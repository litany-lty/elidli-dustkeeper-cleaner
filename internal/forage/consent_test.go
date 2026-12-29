package forage

import (
	"encoding/json"
	"os"
	"strings"
	"testing"
	"time"
)

const (
	testSnackConsent  = "5b1878a9-cedd-4714-a1d0-6abfbd1646ea"
	testReliefConsent = "4129FD50-3E31-43D2-85AE-60457D153996"
	testNewConsent    = "c5a273cf-e5d0-4898-b53b-b023c46788c9"
)

func grantSnacks(env *Env) {
	env.Config.AutoSnacks, env.Config.AutoSnacksConsent = true, testSnackConsent
}

func grantRelief(env *Env) {
	env.Config.AutoRelief, env.Config.AutoReliefConsent = true, testReliefConsent
}

func TestConsentDefaultLegacyAndInvalid(t *testing.T) {
	for _, id := range []string{
		"", "yes", " ", "00000000-0000-0000-0000-000000000000", " " + testSnackConsent,
		testSnackConsent + "\n", strings.ReplaceAll(testSnackConsent, "-", ""),
		strings.Replace(testSnackConsent, "-4714-", "-1714-", 1),
		strings.Replace(testSnackConsent, "-a1d0-", "-71d0-", 1),
	} {
		cfg := Config{AutoSnacks: true, AutoRelief: true, AutoSnacksConsent: id}
		if cfg.snackConsent() != "" || cfg.reliefConsent() != "" {
			t.Fatal("accepted invalid consent", id)
		}
		cfg.AutoSnacksConsent, cfg.AutoReliefConsent = "", id
		if cfg.snackConsent() != "" || cfg.reliefConsent() != "" {
			t.Fatal("accepted invalid consent", id)
		}
	}
	f := idleFixture(t)
	validGoFixture(t, f, consentCache, false)
	file := f.p(consentCache + "/README")
	f.want(f.scan(), "Library/Caches/go-build", TierSnack, KindCache)
	for _, cfg := range []Config{
		defaultConfig(),
		{AutoSnacks: true, AutoRelief: true},
		{AutoSnacks: true, AutoSnacksConsent: testSnackConsent, AutoRelief: true, AutoReliefConsent: strings.ToUpper(testSnackConsent)},
		{AutoSnacksConsent: testSnackConsent, AutoReliefConsent: testReliefConsent},
	} {
		cfg.MealDigestDays, cfg.SnackDigestHours = 7, 24
		f.env.Config = cfg
		if s := GetStatus(f.env); s.AutoSnacks || s.AutoRelief {
			t.Fatal(s)
		}
		if _, err := Eat(f.env, nil, true); err == nil || !exists(file) {
			t.Fatal("unauthorized move", err)
		}
		if d, err := Digest(f.env, nil); err != nil || len(d.Digested) != 0 {
			t.Fatal(d, err)
		}
		if r, err := relieve(f.env, time.Second, func() bool { return true }); err != nil || r.Ran || !exists(file) {
			t.Fatal(r, err)
		}
	}
}

const consentCache = "Library/Caches/go-build"

func stageTestSnack(t *testing.T, f *fixture) Entry {
	t.Helper()
	validGoFixture(t, f, consentCache, false)
	f.want(f.scan(), consentCache, TierSnack, KindCache)
	r, err := Eat(f.env, nil, true)
	if err != nil || len(r.Eaten) != 1 || r.Eaten[0].DigestPaused || r.Eaten[0].SnackMarker == "" {
		t.Fatal(err, r)
	}
	return r.Eaten[0]
}

func TestConsentNeverRetroactive(t *testing.T) {
	for _, mode := range []string{"legacy", "manual", "revoked", "new-grant", "deadline-changed"} {
		t.Run(mode, func(t *testing.T) {
			f := idleFixture(t)
			grantSnacks(f.env)
			var e Entry
			if mode == "manual" {
				validGoFixture(t, f, consentCache, false)
				c := f.want(f.scan(), consentCache, TierSnack, KindCache)
				r, err := Eat(f.env, []string{c.ID}, false)
				if err != nil || len(r.Eaten) != 1 || !r.Eaten[0].DigestPaused || r.Eaten[0].SnackMarker != "" {
					t.Fatal(r, err)
				}
				e = r.Eaten[0]
			} else {
				e = stageTestSnack(t, f)
			}
			switch mode {
			case "legacy", "manual", "deadline-changed":
				e.DigestPaused = false
				if mode == "deadline-changed" {
					e.DigestAt = e.DigestAt.Add(-time.Hour)
				} else {
					e.SnackMarker = ""
				}
				if err := saveLedger(f.env, &Ledger{Entries: []Entry{e}}); err != nil {
					t.Fatal(err)
				}
			case "revoked":
				f.env.Config.AutoSnacks = false
			case "new-grant":
				f.env.Config.AutoSnacksConsent = testNewConsent
			}
			f.env.Now = func() time.Time { return e.DigestAt.Add(time.Minute) }
			if s := GetStatus(f.env).Stomach; s.Paused != 1 || s.NextDigestAt != nil {
				t.Fatal(s)
			}
			d, err := Digest(f.env, nil)
			if err != nil || len(d.Digested) != 0 || !exists(e.Bites[0].Stored) {
				t.Fatal(err, d)
			}
			grantRelief(f.env)
			r, err := relieve(f.env, time.Second, func() bool { return true })
			if err != nil || !r.Ran || r.DeletedCount != 0 || !exists(e.Bites[0].Stored) {
				t.Fatal(err, r)
			}
			if _, skips, err := Spit(f.env, e.ID); err != nil || len(skips) != 0 || !exists(f.p(consentCache+"/README")) {
				t.Fatal(skips, err)
			}
		})
	}
}

