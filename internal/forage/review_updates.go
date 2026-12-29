package forage

import (
	"crypto/sha512"
	"encoding/base64"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"time"
)

// Never follow the paths in an updater's manifest. All probes are exact
// children of independently established, local application directories.
type updateManifest struct {
	Version        string
	TargetBundleID string
	Phase          string
	FileName       string
	SHA512         string
}

func migrationState(dir string, expected appRelease, deadline time.Time) (string, []Fingerprint, bool) {
	var version string
	var prints []Fingerprint
	for i, name := range []string{"install-in-progress.json", "pending-update.json"} {
		m, fp, ok := reviewManifest[updateManifest](filepath.Join(dir, name), 64<<10, deadline)
		if !ok || m.TargetBundleID != expected.id || !versionDigits.MatchString(m.Version) ||
			!(m.Version == expected.version || strings.HasPrefix(m.Version, expected.version+".")) ||
			i == 0 && m.Phase != "prepared" || i == 1 && m.Version != version {
			return "", nil, false
		}
		version = m.Version
		prints = append(prints, fp)
	}
	// Only a validated numeric component can name the extracted build.
	p := filepath.Join(dir, "extracted", version, expected.name, "Contents/Info.plist")
	if !locallyAvailable(p) || time.Now().After(deadline) {
		return "", nil, false
	}
	data, fp, ok := reviewBytes(p, 512<<10, nil)
	if !ok {
		return "", nil, false
	}
	a, ok := releaseFromPlist(data, expected.name, deadline)
	if !ok || a != expected || !unchangedLocal(fp) {
		return "", nil, false
	}
	return version, append(prints, fp), true
}

func uniqueUpdate(dir string, deadline time.Time) (string, appRelease, bool) {
	archive := updateArchive(dir)
	if archive == "" || !plainComponent(filepath.Base(archive)) || !locallyAvailable(archive) {
		return "", appRelease{}, false
	}
	v, ok := readAppArchive(archive, deadline)
	return archive, v, ok
}

func (e *Env) newerMigration(b Bite, old, installed appRelease, deadline time.Time) *StoredVerdict {
	if compareRelease(installed.version, old.version) <= 0 || filepath.Base(b.Orig) != old.id+".BundleMigration" ||
		e.isProtected(b.Orig) || !plainPath(b.Orig, false) || e.inCheckout(b.Orig) || !locallyAvailable(b.Orig) {
		return nil
	}
	before, err := fingerprint(b.Orig)
	if err != nil || !before.IsDir {
		return nil
	}
	_, previous, ok := migrationState(b.Stored, old, deadline)
	if !ok {
		return nil
	}
	archive, current, ok := uniqueUpdate(filepath.Join(b.Orig, "downloads"), deadline)
	if !ok || current.id != old.id || current.name != old.name || current.exe != old.exe || compareRelease(current.version, installed.version) < 0 {
		return nil
	}
	fp, err := fingerprint(archive)
	if err != nil {
		return nil
	}
	_, next, ok := migrationState(b.Orig, current, deadline)
	if !ok {
		return nil
	}
	for _, v := range append(append(previous, next...), before, fp) {
		if !unchangedLocal(v) {
			return nil
		}
	}
	if again, ok := e.findInstalledVersion(old, deadline); !ok || again != installed {
		return nil
	}
	note := fmt.Sprintf("%s 旧包 %s，已装 %s，原位置准备的是 %s。两套迁移标记、安装包和解包信息分别一致，旧包已被取代。保留当前更新和可能的回退文件。", strings.TrimSuffix(old.name, ".app"), old.version, installed.version, current.version)
	return verdict("superseded", "原更新已被取代", note, 0)
}

// A matching updater manifest is stronger than two identical filenames.
// Verify the bytes offline and keep every active or higher build protected.
func updaterDigest(archive string, deadline time.Time) bool {
	meta, one, ok := reviewManifest[updateManifest](filepath.Join(filepath.Dir(archive), "update-info.json"), 64<<10, deadline)
	if !ok || meta.FileName != filepath.Base(archive) {
		return false
	}
	digest, err := base64.StdEncoding.DecodeString(meta.SHA512)
	budget := payloadBudget{deadline, 1 << 30}
	return err == nil && len(digest) == sha512.Size && budget.matches(archive, digest, 1<<30) && unchangedLocal(one)
}

func (e *Env) updateVerdict(b Bite, r *StoredAdvice, archive string, old, installed appRelease, installer, updater bool, deadline time.Time) *StoredVerdict {
	if r.update == nil || time.Now().After(deadline) || old.id != installed.id || e.excludedStored(b.Stored) || e.isProtected(b.Orig) {
		return nil
	}
	if installer {
		if r.update.Kind == "update_old" {
			return verdict("rollback", "本机已升级，保留回退选项", fmt.Sprintf("安装包 %s，已装 %s。日常运行不依赖此安装包，仍可能用于重装或回退。", old.version, installed.version), 0)
		}
		return nil
	}
	if !updater {
		return e.newerMigration(b, old, installed, deadline)
	}
	if !updaterDigest(archive, deadline) {
		return nil
	}
	st, err := os.Lstat(archive)
	if err != nil {
		return nil
	}
	subject := fmt.Sprintf("%s %s，已装 %s。两份更新包内容一致，且与更新清单的校验值吻合。", strings.TrimSuffix(old.name, ".app"), old.version, installed.version)
	switch r.update.Kind {
	case "update_old":
		return verdict("superseded", "已装版本高于更新包", subject+"已无需用它升级，仍保留回退可能。", diskBytes(st))
	case "update_same":
		return verdict("installed", "相同构建已经安装", subject+"构建号一致，未确认离线重装需求。", diskBytes(st))
	case "update_new":
		if !e.isProtected(b.Orig) && plainPath(b.Orig, false) && !e.inCheckout(b.Orig) {
			p, newer, ok := uniqueUpdate(filepath.Join(b.Orig, "pending"), deadline)
			if ok && newer.id == old.id && newer.name == old.name && newer.exe == old.exe && compareRelease(newer.version, old.version) > 0 && updaterDigest(p, deadline) {
				if _, same := sameLocalFile(p, filepath.Join(b.Orig, "update.zip"), deadline); same && newer.build != "" {
					return verdict("check", "原处已备妥更高版本", subject+"原处两份 "+newer.version+" 更新包内容相同，清单吻合。旧包属于中间版本，当前安装仍落后，不排除需分步更新。", 0)
				}
				return verdict("check", "另有更高版本，暂不处理", subject+"原位置另有 "+newer.version+"，未确认安装完成。", 0)
			}
		}
	}
	return nil
}
