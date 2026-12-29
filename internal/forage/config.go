package forage

import (
	"encoding/json"
	"errors"
	"os"
	"path/filepath"
	"reflect"
	"slices"
	"strings"
	"time"

	"dustkeeper/internal/strictjson"

	"golang.org/x/text/unicode/norm"
)

// Config is ~/.dustkeeper-pet/config.json. Every field has a safe default, so
// the file is optional.
type Config struct {
	KeepEntries      []string          `json:"keep_entries,omitempty"`
	ArchiveApprovals map[string]string `json:"archive_approvals,omitempty"`
	AutoSort         bool              `json:"auto_sort"`
	AutoSortConsent  string            `json:"auto_sort_consent,omitempty"`
	// Protect lists extra paths (absolute, or relative to home) that forage
	// must never eat or look inside.
	Protect []string `json:"protect"`
	// ProjectRoots are extra folders to search for stale projects and
	// AI leftovers, on top of the built-in ones.
	ProjectRoots []string `json:"project_roots"`
	// SnackDigestHours: how long an auto-eaten cache stays recoverable.
	SnackDigestHours int `json:"snack_digest_hours"`
	// MealDigestDays: how long anything the user confirmed stays recoverable.
	MealDigestDays int `json:"meal_digest_days"`
	// Each explicit opt-in creates a fresh UUIDv4. Clear it on opt-out.
	// The legacy booleans alone never authorize any operation.
	AutoSnacks           bool   `json:"auto_snacks"`
	AutoSnacksConsent    string `json:"auto_snacks_consent,omitempty"`
	AutoRelief           bool   `json:"auto_relief"`
	AutoReliefConsent    string `json:"auto_relief_consent,omitempty"`
	AutoProfiles         bool   `json:"auto_profile_scripts"`
	AutoProfilesConsent  string `json:"auto_profile_scripts_consent,omitempty"`
	AutoWeb              bool   `json:"auto_web"`
	AutoWebConsent       string `json:"auto_web_consent,omitempty"`
	AutoArchives         bool   `json:"auto_archives"`
	AutoArchivesConsent  string `json:"auto_archives_consent,omitempty"`
	AutoRenewable        bool   `json:"auto_renewable"`
	AutoRenewableConsent string `json:"auto_renewable_consent,omitempty"`
}

func defaultConfig() Config {
	return Config{SnackDigestHours: 24, MealDigestDays: 7}
}

// Env is everything forage needs from the outside world. Tests replace it.
type Env struct {
	dishGuard func(string, Fingerprint) bool
	// Local diagnostics only. Never accept a trace ID as an authorization.
	operationID       string
	step              *careStep
	creatorFolderOnce string
	compareModels     bool
	// Set only by the two read-only CLI commands. Counts never include paths.
	InspectionProgress func(stage string, completed, total int)
	Home               string
	DataDir            string
	Now                func() time.Time
	Config             Config
	Sys                System
	profileScripts     bool // private copy used only by the dedicated heartbeat
	fromDisk           bool
	inputHome          string
	avoid              []string
	userAvoid          []string
	trackReserve       []string
	choices            preferences

	// Tests may point the Blender cache lookup at a disposable directory.
	blenderCacheOverride string
}

// NewEnv builds the real environment for home (empty = current user).
func NewEnv(home string) (*Env, error) {
	return NewEnvWithData(home, "")
}

// NewEnvWithData selects the data directory before loading its config.
func NewEnvWithData(home, data string) (*Env, error) {
	if home == "" {
		h, err := os.UserHomeDir()
		if err != nil {
			return nil, err
		}
		home = h
	}
	home, err := filepath.Abs(home)
	if err != nil {
		return nil, err
	}
	inputHome := home
	home, err = filepath.EvalSymlinks(home)
	if err != nil || home == "/" {
		return nil, errors.New("无法确定用户目录")
	}
	if data == "" {
		data = filepath.Join(home, ".dustkeeper-pet")
	} else {
		data, err = filepath.Abs(data)
		if err != nil {
			return nil, err
		}
		// A command launched via /var or /tmp on macOS may refer to a
		// canonical home under /private. Resolve the existing parent only.
		parent := filepath.Dir(data)
		for {
			real, err := filepath.EvalSymlinks(parent)
			if err == nil {
				rel, _ := filepath.Rel(parent, data)
				data = filepath.Join(real, rel)
				break
			}
			if !errors.Is(err, os.ErrNotExist) || parent == "/" {
				return nil, err
			}
			parent = filepath.Dir(parent)
		}
	}
	if contains(data, home) || !plainPath(data, true) {
		return nil, errors.New("数据目录不能包含用户目录或经过符号链接")
	}
	env := &Env{
		Home:      home,
		DataDir:   data,
		fromDisk:  true,
		inputHome: inputHome,
		Now:       time.Now,
		Config:    defaultConfig(),
		Sys:       realSystem{},
	}
	if err := env.loadConfig(); err != nil {
		return nil, err
	}
	return env, nil
}

