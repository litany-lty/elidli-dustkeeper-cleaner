package forage

import (
	"path/filepath"
	"slices"
	"strings"
)

// An answer can mention an old input or an intermediate file. Require a
// positive event AND a physically matched sibling output from the same
// project and interval. Multiple touched areas share a turn, not provenance.
func (w *taskWalk) associate(a *taskDir, before, after map[string]string) {
	var last, stopped int64
	owners := 0
	known := true
	score := -1
	for _, t := range w.byBase[a.base] {
		matched := false
		for _, r := range t.Events {
			if a.born <= 0 || a.born > r.End {
				continue
			}
			direct, cited := slices.Contains(r.Work, a.key), slices.Contains(r.Cited, a.key)
			if !direct && !cited {
				continue
			}
			matched = true
			a.Cited = a.Cited || cited
			if *r.Partial {
				a.study.noSubsets = true
			}
			if cited {
				root := "Documents/" + a.Folder
				if !slices.Contains(r.Cited, w.idx.token("known-links", root)) {
					a.study.noSubsets = true
				}
				if a.study.protected == nil {
					a.study.protected = map[string]bool{}
				}
				for _, token := range r.Cited {
					a.study.protected[token] = true
				}
			}
			if t.State != "ended" || *t.Partial {
				a.study.watch = true
			}
			a.Related = true
			last = max(last, r.End)
			if r.State == "stopped" || r.State == "unfinished" {
				stopped = max(stopped, r.End)
			}
			if !direct || r.State != "delivery" || r.End < a.Delivery {
				continue
			}
			n := 0
			name, example, proofKey := "", "", ""
			web := false
			rank := -1
			for _, k := range r.Outputs {
				p, ok := w.found[k]
				if !ok || p.base != a.base || p.created < r.Start || p.created > r.End {
					continue
				}
				n++
				label := filepath.Base(p.rel)
				weight := 1
				if ext := strings.ToLower(filepath.Ext(label)); ext == ".html" || ext == ".htm" || ext == ".m3u8" || ext == ".gltf" {
					web = true
				}
				switch strings.ToLower(filepath.Ext(label)) {
				case ".pdf", ".pptx", ".docx", ".xlsx", ".html", ".mp4", ".mov", ".webm", ".m4v", ".zip", ".glb":
					weight = 3
				case ".png", ".webp", ".jpg", ".jpeg", ".wav", ".mp3", ".md":
					weight = 2
				}
				if weight > rank || weight == rank && label < name {
					name = label
					proofKey = k
					example = strings.TrimPrefix(p.rel, "Documents/")
					rank = weight
				}
			}
			if n == 0 {
				continue
			}
			if r.End == a.Delivery {
				a.Ambiguous = true
				if rank <= score {
					continue
				}
			}
			a.Delivery = r.End
			a.Output = name
			a.Example = example
			a.outputKey = proofKey
			a.Batch = r.batch
			a.Web = web
			a.Results = n
			a.study.outputKeys = append([]string(nil), r.Outputs...)
			a.study.AllExamples = nil
			a.study.ProjectOutput = false
			a.study.standaloneCount = 0
			for _, key := range r.Outputs {
				p, ok := w.found[key]
				if !ok || p.base != a.base || p.created < r.Start || p.created > r.End {
					continue
				}
				if standaloneResult.MatchString(p.rel) {
					a.study.standaloneCount++
				}
				switch strings.ToLower(filepath.Ext(p.rel)) {
				case ".zip", ".blend", ".aep", ".prproj", ".psd", ".7z", ".drp", ".otio", ".glb":
					a.study.ProjectOutput = true
				}
				if len(a.study.AllExamples) < 8 && len(p.rel) < 480 {
					a.study.AllExamples = append(a.study.AllExamples, strings.TrimPrefix(p.rel, "Documents/"))
				}
			}
			a.study.missingOutput = n != len(r.Outputs)
			score = rank
			a.Ambiguous = a.Ambiguous || len(r.Work) > 1
			a.Incomplete = a.Incomplete || *r.Partial
		}
		if !matched {
			continue
		}
		owners++
		known = known && t.State == "ended" && !*t.Partial
		a.Open = a.Open || t.State == "busy"
		a.Stopped = a.Stopped || t.State == "stopped"
		a.Incomplete = a.Incomplete || *t.Partial || t.State == "unknown"
		a.Updated = a.Updated || t.Mark == "" || before[t.Key] != t.Mark || after[t.Key] != t.Mark
	}
	a.Ambiguous = a.Ambiguous || owners > 1
	a.Incomplete = a.Incomplete || w.out.Limited || w.out.Stale || w.idx.Partial != nil && *w.idx.Partial
	a.Stopped = a.Stopped || stopped > 0 && stopped >= a.Delivery
	// ctime can change on a permission change or a storage-sharing pass.
	// atime can reflect a scanner. Neither alone proves an edit.
	a.LatestTurn = last
	a.Continued = a.Delivery > 0 && (last > a.Delivery || a.Written > a.Delivery)
	// "Review first" means only that no subsequent write or turn was
	// observed and no working file was linked in the available replies.
	// Surface gaps, access and metadata changes separately even here.
	a.ReviewFirst = known && a.Delivery > 0 && !a.Continued && !a.Cited && !a.Open && !a.Paused && !a.Stopped &&
		!a.Updated && w.out.ActivityKnown && !w.out.Stale && !w.out.Limited && w.idx.Partial != nil && !*w.idx.Partial
	a.Touched = a.Delivery > 0 && a.Access > a.Delivery
	switch {
	case a.Open || a.Paused:
		a.State = "busy"
	case a.Cited:
		a.State = "linked"
	case a.Delivery == 0:
		a.State = "unknown"
	case a.Continued || a.Stopped:
		a.State = "continued"
	case a.Changed > a.Delivery || a.Updated || a.Partial || a.Incomplete || a.Ambiguous || !w.out.ActivityKnown:
		a.State = "verify"
	case a.Touched:
		a.State = "access"
	default:
		a.State = "quiet"
	}
}
