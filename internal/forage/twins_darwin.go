package forage

import (
	"context"
	"crypto/rand"
	"crypto/sha256"
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"time"

	"dustkeeper/internal/domain"
	"dustkeeper/internal/fsops"
	"dustkeeper/internal/strictjson"
	"golang.org/x/sys/unix"
)

// Keep each read-only round independent, even when two windows start in
// the same second. A policy replacement or any intervening ledger commit
// retires the whole round. No capability, nonce or fresh proof is persisted.
type twinRun struct {
	ctx                context.Context
	e, source          *Env
	at                 int64
	until              time.Time
	prefix             string
	home               *fsops.Root
	volume             domain.FileIdentity
	dev                int32
	ledger             *Ledger
	origins            map[string]int
	retained           map[string]bool
	policy             []Fingerprint
	seal, originalSeal Fingerprint
	lock               Fingerprint
	config             [32]byte
	pauses             goalPauses
	stage              string
	done, total        int
	lastProgress       time.Time
}

func (r *twinRun) progress(force bool) {
	if r.stage == "" || !force && time.Since(r.lastProgress) < 300*time.Millisecond {
		return
	}
	r.lastProgress = time.Now()
	r.e.inspectionProgress(r.stage, r.done, r.total)
}
func (r *twinRun) start(stage string, total int) {
	r.stage, r.done, r.total = stage, 0, total
	r.progress(true)
}

func twinConfig(e *Env) [32]byte {
	b, _ := json.Marshal(e.Config)
	return sha256.Sum256(b)
}

func twinWitness(p string) (Fingerprint, bool) {
	if !plainPath(p, true) {
		return Fingerprint{}, false
	}
	var st unix.Stat_t
	if err := unix.Lstat(p, &st); err == unix.ENOENT {
		return Fingerprint{Path: p}, true
	} else if err != nil || st.Mode&unix.S_IFMT != unix.S_IFREG || st.Nlink != 1 ||
		st.Uid != uint32(os.Getuid()) || st.Mode&0022 != 0 || st.Flags&0x40000000 != 0 || st.Size > 32<<20 {
		return Fingerprint{}, false
	}
	fp, err := fingerprint(p)
	return fp, err == nil && fp.Inode == st.Ino && fp.ChangeNS == st.Ctim.Nano()
}

func twinCurrent(w Fingerprint) bool {
	got, ok := twinWitness(w.Path)
	return ok && got.matches(w)
}

func (r *twinRun) timeOK() bool {
	now := r.source.Now().Unix()
	return r.ctx.Err() == nil && time.Now().Before(r.until) && now >= r.at && now-r.at < int64(twinLifetime/time.Second)
}
func (r *twinRun) ready() error {
	if !r.timeOK() {
		return errTwinStop
	}
	if !twinCurrent(r.seal) || r.lock.Inode != 0 && !twinCurrent(r.lock) {
		return errTwinLedger
	}
	if goalInterrupted(r.e) || !r.source.fromDisk && twinConfig(r.source) != r.config ||
		!goalSameDir(r.home.DirFD(), r.e.Home) {
		return errTwinChanged
	}
	for _, w := range r.policy {
		if !twinCurrent(w) {
			return errTwinChanged
		}
	}
	return nil
}

