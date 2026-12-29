package forage

import (
	"context"
	"path/filepath"
	"time"
)

func renderStamp(ids []string, now time.Time) (int64, bool) {
	stamp, batch := (selectionFormat{"R1", maxRenderGroups, 80, 3, renderLifetime}).parse(ids, now)
	return stamp, batch != nil
}

// The R1 proof owns both options. A shot can be selected only once and
// its complement never becomes a fallback if the approved subset changes.
func (r *workRun) frameSelection(ids []string) ([]*verifiedWork, error) {
	idx := &renderIndex{ctx: r.ctx, stamp: r.stamp}
	usage, err := inspectUsage(r.e, time.Until(r.until), idx)
	if err != nil {
		return nil, err
	}
	chosen, ok := idx.selected(ids)
	if !ok || usage.Limited || !usage.ActivityKnown || r.guard() != nil {
		return nil, errRenderChanged
	}
	return chosen, nil
}

func (idx *renderIndex) selected(ids []string) ([]*verifiedWork, bool) {
	if idx.review.Limited || len(ids) == 0 {
		return nil, false
	}
	backed := map[string]*renderShot{}
	for _, s := range idx.groups {
		backed[s.AllID] = s
		if s.OutsideID != "" {
			backed[s.OutsideID] = s
		}
	}
	seen := map[string]bool{}
	var chosen []*verifiedWork
	for _, id := range ids {
		s := backed[id]
		if s == nil || seen[pathKey(s.dir)] || !s.live() {
			return nil, false
		}
		seen[pathKey(s.dir)] = true
		v := &verifiedWork{WorkChoice: WorkChoice{Kind: "render", ID: id}, scope: s.area, shot: s}
		for _, f := range s.frames {
			if id != s.OutsideID || f.unused {
				v.pieces = append(v.pieces, workPiece{f.compilerEntry, f.stat, s.folder, filepath.Join(s.dir, f.name)})
			}
		}
		if len(v.pieces) == 0 {
			return nil, false
		}
		chosen = append(chosen, v)
	}
	return chosen, true
}

func trimRenders(ctx context.Context, env *Env, ids []string, target int64, budget time.Duration, readFree func(string) (int64, error)) (*RenderReceipt, error) {
	stamp, ok := renderStamp(ids, env.Now())
	if !ok || target <= 0 || budget <= 0 {
		return nil, errRenderChanged
	}
	plan := manualSelection{"render", stamp, renderLifetime, 0, errRenderChanged, (*workRun).frameSelection}
	r, err := plan.execute(ctx, env, ids, target, budget, readFree)
	if err != nil {
		return nil, err
	}
	return &RenderReceipt{r.Before, r.After, r.Target, r.Deleted, r.Files, len(r.Completed), r.Remaining, r.Reason}, nil
}
