package main

import (
	"bytes"
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"reflect"
	"strings"
	"testing"

	"dustkeeper/internal/forage"
)

// A non-canonical fixture HOME also keeps the macOS-only native-user probes
// (shared temporary directory, system Blender cache) out of these tests.
func assistHome(t *testing.T) string {
	t.Helper()
	home := t.TempDir()
	t.Setenv("HOME", home+"/.")
	env, err := forage.NewEnv("")
	if err != nil || os.Getenv("HOME") == env.Home {
		t.Fatal("expected isolated fixture", err)
	}
	return env.Home
}

func TestAssistCLIRejectsOverridesAndAmbiguousCalls(t *testing.T) {
	home := assistHome(t)
	for _, args := range [][]string{
		{}, {"-json"}, {"--json=false"}, {"--json=true"}, {"--json", "--json"}, {"--json", "--"}, {"--json", "--query"}, {"--json", "--query", ""},
		{"--json", "--query", "--confirm"}, {"--json", "--query", "/PrivateName"}, {"--json", "--query", "ok --path"},
		{"--json", "--scope", "all", "--scope", "large"}, {"--json", "--query", "A", "--query", "B"}, {"--json", "--budget", "1s", "--budget", "10s"},
		{"--json", "--budget", "0s"}, {"--json", "--budget", "2m1ns"}, {"--json", "--scope", "../PrivateName"}, {"--json", "--scope=large"},
		{"--json", "--scope", "recent"}, {"--json", "--query", "private", "stage-disk"}, {"--json", "--progress"},
		{"--json", "--json", "--confirm"}, {"--json", "--id", "PrivateName"}, {"--json", "--data", home}, {"--json", "--ids", "PrivateName"},
		{"--json", "--home", home}, {"--json", "--path", home}, {"--json", "--confirm"}, {"--json", "--snacks"}, {"--json", "--always"}, {"--json", "--model", "PrivateName"},
	} {
		var out, errw bytes.Buffer
		if code := run(append([]string{"assist"}, args...), &out, &errw); code != 2 || !json.Valid(out.Bytes()) || errw.Len() != 0 || strings.Contains(out.String(), home) || strings.Contains(out.String(), "PrivateName") {
			t.Fatalf("invalid args %q -> %d %s %s", args, code, out.String(), errw.String())
		}
	}
	var out, errw bytes.Buffer
	if run([]string{"assist-mcp", "--home", home}, &out, &errw) != 2 || out.Len() != 0 || strings.Contains(errw.String(), home) {
		t.Fatal("MCP accepted command-line flags")
	}
	if entries, err := os.ReadDir(home); err != nil || len(entries) != 0 {
		t.Fatal("invalid request made changes", entries, err)
	}
}

const assistInit = `{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"local-agent","version":"1"}}}`
const assistReady = `{"jsonrpc":"2.0","method":"notifications/initialized"}`