func newTwinRun(ctx context.Context, env, e *Env, at int64, prefix string) (*twinRun, error) {
	until, _ := ctx.Deadline()
	r := &twinRun{ctx: ctx, source: env, e: e, at: at, prefix: prefix, until: until}
	if !r.timeOK() {
		return nil, errTwinStop
	}
	dev, err := goalVolume(e)
	if err != nil || !plainPath(e.Home, false) || e.DataDir != e.rel(".dustkeeper-pet") || !plainPath(e.stomachDir(), true) {
		return nil, errTwinChanged
	}
	r.dev = dev
	for _, path := range []string{e.configPath(), e.preferencesPath(), e.pausePath()} {
		w, ok := twinWitness(path)
		if !ok {
			return nil, errTwinChanged
		}
		r.policy = append(r.policy, w)
	}
	var ok bool
	r.seal, ok = twinWitness(e.ledgerPath())
	r.originalSeal = r.seal
	if !ok {
		return nil, errTwinLedger
	}
	if e.fromDisk && e.loadConfig() != nil || e.loadProtection() != nil {
		return nil, errTwinChanged
	}
	if r.policy[1].Inode != 0 {
		data, err := os.ReadFile(e.preferencesPath())
		var p preferences
		if err != nil || strictjson.Unmarshal(data, &p, strictjson.Defaults()) != nil || p.Paths == nil {
			return nil, errTwinChanged
		}
	}
	r.config = twinConfig(e)
	g := goalScan{e: e}
	if g.readPauses() != nil {
		return nil, errTwinChanged
	}
	r.pauses = g.pauses
	// Validate the actual bytes before a future journal write. Ambiguous
	// keys or unknown fields must not silently change an unrelated entry.
	if r.seal.Inode == 0 {
		r.ledger, err = loadLedger(e)
		if err != nil || len(r.ledger.Entries) != 0 {
			return nil, errTwinLedger
		}
	} else {
		data, err := os.ReadFile(r.seal.Path)
		opts := strictjson.Defaults()
		opts.MaxBytes = 32 << 20
		r.ledger = &Ledger{}
		if err != nil || strictjson.Unmarshal(data, r.ledger, opts) != nil || r.ledger.Entries == nil || !careReady(r.ledger) {
			return nil, errTwinLedger
		}
		seen := map[string]bool{}
		stored := map[string]bool{}
		r.origins = map[string]int{}
		r.retained = map[string]bool{}
		for _, v := range r.ledger.Entries {
			key := pathKey(v.ID)
			if !plainComponent(v.ID) || seen[key] || len(v.Bites) == 0 {
				return nil, errTwinLedger
			}
			seen[key] = true
			if v.State != StateInStomach {
				continue
			}
			if v.KeepPath != "" {
				r.retained[pathKey(v.KeepPath)] = true
			}
			for _, b := range v.Bites {
				if b.PendingTo != "" {
					return nil, errTwinLedger
				}
				if b.Gone {
					continue
				}
				k := pathKey(b.Stored)
				if b.Stored == "" || stored[k] {
					return nil, errTwinLedger
				}
				stored[k] = true
				r.origins[pathKey(b.Orig)]++
			}
		}
	}
	e.choices.rememberRestores(r.ledger)
	r.home, err = fsops.OpenRoot(e.Home)
	if err != nil {
		return nil, errTwinChanged
	}
	r.volume, _, err = r.home.Stat()
	if err != nil || r.volume.Device != fileDevice(dev) || r.seal.Inode != 0 && r.seal.Device != r.volume.Device || r.ready() != nil {
		r.home.Close()
		return nil, errTwinChanged
	}
	return r, nil
}

// The first bytes of the binding select an in-memory record without reading
// the contents of unselected groups. The remainder requires the live proofs.
func (r *twinRun) key(v *Entry) string {
	b, _ := json.Marshal([]any{r.prefix, r.e.Home, r.volume, r.originalSeal, r.policy, r.config, v})
	return r.prefix + fmt.Sprintf("%x", sha256.Sum256(b))[:16]
}

func (p *TwinPlan) hold(reason string) {
	for i := range p.Held {
		if p.Held[i].Reason == reason {
			p.Held[i].Count++
			return
		}
	}
	p.Held = append(p.Held, TwinHold{reason, 1})
}

func planTwins(ctx context.Context, env *Env, budget time.Duration) (*TwinPlan, error) {
	ctx, cancel := context.WithTimeout(ctx, budget)
	defer cancel()
	e := *env
	at := e.Now().Unix()
	var nonce [16]byte
	rand.Read(nonce[:])
	prefix := fmt.Sprintf("tw1.%d.%x.", at, nonce)
	if len(prefix) != 48 || at < 1000000000 {
		return nil, errTwinInput
	}
	p := &TwinPlan{Started: at, Expires: at + int64(twinLifetime/time.Second), ReadOnly: true, Choices: []TwinChoice{}, Held: []TwinHold{}}
	r, err := newTwinRun(ctx, env, &e, at, prefix)
	if err != nil {
		return nil, err
	}
	defer r.home.Close()
	count := 0
	for _, v := range r.ledger.Entries {
		if v.State == StateInStomach && v.Kind == KindDuplicate {
			count++
		}
	}
	r.start("twinsProof", count)
	seen := map[string]bool{}
	for i := range r.ledger.Entries {
		v := &r.ledger.Entries[i]
		if v.State != StateInStomach || v.Kind != KindDuplicate {
			continue
		}
		if len(p.Choices) == twinLimit || !r.timeOK() {
			p.Limited = true
			break
		}
		r.progress(false)
		if len(v.Bites) > twinMaxFiles {
			p.Limited = true
			p.hold("scope")
			r.done++
			continue
		}
		group, why := r.inspect(v, false)
		r.done++
		if why != "" {
			p.hold(why)
			continue
		}
		group.close()
		key := r.key(v)
		if seen[key] {
			return nil, errTwinLedger
		}
		seen[key] = true
		p.Choices = append(p.Choices, group.choice)
	}
	r.progress(true)
	if err := r.ready(); err != nil {
		if err != errTwinStop || ctx.Err() == context.Canceled {
			return nil, err
		}
		p.Limited = true
		p.Choices = []TwinChoice{}
	}
	sort.SliceStable(p.Choices, func(i, j int) bool { return p.Choices[i].Bytes > p.Choices[j].Bytes })
	return p, nil
}

