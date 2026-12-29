package forage

import (
	"bytes"
	"encoding/hex"
	"encoding/json"
	"regexp"
	"strconv"
	"strings"
	"unicode/utf8"

	"dustkeeper/internal/strictjson"
)

const (
	captureLogLimit   = 8 << 20
	captureEditLimit  = 1 << 20
	captureFrameLimit = 10000 // exactly four digits
)

type captureManifest struct {
	sum         [32]byte
	states      map[string]int
	interrupted bool
}

// State content is private. Only retain lengths, never the route, seed, a
// path, or a value that could later be mistaken for a filesystem selector.
func captureStates(raw json.RawMessage) int {
	if len(raw) < 2 || raw[0] != '[' {
		return 0
	}
	d := json.NewDecoder(bytes.NewReader(raw))
	if _, err := d.Token(); err != nil {
		return 0
	}
	var v json.RawMessage
	n := 0
	for d.More() {
		if n >= captureFrameLimit || d.Decode(&v) != nil || len(v) == 0 || (v[0] != '{' && v[0] != '[') {
			return 0
		}
		n++
	}
	return n
}

func parseCaptureManifest(raw []byte, movie bool) (captureManifest, bool) {
	var bad captureManifest
	var m map[string]json.RawMessage
	if len(raw) > captureLogLimit || bytes.Count(raw, []byte(",")) > 320000 || strictjson.Unmarshal(raw, &m, strictjson.Options{MaxDepth: 24, MaxBytes: captureLogLimit}) != nil || len(m) > 96 {
		return bad, false
	}
	var fps float64
	var sum string
	var errors []json.RawMessage
	if json.Unmarshal(m["fps"], &fps) != nil || fps < 1 || fps > 240 ||
		json.Unmarshal(m["sha"], &sum) != nil || len(sum) != 64 ||
		json.Unmarshal(m["errors"], &errors) != nil || errors == nil || len(errors) > 1024 {
		return bad, false
	}
	out := captureManifest{states: map[string]int{}, interrupted: len(errors) > 0}
	if _, err := hex.Decode(out.sum[:], []byte(sum)); err != nil {
		return bad, false
	}
	if complete, found := m["complete"]; movie || found {
		if string(complete) != "true" && string(complete) != "false" {
			return bad, false
		}
		out.interrupted = out.interrupted || string(complete) != "true"
	}
	if movie {
		for key, v := range m {
			if key == "errors" || key == "path" || key == "route" || key == "size" || len(key) > 100 || !goalComponent(key) {
				continue
			}
			// Keys are looked up with actual directory names. No path is
			// ever constructed from the manifest, including channel names.
			if n := captureStates(v); n > 0 {
				out.states[key] = n
			}
		}
	} else {
		for _, key := range []string{"route", "seed", "path"} {
			v := m[key]
			if len(v) == 0 || bytes.Equal(v, []byte(`""`)) || v[0] == 'n' || v[0] == 't' || v[0] == 'f' ||
				key == "seed" && (v[0] == '[' || v[0] == '{' || len(v) > 256) {
				return bad, false
			}
		}
		if n := captureStates(m["states"]); n > 0 {
			out.states[""] = n
		}
	}
	return out, len(out.states) > 0
}

// Parse one literal assignment, not Python. A second assignment, a computed
// endpoint, a string escape or a trailing expression invalidates the list.
// Intervals are half-open, matching the source frame numbers used by a cut.
type captureInterval struct{ first, end int }
type captureShots map[string][]captureInterval

var captureAssignment = regexp.MustCompile(`(?m)^[\t ]*shots[\t ]*(?:[.:+*/-]?=|\.|\[)`)
var captureStart = regexp.MustCompile(`^shots[\t ]*=$`)
var captureTuple = regexp.MustCompile(`^\s*\(\s*(?:'([\pL\pN_-]{1,80})'|"([\pL\pN_-]{1,80})")\s*,\s*(0|[1-9][0-9]{0,3})\s*,\s*([1-9][0-9]{0,3}|10000)\s*\)\s*`)

func parseCaptureShots(data []byte) captureShots {
	if len(data) > captureEditLimit || !utf8.Valid(data) || bytes.IndexByte(data, 0) >= 0 {
		return nil
	}
	matches := captureAssignment.FindAllIndex(data, 2)
	if len(matches) != 1 || !captureStart.Match(data[matches[0][0]:matches[0][1]]) {
		return nil
	}
	before := data[:matches[0][0]]
	if bytes.Contains(before, []byte(`"""`)) || bytes.Contains(before, []byte("'''")) {
		return nil
	}
	raw := strings.TrimLeft(string(data[matches[0][1]:]), " \t")
	if !strings.HasPrefix(raw, "[") {
		return nil
	}
	raw = raw[1:]
	out := captureShots{}
	for n := 0; n < 2048; n++ {
		m := captureTuple.FindStringSubmatch(raw)
		if m == nil {
			return nil
		}
		a, _ := strconv.Atoi(m[3])
		b, _ := strconv.Atoi(m[4])
		if b <= a {
			return nil
		}
		key := m[1] + m[2]
		out[key] = append(out[key], captureInterval{a, b})
		raw = raw[len(m[0]):]
		hasComma := strings.HasPrefix(raw, ",")
		if hasComma {
			raw = strings.TrimLeft(raw[1:], " \t\r\n")
		}
		if strings.HasPrefix(raw, "]") {
			rest, _, _ := strings.Cut(raw[1:], "\n")
			if rest = strings.TrimSpace(rest); rest == "" || strings.HasPrefix(rest, "#") {
				return out
			}
			return nil
		}
		if !hasComma {
			return nil
		}
	}
	return nil
}
