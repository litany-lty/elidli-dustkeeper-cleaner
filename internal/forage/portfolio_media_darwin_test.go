package forage

import (
	"bytes"
	"context"
	"testing"
)

func TestPortfolioExactMedia(t *testing.T) {
	ctx := context.Background()
	idr, p := avcTestNALs(4, avcTestIDR), avcTestNALs(4, avcTestP)
	movie := avcTestMovie{width: 4, chunks: [][][]byte{{idr, p, p, p, p}, {idr, p, p, p, p}}}.build()
	units, ok := workMovie(ctx, bytes.NewReader(movie), int64(len(movie)))
	if !ok {
		t.Fatal("missing movie units")
	}
	var b bytes.Buffer
	_, err := streamAVC(ctx, bytes.NewReader(movie), int64(len(movie)), func(u []byte) error {
		if u[0]&31 == 5 {
			b.Write([]byte{0, 0, 1})
		} else {
			b.Write([]byte{0, 0, 0, 1})
		}
		b.Write(u)
		return nil
	})
	if err != nil {
		t.Fatal(err)
	}
	raw, ok := workAnnex(ctx, bytes.NewReader(b.Bytes()), int64(b.Len()), 100)
	if !ok || !containsUnits(units, raw) || len(raw) != len(units) {
		t.Fatal("complete stream missed", len(raw), len(units))
	}
	if !containsUnits(units, raw[1:len(raw)-2]) {
		t.Fatal("middle section not located")
	}
	// Detection covers ordered video units only. Never promote these hints
	// to equality of the complete file.
	key := pictureKey(units)
	if key != pictureKey(raw) || key == pictureKey(raw[1:]) {
		t.Fatal("video evidence must distinguish a whole stream from its suffix")
	}
	for i := 0; i < 3; i++ {
		changed := append([]workUnit(nil), units...)
		switch i {
		case 0:
			changed[0], changed[len(changed)-1] = changed[len(changed)-1], changed[0]
		case 1:
			changed[0].size++
		case 2:
			changed[0].digest[0] ^= 1
		}
		if pictureKey(changed) == key {
			t.Fatalf("video difference %d ignored", i)
		}
	}
	altered := bytes.Clone(b.Bytes())
	altered[len(altered)-1] ^= 1
	extra := append(bytes.Clone(b.Bytes()), 0, 0, 0, 1, 0x41, 0x88)
	for _, v := range [][]byte{altered, extra, b.Bytes()[:b.Len()-1], append([]byte("unrelated"), b.Bytes()...), {}, b.Bytes()[:5]} {
		u, ok := workAnnex(ctx, bytes.NewReader(v), int64(len(v)), 100)
		if ok && containsUnits(units, u) {
			t.Fatal("damaged or extra bytes counted as equivalent")
		}
	}
	canceled, cancel := context.WithCancel(ctx)
	cancel()
	if _, ok := workAnnex(canceled, bytes.NewReader(b.Bytes()), int64(b.Len()), 100); ok {
		t.Fatal("canceled read counted")
	}
	if _, ok := workAnnex(ctx, bytes.NewReader(b.Bytes()), int64(b.Len()), 2); ok {
		t.Fatal("over budget")
	}
}
