package forage

import (
	"os"
	"path/filepath"
	"testing"
)

func TestDigestMissingProofRestoreOnly(t *testing.T) {
	for _, mode := range []string{"none", "inode", "path", "tree", "one-of-two", "changed"} {
		t.Run(mode, func(t *testing.T) {
			fx := idleFixture(t)
			buildHome(fx)
			src := fx.p("Downloads/ChatGPT.dmg")
			first := findByPath(fx.scan(), src)
			picked, err := Eat(fx.env, []string{first.ID}, false)
			if err != nil || len(picked.Eaten) != 1 {
				t.Fatal(err, picked)
			}
			item := picked.Eaten[0]
			p := item.Bites[0].Stored
			switch mode {
			case "none":
				item.Bites[0].Print = Fingerprint{}
			case "inode":
				item.Bites[0].Print.Inode = 0
			case "tree":
				item.Bites[0].Print.Tree = ""
			case "path":
				item.Bites[0].Print.Path = src + "-changed"
			case "one-of-two":
				b := item.Bites[0]
				b.Stored = filepath.Join(filepath.Dir(p), "001-second.dmg")
				b.Orig = src + "2"
				b.Print = Fingerprint{}
				item.Bites = append(item.Bites, b)
			case "changed":
				if err := os.WriteFile(p, []byte("new owner data"), 0600); err != nil {
					t.Fatal(err)
				}
			}
			if err := saveLedger(fx.env, &Ledger{Entries: []Entry{item}}); err != nil {
				t.Fatal(err)
			}
			d, err := Digest(fx.env, []string{item.ID})
			if err != nil || d.Bytes != 0 || len(d.Errors) == 0 || !exists(p) {
				t.Fatalf("%v: %+v", err, d)
			}
			if mode == "none" {
				if _, skips, err := Spit(fx.env, item.ID); err != nil || len(skips) != 0 || !exists(src) {
					t.Fatal("restore must remain available", err, skips)
				}
			}
		})
	}
}
