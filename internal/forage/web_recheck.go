package forage

import (
	"crypto/sha256"
	"errors"
	"fmt"
	"strconv"
	"time"
)

// A prior web listing is evidence, never permission. Passing the exact list
// through another inspection prevents newly old entries from rolling into the
// same batch. No paths, web keys or lists of files are persisted.
var errWebRecheck = errors.New("上次的缓存范围无法核实，请重新检查。没有沿用上次的确认")

// Rechecked IDs still use the normal fifteen-minute outer ticket. The last
// field binds the exact earlier manifest and its age boundary to that ticket.
// Dropping, splicing or editing either part cannot name a different selection.
func (a manifestID) ticket(s *webSet, now time.Time) string {
	sum := sha256.Sum256([]byte("web-recheck/v1/" + a.id + "/" + s.revision + "/" + strconv.FormatInt(now.UnixNano(), 36)))
	return fmt.Sprintf("w.%s.%s.%x~%s~%s", strconv.FormatInt(now.UnixNano(), 36), a.key, sum[:16], strconv.FormatInt(a.at.UnixNano(), 36), a.id[len(a.id)-32:])
}

type webUse uint8

const (
	webApply webUse = iota
	webProtect
	webProtectWatch
)

// Reconstruct the exact manifest at its original age boundary. A later
// preview can narrow a group, but a watch-list reference is only valid for
// adding protection. It can never supply an actionable subset.
func (e *Env) webProof(loc webLocation, t diskTicket, deadline time.Time, use webUse) (*webSet, error) {
	a := t.original
	narrow := a.id != t.id
	if a.key != pathID(loc.path) || use == webProtectWatch && narrow {
		return nil, errCareChanged
	}
	set, err := e.inspectWeb(loc, a.at, deadline)
	if err != nil {
		return nil, errCareChanged
	}
	members, err := e.webObservationMembers()
	if err != nil {
		return nil, errCareChanged
	}
	part := set.notObserved(members, a.at)
	if use == webProtectWatch {
		if part.bytes == set.bytes {
			return nil, errCareChanged
		}
	} else {
		set = part
		if set.id != a.id && (use == webApply || narrow) {
			set, _ = set.mature(a.at)
		}
	}
	if set.bytes < webMinBatch || len(set.items) == 0 || set.id != a.id || narrow && a.ticket(set, t.at) != t.id {
		return nil, errCareChanged
	}
	return set, nil
}

// Scope narrowing is applied only to groups that are still in a current,
// unprotected, idle scan. A failed match is omitted, never replaced. This
// does not affect automatic cleaning, the observation ledger or direct CLI
// calls that explicitly ask for a completely new scan.
func (e *Env) recheckWebChoices(rows []CareChoice, ids []string, at, deadline time.Time) ([]CareChoice, error) {
	if len(ids) == 0 {
		return rows, nil
	}
	if len(ids) > 96 {
		return nil, errWebRecheck
	}
	tickets := map[string]diskTicket{}
	for _, id := range ids {
		t, ok := readTicket(id, "w", at)
		if !ok || tickets[t.original.key].id != "" {
			return nil, errWebRecheck
		}
		tickets[t.original.key] = t
	}
	locations := map[string]webLocation{}
	for _, loc := range e.webLocations(deadline) {
		key := pathID(loc.path)
		if _, found := locations[key]; found {
			return nil, errWebRecheck
		}
		locations[key] = loc
	}
	obs := e.webOpen(deadline)
	out := make([]CareChoice, 0, len(rows))
	for _, row := range rows {
		key := pathID(row.Path)
		ticket, ok := tickets[key]
		if !ok {
			out = append(out, row)
			continue
		}
		loc, found := locations[key]
		if !found || row.Kind != "web_cache" || loc.path != row.Path || e.webBusy(loc, obs) {
			continue
		}
		s, err := e.webProof(loc, ticket, deadline, webApply)
		if err != nil {
			continue
		}
		a := ticket.original
		idle := int(at.Sub(s.items[0].used) / archiveDay)
		for _, item := range s.items {
			idle = min(idle, int(at.Sub(item.used)/archiveDay))
		}
		row.ID = a.ticket(s, at)
		row.Revision = s.revision
		row.IdleDays = idle
		row.Files = len(s.items)
		row.Bytes = s.bytes
		row.Reason = fmt.Sprintf("复核通过，仅含原清单的 %d 个文件。未加入刚满闲置天数的缓存。", row.Files)
		row.Mature = nil
		if older, days := s.mature(a.at); older.bytes >= webMinBatch && older.bytes < s.bytes {
			sub, ok := readTicket(older.id, "w", at)
			if !ok {
				continue
			}
			row.Mature = &WebSubset{sub.original.ticket(older, at), older.revision, days, len(older.items), older.bytes}
		}
		out = append(out, row)
	}
	return out, nil
}
