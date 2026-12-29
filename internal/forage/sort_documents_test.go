package forage

import (
	"os"
	"testing"
)

// Same old name, age, observation interval and package structure. Only the
// member name varies. Exercise the policy end-to-end with disposable files.
func TestSortEmbeddedUserFiles(t *testing.T) {
	tests := []struct {
		name  string
		allow bool
	}{
		{"drawing.psb", false}, {"untitled.kra", false}, {"notes.odt", false},
		{"family.ARW", false}, {"portrait.heif", false}, {"diary.pages", false},
		{"Client/estimates.csv", false}, {"sync/contacts.vcf", false}, {"calendar.ics", false},
		{"sync/memo.m4a", false}, {"hist/logins.kdbx", false}, {"db/mail.mbox", false},
		{"set/data.parquet", false}, {"runs/experiment.ipynb", false}, {"models/weights.safetensors", false},
		{"myrecording.wav", false}, {"film/final.aep", false}, {"scene.usda", false},
		{"invoice.docx", false}, {"components/mywork.fig", false}, {"data/entries.jsonl", false},
		{"credentials/id_rsa", false}, {"resume/letter.rtf", false}, {"speech.opus", false},
		{"sample.txt", false}, {"meeting/notes.md", false}, {"picture.png", false}, {"unknown.data", false}, {"other/archive.zip", false}, {"inner/catalog.json", false},
		{"installer.bin", true}, {"Software/Setup.exe", true}, {"tool.pkg", true}, {"client.dmg", true},
		{"Product.app/Contents/MacOS/Product", true}, {"tools/library.dylib", true},
	}
	for _, tc := range tests {
		t.Run(tc.name, func(t *testing.T) {
			f := sortFixture(t)
			path := f.file("Downloads/bundle.zip", 1)
			if err := os.WriteFile(path, sortZip(t, tc.name, 'x'), 0600); err != nil {
				t.Fatal(err)
			}
			sortPass(t, f, 0)
			r := sortPass(t, f, 25)
			if tc.allow != (r.Staged == 1) || exists(path) == tc.allow {
				t.Fatalf("eligible=%t staged=%d", tc.allow, r.Staged)
			}
		})
	}
}
