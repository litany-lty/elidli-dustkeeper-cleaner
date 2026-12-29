package forage

import (
	"fmt"
	"path/filepath"
	"slices"
	"time"

	"dustkeeper/internal/fsops"
)

// A match at the original location takes precedence over a stomach peer.
// These are observations about installed files, never a release decision.
type nodeCopy struct {
	group             int
	live, hasOriginal bool
	root              *fsops.Root
	before, manifest  Fingerprint
	lock              dependencyLock
	seen              map[string]bool
	exact             map[string]bool
	bytes             int64
}

func openNodeCopy(path string, group int, live bool, deadline time.Time) *nodeCopy {
	if !plainPath(path, false) || !locallyAvailable(path) || !time.Now().Before(deadline) {
		return nil
	}
	fp, err := fingerprint(path)
	if err != nil || !fp.IsDir {
		return nil
	}
	lock, manifest, ok := readDependencyLock(filepath.Join(path, ".package-lock.json"), deadline)
	if !ok || manifest.Device != fp.Device {
		return nil
	}
	r, err := fsops.OpenRoot(path)
	if err != nil {
		return nil
	}
	id, tok, err := r.Stat()
	if err != nil || id.Device != fp.Device || id.Inode != fp.Inode || tok.CTimeNS != fp.ChangeNS || !unchangedLocal(fp) {
		r.Close()
		return nil
	}
	return &nodeCopy{group: group, live: live, root: r, before: fp, manifest: manifest, lock: lock, seen: map[string]bool{}, exact: map[string]bool{}}
}

func (e *Env) peerEvidence(out *SpaceReview, entries []Entry, deadline time.Time) {
	if len(out.Stored) != len(entries) {
		return
	}
	end := minDeadline(deadline, 14*time.Second)
	scan := nodeScan{materialScan: materialScan{
		entries: 144000, dirs: 11000, pairs: 52000, remaining: 896 << 20,
		deadline: end.Add(-min(time.Until(end)/4, 2500*time.Millisecond)),
	}}
	var stored []*nodeCopy
	var pairs [][2]*nodeCopy
	for i, v := range entries {
		if len(stored) >= 8 || !time.Now().Before(scan.deadline) {
			break
		}
		r := &out.Stored[i]
		if v.Kind != KindDeps || len(v.Bites) != 1 || v.Pending != "" || r.EntryID != v.ID || !r.inspected || r.Changed ||
			r.Verdict == nil || r.Verdict.Kind != "keep" || r.Judgment == nil || r.Judgment.Kind != "dependency_match" {
			continue
		}
		b := v.Bites[0]
		if b.Gone || b.PendingTo != "" || b.RestoredTo != "" || filepath.Base(b.Orig) != "node_modules" || r.Path != b.Stored ||
			!e.insideHome(b.Stored) || !e.insideHome(b.Orig) || e.excludedStored(b.Stored) || e.isProtected(b.Orig) ||
			v.ID != "" && (!v.DigestPaused || !e.validBite(v.ID, b)) {
			continue
		}
		a := openNodeCopy(b.Stored, i, false, scan.deadline)
		if a == nil {
			continue
		}
		defer a.root.Close()
		if want := b.Print; want.Inode != 0 {
			want.Tree = ""
			want.Device = a.before.Device
			if !want.matches(a.before) {
				continue
			}
		}
		stored = append(stored, a)
		if c := openNodeCopy(b.Orig, i, true, scan.deadline); c != nil {
			defer c.root.Close()
			pairs = append(pairs, [2]*nodeCopy{a, c})
		}
	}
	// Check the most closely related installed sets first. Cap work across
	// all pairs, including rejected files and incomplete directory listings.
	var peers [][2]*nodeCopy
	for i, a := range stored {
		for _, b := range stored[i+1:] {
			peers = append(peers, [2]*nodeCopy{a, b})
		}
	}
	distance := func(p [2]*nodeCopy) int {
		n := len(p[0].lock.Packages) - len(p[1].lock.Packages)
		return max(n, -n)
	}
	slices.SortStableFunc(peers, func(a, b [2]*nodeCopy) int { return distance(a) - distance(b) })
	for _, pair := range append(pairs, peers...) {
		a, b := pair[0], pair[1]
		if !scan.available() {
			break
		}
		if a.before.sameObject(b.before) || a.manifest.sameObject(b.manifest) || a.hasOriginal && b.hasOriginal {
			continue
		}
		scan.roots = [2]*fsops.Root{a.root, b.root}
		scan.pair = pair
		scan.found = scan.found[:0]
		scan.walk([2]*fsops.Dir{}, "", "", 0)
		for _, m := range scan.found {
			for i, c := range pair {
				fp := m.files[i]
				if c.live || c.hasOriginal || c.seen[fp.Path] {
					continue
				}
				c.seen[fp.Path] = true
				if i == 0 {
					c.bytes += m.bytes
				} else {
					c.bytes += m.other
				}
			}
		}
		if b.live && a.bytes > 0 {
			a.hasOriginal = true
		}
	}
	if !scan.valid(end) {
		return
	}
	for _, a := range stored {
		r := &out.Stored[a.group]
		if a.bytes <= 0 || a.bytes > r.Bytes {
			continue
		}
		kind, label, where := "peer", "相同组件仍在暂存中", "其他暂存组"
		if a.hasOriginal {
			kind, label, where = "matched_parts", "原项目已有相同组件", "原项目"
		}
		note := fmt.Sprintf("%s有 %d 个同版本、同路径文件与暂存逐字节一致，占 %s。", where, len(a.seen), displaySize(a.bytes))
		if len(a.exact) > 0 {
			note += fmt.Sprintf("其中 %d 个包的目录和全部文件内容相同。", len(a.exact))
		}
		if a.bytes < r.Bytes {
			note += "其余 " + displaySize(r.Bytes-a.bytes) + " 未核实。"
		}
		if !a.hasOriginal {
			note += "相同件也在胃里，不能互相当作外部保留件。"
		}
		r.Verdict = verdict(kind, label, note+r.Judgment.Note, a.bytes)
	}
}
