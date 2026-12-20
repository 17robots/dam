package dam

import (
	"encoding/json"
	"time"
)

// Diagnostic is one message dam wrote to stderr.
type Diagnostic struct {
	Severity string `json:"severity"` // "error", "warning" or "info" (more may come)
	Message  string `json:"message"`
	Address  string `json:"address,omitempty"` // the resource the message names, if any
}

// Result is the envelope every dam.result/v1 object has. Each command's result
// type embeds it.
type Result struct {
	Schema      string       `json:"schema"`
	Command     string       `json:"command"`
	OK          bool         `json:"ok"`
	ExitCode    int          `json:"exit_code"`
	DamVersion  string       `json:"dam_version"`
	DurationMS  int64        `json:"duration_ms"`
	Diagnostics []Diagnostic `json:"diagnostics"`
	// Policy is the policy report when the command ran with --policy.
	Policy *PolicyReport `json:"policy,omitempty"`
	// Interrupted is set when SIGINT or SIGTERM stopped the command (exit
	// code 130 or 143).
	Interrupted *Interrupted `json:"interrupted,omitempty"`

	// Raw is the whole result line, for fields this SDK does not model.
	Raw json.RawMessage `json:"-"`
}

func (r *Result) base() *Result { return r }

// Interrupted says which signal stopped dam. Forced: a second signal, or the
// end of dam's grace, stopped it at once instead of after the operations in
// flight finished.
type Interrupted struct {
	Signal string `json:"signal"` // "SIGINT" or "SIGTERM"
	Forced bool   `json:"forced"`
}

// Lookup decodes the top-level field name of the raw result into v. It
// reports whether the field was present.
func (r *Result) Lookup(name string, v any) (bool, error) {
	var m map[string]json.RawMessage
	if err := json.Unmarshal(r.Raw, &m); err != nil {
		return false, err
	}
	f, ok := m[name]
	if !ok {
		return false, nil
	}
	return true, json.Unmarshal(f, v)
}

func (r *Result) has(name string) bool {
	var m map[string]json.RawMessage
	if json.Unmarshal(r.Raw, &m) != nil {
		return false
	}
	_, ok := m[name]
	return ok
}

// Errors returns the diagnostics with severity "error".
func (r *Result) Errors() []Diagnostic {
	var out []Diagnostic
	for _, d := range r.Diagnostics {
		if d.Severity == "error" {
			out = append(out, d)
		}
	}
	return out
}

// PlannedResource is one resource of a plan: in plan, drift and apply results
// and in resource_planned events.
type PlannedResource struct {
	Address       string   `json:"address"`
	Kind          string   `json:"kind"`
	Action        string   `json:"action"` // create, update, replace, move, repair, destroy, none (more may come)
	Summary       string   `json:"summary"`
	UnknownValues bool     `json:"unknown_values"`
	Sensitive     bool     `json:"sensitive"`
	Diffs         []string `json:"diffs"`
}

// VersionResult is the result of `dam version`.
type VersionResult struct {
	Result
	Version string      `json:"version"`
	API     APIVersions `json:"api"`
}

// APIVersions lists the schema versions a dam speaks.
type APIVersions struct {
	Result []string `json:"result"`
	Event  []string `json:"event"`
}

// PlanResult is the result of `dam plan`.
type PlanResult struct {
	Result
	Stack          string            `json:"stack"`
	Create         int               `json:"create"`
	Update         int               `json:"update"`
	Move           int               `json:"move"`
	Drift          int               `json:"drift"`
	Destroy        int               `json:"destroy"`
	Unchanged      int               `json:"unchanged"`
	HasChanges     bool              `json:"has_changes"`
	Refreshed      bool              `json:"refreshed"`
	DestroyPlan    bool              `json:"destroy_plan"`
	PlanFile       string            `json:"plan_file"`
	Resources      []PlannedResource `json:"resources"`
	Warnings       []string          `json:"warnings"`
	Snapshot       bool              `json:"snapshot"`
	SnapshotSerial int64             `json:"snapshot_serial"`
	SnapshotDigest string            `json:"snapshot_digest"`
}

// ApplyResult is the result of `dam apply`.
type ApplyResult struct {
	Result
	Stack     string            `json:"stack"`
	RunID     int64             `json:"run_id"`
	Created   int               `json:"created"`
	Updated   int               `json:"updated"`
	Destroyed int               `json:"destroyed"`
	PlanFile  string            `json:"plan_file"`
	Resources []PlannedResource `json:"resources"`
	// Outputs maps output name to value; a sensitive output is "<sensitive>".
	Outputs  map[string]any `json:"outputs"`
	Warnings []string       `json:"warnings"`
}

// DestroyResult is the result of `dam destroy`.
type DestroyResult struct {
	Result
	Stack     string `json:"stack"`
	RunID     int64  `json:"run_id"`
	Destroyed int    `json:"destroyed"`
}

