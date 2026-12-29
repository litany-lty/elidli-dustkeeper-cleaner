package forage

import (
	"sort"
	"time"
)

// Keep the volume viewer read-only. Reuse the goal walk for task markers
// and links, opening only matched paths for metadata. Bytes already matched
// in compareContent are never hashed twice. Never construct goal tickets.
func (w *volumeWalk) workReasons() map[int]string {
	result := make(map[int]string)
	if w.stop() || !w.out.ActivityKnown || w.out.Limited || goalInterrupted(w.e) {
		return result
	}
	indices := make([]int, 0)
	paths := map[string]bool{}
	for i, vs := range w.verified {
		if len(vs) < 2 || len(vs) > 256 || w.copyReason(vs) != "work" {
			continue
		}
		if len(paths)+len(vs) > 4096 {
			w.out.CompareLimited = true
			break
		}
		for _, v := range vs {
			paths[v.path] = true
		}
		indices = append(indices, i)
	}
	if len(indices) == 0 || w.stop() || w.guard() != nil || time.Until(w.until) < 2*time.Second {
		return result
	}
	w.e.inspectionProgress("volumeReferences", 0, 0)
	e := *w.e
	e.InspectionProgress = func(stage string, done, total int) {
		if stage == "goalWalk" && done > 0 {
			w.e.inspectionProgress("volumeReferences", done, 0)
		}
	}
	g := goalScan{e: &e, plan: &GoalPlan{}, deadline: minDeadline(w.until.Add(-time.Second), 45*time.Second),
		cutoff: time.Unix(w.now, 0).Add(-goalMinAge).UnixNano(), dev: w.dev,
		reviewPaths: paths, reviewCanceled: func() bool { return w.ctx.Err() != nil }, pauses: w.pauses,
		blocked: w.open, workBusy: w.open}
	g.gather()
	records, err := e.readPairs()
	if err != nil {
		w.out.CompareLimited = true
		return result
	}
	g.pairVeto = records
	if g.stopped() || g.plan.Blocked != "" || w.stop() || w.guard() != nil {
		w.out.CompareLimited = true
		return result
	}
	byPath := make(map[string]*goalFile, len(g.files))
	for _, f := range g.files {
		byPath[f.path] = f
	}
	var pairs []goalMatch
	ends := make(map[int][2]int)
	for _, index := range indices {
		vs := w.verified[index]
		files := make([]*goalFile, 0, len(vs))
		for _, v := range vs {
			f := byPath[v.path]
			if f == nil || !v.match(f.stat, w.dev) || f.allocation.private != v.e.private {
				break
			}
			files = append(files, f)
		}
		// A cross-project or mixed-purpose set cannot be treated as a single
		// suggestion, even if some pair inside it could be checked separately.
		if len(files) != len(vs) {
			result[index] = "role"
			continue
		}
		sort.Slice(files, func(i, j int) bool { return goalPreferred(files[i], files[j]) })
		keep := files[0]
		at := len(pairs)
		for _, f := range files[1:] {
			if !goalCompatible(f, keep) {
				break
			}
			pairs = append(pairs, goalMatch{f: f, keep: keep})
		}
		if len(pairs)-at != len(vs)-1 {
			pairs = pairs[:at]
			result[index] = "role"
			continue
		}
		ends[index] = [2]int{at, len(pairs)}
	}
	g.preflightTasks(pairs)
	if g.stopped() || w.stop() || w.guard() != nil || !w.handles() || goalInterrupted(w.e) {
		w.out.CompareLimited = true
		return result
	}
	for _, i := range indices {
		span, ok := ends[i]
		if !ok {
			continue
		}
		reason := "work"
		for _, m := range pairs[span[0]:span[1]] {
			a, b := m.f, m.keep
			if g.stopped() || w.stop() {
				w.out.CompareLimited = true
				return result
			}
			if !g.clear(a) || !g.clear(b) {
				reason = "busy"
				break
			}
			if !goalLive(a.path, a.stat, true) || !goalLive(b.path, b.stat, true) || !e.goalAncestors(a) || !e.goalAncestors(b) {
				reason = "context"
				break
			}
			// waitReason can look at two 256 KiB headers or a packaged preview.
			// Reserve the larger bound before entering, including unmetered magic bytes.
			if w.read > (64<<30)-(513<<10) {
				w.out.CompareLimited = true
				reason = "context"
				break
			}
			start := g.plan.Read
			code := g.waitReason(a, b)
			w.read += g.plan.Read - start
			if a.kind == "离线预览" && !a.reportPage() {
				w.read += 1536
			}
			switch code {
			case "":
				continue
			case "raw", "reference", "sequence", "role", "delivery", "format":
				reason = code
			case "origin", "dates":
				reason = "role"
			case "activity":
				reason = "busy"
			case "read", "quiet", "media", "updated":
				reason = "recent"
			case "project", "task":
				reason = "task"
			case "script":
				reason = "format"
			default:
				reason = "context"
			}
			break
		}
		result[i] = reason
	}
	return result
}
