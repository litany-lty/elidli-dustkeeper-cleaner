package forage

import (
	"bytes"
	"encoding/json"
	"os"
	"testing"
	"time"
)

func TestReceiptOnlyCountsCompletedBytesAndOrigin(t *testing.T) {
	for _, automatic := range []bool{false, true} {
		f := idleFixture(t)
		f.python39(renewalSample)
		if automatic {
			grantRelief(f.env)
			r, err := relieve(f.env, 5*time.Second, func() bool { return true })
			if err != nil || r.DeletedCount != 1 {
				t.Fatal(err, r)
			}
		} else {
			p := f.file("Downloads/example.tmp", 24<<10)
			r, err := Feed(f.env, []string{p})
			if err != nil || len(r.Eaten) != 1 {
				t.Fatal(err, r)
			}
			d, err := Digest(f.env, []string{r.Eaten[0].ID})
			if err != nil || len(d.Digested) != 1 {
				t.Fatal(err, d)
			}
		}
		raw, err := os.ReadFile(f.env.logPath())
		if err != nil {
			t.Fatal(err)
		}
		rows := 0
		for _, line := range bytes.Split(bytes.TrimSpace(raw), []byte{'\n'}) {
			var record struct {
				Event     string
				Bytes     int64
				Automatic *bool
				Complete  bool
			}
			if err := json.Unmarshal(line, &record); err != nil {
				t.Fatal(err)
			}
			if record.Event != "digest" {
				continue
			}
			if record.Automatic == nil || *record.Automatic != automatic || record.Bytes <= 0 || !record.Complete {
				t.Fatal(record)
			}
			rows++
		}
		if rows != 1 {
			t.Fatal(rows)
		}
	}
}