func (e *Env) configPath() string     { return filepath.Join(e.DataDir, "config.json") }
func (e *Env) menuPath() string       { return filepath.Join(e.DataDir, "menu.json") }
func (e *Env) statePath() string      { return filepath.Join(e.DataDir, "state.json") }
func (e *Env) ledgerPath() string     { return filepath.Join(e.DataDir, "stomach", "ledger.json") }
func (e *Env) stomachDir() string     { return filepath.Join(e.DataDir, "stomach") }
func (e *Env) logPath() string        { return filepath.Join(e.DataDir, "log.jsonl") }
func (e *Env) lockPath() string       { return filepath.Join(e.DataDir, "lock") }
func (e *Env) rel(p ...string) string { return filepath.Join(append([]string{e.Home}, p...)...) }

// Refresh the on-disk rules and protections before inspecting local data.
// Injected environments keep their own configuration.
func (e *Env) refreshProtection() error {
	if e.fromDisk {
		if err := e.loadConfig(); err != nil {
			return err
		}
	}
	return e.loadProtection()
}

func (e *Env) loadConfig() error {
	if !plainPath(e.configPath(), true) {
		return errors.New("配置文件路径不安全")
	}
	b, err := os.ReadFile(e.configPath())
	if errors.Is(err, os.ErrNotExist) {
		e.Config = defaultConfig()
		return nil
	}
	if err != nil {
		return err
	}
	// Preserve unrelated app settings, but never resolve ambiguous opt-ins
	// by relying on encoding/json's case folding or last-key-wins behaviour.
	var fields map[string]json.RawMessage
	opts := strictjson.Defaults()
	opts.StrictStruct, opts.IntegerOnly = false, false
	if err := strictjson.Unmarshal(b, &fields, opts); err != nil || fields == nil {
		return errors.New("config.json 格式不对或有重复的设置")
	}
	// Every Config field can affect selection or retention. Derive the names
	// from the schema so future protections do not silently accept aliases.
	schema := reflect.TypeOf(Config{})
	for i := 0; i < schema.NumField(); i++ {
		name, _, _ := strings.Cut(schema.Field(i).Tag.Get("json"), ",")
		for key := range fields {
			if key != name && strings.EqualFold(key, name) {
				return errors.New("config.json 中有大小写不一致的设置，已暂停处理")
			}
		}
	}
	cfg := defaultConfig()
	if err := json.Unmarshal(b, &cfg); err != nil {
		return errors.New("config.json 格式不对: " + err.Error())
	}
	cfg.AutoProfiles = cfg.profileConsent() != ""
	cfg.AutoSort = cfg.sortConsent() != ""
	cfg.AutoWeb, cfg.AutoArchives, cfg.AutoSnacks, cfg.AutoRelief, cfg.AutoRenewable = cfg.webConsent() != "", cfg.archiveConsent() != "", cfg.snackConsent() != "", cfg.reliefConsent() != "", cfg.renewableConsent() != ""
	if cfg.SnackDigestHours < 1 {
		cfg.SnackDigestHours = 1
	}
	if cfg.MealDigestDays < 1 {
		cfg.MealDigestDays = 1
	}
	if cfg.SnackDigestHours > 24*365*100 || cfg.MealDigestDays > 365*100 {
		return errors.New("保留时间超过可用范围")
	}
	e.Config = cfg
	return nil
}

// builtinProtect excludes these paths from ordinary scanning, staging,
// deletion and all automation. A separate foreground goal operation can
// share verified working copies only in the two explicit project layouts.
var builtinProtect = []string{
	".ssh", ".gnupg", ".aws", ".kube", ".docker", ".config", ".password-store",
	".gitconfig", ".netrc", ".npmrc", ".zshrc", ".zprofile", ".zshenv", ".bashrc", ".bash_profile", ".profile",
	".oh-my-zsh", ".nvm", ".rustup", ".cargo/bin", ".cargo/config.toml", ".cargo/credentials.toml",
	".sdkman", ".pyenv", ".rbenv", ".volta", ".bun/bin", ".deno",
	".local/bin", ".local/state", ".dsh", ".claude", ".claude.json", ".codex", ".cursor", ".vscode",
	".dustkeeper-pet", ".Trash", ".m2/settings.xml",
	"Documents", "Pictures", "Music", "Applications", "Public",
	"Library/Keychains", "Library/Mobile Documents", "Library/CloudStorage", "Library/Application Support",
	"Library/Containers", "Library/Group Containers", "Library/Mail", "Library/Messages", "Library/Photos",
}