func twinName(name string) bool {
	return plainComponent(name) && goalComponent(name) && duplicateNameOK(name, false) &&
		!refPrivate.MatchString(name) && !strings.Contains(strings.ToLower(name), "application-local")
}

func twinPrintValid(fp Fingerprint) bool {
	return !fp.IsDir && fp.Device != 0 && fp.Inode != 0 && fp.ChangeNS > 0 && !fp.ModTime.IsZero() &&
		fp.Size > 0 && len(fp.Tree) == 64 && strings.Trim(fp.Tree, "0123456789abcdef") == ""
}

// Test scope and policy before opening either endpoint. Ledger-derived
// keepers reserve the live reference as expected. The owner's protection,
// restore and rejection decisions still override this foreground review.
func (r *twinRun) scope(v *Entry) string {
	e := r.e
	if v.State != StateInStomach || v.Kind != KindDuplicate || !v.DigestPaused || v.Pending != "" || v.Dish != nil ||
		v.Tier != TierMeal && v.Tier != TierMaybe || v.SortMarker != "" || v.SnackMarker != "" ||
		v.ArchiveActive || v.ArchiveKind != "" || v.ArchiveEarliest != nil || v.SortActive ||
		len(v.Bites) == 0 || len(v.Bites) > twinMaxFiles {
		return "scope"
	}
	if e.Config.held(v.ID) || v.Held || v.ManualBlocked || v.Note != "" || e.Config.ArchiveApprovals[v.ID] != "" {
		return "protected"
	}
	if len(v.ContentHash) != 64 || strings.Trim(v.ContentHash, "0123456789abcdef") != "" || v.Bytes <= 0 || v.KeepPath == "" ||
		v.KeepPrint != nil && (!twinPrintValid(*v.KeepPrint) || v.KeepPrint.Path != v.KeepPath) {
		return "proof"
	}
	if daysSince(time.Unix(r.at, 0), v.EatenAt) < 7 {
		return "age"
	}
	dir := filepath.Dir(v.KeepPath)
	if !e.insideHome(v.KeepPath) || dir != e.rel("Downloads") && dir != e.rel("Desktop") || !twinName(filepath.Base(v.KeepPath)) {
		return "scope"
	}
	if e.isProtected(v.KeepPath) || !plainPath(dir, false) || e.inCheckout(v.KeepPath) || e.duplicateProject(dir) {
		return "protected"
	}
	if !plainPath(v.KeepPath, false) || !locallyAvailable(v.KeepPath) {
		return "keeper"
	}
	// A reused pathname can point to different downloads in different
	// rounds. Keep all conflicting groups, including conflicts outside the
	// page limit. A shared live keeper is fine if never itself staged.
	if r.origins[pathKey(v.KeepPath)] > 0 {
		return "reused"
	}
	seen := map[string]bool{pathKey(v.KeepPath): true}
	key, base := dupKey(filepath.Base(v.KeepPath), false)
	left := v.Bytes
	for _, b := range v.Bites {
		name := filepath.Base(b.Orig)
		k, stem := dupKey(name, false)
		if filepath.Dir(b.Orig) != dir || !e.insideHome(b.Orig) || !twinName(name) || len(name)+twinDigits+1 > 255 ||
			k != key || stem == name && base == filepath.Base(v.KeepPath) || seen[pathKey(b.Orig)] {
			return "scope"
		}
		if r.origins[pathKey(b.Orig)] > 1 || r.retained[pathKey(b.Orig)] {
			return "reused"
		}
		seen[pathKey(b.Orig)] = true
		if b.Gone || !b.recordedForRemoval() || !twinPrintValid(b.Print) || b.Bytes <= 0 || b.Bytes > left ||
			b.Print.Device != v.Bites[0].Print.Device || !e.validBite(v.ID, b) {
			return "proof"
		}
		if e.isProtected(b.Orig) || e.excludedStored(b.Stored) {
			return "protected"
		}
		if hide, lower := e.choices.decision(b.Print, TierSnack); hide || lower {
			return "history"
		}
		if _, err := os.Lstat(b.Orig + ".aria2"); !os.IsNotExist(err) {
			return "busy"
		}
		left -= b.Bytes
	}
	if left != 0 {
		return "proof"
	}
	if !e.stableDropCopy(*v, v.KeepPath, r.until) {
		return "changed"
	}
	return ""
}
