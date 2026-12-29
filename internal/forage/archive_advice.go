package forage

import "time"

type ArchiveAdvice struct {
	Protected bool       `json:"protected"`
	Kind      string     `json:"kind"`
	Label     string     `json:"label"`
	Basis     string     `json:"basis"`
	Bytes     int64      `json:"bytes"`
	Records   int        `json:"records"`
	Days      int        `json:"days"`
	Checks    int        `json:"checks"`
	First     *time.Time `json:"first,omitempty"`
	Earliest  *time.Time `json:"earliest,omitempty"`
	Mode      string     `json:"mode"`
}

func (p *archiveProof) advice() *ArchiveAdvice {
	days := 7
	if p.kind == "metal" || p.kind == "go" {
		days = 14
	}
	return &ArchiveAdvice{Protected: p.protected, Kind: p.kind, Label: p.label, Basis: p.basis, Bytes: p.bytes, Records: p.records, Days: days, Mode: "off"}
}
