package forage

import (
	"errors"
	"math"
	"os"
	"syscall"
	"time"
)

// Hunger: a full stomach empties in about three days without food.
const fullnessDecayPerHour = 100.0 / 72.0

// State is the pet's own memory, ~/.dustkeeper-pet/state.json.
type State struct {
	LastSnapshotID  string    `json:"last_snapshot_id,omitempty"`
	Fullness        float64   `json:"fullness"` // as of UpdatedAt, 0..100
	UpdatedAt       time.Time `json:"updated_at"`
	LastMealAt      time.Time `json:"last_meal_at"`
	LastScanAt      time.Time `json:"last_scan_at"`
	LastEmptyScanAt time.Time `json:"last_empty_scan_at"`
	TotalEatenBytes int64     `json:"total_eaten_bytes"`
	Meals           int       `json:"meals"`
}

func loadState(env *Env) (State, error) {
	var st State
	err := readJSON(env.statePath(), &st)
	if errors.Is(err, os.ErrNotExist) {
		return State{Fullness: 50, UpdatedAt: env.Now()}, nil
	}
	if err != nil {
		return State{Fullness: 50, UpdatedAt: env.Now()}, err
	}
	return st, nil
}

func saveState(env *Env, st State) error { return writeJSON(env.statePath(), st) }

func (st State) fullnessAt(now time.Time) float64 {
	h := now.Sub(st.UpdatedAt).Hours()
	if h < 0 {
		h = 0
	}
	return math.Max(0, math.Min(100, st.Fullness-h*fullnessDecayPerHour))
}

// Credit each entry once when staging succeeds. Later digestion adds nothing.
func (st *State) feed(now time.Time, bytes int64, bites int) {
	f := st.fullnessAt(now) + float64(bites)*12 + float64(bytes)/float64(gb)*8
	st.Fullness = math.Min(100, f)
	st.UpdatedAt = now
	st.LastMealAt = now
	st.TotalEatenBytes += bytes
	st.Meals += bites
}

// Mood names the pet's state for the app.
func Mood(fullness float64) (string, string) {
	switch {
	case fullness >= 70:
		return "full", "吃得饱饱的"
	case fullness >= 35:
		return "ok", "不饿"
	case fullness >= 10:
		return "hungry", "肚子饿了"
	default:
		return "starving", "饿得咕咕叫"
	}
}

// Status is everything the app shows.
type Status struct {
	SnackDigestHours int         `json:"snack_digest_hours"`
	AutoSort         bool        `json:"auto_sort"`
	Sorting          *SortResult `json:"sorting,omitempty"`
	Fullness         int         `json:"fullness"`
	Mood             string      `json:"mood"`
	MoodText         string      `json:"mood_text"`
	LastMealAt       *time.Time  `json:"last_meal_at,omitempty"`
	LastScanAt       *time.Time  `json:"last_scan_at,omitempty"`
	LastScanEmpty    bool        `json:"last_scan_empty"`
	TotalEatenBytes  int64       `json:"total_eaten_bytes"`
	Meals            int         `json:"meals"`
	Menu             struct {
		Exists    bool            `json:"exists"`
		Fresh     bool            `json:"fresh"`
		ScannedAt *time.Time      `json:"scanned_at,omitempty"`
		Totals    map[Tier]Totals `json:"totals"`
	} `json:"menu"`
	Stomach struct {
		Count           int        `json:"count"`
		ArchiveApproved int        `json:"archive_approved"`
		Unavailable     bool       `json:"unavailable,omitempty"`
		Paused          int        `json:"paused"`
		Bytes           int64      `json:"bytes"`
		NextDigestAt    *time.Time `json:"next_digest_at,omitempty"`
	} `json:"stomach"`
	Disk struct {
		Free  int64 `json:"free"`
		Total int64 `json:"total"`
	} `json:"disk"`
	AutoSnacks               bool               `json:"auto_snacks"`
	AutoRelief               bool               `json:"auto_relief"`
	UpdateObservation        *UpdateObservation `json:"update_observation,omitempty"`
	UpdateObservationBlocked bool               `json:"update_observation_blocked,omitempty"`
	WebObservationBlocked    bool               `json:"web_observation_blocked,omitempty"`
	WebObservation           *WebObservation    `json:"web_observation,omitempty"`
	AutoProfiles             bool               `json:"auto_profile_scripts"`
	Profiles                 *WebResult         `json:"profile_scripts_watch,omitempty"`
	AutoWeb                  bool               `json:"auto_web"`
	Web                      *WebResult         `json:"web_watch,omitempty"`
	AutoArchives             bool               `json:"auto_archives"`
	Archives                 *ArchiveResult     `json:"archives,omitempty"`
	AutoRenewable            bool               `json:"auto_renewable"`
	RenewalEpoch             string             `json:"renewal_epoch,omitempty"`
	Renewal                  *RenewalResult     `json:"renewal,omitempty"`
}

