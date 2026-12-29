package forage

import (
	"image/jpeg"
	"image/png"
	"io"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"time"

	"golang.org/x/sys/unix"
)

func (i *renderIndex) captureGroup(a *usageArea, area, dir string) (captureFinding, bool) {
	c := i.captures
	v := captureFinding{area: area, partial: a.Partial}
	g := &v.group
	g.Folder, _ = filepath.Rel(i.g.e.rel("Documents"), dir)
	g.Format, g.Kind, g.Source, g.Status, g.ReadOnly = "preview", "preview", "unknown", "unknown", true
	root, tag := filepath.Dir(dir), filepath.Base(dir)
	log, take := c.files[filepath.Join(dir, "take.json")]
	run, play := c.files[filepath.Join(dir, "play.json")]
	rec, movie := c.files[filepath.Join(root, "record.json")]
	movie = movie && filepath.Base(root) == "movie"
	if play && (take || movie) || (take && movie) || !contains(area, root) {
		return v, false
	}
	if take {
		g.Format = "take"
	} else if play {
		g.Format = "play"
		log = run
	} else if movie {
		g.Format = "record"
		log = rec
		root = filepath.Dir(root)
	} else if !capturePreview.MatchString(filepath.Base(root) + "/" + tag) {
		return v, false
	}
	if !contains(area, root) {
		return v, false
	}
	for p := dir; ; p = filepath.Dir(p) {
		var st unix.Stat_t
		if unix.Lstat(p, &st) != nil || !i.g.e.eligibleFolder(p, i.g.dev) || protectedBy(i.g.e.userAvoid, p, true) {
			return v, false
		}
		v.dirs = append(v.dirs, renderWitness{p, st})
		if p == area {
			break
		}
		if filepath.Dir(p) == p {
			return v, false
		}
	}
	if !i.g.e.goalAncestors(&goalFile{path: dir, stat: v.dirs[0].stat}) {
		return v, false
	}
	var states int
	var m captureManifest
	var edits captureCut
	if play {
		raw, ok := i.captureWitness(run, 256<<10)
		if !ok {
			return v, false
		}
		m, ok = parsePlayManifest(raw, tag)
		if !ok {
			return v, false
		}
		states = m.states[""]
		v.files = append(v.files, log)
		g.Kind = "unknown"
	} else if movie || take {
		var found bool
		m, found = c.logs[log.path]
		if !found {
			raw, ok := i.captureWitness(log, captureLogLimit)
			if !ok {
				return v, false
			}
			m, _ = parseCaptureManifest(raw, movie)
			c.logs[log.path] = m
		}
		channel := ""
		if movie {
			channel = tag
		}
		states = m.states[channel]
		if states == 0 {
			return v, false
		}
		v.files = append(v.files, log)
		edits = i.captureEdits(root)
		v.files = append(v.files, edits.evidence...)
		g.Kind = "unknown"
	}
	set, ok := i.captureFrames(&v, dir)
	if !ok {
		return v, false
	}
	if w := c.video[a]; w.path != "" && i.allowed(w.path, w.stat) && goalLive(w.path, w.stat, true) {
		g.VideoHint = true
		v.files = append(v.files, w)
	}
	if movie || take || play {
		g.Source = i.captureSource(a, &v, m.sum)
		if play {
			g.Total = states
			g.Status = "unknown"
			samples := m.states["samples"]
			switch {
			case samples > 0 && samples < states && set.last < states:
				g.Total = samples
				if samples == g.Count {
					g.Status = "sampled"
				} else if samples > g.Count {
					g.Status = "missing"
				}
			case g.Step == 1 && set.present[0] && set.last == states-1 && g.Count == states:
				g.Status = "complete"
			case samples == states && g.Count < states && set.last < states:
				g.Status = "missing"
			case samples == 0 && g.Count == states && set.last >= states:
				g.Status = "sampled"
			}
			if m.interrupted {
				g.Status = "incomplete"
			}
		} else {
			set.classify(g, states, m.interrupted, edits, tag)
		}
		if set.written > log.stat.Mtim.Nano() && g.Status == "complete" {
			g.Status = "unknown"
			if g.Kind == "trial" {
				g.Kind = "unknown"
			}
			g.Reason = "原帧晚于录制日志，可能已经改动。"
			return v, true
		}
	}
	g.Reason = captureReason(*g)
	return v, true
}

