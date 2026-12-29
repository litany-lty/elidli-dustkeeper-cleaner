//go:build darwin

package main

import (
	"bufio"
	"bytes"
	"context"
	"encoding/json"

	"fmt"
	"io"
	"net"
	"net/http"
	"os"
	"os/exec"
	"strconv"
	"sync"
	"time"
)

// Each temporary allocation has its own OS process. No PID, path, command,
// executable or callback from a client is accepted by the broker.
const maxLine = 2 << 20
const grace = 30 * time.Second
const proofGap = 30 * time.Second

type operation struct {
	Op      string `json:"op"`
	ID      string `json:"id,omitempty"`
	Name    string `json:"name,omitempty"`
	Kind    string `json:"kind,omitempty"`
	Size    int    `json:"size,omitempty"`
	Data    []byte `json:"data,omitempty"`
	Token   string `json:"token,omitempty"`
	Version uint64 `json:"version,omitempty"`
	Auto    bool   `json:"auto,omitempty"`
	Ready   bool   `json:"ready,omitempty"`
}
type result struct {
	OK      bool     `json:"ok"`
	Error   string   `json:"error,omitempty"`
	ID      string   `json:"id,omitempty"`
	Token   string   `json:"token,omitempty"`
	Data    []byte   `json:"data,omitempty"`
	Port    int      `json:"port,omitempty"`
	Active  int      `json:"active,omitempty"`
	Version uint64   `json:"version,omitempty"`
	Rows    []record `json:"rows,omitempty"`
}

func reject(reason string) result { return result{Error: reason} }
func lines(r io.Reader) *bufio.Scanner {
	s := bufio.NewScanner(r)
	s.Buffer(make([]byte, 4096), maxLine)
	return s
}
func parse(data []byte) (op operation, ok bool) {
	d := json.NewDecoder(bytes.NewReader(data))
	d.DisallowUnknownFields()
	if d.Decode(&op) != nil || d.Decode(new(any)) != io.EOF || len(op.Data) > 1<<20 {
		return operation{}, false
	}
	return op, true
}

type allocation struct {
	sync.Mutex
	kind        string
	size        int
	store       []byte
	file        *os.File
	server      *http.Server
	listener    net.Listener
	connections map[net.Conn]bool
	version     uint64
	last        time.Time
	draining    bool
}

func (a *allocation) activity() { a.last = time.Now(); a.version++ }
func (a *allocation) httpState(c net.Conn, state http.ConnState) {
	a.Lock()
	defer a.Unlock()
	switch state {
	case http.StateNew:
		a.connections[c] = true
	case http.StateClosed, http.StateHijacked:
		delete(a.connections, c)
	}
	a.activity()
}
func (a *allocation) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	if r.URL.Path != "/" || (r.Method != "GET" && r.Method != "HEAD") || r.Host != a.listener.Addr().String() {
		http.NotFound(w, r)
		return
	}
	a.Lock()
	if a.draining {
		a.Unlock()
		http.Error(w, "closing", 503)
		return
	}
	b := bytes.Clone(a.store[:a.size])
	a.Unlock()
	w.Header().Set("Cache-Control", "no-store")
	w.Header().Set("Content-Type", "text/plain; charset=utf-8")
	w.Header().Set("X-Content-Type-Options", "nosniff")
	w.Header().Set("Content-Length", strconv.Itoa(len(b)))
	_, _ = w.Write(b)
}
func (a *allocation) setup(op operation) result {
	if !validAllocation(op) {
		return reject("invalid allocation")
	}
	a.kind = op.Kind
	a.version = 1
	a.last = time.Now()
	answer := result{OK: true, Version: a.version}
	switch a.kind {
	case "scratch":
		file, e := os.CreateTemp("", "whale-private-*")
		if e != nil {
			return reject("scratch unavailable")
		}
		a.file = file
		if os.Remove(file.Name()) != nil {
			file.Close()
			return reject("cannot unlink")
		}
		if file.Truncate(int64(op.Size)) != nil {
			return reject("cannot allocate")
		}
	case "memory", "preview":
		a.store = make([]byte, op.Size)
		for i := 0; i < len(a.store); i += 16384 {
			a.store[i] = 1
		}
		if a.kind == "preview" {
			l, e := net.Listen("tcp4", "127.0.0.1:0")
			if e != nil {
				return reject("listen failed")
			}
			a.listener = l
			a.connections = map[net.Conn]bool{}
			a.server = &http.Server{Handler: a, ConnState: a.httpState, ReadHeaderTimeout: 10 * time.Second, ReadTimeout: 15 * time.Second, WriteTimeout: 15 * time.Second, IdleTimeout: 8 * time.Second, MaxHeaderBytes: 8192}
			answer.Port = l.Addr().(*net.TCPAddr).Port
		}
	}
	if !a.write(op.Data) {
		return reject("write failed")
	}
	if a.server != nil {
		go func() {
			if e := a.server.Serve(a.listener); e != http.ErrServerClosed {
				os.Exit(5)
			}
		}()
	}
	return answer
}
func (a *allocation) write(data []byte) bool {
	if a.file != nil {
		if _, err := a.file.WriteAt(data, 0); err != nil {
			return false
		}
	} else if len(data) > len(a.store) {
		return false
	} else {
		copy(a.store, data)
	}
	a.size = len(data)
	return true
}
func (a *allocation) step(op operation, limit int) result {
	a.Lock()
	defer a.Unlock()
	switch op.Op {
	case "put":
		if len(op.Data) > limit || !a.write(op.Data) {
			return reject("write failed")
		}
		a.activity()
	case "get":
		a.activity()
		if a.file == nil {
			return result{OK: true, Data: bytes.Clone(a.store[:a.size]), Version: a.version}
		}
		b := make([]byte, a.size)
		if _, e := a.file.ReadAt(b, 0); e != nil {
			return reject("read failed")
		}
		return result{OK: true, Data: b, Version: a.version}
	case "probe":
	case "drain":
		if a.version != op.Version || len(a.connections) > 0 || time.Since(a.last) < grace {
			return reject("active")
		}
		a.draining = true
	default:
		return reject("unsupported")
	}
	return result{OK: true, Version: a.version, Active: len(a.connections)}
}
func validAllocation(op operation) bool {
	switch op.Kind {
	case "memory", "scratch":
		return op.Size >= 1 && op.Size <= 16<<20 && len(op.Data) <= op.Size
	case "preview":
		return op.Size >= 1 && op.Size <= 1<<20 && len(op.Data) <= op.Size
	case "slot":
		return op.Size == 0 && len(op.Data) == 0
	}
	return false
}
func worker() int {
	scan := lines(os.Stdin)
	out := json.NewEncoder(os.Stdout)
	if !scan.Scan() {
		return 2
	}
	initial, ok := parse(scan.Bytes())
	if !ok || initial.Op != "create" {
		return 2
	}
	a := &allocation{}
	start := a.setup(initial)
	if out.Encode(start) != nil || !start.OK {
		return 3
	}
	for scan.Scan() {
		op, ok := parse(scan.Bytes())
		if !ok {
			return 3
		}
		reply := a.step(op, initial.Size)
		if op.Op == "drain" && reply.OK {
			if a.server != nil {
				// Stop admission first. Recheck in-flight handlers before exiting.
				if a.server.Shutdown(context.Background()) != nil {
					return 4
				}
			}
			if a.file != nil && a.file.Close() != nil {
				return 4
			}
			if out.Encode(reply) != nil {
				return 4
			}
			return 0
		}
		if out.Encode(reply) != nil {
			return 4
		}
	}
	return 5
}