func tptr(t time.Time) *time.Time {
	if t.IsZero() {
		return nil
	}
	return &t
}

// GetStatus reads state, menu, stomach and disk.
func GetStatus(env *Env) Status {
	// A command may have spent minutes scanning since its initial read.
	// A failed refresh must not advertise old grants or a pending expiry.
	if env.fromDisk {
		snapshot := *env
		if err := snapshot.loadConfig(); err != nil {
			snapshot.Config = defaultConfig()
		}
		env = &snapshot
	}
	now := env.Now()
	st, _ := loadState(env)
	var s Status
	s.SnackDigestHours = env.Config.SnackDigestHours
	f := st.fullnessAt(now)
	s.Fullness = int(math.Round(f))
	s.Mood, s.MoodText = Mood(f)
	s.LastMealAt = tptr(st.LastMealAt)
	s.LastScanAt = tptr(st.LastScanAt)
	s.LastScanEmpty = !st.LastEmptyScanAt.IsZero() && st.LastEmptyScanAt.Equal(st.LastScanAt)
	s.TotalEatenBytes = st.TotalEatenBytes
	s.Meals = st.Meals
	s.AutoSnacks = env.Config.snackConsent() != ""
	s.AutoRelief = env.Config.reliefConsent() != ""
	s.UpdateObservation, s.UpdateObservationBlocked = env.UpdateObservationStatus()
	s.WebObservation = env.WebObservationStatus()
	s.WebObservationBlocked = s.WebObservation == nil && env.webObservationHolds()
	s.AutoProfiles = env.Config.profileConsent() != ""
	if s.AutoProfiles {
		scoped := *env
		scoped.profileScripts = true
		if h, err := scoped.readWebHistory(); err == nil && !h.Last.Checked.IsZero() {
			s.Profiles = &h.Last
		}
	}
	s.AutoWeb = env.Config.webConsent() != ""
	if s.AutoWeb {
		if history, err := env.readWebHistory(); err == nil && !history.Last.Checked.IsZero() {
			s.Web = &history.Last
		}
	}
	s.AutoArchives = env.Config.archiveConsent() != ""
	if h, err := env.readArchives(); err == nil {
		s.Archives = h.Last
	}
	s.AutoSort = env.Config.sortConsent() != ""
	if s.AutoSort {
		if h, err := env.sortHistory(); err == nil && !h.Last.Checked.IsZero() {
			s.Sorting = &h.Last
		}
	}
	s.AutoRenewable = env.Config.renewableConsent() != ""
	if s.AutoRenewable {
		if os.Getenv("DUSTKEEPER_INTERFACE") == "desktop" {
			s.RenewalEpoch = renewalScope(env.Config.renewableConsent())
		}
		if w, err := env.readRenewal(); err == nil && !w.Last.Checked.IsZero() {
			s.Renewal = &w.Last
		}
	}
	s.Menu.Totals = map[Tier]Totals{TierSnack: {}, TierMeal: {}, TierMaybe: {}}
	if m, err := LoadMenu(env); err == nil {
		s.Menu.Exists = true
		s.Menu.ScannedAt = tptr(m.ScannedAt)
		s.Menu.Fresh = m.fresh(env)
		s.Menu.Totals = m.Totals()
	}
	if l, err := loadLedger(env); err == nil {
		var next time.Time
		for _, e := range l.Entries {
			if e.State != StateInStomach {
				continue
			}
			s.Stomach.Count++
			approved := env.Config.approvedArchive(e.ID) && env.archiveKind(e) != ""
			if approved {
				s.Stomach.ArchiveApproved++
			}
			managed := env.sorted(&e) || approved
			if e.DigestPaused && !managed {
				s.Stomach.Paused++
			}
			s.Stomach.Bytes += e.Bytes
			if !e.DigestPaused && (next.IsZero() || e.DigestAt.Before(next)) {
				next = e.DigestAt
			}
		}
		s.Stomach.NextDigestAt = tptr(next)
	} else {
		s.Stomach.Unavailable = true
	}
	var fs syscall.Statfs_t
	if err := syscall.Statfs(env.Home, &fs); err == nil {
		bs := int64(fs.Bsize)
		s.Disk.Free = int64(fs.Bavail) * bs
		s.Disk.Total = int64(fs.Blocks) * bs
	}
	return s
}