// RefreshResult is the result of `dam refresh`.
type RefreshResult struct {
	Result
	Stack   string `json:"stack"`
	Checked int    `json:"checked"`
	Drifted int    `json:"drifted"`
	Missing int    `json:"missing"`
}

// DriftResult is the result of `dam drift`.
type DriftResult struct {
	Result
	Stack      string            `json:"stack"`
	Drifted    bool              `json:"drifted"`
	DriftCount int               `json:"drift_count"`
	Create     int               `json:"create"`
	Update     int               `json:"update"`
	Destroy    int               `json:"destroy"`
	Unchanged  int               `json:"unchanged"`
	Resources  []PlannedResource `json:"resources"`
}

// OutputResult is the result of `dam output`.
type OutputResult struct {
	Result
	// Outputs maps output name to value; a sensitive output is "<sensitive>".
	Outputs map[string]any `json:"outputs"`
	Items   []OutputItem   `json:"items"`
}

// OutputItem is one output of one stack.
type OutputItem struct {
	Stack     string `json:"stack"`
	Name      string `json:"name"`
	Value     any    `json:"value"`
	Sensitive bool   `json:"sensitive"`
}

// StateListResult is the result of `dam state list`.
type StateListResult struct {
	Result
	Resources []StateResource `json:"resources"`
}

// StateResource is one resource recorded in state.
type StateResource struct {
	Address    string `json:"address"`
	Kind       string `json:"kind"`
	Status     string `json:"status"`
	ProviderID string `json:"provider_id"`
	PropsHash  string `json:"props_hash"`
	Stack      string `json:"stack"`
}

// PolicyDetails are the fields of a policy report.
type PolicyDetails struct {
	Stack              string            `json:"stack"`
	CheckedResources   int               `json:"checked_resources"`
	CheckedRules       int               `json:"checked_rules"`
	Denies             int               `json:"denies"`
	Warns              int               `json:"warns"`
	PlanChecked        bool              `json:"plan_checked"`
	CheckedChanges     int               `json:"checked_changes"`
	ChangeRulesSkipped int               `json:"change_rules_skipped"`
	Violations         []PolicyViolation `json:"violations"`
}

// PolicyViolation is one rule a resource or change broke.
type PolicyViolation struct {
	Rule     string `json:"rule"`
	Severity string `json:"severity"` // "deny" or "warn"
	Stack    string `json:"stack"`
	Address  string `json:"address"`
	Kind     string `json:"kind"`
	Item     any    `json:"item"`
	ItemPath string `json:"item_path"`
	Action   string `json:"action"`
	Message  string `json:"message"`
}

// PolicyReport is a policy report as it appears in Result.Policy and in
// policy_result events.
type PolicyReport struct {
	OK bool `json:"ok"`
	PolicyDetails
}

// PolicyCheckResult is the result of `dam policy check`. A denial (exit 3)
// is returned as a result with OK false, not as an error.
type PolicyCheckResult struct {
	Result
	PolicyDetails
}

// CostDetails are the fields of a cost report.
type CostDetails struct {
	Currency    string         `json:"currency"`
	LimitSource string         `json:"limit_source"`
	Phase       string         `json:"phase"`
	Stacks      []string       `json:"stacks"`
	Total       CostAmounts    `json:"total"`
	Clouds      []CostCloud    `json:"clouds"`
	Resources   []CostResource `json:"resources"`
	Problems    []string       `json:"problems"`
}

// CostAmounts are a total; nil means dam had no number (null).
type CostAmounts struct {
	Current *float64 `json:"current"`
	Planned *float64 `json:"planned"`
	Delta   *float64 `json:"delta"`
	Limit   *float64 `json:"limit"`
}

// CostCloud is the cost of one cloud.
type CostCloud struct {
	Cloud string `json:"cloud"`
	CostAmounts
	Active bool `json:"active"`
	OK     bool `json:"ok"`
}

// CostResource is the price of one resource.
type CostResource struct {
	Stack   string   `json:"stack"`
	Address string   `json:"address"`
	Kind    string   `json:"kind"`
	Cloud   string   `json:"cloud"`
	Current *float64 `json:"current"`
	Planned *float64 `json:"planned"`
	Basis   string   `json:"basis"`
	Status  string   `json:"status"`
	Error   string   `json:"error"`
}

// CostReport is a cost report as it appears in cost_result events.
type CostReport struct {
	OK bool `json:"ok"`
	CostDetails
}

// CostResult is the result of `dam cost`. A failed gate (exit 1 with a
// report) is returned as a result with OK false, not as an error.
type CostResult struct {
	Result
	CostDetails
}

// TestResult is the result of `dam test`. Failing tests are returned as a
// result with OK false, not as an error.
type TestResult struct {
	Result
	Passed int        `json:"passed"`
	Failed int        `json:"failed"`
	Files  []TestFile `json:"files"`
}

// TestFile is one *.test.dcf file.
type TestFile struct {
	Path    string    `json:"path"`
	Stack   string    `json:"stack"`
	OK      bool      `json:"ok"`
	Error   string    `json:"error"`
	Runs    []TestRun `json:"runs"`
	KeptDir string    `json:"kept_dir,omitempty"`
	Retry   string    `json:"retry,omitempty"`
	Leaked  []string  `json:"leaked,omitempty"`
}