// plainPath refuses symlinks in any component, including an alias to a
// second path within the same home. Missing tails are allowed for restores.
func plainPath(p string, allowMissing bool) bool {
	if !filepath.IsAbs(p) || filepath.Clean(p) != p {
		return false
	}
	resolved, err := filepath.EvalSymlinks(p)
	if err == nil {
		return resolved == p
	}
	if allowMissing && errors.Is(err, os.ErrNotExist) && p != "/" {
		// EvalSymlinks also reports ENOENT for a dangling symlink.
		if _, statErr := os.Lstat(p); errors.Is(statErr, os.ErrNotExist) {
			return plainPath(filepath.Dir(p), true)
		}
	}
	return false
}

// Compare conservatively on case-insensitive, Unicode-normalising volumes.
// Only the original spelling ever reaches the filesystem.
func pathKey(p string) string { return strings.ToLower(norm.NFC.String(filepath.Clean(p))) }
func contains(base, p string) bool {
	base, p = pathKey(base), pathKey(p)
	return base == "/" || base == p || strings.HasPrefix(p, base+"/")
}

func containsAny(s string, terms ...string) bool {
	return slices.ContainsFunc(terms, func(term string) bool { return strings.Contains(s, term) })
}

func hasAnyPrefix(s string, prefixes ...string) bool {
	return slices.ContainsFunc(prefixes, func(prefix string) bool { return strings.HasPrefix(s, prefix) })
}

func hasAnySuffix(s string, suffixes ...string) bool {
	return slices.ContainsFunc(suffixes, func(suffix string) bool { return strings.HasSuffix(s, suffix) })
}

func overlaps(a, b string) bool { return contains(a, b) || contains(b, a) }

func (e *Env) protected(p string, whole bool) bool {
	return protectedBy(e.avoid, p, whole)
}

func protectedBy(roots []string, p string, whole bool) bool {
	key := pathKey(p)
	for _, q := range roots {
		if q == "/" || key == q || strings.HasPrefix(key, q+"/") || whole && strings.HasPrefix(q, key+"/") {
			return true
		}
	}
	return false
}

func (e *Env) isProtected(p string) bool { return e.protected(p, true) }

func (e *Env) loadProtection() error {
	prefs, err := readPreferences(e)
	if err != nil {
		return err
	}
	e.choices = prefs
	e.avoid = []string{pathKey(e.DataDir)}
	custom := append([]string{}, e.Config.Protect...)
	for p, choice := range prefs.Paths {
		if choice.Always {
			custom = append(custom, p)
		}
	}
	for _, r := range custom {
		if r == "" {
			continue
		}
		if r == "~" {
			r = e.Home
		}
		if !filepath.IsAbs(r) {
			r = e.rel(strings.TrimPrefix(r, "~/"))
		}
		e.avoid = append(e.avoid, pathKey(r))
		if q, err := filepath.EvalSymlinks(r); err == nil && q != r {
			e.avoid = append(e.avoid, pathKey(q))
		}
	}
	// Manual render inventory honours user exclusions even inside an
	// otherwise never-clean location. All mutation paths use the full list.
	e.userAvoid = e.avoid[:len(e.avoid):len(e.avoid)]
	// Preserve both sides of every restoration recipe in all ordinary
	// scans. Restoration itself still honours every user exclusion.
	e.trackReserve = e.trackProtections()
	e.avoid = append(e.avoid, e.trackReserve...)
	for _, r := range builtinProtect {
		e.avoid = append(e.avoid, pathKey(e.rel(r)))
	}
	return nil
}

// Translate the exact spelling of the home supplied by the caller, e.g.
// /var/folders -> /private/var/folders. Do not resolve anything below home:
// every component of the remaining path still goes through plainPath.
func (e *Env) homePath(p string) string {
	if e.inputHome != "" && e.inputHome != e.Home && strings.HasPrefix(p, e.inputHome+"/") {
		return e.Home + p[len(e.inputHome):]
	}
	return p
}

func (e *Env) insideHome(p string) bool {
	return filepath.Clean(p) == p && strings.HasPrefix(p, e.Home+"/")
}

func (e *Env) canList(p string) bool {
	return (p == e.Home || e.insideHome(p)) && !e.protected(p, false) && plainPath(p, false)
}
