package forage

import (
	"fmt"
	"path/filepath"
	"strings"
	"time"
)

func pendingArchives(dir string) bool {
	_, ok := regularUpdateZip(filepath.Join(dir, "update.zip"))
	return ok && plainPath(filepath.Join(dir, "pending"), false)
}

func regularUpdateZip(p string) (Fingerprint, bool) {
	f, fp, ok := localReviewFile(p, 1<<30)
	if ok {
		f.Close()
	}
	return fp, ok
}

func updateArchive(dir string) string {
	files, ok := apkEntries(dir, 16)
	if !ok {
		return ""
	}
	var archive string
	for _, d := range files {
		if strings.HasSuffix(strings.ToLower(d.Name()), ".zip") {
			if archive != "" || !d.Type().IsRegular() {
				return ""
			}
			archive = filepath.Join(dir, d.Name())
		}
	}
	return archive
}

// Pending updates, migration leftovers and payload installers can look
// identical to ordinary caches. Even an older version remains a manual
// decision: the package may be the only offline recovery option.
func (e *Env) explainBundle(b Bite, installer bool, deadline time.Time, r *StoredAdvice) string {
	var dir string
	updater := false
	switch {
	case installer:
		dir = filepath.Join(b.Stored, "Contents/Resources/payload")
	case strings.HasSuffix(b.Orig, ".BundleMigration"):
		dir = filepath.Join(b.Stored, "downloads")
	default:
		dir = filepath.Join(b.Stored, "pending")
		updater = true
	}
	archive := updateArchive(dir)
	if archive == "" {
		return ""
	}
	archiveBefore, ok := regularUpdateZip(archive)
	if !ok {
		return ""
	}
	pkg, ok := readAppArchive(archive, deadline)
	if !ok {
		return ""
	}
	if !installer && !updater && filepath.Base(b.Orig) != pkg.id+".BundleMigration" {
		return ""
	}
	local, ok := e.findInstalledVersion(pkg, deadline)
	if !ok {
		return ""
	}
	defer func() {
		if unchangedLocal(archiveBefore) {
			r.updateEvidence = e.updateVerdict(b, r, archive, pkg, local, installer, updater, minDeadline(deadline, 6*time.Second))
			if !unchangedLocal(archiveBefore) {
				r.updateEvidence = nil
			} else if !installer && r.update != nil && r.update.Kind == "update_old" {
				r.observedBuild = &updateBuild{pkg, local, archiveBefore, updater}
			}
		}
	}()
	relation := compareRelease(pkg.version, local.version)
	sameBuild := pkg.build != "" && pkg.build == local.build
	reason := fmt.Sprintf("%s 包内版本 %s，本机 %s。", strings.TrimSuffix(pkg.name, ".app"), pkg.version, local.version)
	if updater {
		if n, ok := sameLocalFile(archive, filepath.Join(b.Stored, "update.zip"), deadline); ok {
			files := []DiskItem{{Path: archive, Bytes: n}, {Path: filepath.Join(b.Stored, "update.zip"), Bytes: n}}
			annotateClones(files, deadline)
			if files[0].CloneGroup != "" && files[0].CloneGroup == files[1].CloneGroup {
				reason += "两份安装数据共享同一批磁盘块，单删一份预计无收益。"
			}
			reason += "两个更新包内容一致。"
		} else {
			return reason + "未确认更新包一致，保留整组。"
		}
	}
	switch {
	case relation > 0:
		r.update = judgment("update_new", "包内版本较新", "可能是尚未安装的更新，保留整套。", -1)
		return reason + "安装包版本更高，可能还要更新，请保留。"
	case relation < 0 && installer:
		r.update = judgment("update_old", "本机版本较新", "旧安装包主要用于回退或重装，保留原件。", -1)
		return reason + "已安装较新版本，只有不再需要回退或离线安装时才考虑清理。"
	case relation < 0:
		r.update = judgment("update_old", "旧更新包", "未核实迁移或回退状态，不能当成普通缓存。", -1)
		return reason + "更新包较旧，须先排除迁移未完成或还需回退的情况。"
	case pkg.version == local.version && sameBuild:
		r.update = judgment("update_same", "版本和构建号相同", "安装版本已经一致。待更新目录仍可能用于回退，保留整套。", -1)
		return reason + "构建号也一致，仍需确认更新流程已结束且无需离线重装。"
	default:
		return reason + "构建号不同或无法核实，保留整组。"
	}
}
