package forage

import (
	"bytes"
	"image/jpeg"
	"path/filepath"
	"strings"
)

// Trial names nominate a file, never prove its type. Reject renamed text,
// foreign containers and incomplete headers before any proposal is executable.
func (z *studyFence) formatOK(p string) bool {
	if !z.check() {
		return false
	}
	st, ok := z.walk.standalone(p)
	if !ok || st.Mode&0133 != 0 {
		return false
	}
	switch strings.ToLower(filepath.Ext(p)) {
	case ".mp4", ".mov", ".m4v":
		_, ok := z.walk.videoHeader(z.walk.ctx, &goalFile{path: p, stat: st})
		if ok {
			z.stamps[p] = taskStamp(&st)
		}
		return ok
	case ".png", ".jpeg", ".jpg":
		b, _, ok := z.readFile(p, 40<<20)
		if !ok {
			return false
		}
		if strings.EqualFold(filepath.Ext(p), ".png") {
			_, ok = imageCheck(b)
			return ok
		}
		c, err := jpeg.DecodeConfig(bytes.NewReader(b))
		return err == nil && c.Width > 0 && c.Height > 0 && max(c.Width, c.Height) <= 8192 && bytes.HasSuffix(b, []byte{0xff, 0xd9})
	}
	return false
}
