package forage

import (
	"strings"
	"time"
)

// A selection contains evidence identifiers, never a caller-supplied path.
// The only permitted extension is a web recheck: its outer time authorizes
// this pass, its older manifest fixes the exact members and their age cutoff.
type manifestID struct {
	id, key string
	at      time.Time
}
type diskTicket struct {
	id       string
	at       time.Time
	original manifestID
}

func readTicket(id, kinds string, now time.Time) (diskTicket, bool) {
	if len(id) < 3 || id[1] != '.' || !strings.ContainsRune(kinds, rune(id[0])) {
		return diskTicket{}, false
	}
	token, previous, narrow := strings.Cut(id[2:], "~")
	at, key, err := releaseTime(token)
	if err != nil || now.Before(at) {
		return diskTicket{}, false
	}
	t := diskTicket{id, at, manifestID{id, key, at}}
	if narrow {
		stamp, digest, ok := strings.Cut(previous, "~")
		if id[0] != 'w' || !ok || len(previous) > 47 {
			return diskTicket{}, false
		}
		prior := stamp + "." + key + "." + digest
		issued, _, err := releaseTime(prior)
		if err != nil || issued.After(at) {
			return diskTicket{}, false
		}
		t.original = manifestID{"w." + prior, key, issued}
	}
	return t, true
}

func (t diskTicket) expired(now time.Time) bool {
	return now.Before(t.at) || now.Sub(t.at) > releaseLifetime
}

type diskBatch struct {
	at   time.Time
	rows []diskTicket
	need map[byte]map[string]bool
}

// A typed batch can only combine distinct objects from one live inventory.
// No resolution or I/O occurs until the entire request passes.
func selectDisk(ids []string, kinds string, maxItems int, now time.Time) (diskBatch, bool) {
	if len(ids) == 0 || len(ids) > maxItems {
		return diskBatch{}, false
	}
	b := diskBatch{need: map[byte]map[string]bool{}}
	seen := map[string]bool{}
	for _, id := range ids {
		t, ok := readTicket(id, kinds, now)
		k := t.original.key
		if !ok || seen[k] || t.expired(now) || !b.at.IsZero() && !t.at.Equal(b.at) {
			return diskBatch{}, false
		}
		b.at = t.at
		b.rows = append(b.rows, t)
		if b.need[id[0]] == nil {
			b.need[id[0]] = map[string]bool{}
		}
		b.need[id[0]][k], seen[k] = true, true
	}
	return b, true
}

// Sources come exclusively from the live local inventory under the lock.
// Discovery and staging share this index. Automatic grants never enter it.
type diskSource struct {
	web      webLocation
	cache    diskTarget
	compiler ReviewEvidence
	entryID  string
	file     DiskItem
}

func (e *Env) resolveDisk(b diskBatch, l *Ledger, deadline time.Time, minimum int64) map[string]diskSource {
	sources := map[string]diskSource{}
	put := func(kind byte, path string, source diskSource) {
		key := pathID(path)
		if b.need[kind][key] {
			sources[key] = source
		}
	}
	if want := b.need['f']; len(want) > 0 {
		rows, _, _ := collectInventory(e, deadline, minimum, false, want)
		for _, v := range rows {
			put('f', v.Path, diskSource{file: v})
		}
	}
	if b.need['b'] != nil {
		r := DiskReport{}
		r.inspectBlender(e, deadline)
		for _, v := range r.Items {
			put('b', v.Path, diskSource{file: v})
		}
	}
	if b.need['w'] != nil {
		for _, loc := range e.webLocations(deadline) {
			put('w', loc.path, diskSource{web: loc})
		}
	}
	if b.need['h'] != nil {
		for _, t := range e.diskTargets(deadline) {
			if t.format != "" {
				put('h', t.path, diskSource{cache: t})
			}
		}
	}
	if b.need['g'] != nil {
		for _, v := range l.Entries {
			if v.State == StateInStomach && v.Kind == "fed" && len(v.Bites) == 1 {
				put('g', v.Bites[0].Stored, diskSource{entryID: v.ID})
			}
		}
	}
	if b.need['c'] != nil {
		r := DiskReport{}
		r.inspectTemporary(e, deadline)
		for _, w := range r.Items {
			for _, hint := range w.Evidence {
				if compilerTitle(hint.Kind) != "" && e.compilerRoot(hint.Path) == w.Path {
					put('c', hint.Path, diskSource{compiler: hint})
				}
			}
		}
	}
	return sources
}

func (e *Env) selectedCache(t diskTarget, v manifestID, deadline time.Time) (Measure, string) {
	if t.format == "" || v.key != pathID(t.path) || e.isProtected(t.path) || !plainPath(t.path, false) {
		return Measure{}, "缓存位置已变化或受保护"
	}
	m := e.measurePath(t.path, deadline, nil)
	if !m.Complete || releaseID(v.at, m) != strings.TrimPrefix(v.id, "h.") {
		return Measure{}, "缓存已变化或无法完整核对，请重新盘点"
	}
	return m, ""
}