type workerProcess struct {
	toolPID   int
	toolStart int64
	notified  bool

	cmd     *exec.Cmd
	input   *os.File
	output  *os.File
	decoder *json.Decoder
	done    chan struct{}
	err     error
}

func startWorker(initial operation) (*workerProcess, result) {
	exe, e := os.Executable()
	if e != nil {
		return nil, reject("executable missing")
	}
	in, send, e := os.Pipe()
	if e != nil {
		return nil, reject("pipe failed")
	}
	defer in.Close()
	recv, out, e := os.Pipe()
	if e != nil {
		send.Close()
		return nil, reject("pipe failed")
	}
	defer out.Close()
	cmd := exec.Command(exe, "worker")
	cmd.Stdin = in
	cmd.Stdout = out
	cmd.Env = []string{"PATH=/usr/bin:/bin", "TMPDIR=" + os.TempDir()}
	if cmd.Start() != nil {
		send.Close()
		recv.Close()
		return nil, reject("worker unavailable")
	}
	w := &workerProcess{cmd: cmd, input: send, output: recv, decoder: json.NewDecoder(recv), done: make(chan struct{})}
	go func() { w.err = cmd.Wait(); close(w.done) }()
	r := w.call(initial)
	if !r.OK {
		w.dispose()
		return nil, r
	}
	return w, r
}
func (w *workerProcess) call(op operation) result {
	if w.toolPID > 0 {
		return w.toolStep(op)
	}
	deadline := time.Now().Add(3 * time.Second)
	if w.input.SetWriteDeadline(deadline) != nil || w.output.SetReadDeadline(deadline) != nil {
		return reject("deadline")
	}
	if json.NewEncoder(w.input).Encode(op) != nil {
		return reject("lost")
	}
	var r result
	if w.decoder.Decode(&r) != nil {
		return reject("lost")
	}
	return r
}
func (w *workerProcess) dispose() {
	if !w.notified {
		w.input.Close()
	}
	if w.output != nil {
		w.output.Close()
	}
}
func (w *workerProcess) exit() (bool, bool) {
	if w.toolPID > 0 {
		if birth(w.toolPID) == w.toolStart {
			return false, false
		}
		gone, clear, known := toolStatus(w.toolPID, w.toolStart)
		if !known {
			return false, false
		}
		return gone, clear && w.notified
	}
	select {
	case <-w.done:
		return true, w.err == nil
	default:
		return false, false
	}
}
func portFree(port int) bool {
	if port == 0 {
		return true
	}
	l, e := net.Listen("tcp4", fmt.Sprintf("127.0.0.1:%d", port))
	if e != nil {
		return false
	}
	return l.Close() == nil
}
