package forage

import (
	"errors"
	"os"
	"path/filepath"
	"strings"
	"time"
)

// StageFrames is deliberately single-selection. It cannot be reached via
// auto-snacks, a saved menu, drag and drop or a cache release ID.
func StageFrames(env *Env, dir, ticket string) (*EatResult, error) {
	id, ok := strings.CutPrefix(ticket, "frames-")
	at, key, err := releaseTime(id)
	if !ok || err != nil || releaseExpired(id, env.Now()) || key != pathID(dir) {
		return nil, errors.New("帧目录与本次盘点不符或已过期，请重新扫描")
	}
	unlock, err := env.lock()
	if err != nil {
		return nil, err
	}
	defer unlock()
	project, ok := frameProject(env, dir)
	if !ok || !plainPath(dir, false) {
		return nil, errors.New("帧目录受保护或已变化")
	}
	home, err := fingerprint(env.Home)
	if err != nil {
		return nil, err
	}
	item, m, err := inspectSequence(env, project, dir, home.Device, at, time.Now().Add(15*time.Second))
	if err != nil {
		return nil, err
	}
	if item.Frames != nil {
		for _, video := range item.Frames.Videos {
			if video.Ticket != ticket {
				continue
			}
			fp, err := fingerprint(video.Path)
			if err != nil || frameTicket(at, m, fp) != ticket {
				break
			}
			c := Candidate{
				ID: ticket, Kind: kindFrames, Tier: TierMeal, Title: item.Title,
				Reason: "手动核对后暂存的渲染帧", Exact: true, Paths: []string{dir}, Prints: []Fingerprint{m.Print},
				Bytes: m.Bytes, Newest: item.Frames.Newest, KeepPath: video.Path, ContentHash: videoIdentity(fp),
			}
			return serve(env, nil, []Candidate{c}, nil)
		}
	}
	return nil, errors.New("渲染帧或参考视频已变化，请重新扫描并核对")
}

func (env *Env) frameReferenceOK(dir, video, identity string) bool {
	project, ok := frameProject(env, dir)
	if !ok || !contains(project.root, video) || protectedBy(env.userAvoid, video, false) || !plainPath(video, false) {
		return false
	}
	info, err := os.Lstat(video)
	return err == nil && info.Mode().IsRegular() && videoIdentity(filePrint(video, info)) == identity
}

func (env *Env) checkFrameMove(dir string, fp Fingerprint, c Candidate) (Measure, string) {
	if !env.frameReferenceOK(dir, c.KeepPath, c.ContentHash) || !plainPath(dir, false) || dir != fp.Path {
		return Measure{}, "目录受保护或参考视频已变化"
	}
	if hide, lower := env.choices.decision(fp, TierSnack); hide || lower {
		return Measure{}, "你之前保留或恢复过这组帧"
	}
	if env.inCheckout(dir) {
		// Only generated directories explicitly ignored by the project's
		// Git rules may move. Include tracked files even when ignored.
		out, err := runQuiet(4*time.Second, "git", "-C", filepath.Dir(dir), "-c", "core.fsmonitor=false",
			"ls-files", "--cached", "--others", "--exclude-standard", "--", filepath.Base(dir)+"/")
		if err != nil || out != "" {
			return Measure{}, "仓库中存在受版本管理或未忽略的文件，已保留"
		}
	}
	if why := env.activityRisk(dir, true, 2*time.Hour); why != "" {
		return Measure{}, why
	}
	m := measure(dir, time.Now().Add(15*time.Second), nil)
	if !m.Complete || m.Unsafe != "" || m.Links || m.HasUserState || !m.Print.matches(fp) ||
		releaseExpired(strings.TrimPrefix(c.ID, "frames-"), env.Now()) || !env.frameReferenceOK(dir, c.KeepPath, c.ContentHash) {
		return Measure{}, "复核时帧目录或视频已变化，或盘点已过期"
	}
	return m, ""
}