// Change the on-disk config from within a simulated activity probe.
// These are deterministic interruptions in the move and delete paths.
type consentProbe struct {
	fakeSys
	change func(string)
}

func (s consentProbe) Open(path string, _ bool) (bool, bool) {
	s.change(path)
	return false, true
}

func TestConsentRecheckedAtMutation(t *testing.T) {
	for _, operation := range []string{"snack-move", "snack-delete", "relief-move", "relief-delete"} {
		for _, change := range []string{"off", "new-grant", "protect", "malformed"} {
			t.Run(operation+"/"+change, func(t *testing.T) {
				f := idleFixture(t)
				pressure := strings.HasPrefix(operation, "relief")
				removal := strings.HasSuffix(operation, "delete")
				if pressure {
					grantRelief(f.env)
				} else {
					grantSnacks(f.env)
				}
				if err := writeJSON(f.env.configPath(), f.env.Config); err != nil {
					t.Fatal(err)
				}
				f.env.fromDisk = true
				root := consentCache
				if pressure {
					root = "Library/Caches/com.apple.python"
					f.python39(renewalSample)
				} else if removal {
					e := stageTestSnack(t, f)
					f.env.Now = func() time.Time { return e.DigestAt.Add(time.Minute) }
				} else {
					validGoFixture(t, f, consentCache, false)
					f.scan()
				}
				calls, changed := 0, false
				f.env.Sys = consentProbe{f.sys, func(path string) {
					if changed || removal != contains(f.env.stomachDir(), path) {
						return
					}
					calls++
					// Relief probes the original once during inventory and
					// again before staging. Interrupt only the latter.
					if pressure && !removal && calls == 1 {
						return
					}
					changed = true
					cfg := f.env.Config
					switch change {
					case "off":
						cfg.AutoSnacks, cfg.AutoRelief = false, false
					case "new-grant":
						if pressure {
							cfg.AutoReliefConsent = testNewConsent
						} else {
							cfg.AutoSnacksConsent = testNewConsent
						}
					case "protect":
						cfg.Protect = []string{root}
					case "malformed":
						if err := os.WriteFile(f.env.configPath(), []byte("{"), 0600); err != nil {
							t.Fatal(err)
						}
						return
					}
					if err := writeJSON(f.env.configPath(), cfg); err != nil {
						t.Fatal(err)
					}
				}}
				switch {
				case pressure:
					r, err := relieve(f.env, 5*time.Second, func() bool { return true })
					if err != nil || r.DeletedCount != 0 || r.DeletedBytes != 0 {
						t.Fatal(err, r)
					}
				case removal:
					d, err := Digest(f.env, nil)
					if err != nil || len(d.Digested) != 0 || len(d.Errors) != 1 {
						t.Fatal(err, d)
					}
				default:
					r, err := Eat(f.env, nil, true)
					if err != nil || len(r.Eaten) != 0 || len(r.Skipped) != 1 {
						t.Fatal(err, r)
					}
				}
				if !changed {
					t.Fatal("activity probe never reached")
				}
				l, err := loadLedger(f.env)
				if err != nil {
					t.Fatal(err)
				}
				if removal {
					if len(l.Entries) != 1 || l.Entries[0].State != StateInStomach || !l.Entries[0].DigestPaused || !exists(l.Entries[0].Bites[0].Stored) {
						t.Fatal(l)
					}
				} else if len(l.Entries) != 0 || !exists(f.p(root)) {
					t.Fatal("moved despite revoked consent", l)
				}
				if change == "off" || change == "malformed" {
					if s := GetStatus(f.env); s.AutoSnacks || s.AutoRelief {
						t.Fatal(s)
					}
				}
			})
		}
	}
}

func TestConsentMarkerAndOutput(t *testing.T) {
	f := idleFixture(t)
	grantSnacks(f.env)
	grantRelief(f.env)
	e := stageTestSnack(t, f)
	if !f.env.scheduledSnack(&e) {
		t.Fatal("valid consent not persisted")
	}
	e.ID += "other"
	if f.env.scheduledSnack(&e) {
		t.Fatal("transplanted marker accepted")
	}
	for _, v := range []any{GetStatus(f.env), e} {
		b, err := json.Marshal(v)
		if err != nil || strings.Contains(string(b), testSnackConsent) || strings.Contains(string(b), testReliefConsent) {
			t.Fatal("raw consent in output", err)
		}
	}
}

func TestReenabledSnacksExpireOnlyNewMoves(t *testing.T) {
	f := idleFixture(t)
	grantSnacks(f.env)
	old := stageTestSnack(t, f)
	f.env.Config.AutoSnacks = false
	f.env.Config.AutoSnacksConsent = ""
	if s := GetStatus(f.env); s.AutoSnacks || s.Stomach.Paused != 1 || s.Stomach.NextDigestAt != nil {
		t.Fatal(s)
	}
	f.env.Config.AutoSnacks = true
	f.env.Config.AutoSnacksConsent = testNewConsent
	fresh := stageTestSnack(t, f)
	f.env.Now = func() time.Time { return fresh.DigestAt }
	d, err := Digest(f.env, nil)
	if err != nil || len(d.Digested) != 1 || d.Digested[0].ID != fresh.ID || !exists(old.Bites[0].Stored) || exists(fresh.Bites[0].Stored) {
		t.Fatal(d, err)
	}
	if s := GetStatus(f.env).Stomach; s.Count != 1 || s.Paused != 1 || s.NextDigestAt != nil {
		t.Fatal(s)
	}
}
