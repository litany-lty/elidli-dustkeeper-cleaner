package forage

import (
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"fmt"
	"strconv"
	"strings"
	"time"
)

const (
	kindDiskCache   = "disk_cache"
	releaseLifetime = 15 * time.Minute
)

type ReleaseSkip struct {
	ID  string `json:"id"`
	Why string `json:"why"`
}

type ReleaseResult struct {
	DeletedBytes int64         `json:"deleted_bytes"`
	DeletedCount int           `json:"deleted_count"`
	FreeChange   *int64        `json:"free_change,omitempty"`
	Skipped      []ReleaseSkip `json:"skipped"`
}

func pathID(p string) string {
	sum := sha256.Sum256([]byte(p))
	return fmt.Sprintf("%x", sum[:10])
}

// The timestamp and tree identity travel with the selection. No snapshot is
// written by Disk, and no text supplied as an ID is ever used as a path.
func releaseID(at time.Time, m Measure) string {
	fp := m.Print
	input := fmt.Sprintf("%d:%s:%d:%d:%d:%d:%d:%d:%s", at.UnixNano(), fp.Path, fp.Device, fp.Inode, fp.Size, fp.ModTime.UnixNano(), fp.ChangeNS, m.Bytes, fp.Tree)
	sum := sha256.Sum256([]byte(input))
	return fmt.Sprintf("%s.%s.%x", strconv.FormatInt(at.UnixNano(), 36), pathID(fp.Path), sum[:16])
}

func releaseTime(id string) (time.Time, string, error) {
	stamp, other, ok := strings.Cut(id, ".")
	key, digest, marked := strings.Cut(other, ".")
	ns, err := strconv.ParseInt(stamp, 36, 64)
	invalid := errors.New("请选择本次盘点中可清理的缓存")
	if !ok || !marked || err != nil || ns <= 0 || strconv.FormatInt(ns, 36) != stamp || len(key) != 20 || len(digest) != 32 {
		return time.Time{}, "", invalid
	}
	fields := key + digest
	if _, err := hex.DecodeString(fields); err != nil || strings.ToLower(fields) != fields {
		return time.Time{}, "", invalid
	}
	return time.Unix(0, ns), key, nil
}

func releaseExpired(id string, now time.Time) bool {
	at, _, err := releaseTime(id)
	return err != nil || now.Before(at) || now.Sub(at) > releaseLifetime
}

func cacheCandidate(t diskTarget, m Measure, id, reason string) Candidate {
	return Candidate{
		ID: id, Tier: TierMeal, Kind: kindDiskCache, Title: t.title, Reason: reason,
		Paths: []string{t.path}, Prints: []Fingerprint{m.Print}, Bytes: m.Bytes, Exact: true, Newest: m.Newest,
	}
}

// Release stages the selected cache under the existing intent journal.
// Staging leaves automatic expiry paused. A failed post-move check leaves
// the object recoverable, including after a crash or a partial batch.
func Release(env *Env, ids []string) (*ReleaseResult, error) {
	if len(ids) == 0 {
		return nil, errors.New("需要明确指定要删除的缓存编号")
	}
	res := &ReleaseResult{Skipped: []ReleaseSkip{}}
	skip := func(id, why string) { res.Skipped = append(res.Skipped, ReleaseSkip{ID: id, Why: why}) }
	var want []manifestID
	keys := map[string]bool{}
	for _, id := range dedupeStrings(ids) {
		at, key, err := releaseTime(id)
		if err != nil {
			skip(id, err.Error())
			continue
		}
		if now := env.Now(); now.Before(at) || now.Sub(at) > releaseLifetime {
			skip(id, "盘点结果已过期，请重新盘点")
			continue
		}
		keys[key] = true
		want = append(want, manifestID{id, key, at})
	}
	if len(want) == 0 {
		return res, nil
	}
	unlock, err := env.lock()
	if err != nil {
		return nil, err
	}
	defer unlock()
	ledger, err := reconcile(env)
	if err != nil {
		return nil, err
	}
	env.choices.rememberRestores(ledger)
	scope := diskBatch{need: map[byte]map[string]bool{'h': keys}}
	sources := env.resolveDisk(scope, ledger, time.Now().Add(15*time.Second), 0)
	var chosen []Candidate
	for _, v := range want {
		t := sources[v.key].cache
		m, why := env.selectedCache(t, v, time.Now().Add(15*time.Second))
		if why != "" {
			skip(v.id, why)
			continue
		}
		delete(sources, v.key)
		chosen = append(chosen, cacheCandidate(t, m, v.id, "手动确认清理的闲置缓存"))
	}
	if len(chosen) == 0 {
		return res, nil
	}
	return releaseChosen(env, chosen, res, nil)
}

// The caller holds the mutation lock. serve rechecks identity, format,
// activity, idle age and protection immediately before staging.
func releaseChosen(env *Env, chosen []Candidate, res *ReleaseResult, grant *autoGrant) (*ReleaseResult, error) {
	staged, err := serveWithGrant(env, nil, chosen, nil, grant)
	if err != nil {
		return nil, err
	}
	for _, item := range staged.Skipped {
		res.Skipped = append(res.Skipped, ReleaseSkip{ID: item.ID, Why: item.Why})
	}
	// An empty list has a different meaning in Digest: never sweep earlier
	// entries when every selected cache was skipped.
	if len(staged.Eaten) == 0 {
		return res, nil
	}
	if env.step != nil {
		env.step.staged = true
	}
	var fresh []string
	orig := map[string]string{}
	for _, entry := range staged.Eaten {
		fresh = append(fresh, entry.ID)
		orig[entry.ID] = entry.CandidateID
	}
	d, err := digestLocked(env, fresh, grant, staged.Eaten)
	if d != nil {
		res.DeletedCount, res.DeletedBytes = len(d.Digested), d.Bytes
		res.FreeChange = d.FreeChange
	}
	if err != nil {
		return res, err
	}
	for _, issue := range d.Errors {
		res.Skipped = append(res.Skipped, ReleaseSkip{ID: orig[issue.ID], Why: issue.Why + "，已暂停删除，可在胃里查看"})
	}
	return res, nil
}
