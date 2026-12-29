package forage

import (
	"os"
	"path/filepath"
	"sort"
	"time"

	"golang.org/x/sys/unix"
)

// An identical frame in a different cut, or repeated in a hold, still
// belongs to its sequence. The evidence here can never select a file.
type goalFrame struct {
	path string
	stat unix.Stat_t
	info *FrameEvidence
}

func (g *goalScan) frameEvidence(report *DiskReport) map[string]*FrameEvidence {
	if report == nil {
		return nil
	}
	until := minDeadline(g.deadline, 28*time.Second)
	remaining := int64(12 << 30)
	rows := map[string]*FrameEvidence{}
	sizes := map[int64][]goalFrame{}
	visited := 0
	extraChecked, extraOK := false, false
	active := func() bool { return visited < 90000 && time.Now().Before(until) && g.plan.Read < goalMaxRead }
	for _, v := range report.Items {
		if v.Frames == nil || v.Group != "sequence" || rows[v.Path] != nil {
			continue
		}
		fact := &FrameEvidence{Count: v.Frames.Count, Nearby: len(v.Frames.Videos), Note: v.Reason}
		rows[v.Path] = fact
		if !v.Exact || !active() || fact.Count < 12 || fact.Count > 30000 {
			continue
		}
		dir := v.Path
		project, ok := frameProject(g.e, dir)
		if !ok || !g.e.eligibleFolder(dir, g.dev) {
			fact.Note = "目录受保护或无法核实，保留整组帧。"
			continue
		}
		if project.source == "聚宝盆" {
			if !extraChecked {
				extraChecked = true
				extraOK = g.trackOpened(g.e.rel(jubaopenWork))
			}
			if !extraOK {
				fact.Note = "无法核对使用情况，已跳过内容比对。"
				continue
			}
		}
		var ds unix.Stat_t
		if unix.Lstat(dir, &ds) != nil || !g.e.goalAncestors(&goalFile{path: dir, stat: ds}) {
			fact.Note = "上级目录受保护或状态无法核实，已跳过内容比对。"
			for p := filepath.Dir(dir); p != g.e.Home && p != "/"; p = filepath.Dir(p) {
				if _, err := os.Lstat(filepath.Join(p, ".git")); err == nil {
					fact.Note = "位于版本库，保留原有帧号和目录。未读取帧内容。"
					break
				}
			}
			continue
		}
		reader, err := (directoryScope{dev: g.dev}).read(dir, &ds, 0)
		if err != nil {
			continue
		}
		var list []goalFrame
		var allocated int64
		for name := range reader.entries(256, func() bool { return !active() }) {
			visited++
			if !frameImage.MatchString(name) {
				continue
			}
			s, err := reader.member(name)
			if err != nil || s.Mode&unix.S_IFMT != unix.S_IFREG || s.Flags != 0 || s.Nlink != 1 || s.Size <= 0 || s.Size > 64<<20 ||
				s.Blocks <= 0 || s.Blocks > 1<<18 || s.Btim.Nano() <= 0 || s.Mtim.Nano() <= 0 ||
				s.Btim.Nano() > g.cutoff || s.Mtim.Nano() > g.cutoff || g.e.goalReserved(s) {
				continue
			}
			path := filepath.Join(dir, name)
			if protectedBy(g.e.userAvoid, path, true) || !g.clear(&goalFile{path: path}) {
				continue
			}
			list = append(list, goalFrame{path, s, fact})
			allocated += s.Blocks * 512
		}
		reader.Close()
		if reader.err != nil || len(list) != fact.Count || allocated != v.Bytes {
			fact.Note = "存在近期写入、受保护或未能完整复核的帧，已保留整组。"
			continue
		}
		fact.Complete = true
		for _, f := range list {
			sizes[f.stat.Size] = append(sizes[f.stat.Size], f)
		}
	}
	// Compare only repeated lengths. A size match alone is not evidence.
	keys := duplicateSizes(sizes, nil)
	if g.buf == nil {
		g.buf = make([]byte, 512<<10)
	}
	for _, size := range keys {
		group := sizes[size]
		sort.Slice(group, func(i, j int) bool { return group[i].path < group[j].path })
		byHash := map[[32]byte][]goalFrame{}
		for _, f := range group {
			if !active() || size > remaining || size > goalMaxRead-g.plan.Read {
				f.info.Complete = false
				continue
			}
			remaining -= size
			sum, ok := g.frameHash(f, until)
			if !ok {
				f.info.Complete = false
				continue
			}
			byHash[sum] = append(byHash[sum], f)
		}
		for _, same := range byHash {
			if len(same) < 2 {
				continue
			}
			var live []goalFrame
			for _, f := range same {
				if !goalLive(f.path, f.stat, true) {
					f.info.Complete = false
					continue
				}
				live = append(live, f)
			}
			if len(live) < 2 {
				continue
			}
			for i, f := range live {
				f.info.Matching++
				if i > 0 {
					f.info.Extra += f.stat.Blocks * 512
				}
			}
		}
	}
	return rows
}

func (g *goalScan) frameHash(f goalFrame, until time.Time) ([32]byte, bool) {
	var proof [32]byte
	fd, err := unix.Open(f.path, goalRead, 0)
	if err != nil {
		return proof, false
	}
	defer unix.Close(fd)
	matches := func() bool {
		var s unix.Stat_t
		return unix.Fstat(fd, &s) == nil && goalSame(s, f.stat) && s.Ctim == f.stat.Ctim && goalLive(f.path, s, true)
	}
	if !matches() {
		return proof, false
	}
	r := contentRead{fd, f.stat.Size, g.buf, &g.plan.Read, func() bool { return !time.Now().Before(until) }, nil}
	digest, ok := r.digest(0, false)
	return digest, ok && matches()
}