func TestAssistCLIAndMCPExposeOnlyReadOnlyAggregates(t *testing.T) {
	home := assistHome(t)
	frames := filepath.Join(home, "Documents/dongmanmake/renders/PrivateName/frames")
	if err := os.MkdirAll(frames, 0700); err != nil {
		t.Fatal(err)
	}
	payload := bytes.Repeat([]byte("x"), 1536<<10)
	for i := 1; i <= 12; i++ {
		if err := os.WriteFile(filepath.Join(frames, fmt.Sprintf("frame%03d.png", i)), payload, 0600); err != nil {
			t.Fatal(err)
		}
	}
	report := func() forage.AssistReport {
		var out, errw bytes.Buffer
		if code := run([]string{"assist", "--json", "--query", "privateNAME 焦糖爆米花", "--scope", "projects", "--budget", "5s"}, &out, &errw); code != 0 || errw.Len() > 0 {
			t.Fatal(code, out.String(), errw.String())
		}
		var r forage.AssistReport
		if json.Unmarshal(out.Bytes(), &r) != nil || strings.Contains(strings.ToLower(out.String()), "privatename") || strings.Contains(out.String(), home) {
			t.Fatal(out.String())
		}
		return r
	}
	first := report()
	if !first.ReadOnly || first.Matched != 1 || first.Bytes < 16<<20 || len(first.Groups) != 1 || first.Groups[0].Decision != "keep" || first.Groups[0].Dish != "焦糖爆米花" {
		t.Fatal(first)
	}
	data := filepath.Join(home, ".dustkeeper-pet")
	if _, err := os.Stat(data); !os.IsNotExist(err) {
		t.Fatal("inventory created state")
	}
	if err := os.Mkdir(data, 0700); err != nil {
		t.Fatal(err)
	}
	config := filepath.Join(data, "config.json")
	// Valid opt-ins must not turn a tool call into tick, maintenance or a scan that writes a menu.
	cfg := []byte(`{"auto_snacks":true,"auto_snacks_consent":"4483db80-d174-43ec-81b2-2db70164ef76","auto_sort":true,"auto_sort_consent":"a56ce952-63ed-48a1-a92d-a1644d318b8f"}`)
	if err := os.WriteFile(config, cfg, 0600); err != nil {
		t.Fatal(err)
	}
	input := strings.Join([]string{assistInit, assistReady,
		`{"jsonrpc":"2.0","id":2,"method":"tools/list"}`,
		`{"jsonrpc":"2.0","id":"try1","method":"tools/call","params":{"name":"assist","arguments":{"scope":"projects","query":"PrivateName 焦糖爆米花","budget":"5s"},"_meta":{"progressToken":3}}}`,
	}, "\n") + "\n"
	var reply bytes.Buffer
	if code := serveAssist(strings.NewReader(input), &reply); code != 0 {
		t.Fatal(code)
	}
	for _, s := range []string{"PrivateName", "frame001", home, "stage_id", "ticket", "consent", "4483db80"} {
		if strings.Contains(reply.String(), s) {
			t.Fatal(reply.String())
		}
	}
	type response struct {
		Result struct {
			Protocol string `json:"protocolVersion"`
			Tools    []struct {
				Name        string
				Annotations struct {
					ReadOnly bool `json:"readOnlyHint"`
				}
			}
			Structured forage.AssistReport `json:"structuredContent"`
			Content    []struct{ Text string }
		}
	}
	var responses []response
	for _, line := range bytes.Split(bytes.TrimSpace(reply.Bytes()), []byte("\n")) {
		var r response
		if err := json.Unmarshal(line, &r); err != nil {
			t.Fatal(err)
		}
		responses = append(responses, r)
	}
	if len(responses) != 3 || responses[0].Result.Protocol != "2025-06-18" || len(responses[1].Result.Tools) != 1 || responses[1].Result.Tools[0].Name != "assist" || !responses[1].Result.Tools[0].Annotations.ReadOnly {
		t.Fatal(reply.String())
	}
	last := responses[2].Result
	var decoded forage.AssistReport
	if len(last.Content) != 1 || json.Unmarshal([]byte(last.Content[0].Text), &decoded) != nil || !reflect.DeepEqual(first, decoded) || !reflect.DeepEqual(first, last.Structured) {
		t.Fatal(reply.String())
	}
	if entries, err := os.ReadDir(data); err != nil || len(entries) != 1 || entries[0].Name() != "config.json" {
		t.Fatal("unexpected state", entries, err)
	}
	if got, err := os.ReadFile(config); err != nil || !bytes.Equal(got, cfg) {
		t.Fatal("preferences changed", err)
	}
	for i := 1; i <= 12; i++ {
		if got, err := os.ReadFile(filepath.Join(frames, fmt.Sprintf("frame%03d.png", i))); err != nil || !bytes.Equal(got, payload) {
			t.Fatal("frame changed", i, err)
		}
	}
	// A long-lived, already initialized process must honor changes on disk.
	var session assistSession
	session.message([]byte(assistInit))
	session.message([]byte(assistReady))
	matches := func(id int) int {
		req := fmt.Sprintf(`{"jsonrpc":"2.0","id":%d,"method":"tools/call","params":{"name":"assist"}}`, id)
		reply := session.message([]byte(req))
		result, _ := reply["result"].(rpcObject)
		report, _ := result["structuredContent"].(*forage.AssistReport)
		if report == nil {
			t.Fatal(reply)
		}
		return report.Matched
	}
	if matches(2) != 1 {
		t.Fatal("missing fixture")
	}
	if err := os.WriteFile(config, []byte(`{"protect":["Documents/dongmanmake/renders/PrivateName"]}`), 0600); err != nil {
		t.Fatal(err)
	}
	if got := report(); got.Matched != 0 || got.Groups == nil || matches(3) != 0 {
		t.Fatal("protection not respected", got)
	}
}

