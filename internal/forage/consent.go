package forage

import (
	"crypto/sha256"
	"fmt"
	"path/filepath"
	"regexp"
	"slices"
	"strings"
	"time"
)

// Swift's UUID.uuidString uses uppercase. Only the canonical, hyphenated
// RFC 4122 version 4 representation is accepted, in either case.
var consentUUID = regexp.MustCompile(`(?i)^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$`)

func (c Config) autoConsent(on bool, id string) string {
	if !on || !consentUUID.MatchString(id) {
		return ""
	}
	// Even a disabled feature reserves its token. A repeated ID cannot
	// authorize either feature, regardless of spelling.
	matches := 0
	for _, token := range [...]string{
		c.AutoSnacksConsent, c.AutoReliefConsent, c.AutoRenewableConsent, c.AutoArchivesConsent,
		c.AutoWebConsent, c.AutoSortConsent, c.AutoProfilesConsent,
	} {
		if strings.EqualFold(id, token) {
			matches++
		}
	}
	if matches != 1 {
		return ""
	}
	return strings.ToLower(id)
}

func (c Config) sortConsent() string {
	return c.autoConsent(c.AutoSort, c.AutoSortConsent)
}

func (c Config) snackConsent() string {
	return c.autoConsent(c.AutoSnacks, c.AutoSnacksConsent)
}

func (c Config) reliefConsent() string {
	return c.autoConsent(c.AutoRelief, c.AutoReliefConsent)
}

func (c Config) renewableConsent() string {
	return c.autoConsent(c.AutoRenewable, c.AutoRenewableConsent)
}

func (c Config) webConsent() string {
	return c.autoConsent(c.AutoWeb, c.AutoWebConsent)
}

func (c Config) archiveConsent() string {
	return c.autoConsent(c.AutoArchives, c.AutoArchivesConsent)
}

func (g *autoGrant) immediate() bool { return g.renew || g.low != nil }

// A job keeps the original grant for its whole run. Relief additionally
// requires live pressure. Neither operation can inherit a later opt-in.
type autoGrant struct {
	guard   *guardFence
	sorting *sortPermit
	id      string
	hours   int
	low     func() bool
	renew   bool
}

func (c Config) snacks() *autoGrant {
	return &autoGrant{id: c.snackConsent(), hours: c.SnackDigestHours}
}

func (g *autoGrant) current(c Config) bool {
	if g.guard != nil && (!g.renew || !g.guard.allows(c)) {
		return false
	}
	if g.id == "" {
		return false
	}
	if g.sorting != nil {
		return !g.immediate() && g.id == c.sortConsent()
	}
	if g.renew {
		return g.low == nil && g.id == c.renewableConsent()
	}
	if g.low != nil {
		return g.id == c.reliefConsent()
	}
	return g.id == c.snackConsent() && g.hours == c.SnackDigestHours
}

// Validate after potentially slow probes and immediately before each
// move or removal. Stop the job on any loss of consent, including a
// malformed or unreadable configuration. A protected path only skips itself.
func (g *autoGrant) refresh(env *Env, l *Ledger) bool {
	if g.id == "" || g.low != nil && !g.low() || env.fromDisk && env.loadConfig() != nil ||
		!g.current(env.Config) || env.loadProtection() != nil {
		g.id = ""
		return false
	}
	env.choices.rememberRestores(l)
	return true
}

func (g *autoGrant) permits(env *Env, l *Ledger, b *Bite) bool {
	if !g.refresh(env, l) || env.Config.held(filepath.Base(filepath.Dir(b.Stored))) || env.isProtected(b.Orig) || !plainPath(b.Orig, true) || env.inCheckout(b.Orig) {
		return false
	}
	if g.immediate() {
		rel, err := filepath.Rel(env.Home, b.Orig)
		if err != nil || !env.insideHome(b.Orig) || !env.Config.directCache(cacheFormatFor(rel)) {
			return false
		}
	}
	if g.sorting != nil {
		if !g.sorting.permits(env, b) || !g.refresh(env, l) || env.isProtected(b.Orig) || env.inCheckout(b.Orig) {
			return false
		}
		if g.sorting.ref != "" && (env.isProtected(g.sorting.ref) || !unchangedLocal(g.sorting.identity)) {
			return false
		}
	}
	hide, lower := env.choices.decision(b.Print, TierSnack)
	return !hide && !lower
}

// Bind one automatically staged cache and its promised deadline to its
// opt-in. The UUID itself never leaves config.json. Manual selections and
// pressure moves never receive an expiry marker, even for identical paths.
func snackMarker(id string, e *Entry) string {
	b := e.Bites[0]
	data := fmt.Sprintf("snack-v1\x00%s\x00%s\x00%s\x00%s\x00%s\x00%s\x00%s\x00%s",
		id, e.ID, e.BatchID, e.CandidateID, b.Orig, b.Print.Tree,
		e.EatenAt.UTC().Format(time.RFC3339Nano), e.DigestAt.UTC().Format(time.RFC3339Nano))
	return fmt.Sprintf("%x", sha256.Sum256([]byte(data)))
}

func (env *Env) scheduledSnack(e *Entry) bool {
	id := env.Config.snackConsent()
	return id != "" && !env.Config.held(e.ID) && e.SnackMarker != "" && e.Pending == "" && env.stagedCache(e) &&
		!e.EatenAt.IsZero() && !e.DigestAt.Before(e.EatenAt.Add(time.Hour)) && e.SnackMarker == snackMarker(id, e)
}

func (c Config) held(id string) bool { return slices.Contains(c.KeepEntries, id) }

// Per-group approval is bound to this opt-in and a fresh observation window.
// Global switches alone never authorize changes to a previously paused group.
func (c Config) approvedArchive(id string) bool {
	grant := c.archiveConsent()
	group, token, ok := strings.Cut(c.ArchiveApprovals[id], "/")
	return grant != "" && !c.held(id) && ok && grant == group && consentUUID.MatchString(token) && !strings.EqualFold(token, grant)
}

func (env *Env) sorted(e *Entry) bool {
	id := env.Config.sortConsent()
	return id != "" && e.Kind == sortDownload && !env.Config.held(e.ID) && e.Pending == "" && len(e.Bites) == 1 && e.SortMarker != "" && e.Note == "" && e.SortMarker == sortMarker(id, e)
}
