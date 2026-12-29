package forage

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

func TestConfigNoAmbiguousSafetyFields(t *testing.T) {
	f := newFixture(t)
	for _, name := range []string{"protect", "project_roots", "snack_digest_hours", "meal_digest_days", "auto_profile_scripts", "auto_profile_scripts_consent", "auto_sort", "keep_entries"} {
		value := "[]"
		if strings.Contains(name, "digest") {
			value = "3"
		}
		if strings.HasPrefix(name, "auto") {
			value = "true"
		}
		if strings.HasSuffix(name, "consent") {
			value = `"bad"`
		}
		data := []byte("{\"" + name + "\":" + value + ",\"" + strings.ToUpper(name) + "\":" + value + "}")
		webWrite(t, f.env.configPath(), data)
		if f.env.loadConfig() == nil {
			t.Error("accepted alias", name)
		}
	}
}
func TestCoachReadOnlyAndRecheck(t *testing.T) {
	f, expected, ids := careFixture(t)
	plan, err := PlanCoach(t.Context(), f.env, 5*time.Second)
	if err != nil || plan == nil || len(plan.Choices) != len(ids) || exists(f.env.DataDir) {
		t.Fatal(err, plan)
	}
	for i, c := range plan.Choices {
		if c.ID != ids[i] || c.Bytes != expected.Choices[i].Bytes {
			t.Fatal("different scope")
		}
	}
	fresh := filepath.Join(plan.Choices[0].Path, "project.blend")
	if err := os.WriteFile(fresh, []byte("unfinished"), 0600); err != nil {
		t.Fatal(err)
	}
	_, _ = ApplyCare(f.env, ids[:1], 0, 5*time.Second)
	for _, path := range []string{fresh, f.p(chromeFile), plan.Choices[1].Path} {
		if !exists(path) {
			t.Error("stale approval or replacement selected")
		}
	}
}