type captureSet struct {
	present [captureFrameLimit]bool
	last    int
	contact bool
	written int64
}

func (i *renderIndex) captureFrames(v *captureFinding, dir string) (*captureSet, bool) {
	f, err := (directoryScope{dev: i.g.dev}).read(dir, nil, captureFrameLimit+64)
	if err != nil {
		return nil, false
	}
	defer f.Close()
	if len(f.names) == 0 {
		return nil, false
	}
	fd, names, g := f.fd, f.names, &v.group
	set := &captureSet{}
	var width, height int
	var latest int64
	var pattern string
	for _, name := range names {
		if !i.captureReady() {
			return nil, false
		}
		i.captures.visited++
		match := frameImage.FindStringSubmatch(name)
		if match == nil {
			if g.Format == "play" && (name == "play.json" || name == "track.json" || name == "captured.log" || name == "support.json") {
				if name == "play.json" {
					continue
				}
				var st unix.Stat_t
				p := filepath.Join(dir, name)
				if unix.Fstatat(fd, name, &st, unix.AT_SYMLINK_NOFOLLOW) != nil || !i.allowed(p, st) {
					return nil, false
				}
				v.files = append(v.files, renderWitness{p, st})
			} else if name == "all.jpg" {
				_, _, w, _, ok := i.captureImage(fd, dir, name)
				if !ok {
					return nil, false
				}
				set.contact = true
				v.files = append(v.files, w)
			} else if name == ".DS_Store" {
				var st unix.Stat_t
				if unix.Fstatat(fd, name, &st, unix.AT_SYMLINK_NOFOLLOW) != nil || !i.allowed(filepath.Join(dir, name), st) {
					return nil, false
				}
				v.files = append(v.files, renderWitness{filepath.Join(dir, name), st})
			} else if name != "take.json" || g.Format != "take" {
				// A different media layout, uninspected sibling or another
				// manifest could change the meaning of the numbered set.
				return nil, false
			}
			continue
		}
		ext := strings.ToLower(filepath.Ext(name))
		if ext != ".png" && ext != ".jpg" && ext != ".jpeg" {
			return nil, false
		}
		if g.Format == "play" && (match[1] != "" || len(match[2]) < 3 || len(match[2]) > 4 || ext != ".jpg") {
			return nil, false
		}
		if g.Format != "play" && g.Format != "preview" && (len(name) != 8 || len(match[2]) != 4 || !strings.HasSuffix(name, ".jpg")) {
			return nil, false
		}
		index, err := strconv.Atoi(match[2])
		if err != nil || index < 0 || index >= captureFrameLimit || set.present[index] {
			return nil, false
		}
		shape := match[1] + strconv.Itoa(len(match[2])) + ext
		w, h, file, private, ok := i.captureImage(fd, dir, name)
		if !ok {
			return nil, false
		}
		if g.Count == 0 {
			width, height, pattern = w, h, shape
		}
		if w != width || h != height || shape != pattern {
			return nil, false
		}
		v.files = append(v.files, file)
		latest = max(latest, file.stat.Btim.Nano(), file.stat.Mtim.Nano())
		g.Count++
		g.Private += private
		if i.g.referenced(&goalFile{path: file.path}) {
			g.Linked++
		}
		set.present[index] = true
		set.last = max(set.last, index)
		set.written = max(set.written, file.stat.Mtim.Nano())
		// Infer the greatest consistent interval, including cases in
		// which one or more early frames are no longer present.
		for index > 0 {
			g.Step, index = index, g.Step%index
		}
	}
	if g.Count < 3 || g.Step == 0 || g.Format == "preview" && g.Count < 12 || !goalSameDir(fd, dir) {
		return nil, false
	}
	g.Days = int(i.g.e.Now().Sub(time.Unix(0, latest)) / (24 * time.Hour))
	return set, true
}

