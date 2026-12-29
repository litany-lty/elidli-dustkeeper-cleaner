package forage

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"testing"
	"time"
)

func pictureSet(t *testing.T, n int) (*fixture, []byte, []DeepRef, []DeepRef) {
	f, _ := goalSetup(t)
	var files, keepers []DeepRef
	for i := 0; i < n; i++ {
		mk := func(role string) DeepRef {
			name := fmt.Sprintf("Documents/Studio/renders/%s/%04d.png", role, i)
			p := f.file(name, 163840+i)
			h, err := os.OpenFile(p, os.O_WRONLY, 0)
			if err != nil {
				t.Fatal(err)
			}
			if _, err = h.Write([]byte("\x89PNG\r\n\x1a\n\x00\x00\x00\rIHDR")); err != nil {
				t.Fatal(err)
			}
			if h.Close() != nil {
				t.Fatal("close")
			}
			if _, err := os.ReadFile(p); err != nil {
				t.Fatal(err)
			}
			return deepGuardRef(t, f, name)
		}
		files = append(files, mk("checks"))
		keepers = append(keepers, mk("reference"))
	}
	return f, deepGuardScope(t, files, keepers...), files, keepers
}
func photoPreview(t *testing.T, f *fixture, p []byte) *PictureReport {
	r, err := ReviewPictures(context.Background(), f.env, p, "", 0, time.Minute)
	if err != nil {
		t.Fatal(err)
	}
	return r
}
func TestPictureShareApproved(t *testing.T) {
	f, scope, files, refs := pictureSet(t, 21)
	plan := photoPreview(t, f, scope)
	if len(plan.Options) != 21 || plan.Confirmation == "" {
		t.Fatalf("preview %+v", plan)
	}
	r, err := ReviewPictures(context.Background(), f.env, scope, plan.Confirmation, 1<<60, time.Minute)
	if err != nil || r.Pending || len(r.Done) != len(files) || r.Shared != plan.Bytes || goalInterrupted(f.env) {
		t.Fatalf("result=%+v err=%v", r, err)
	}
	for i, v := range files {
		x, y := f.p(v.Path), f.p(refs[i].Path)
		old := goalStat(t, y)
		actual := goalStat(t, x)
		if actual.Ino == v.Inode || actual.Ino == old.Ino || old.Ino != refs[i].Inode || actual.Mtim.Sec != v.Modified {
			t.Fatal("path identity")
		}
		a, err := os.ReadFile(x)
		if err != nil {
			t.Fatal(err)
		}
		b, err := os.ReadFile(y)
		if err != nil || !bytes.Equal(a, b) {
			t.Fatal("changed contents")
		}
		if os.WriteFile(x, []byte("change only this path"), 0644) != nil {
			t.Fatal("write")
		}
		b, err = os.ReadFile(y)
		if err != nil || !bytes.Equal(a, b) {
			t.Fatal("edits propagated")
		}
	}
}
func TestPictureShareGuards(t *testing.T) {
	f, scope, a, b := pictureSet(t, 2)
	p := photoPreview(t, f, scope)
	check := func(s string) {
		r, err := ReviewPictures(context.Background(), f.env, scope, s, 1<<60, time.Minute)
		if err == nil || r != nil || goalStat(t, f.p(a[0].Path)).Ino != a[0].Inode {
			t.Fatal("unapproved replacement")
		}
	}
	check("")
	check("I1.999.no")
	r, err := ReviewPictures(context.Background(), f.env, scope, p.Confirmation, 1, time.Minute)
	if err != nil || len(r.Done) > 0 || r.Stop == "" {
		t.Fatal("ignored target")
	}
	if os.WriteFile(f.p(b[1].Path), []byte("preserve change"), 0600) != nil {
		t.Fatal("edit")
	}
	check(p.Confirmation)
	if os.Symlink(f.p(a[1].Path), f.p("Documents/Studio/link")) != nil {
		t.Fatal("link")
	}
	old := a[0]
	old.Path = "Documents/Studio/link"
	v, _ := json.Marshal(DeepScope{Schema: DeepSchema, Files: []DeepRef{old}, References: b})
	if r, _ := ReviewPictures(context.Background(), f.env, v, "", 0, time.Minute); r != nil && r.Confirmation != "" {
		t.Fatal("alias")
	}
	for _, bad := range []string{"Documents/studio/master/renders/old.png", "Documents/studio/outputs/renders/0001.jpg", "Desktop/record.jpg", "Documents/studio/checks/setup.apk", "Documents/studio/.env/render.png"} {
		if picturePath(bad) {
			t.Fatal("invalid boundary", filepath.Base(bad))
		}
	}
}
func TestPictureShareExpiration(t *testing.T) {
	f, scope, a, _ := pictureSet(t, 2)
	p := photoPreview(t, f, scope)
	end := f.env.Now().Add(16 * time.Minute)
	f.env.Now = func() time.Time { return end }
	if _, err := ReviewPictures(t.Context(), f.env, scope, p.Confirmation, 1<<60, time.Minute); err == nil {
		t.Fatal("stale authorization")
	}
	if goalStat(t, f.p(a[0].Path)).Ino != a[0].Inode {
		t.Fatal("stale action changed files")
	}
}

func TestPictureShareWithRealHandles(t *testing.T) {
	f, scope, files, _ := pictureSet(t, 5)
	f.env.Sys = realSystem{}
	plan := photoPreview(t, f, scope)
	if len(plan.Options) != len(files) {
		t.Fatal("missing preview")
	}
	path := f.p(files[0].Path)
	fd, err := os.Open(path)
	if err != nil {
		t.Fatal(err)
	}
	_, err = ReviewPictures(t.Context(), f.env, scope, plan.Confirmation, 1<<60, time.Minute)
	fd.Close()
	if err == nil || goalStat(t, path).Ino != files[0].Inode {
		t.Fatal("member became active after preview")
	}
	r, err := ReviewPictures(t.Context(), f.env, scope, plan.Confirmation, 1<<60, time.Minute)
	if err != nil || r.Pending || len(r.Done) != 5 {
		t.Fatalf("ordinary idle group result %+v %v", r, err)
	}
	if goalInterrupted(f.env) {
		t.Fatal("incorrect recovery after ordinary completion")
	}
}