func TestAssistMCPCannotDispatchOtherCommands(t *testing.T) {
	home := assistHome(t)
	var s assistSession
	call := func(line string) rpcObject { return s.message([]byte(line)) }
	for _, label := range []string{"Claude Desktop", "Anthropic", "ＣＬＡＵＤＥ"} {
		var denied assistSession
		if denied.message([]byte(strings.Replace(assistInit, "local-agent", label, 1)))["error"] == nil ||
			denied.message([]byte(assistInit))["error"] == nil {
			t.Fatal(label)
		}
	}
	list := `{"jsonrpc":"2.0","id":2,"method":"tools/list"}`
	if call(list)["result"] != nil || call(assistInit)["error"] != nil || call(list)["result"] != nil || call(assistReady) != nil || call(list)["result"] == nil {
		t.Fatal("initialization order")
	}
	if call(`{"jsonrpc":"2.0","method":"tools/call","params":{"name":"assist"}}`) != nil {
		t.Fatal("notification dispatched")
	}
	for _, line := range []string{
		`{"jsonrpc":"2.0","id":4,"method":"tick"}`,
		`{"jsonrpc":"2.0","id":4,"method":"resources/read","params":{"uri":"file:///PrivateName"}}`,
		`{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"care-apply"}}`,
		`{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"assist","confirm":true}}`,
		`{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"assist","_meta":{"path":"PrivateName"}}}`,
		`{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"assist","arguments":{"scope":"all","scope":"large"}}}`,
		`{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"assist","arguments":{"query":"../PrivateName"}}}`,
		`{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"assist","arguments":{"query":null}}}`,
		`{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"assist","arguments":{"QuErY":"PrivateName"}}}`,
		`{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"assist","arguments":{"home":"PrivateName","confirm":"true"}}}`,
		`{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"assist","arguments":{"query":"foo","ids":"PrivateName"}}}`,
		`{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"assist","arguments":{"budget":"3m"}}}`,
		`{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"assist","arguments":null}}`,
		`{"jsonrpc":"2.0","id":null,"method":"tools/call","params":{"name":"assist"}}`, `[]`, `null`, `{} {}`,
	} {
		r := call(line)
		b, _ := json.Marshal(r)
		if r["error"] == nil || strings.Contains(string(b), "PrivateName") {
			t.Fatalf("%s -> %s", line, b)
		}
	}
	if entries, err := os.ReadDir(home); err != nil || len(entries) != 0 {
		t.Fatal("unexpected file", entries, err)
	}
}

func TestAssistErrorsDoNotReflectLocalData(t *testing.T) {
	home := assistHome(t)
	if err := os.Mkdir(filepath.Join(home, ".dustkeeper-pet"), 0700); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(home, ".dustkeeper-pet/config.json"), []byte(`{"PrivateName":1,"PrivateName":2}`), 0600); err != nil {
		t.Fatal(err)
	}
	var out, errw bytes.Buffer
	if code := run([]string{"assist", "--json"}, &out, &errw); code != 1 || !json.Valid(out.Bytes()) || errw.Len() != 0 || strings.Contains(out.String(), home) || strings.Contains(out.String(), "PrivateName") {
		t.Fatal(code, out.String())
	}
}
