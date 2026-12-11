package forage

import (
	"encoding/json"
	"errors"
	"os"
	"path/filepath"
	"strings"
	"time"
)

// Config is ~/.dustkeeper-pet/config.json. Every field has a safe default, so
// the file is optional.
type Config struct {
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
	// AutoSnacks lets the pet eat snacks without asking.
	AutoSnacks bool `json:"auto_snacks"`
}

func defaultConfig() Config {
	return Config{SnackDigestHours: 24, MealDigestDays: 7, AutoSnacks: true}
}

// Env is everything forage needs from the outside world. Tests replace it.
type Env struct {
	Home    string
	DataDir string
	Now     func() time.Time
	Config  Config
	Sys     System
}

// NewEnv builds the real environment for home (empty = current user).
func NewEnv(home string) (*Env, error) {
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
	if real, err := filepath.EvalSymlinks(home); err == nil {
		home = real
	}
	env := &Env{
		Home:    home,
		DataDir: filepath.Join(home, ".dustkeeper-pet"),
		Now:     time.Now,
		Config:  defaultConfig(),
		Sys:     realSystem{},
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

func (e *Env) loadConfig() error {
	b, err := os.ReadFile(e.configPath())
	if errors.Is(err, os.ErrNotExist) {
		return nil
	}
	if err != nil {
		return err
	}
	cfg := defaultConfig()
	if err := json.Unmarshal(b, &cfg); err != nil {
		return errors.New("config.json 格式不对: " + err.Error())
	}
	if cfg.SnackDigestHours < 1 {
		cfg.SnackDigestHours = 1
	}
	if cfg.MealDigestDays < 1 {
		cfg.MealDigestDays = 1
	}
	e.Config = cfg
	return nil
}

// builtinProtect are home-relative paths forage never eats and never walks
// into. Library is handled separately: only named cache folders inside it
// are ever considered.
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

// isProtected reports whether p is, or is inside, a protected path.
func (e *Env) isProtected(p string) bool {
	for _, q := range e.protectList() {
		if p == q || strings.HasPrefix(p, q+string(filepath.Separator)) {
			return true
		}
		// A protected path inside p means p cannot be eaten as a whole.
		if strings.HasPrefix(q, p+string(filepath.Separator)) {
			return true
		}
	}
	return false
}

func (e *Env) protectList() []string {
	out := make([]string, 0, len(builtinProtect)+len(e.Config.Protect))
	for _, r := range builtinProtect {
		out = append(out, e.rel(r))
	}
	for _, r := range e.Config.Protect {
		if r == "" {
			continue
		}
		if strings.HasPrefix(r, "~/") {
			r = r[2:]
		}
		if !filepath.IsAbs(r) {
			r = e.rel(r)
		}
		out = append(out, filepath.Clean(r))
	}
	return out
}

// insideHome reports whether p is strictly inside home.
func (e *Env) insideHome(p string) bool {
	p = filepath.Clean(p)
	return strings.HasPrefix(p, e.Home+string(filepath.Separator))
}