// TestRun is one run of a test file.
type TestRun struct {
	Name     string   `json:"name"`
	Command  string   `json:"command"`
	OK       bool     `json:"ok"`
	Failures []string `json:"failures"`
}

// Event types of dam.event/v1. dam may add more; unknown types are delivered
// like any other event.
const (
	EventRunStart           = "run_start"
	EventResourcePlanned    = "resource_planned"
	EventCheckWarning       = "check_warning"
	EventSummary            = "summary"
	EventResourceOpStart    = "resource_op_start"
	EventResourceOpProgress = "resource_op_progress"
	EventResourceOpEnd      = "resource_op_end"
	EventDiagnostic         = "diagnostic"
	EventPolicyResult       = "policy_result"
	EventCostResult         = "cost_result"
	EventOutputs            = "outputs"
	EventTestResult         = "test_result"
	EventRunEnd             = "run_end"
	EventRunInterrupted     = "run_interrupted"
)

// Event is one dam.event/v1 line. The base fields are always set; the others
// are set by the event types that carry them (see docs/automation.md). Raw
// holds the whole line; Decode reads it into a struct of your own.
type Event struct {
	Schema    string    `json:"schema"`
	Seq       int64     `json:"seq"`
	Time      time.Time `json:"time"`
	ElapsedMS int64     `json:"elapsed_ms"`
	Type      string    `json:"type"`

	// run_start, run_end, test_result
	Command    string `json:"command,omitempty"`
	DamVersion string `json:"dam_version,omitempty"`
	ExitCode   int    `json:"exit_code,omitempty"`

	// resource_planned, resource_op_*, summary, check_warning, outputs
	Stack         string   `json:"stack,omitempty"`
	Address       string   `json:"address,omitempty"`
	Kind          string   `json:"kind,omitempty"`
	Action        string   `json:"action,omitempty"`
	Summary       string   `json:"summary,omitempty"`
	UnknownValues bool     `json:"unknown_values,omitempty"`
	Sensitive     bool     `json:"sensitive,omitempty"`
	Diffs         []string `json:"diffs,omitempty"`
	Op            string   `json:"op,omitempty"`
	ProviderID    string   `json:"provider_id,omitempty"`
	// summary: plan, drift, apply, applied, refresh, destroy or interrupted.
	Phase      string `json:"phase,omitempty"`
	RunID      int64  `json:"run_id,omitempty"`
	Created    int    `json:"created,omitempty"`
	Updated    int    `json:"updated,omitempty"`
	Destroyed  int    `json:"destroyed,omitempty"`
	Checked    int    `json:"checked,omitempty"`
	Drifted    int    `json:"drifted,omitempty"`
	Missing    int    `json:"missing,omitempty"`
	Create     int    `json:"create,omitempty"`
	Update     int    `json:"update,omitempty"`
	Move       int    `json:"move,omitempty"`
	Drift      int    `json:"drift,omitempty"`
	Destroy    int    `json:"destroy,omitempty"`
	Unchanged  int    `json:"unchanged,omitempty"`
	HasChanges bool   `json:"has_changes,omitempty"`

	// resource_op_end, run_end, test_result
	OK         bool   `json:"ok,omitempty"`
	DurationMS int64  `json:"duration_ms,omitempty"`
	Error      string `json:"error,omitempty"`

	// diagnostic, check_warning, resource_op_progress
	Severity string `json:"severity,omitempty"`
	Message  string `json:"message,omitempty"`

	// outputs
	Outputs map[string]any `json:"outputs,omitempty"`

	// policy_result, cost_result: see PolicyReport and CostReport.
	Report json.RawMessage `json:"report,omitempty"`

	// test_result
	File     string   `json:"file,omitempty"`
	Run      string   `json:"run,omitempty"`
	Failures []string `json:"failures,omitempty"`

	// run_interrupted: Signal is "SIGINT" or "SIGTERM"; Stage is "stopping"
	// (the operations in flight get GraceMS to finish) or "forced".
	Signal  string `json:"signal,omitempty"`
	Stage   string `json:"stage,omitempty"`
	GraceMS int64  `json:"grace_ms,omitempty"`

	Raw json.RawMessage `json:"-"`
}

// Decode reads the whole event into v (a struct or map of your own).
func (e Event) Decode(v any) error { return json.Unmarshal(e.Raw, v) }

// PolicyReport decodes the report of a policy_result event.
func (e Event) PolicyReport() (*PolicyReport, error) {
	var r PolicyReport
	if err := json.Unmarshal(e.Report, &r); err != nil {
		return nil, err
	}
	return &r, nil
}

// CostReport decodes the report of a cost_result event.
func (e Event) CostReport() (*CostReport, error) {
	var r CostReport
	if err := json.Unmarshal(e.Report, &r); err != nil {
		return nil, err
	}
	return &r, nil
}
