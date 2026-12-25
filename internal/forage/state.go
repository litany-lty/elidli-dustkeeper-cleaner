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
	// Treats are snacks the owner hands her (white rice and the like). They
	// fill her up a little, so a clean computer does not mean a starving pet.
	LastTreatAt time.Time `json:"last_treat_at"`
	TreatDay    string    `json:"treat_day,omitempty"` // local date the count below belongs to
	TreatsToday int       `json:"treats_today"`
	Treats      int       `json:"treats"`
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

func (st *State) feed(now time.Time, bytes int64, bites int) {
	f := st.fullnessAt(now) + float64(bites)*12 + float64(bytes)/float64(gb)*8
	st.Fullness = math.Min(100, f)
	st.UpdatedAt = now
	st.LastMealAt = now
	st.TotalEatenBytes += bytes
	st.Meals += bites
}

// TreatKind is something the owner can feed her by hand.
type TreatKind struct {
	Name string  `json:"name"`
	Fill float64 `json:"fill"`
}

// TreatKinds are the treats she knows. White rice is her favourite.
var TreatKinds = map[string]TreatKind{
	"rice":    {Name: "白米饭", Fill: 12},
	"omurice": {Name: "蛋包饭", Fill: 16},
	"fish":    {Name: "小鱼干", Fill: 6},
	"parfait": {Name: "草莓巴菲", Fill: 9},
}

// MaxTreatsPerDay keeps treats a treat: past this she says she is stuffed.
const MaxTreatsPerDay = 6

// TreatResult says whether she ate it and how full she is now.
type TreatResult struct {
	Kind        string `json:"kind"`
	Name        string `json:"name"`
	Eaten       bool   `json:"eaten"`
	Refused     string `json:"refused,omitempty"` // "full" or "today_limit"
	Fullness    int    `json:"fullness"`
	TreatsToday int    `json:"treats_today"`
}

// Treat feeds her one treat, unless she is full or has had enough today.
func Treat(env *Env, kind string) (*TreatResult, error) {
	t, ok := TreatKinds[kind]
	if !ok {
		return nil, errors.New("没有这种吃的：" + kind)
	}
	unlock, err := env.lock()
	if err != nil {
		return nil, err
	}
	defer unlock()
	now := env.Now()
	st, err := loadState(env)
	if err != nil {
		return nil, err
	}
	day := now.Local().Format("2006-01-02")
	if st.TreatDay != day {
		st.TreatDay = day
		st.TreatsToday = 0
	}
	f := st.fullnessAt(now)
	r := &TreatResult{Kind: kind, Name: t.Name, Fullness: int(math.Round(f)), TreatsToday: st.TreatsToday}
	switch {
	case st.TreatsToday >= MaxTreatsPerDay:
		r.Refused = "today_limit"
	case f >= 96:
		r.Refused = "full"
	}
	if r.Refused != "" {
		return r, nil
	}
	st.Fullness = math.Min(100, f+t.Fill)
	st.UpdatedAt = now
	st.LastTreatAt = now
	st.TreatsToday++
	st.Treats++
	if err := saveState(env, st); err != nil {
		return nil, err
	}
	r.Eaten = true
	r.Fullness = int(math.Round(st.Fullness))
	r.TreatsToday = st.TreatsToday
	return r, nil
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
	Fullness        int        `json:"fullness"`
	Mood            string     `json:"mood"`
	MoodText        string     `json:"mood_text"`
	LastMealAt      *time.Time `json:"last_meal_at,omitempty"`
	LastScanAt      *time.Time `json:"last_scan_at,omitempty"`
	LastScanEmpty   bool       `json:"last_scan_empty"`
	TotalEatenBytes int64      `json:"total_eaten_bytes"`
	Meals           int        `json:"meals"`
	LastTreatAt     *time.Time `json:"last_treat_at,omitempty"`
	TreatsToday     int        `json:"treats_today"`
	Menu            struct {
		Exists    bool            `json:"exists"`
		Fresh     bool            `json:"fresh"`
		ScannedAt *time.Time      `json:"scanned_at,omitempty"`
		Totals    map[Tier]Totals `json:"totals"`
	} `json:"menu"`
	Stomach struct {
		Count        int        `json:"count"`
		Paused       int        `json:"paused"`
		Bytes        int64      `json:"bytes"`
		NextDigestAt *time.Time `json:"next_digest_at,omitempty"`
	} `json:"stomach"`
	Disk struct {
		Free  int64 `json:"free"`
		Total int64 `json:"total"`
	} `json:"disk"`
	AutoSnacks bool `json:"auto_snacks"`
	AutoRelief bool `json:"auto_relief"`
}

func tptr(t time.Time) *time.Time {
	if t.IsZero() {
		return nil
	}
	return &t
}

// GetStatus reads state, menu, stomach and disk.
func GetStatus(env *Env) Status {
	now := env.Now()
	st, _ := loadState(env)
	var s Status
	f := st.fullnessAt(now)
	s.Fullness = int(math.Round(f))
	s.Mood, s.MoodText = Mood(f)
	s.LastMealAt = tptr(st.LastMealAt)
	s.LastScanAt = tptr(st.LastScanAt)
	s.LastScanEmpty = !st.LastEmptyScanAt.IsZero() && st.LastEmptyScanAt.Equal(st.LastScanAt)
	s.TotalEatenBytes = st.TotalEatenBytes
	s.Meals = st.Meals
	s.LastTreatAt = tptr(st.LastTreatAt)
	if st.TreatDay == now.Local().Format("2006-01-02") {
		s.TreatsToday = st.TreatsToday
	}
	s.AutoSnacks = env.Config.AutoSnacks
	s.AutoRelief = env.Config.AutoRelief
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
			if e.DigestPaused {
				s.Stomach.Paused++
			}
			s.Stomach.Bytes += e.Bytes
			if !e.DigestPaused && (next.IsZero() || e.DigestAt.Before(next)) {
				next = e.DigestAt
			}
		}
		s.Stomach.NextDigestAt = tptr(next)
	}
	var fs syscall.Statfs_t
	if err := syscall.Statfs(env.Home, &fs); err == nil {
		bs := int64(fs.Bsize)
		s.Disk.Free = int64(fs.Bavail) * bs
		s.Disk.Total = int64(fs.Blocks) * bs
	}
	return s
}
