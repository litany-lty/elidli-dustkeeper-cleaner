package forage

// Deep review is a read-only inventory. Its local scope is a list of versions,
// not a list of decisions, model inputs, deletion tokens, or source labels.
import (
	"context"
	"dustkeeper/internal/strictjson"
	"errors"
	"time"
)

const DeepSchema = "dustkeeper.review/1"
const DeepScopeLimit = 24 << 20

type DeepRef struct {
	Path     string `json:"path"`
	Inode    uint64 `json:"inode"`
	Size     int64  `json:"size"`
	Modified int64  `json:"modified"`
	Changed  int64  `json:"changed"`
	Private  int64  `json:"exclusive"`
}
type DeepScope struct {
	Schema     string    `json:"schema"`
	Files      []DeepRef `json:"files"`
	References []DeepRef `json:"references"`
}
type DeepNotes struct {
	Scripts     int  `json:"scripts"`
	Registry    int  `json:"registry"`
	Compared    bool `json:"compared"`
	Unconfirmed int  `json:"unconfirmed"`
}
type DeepMember struct {
	Mentions int      `json:"mentions,omitempty"`
	File     DeepRef  `json:"file"`
	Peer     *DeepRef `json:"peer,omitempty"`
	Code     int64    `json:"code,omitempty"`
	Version  string   `json:"version,omitempty"`
}
type DeepRow struct {
	Notes    *DeepNotes   `json:"notes,omitempty"`
	Folder   string       `json:"folder"`
	Kind     string       `json:"kind"`
	Family   string       `json:"family,omitempty"`
	Members  []DeepMember `json:"members"`
	Bytes    int64        `json:"bytes"`
	Days     int          `json:"days"`
	Quiet    int          `json:"quiet"`
	Busy     bool         `json:"busy"`
	Source   bool         `json:"source"`
	Numbered bool         `json:"numbered"`
	Output   bool         `json:"output"`
}
type DeepReview struct {
	Schema    string    `json:"schema"`
	At        int64     `json:"at"`
	Requested int       `json:"requested"`
	Visited   int       `json:"visited"`
	Skipped   int       `json:"skipped"`
	Changed   int       `json:"changed"`
	Protected int       `json:"protected"`
	Shared    int       `json:"shared"`
	Limited   bool      `json:"limited"`
	Activity  bool      `json:"activity"`
	Rows      []DeepRow `json:"rows"`
}

var errDeepScope = errors.New("无法核对大项范围。请使用本机导出的只读清单或重新深查。")

func DeepInspect(ctx context.Context, e *Env, budget time.Duration, payload []byte) (*DeepReview, error) {
	if ctx == nil || e == nil || budget < time.Second || budget > 10*time.Minute {
		return nil, errDeepScope
	}
	var scope *DeepScope
	if payload != nil {
		if len(payload) == 0 || len(payload) > DeepScopeLimit {
			return nil, errDeepScope
		}
		x := new(DeepScope)
		options := strictjson.Defaults()
		options.MaxBytes = DeepScopeLimit
		if strictjson.Unmarshal(payload, x, options) != nil || x.Schema != DeepSchema || len(x.Files) == 0 || len(x.Files) > 60000 || len(x.References) > 10000 {
			return nil, errDeepScope
		}
		scope = x
	}
	return inspectDeep(ctx, e, budget, scope)
}