// Verify local ownership, a stable inode and the image header and end marker.
// This is a structural inspection, never a full decode or a playback claim.
func (i *renderIndex) captureImage(parent int, dir, name string) (int, int, renderWitness, int64, bool) {
	var bad renderWitness
	path := filepath.Join(dir, name)
	var st unix.Stat_t
	if unix.Fstatat(parent, name, &st, unix.AT_SYMLINK_NOFOLLOW) != nil || !i.allowed(path, st) ||
		st.Size < 16 || st.Size > 32<<20 || st.Blocks <= 0 || st.Blocks > 1<<17 {
		return 0, 0, bad, 0, false
	}
	fd, err := unix.Openat(parent, name, goalRead, 0)
	if err != nil {
		return 0, 0, bad, 0, false
	}
	f := os.NewFile(uintptr(fd), "capture-header")
	defer f.Close()
	var check unix.Stat_t
	if unix.Fstat(fd, &check) != nil || !goalSame(st, check) || st.Ctim != check.Ctim {
		return 0, 0, bad, 0, false
	}
	alloc, ok := goalAttributes(fd, st.Ino)
	if !ok {
		return 0, 0, bad, 0, false
	}
	head := io.NewSectionReader(f, 0, min(st.Size, 128<<10))
	var width, height int
	end := "\xff\xd9"
	if strings.EqualFold(filepath.Ext(name), ".png") {
		conf, err := png.DecodeConfig(head)
		if err != nil {
			return 0, 0, bad, 0, false
		}
		width, height = conf.Width, conf.Height
		end = "\x00\x00\x00\x00IEND\xae\x42\x60\x82"
	} else {
		conf, err := jpeg.DecodeConfig(head)
		if err != nil {
			return 0, 0, bad, 0, false
		}
		width, height = conf.Width, conf.Height
	}
	n, _ := head.Seek(0, io.SeekCurrent)
	i.read += n + int64(len(end))
	var tail [12]byte
	if _, err := f.ReadAt(tail[:len(end)], st.Size-int64(len(end))); err != nil || string(tail[:len(end)]) != end ||
		width < 1 || height < 1 || width > 16384 || height > 16384 || !goalLive(path, st, true) {
		return 0, 0, bad, 0, false
	}
	var private int64
	if size := st.Blocks * 512; size >= 256<<10 && alloc.private == size && !alloc.shared {
		private = size
	}
	return width, height, renderWitness{path, st}, private, true
}

func (s *captureSet) classify(g *CaptureGroup, states int, interrupted bool, edits captureCut, tag string) {
	g.Total = (states + g.Step - 1) / g.Step
	g.Status = "complete"
	if g.Count != g.Total || !s.present[0] {
		g.Status = "missing"
	}
	// Count distinct present indices. Overlapping or repeated shots cannot
	// double count; missing referenced indices are a separate warning.
	var delta [captureFrameLimit + 1]int
	for k, ranges := range edits.shots {
		if pathKey(k) != pathKey(tag) {
			continue
		}
		g.Kind = "edit"
		for _, r := range ranges {
			delta[r.first]++
			delta[r.end]--
		}
	}
	active := 0
	for k, present := range s.present {
		active += delta[k]
		if active == 0 {
			continue
		}
		if present {
			g.Referenced++
		} else {
			g.Status = "missing"
		}
	}
	if s.last >= states {
		g.Status = "unknown"
		g.Total = 0
	}
	if interrupted {
		g.Status = "incomplete"
	}
	if g.Kind != "edit" && g.Format == "take" && g.Status == "complete" && g.Source == "same" && g.Linked == 0 &&
		!edits.uncertain && s.contact && len(edits.shots) > 0 {
		g.Kind = "trial"
	}
}

func captureReason(g CaptureGroup) string {
	switch {
	case g.Linked > 0:
		return "仍有链接指向原帧，保留整组。"
	case g.Status == "incomplete":
		return "录制中断或有报错，保留现场。"
	case g.Status == "sampled":
		return "这是抽样录制。现有截图数与采样记录一致，不能当作连续原片。"
	case g.Status == "missing":
		return "帧号或剪辑引用存在缺口，保留现有帧。"
	case g.Kind == "edit":
		return "剪辑表引用了这组原帧，仍需保留。"
	case g.Format == "preview":
		return "疑似预览或诊断序列，未核实是否可重建。"
	case g.Source == "changed":
		return "当前页面与录制摘要不同，可能无法复现。"
	case g.Source == "missing":
		return "同一任务内未找到可核对的来源页面。"
	case g.Kind == "trial":
		return "有缩略图总览，当前剪辑表未列入本组，可能是试录。"
	case g.VideoHint:
		return "同一任务有视频，无法证明已覆盖原帧。"
	default:
		return "证据不足，暂时保留整组。"
	}
}
