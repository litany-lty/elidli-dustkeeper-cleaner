package forage

import (
	"path/filepath"
	"time"

	"golang.org/x/sys/unix"
)

// An explicitly indexed session can have generated files outside Documents.
// Only count the dated layout, never walk chat storage. A completed answer
// does not prove a delivery for any of these files, even with an exact UUID.
func (w *taskWalk) labs() map[string]*taskDir {
	if w.idx.At == 0 || w.stop() {
		return nil
	}
	root := w.g.e.rel(".codex", "visualizations")
	if !w.folder(filepath.Dir(root)) || !w.folder(root) {
		return nil
	}
	valid := map[string]bool{}
	for _, t := range w.idx.Threads {
		if t.Scratch != nil {
			valid[t.Key] = true
		}
	}
	if len(valid) == 0 {
		return nil
	}
	w.g.e.inspectionProgress("taskLab", 0, 0)
	s := &TaskScratch{}
	w.out.Scratch = s
	// Bound this optional secondary pass separately. It may not consume the
	// time needed to validate the actual deliverables and recheck activity.
	lab := *w
	lab.scratch = true
	lab.out = &TaskReview{}
	lab.g.deadline = minDeadline(w.g.deadline.Add(-6*time.Second), 48*time.Second)
	if lab.stop() {
		s.Limited = true
		return nil
	}
	s.ActivityKnown = lab.g.trackOpened(root)
	rows := map[string]*taskDir{}
	complete := lab.dated(root, 0, &lab.out.Visited, 600000, func(dir *localDirectory, name string) {
		if !visualTaskName.MatchString(name) {
			return
		}
		full := filepath.Join(dir.path, name)
		if protectedBy(lab.g.e.userAvoid, full, true) || !lab.folder(full) {
			s.Limited = true
			return
		}
		k := w.idx.token("thread", name)
		s.Count++
		if !valid[k] {
			s.Limited = true
			return
		}
		a := &taskDir{key: k}
		a.bucket.path = full
		a.bucket.Kind = "scratch"
		lab.walk(full, "", a, false, 1, 0)
		s.Matched++
		if prev := rows[k]; prev != nil {
			s.Limited = true
			prev.Open = true
			prev.Files += a.Files
			prev.Exclusive += a.Exclusive
		} else {
			rows[k] = a
		}
	})
	s.Limited = s.Limited || !complete
	if !lab.stop() {
		s.ActivityKnown = lab.g.trackOpened(root) && s.ActivityKnown
	} else {
		s.ActivityKnown = false
	}
	// The exploratory walker owns its own handle sample if no work
	// path was open in Documents. Carry over both snapshots explicitly.
	for _, a := range rows {
		a.Open = a.Open || lab.g.workBusy[pathKey(a.bucket.path)]
	}
	s.Limited = s.Limited || lab.out.Limited || lab.out.Skipped > 0
	if lab.err != nil {
		w.err = lab.err
	}
	w.g.e.inspectionProgress("taskFinish", 0, 0)
	return rows
}

func (w *taskWalk) finishLabs(rows map[string]*taskDir, before, after map[string]string) {
	s := w.out.Scratch
	if s == nil {
		return
	}
	for _, t := range w.idx.Threads {
		a := rows[t.Key]
		if a == nil || t.Scratch == nil {
			continue
		}
		h := t.Scratch
		s.Files += a.Files
		s.Bytes += a.Exclusive
		path := a.bucket.path
		var st unix.Stat_t
		unchanged := plainPath(path, false) && unix.Lstat(path, &st) == nil && taskStamp(&st) == a.stamp
		switch {
		case t.State == "busy" || a.Open || a.Paused || w.g.workBusy[pathKey(path)] || h.End > 0 && a.Written > h.End:
			s.Active += a.Exclusive
		case *h.Linked:
			s.Linked += a.Exclusive
		case t.State == "ended" && *h.Final && h.End > 0 && unchanged && !w.out.Stale && s.ActivityKnown && !w.out.Limited && !*w.idx.Partial && !*t.Partial && t.Mark != "" && before[t.Key] == t.Mark && after[t.Key] == t.Mark:
			s.Answered++
			s.Ended += a.Exclusive
		default:
			s.Unclear += a.Exclusive
		}
	}
}
