// Package dam drives the dam IaC engine through its Automation API: it runs
// the dam binary with --output json --events jsonl, streams its
// dam.event/v1 events and decodes its dam.result/v1 result into typed values.
//
// A Stack names one stack file and how to run dam for it (working directory,
// workspace, inputs, environment, state path). Each method runs one dam
// command and takes per-call Options: OnEvent, EventChannel, OnStderr,
// Timeout, GracePeriod, ExtraArgs, ExtraVars and Bin. Cancel a call with its
// context: dam gets SIGINT, lets the operations in flight finish, records
// them, releases the state lock and prints a result with exit code 130 and
// Interrupted set; it gets SIGKILL only if it still runs after the grace
// period.
//
// A command that fails returns a *DamError carrying the result (when dam
// printed one), its diagnostics and the tail of dam's stderr. The typed result
// is returned alongside the error when there is one. A cancelled call's error
// wraps context.Canceled (or context.DeadlineExceeded), with or without a
// result.
package dam

import (
	"context"
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"time"
)

// Stack is one dam stack and how to run dam for it.
type Stack struct {
	// File is the stack file (.dcf), relative to Dir or absolute. Outputs,
	// StateList and Test do not need it.
	File string
	// Dir is the working directory dam runs in; dam keeps .dam/state.db
	// there. Default: the directory of File (File is then passed by its base
	// name). Other relative paths in options (plan files, policies, prices,
	// StatePath) are relative to Dir.
	Dir string
	// Workspace, when set, is passed as DAM_WORKSPACE (dam keeps state per
	// workspace).
	Workspace string
	// Vars are the stack's inputs (JSON-able values), passed as --vars-json.
	Vars map[string]any
	// Env is added to the parent's environment.
	Env map[string]string
	// Bin is the dam binary. Default: $DAM_BIN, else "dam" on PATH.
	Bin string
	// StatePath, when set, is passed as --state.
	StatePath string
	// GracePeriod sets the default time between SIGINT and SIGKILL on
	// cancellation (default DefaultGracePeriod). Per-call GracePeriod
	// options override it.
	GracePeriod time.Duration
}

// NewStack returns a Stack for file with Dir set to its directory.
func NewStack(file string) *Stack { return &Stack{File: file} }

func (s *Stack) dirAndFile() (dir, file string) {
	dir, file = s.Dir, s.File
	if dir == "" && file != "" {
		dir = filepath.Dir(file)
		if !filepath.IsAbs(file) {
			file = filepath.Base(file)
		}
	}
	return dir, file
}

func (s *Stack) env() []string {
	if len(s.Env) == 0 && s.Workspace == "" {
		return nil
	}
	env := os.Environ()
	for k, v := range s.Env {
		env = append(env, k+"="+v)
	}
	if s.Workspace != "" {
		env = append(env, "DAM_WORKSPACE="+s.Workspace)
	}
	return env
}

type argOpts struct {
	stackFile bool // put the stack file after the command words
	state     bool // --state
	vars      bool // --vars-json
}

func (s *Stack) config(opts []Option) callConfig {
	return newConfigWithGrace(s.GracePeriod, opts)
}

func rejectFlagValue(cmd, name, val string) error {
	if strings.HasPrefix(val, "-") {
		return &DamError{
			Command:  cmd,
			ExitCode: -1,
			Err:      fmt.Errorf("invalid %s %q: must not start with '-'", name, val),
		}
	}
	return nil
}

func rejectFlagValues(cmd, name string, vals []string) error {
	for _, v := range vals {
		if err := rejectFlagValue(cmd, name, v); err != nil {
			return err
		}
	}
	return nil
}

func (s *Stack) exec(ctx context.Context, words []string, a argOpts, extra []string, c callConfig) (*Result, error) {
	cmdName := joinWords(words)
	dir, file := s.dirAndFile()
	args := append([]string{}, words...)
	if a.stackFile {
		if file == "" {
			return nil, &DamError{Command: cmdName, ExitCode: -1, Err: fmt.Errorf("Stack.File is not set")}
		}
		if err := rejectFlagValue(cmdName, "Stack.File", file); err != nil {
			return nil, err
		}
		args = append(args, file)
	}
	if a.state && s.StatePath != "" {
		if err := rejectFlagValue(cmdName, "Stack.StatePath", s.StatePath); err != nil {
			return nil, err
		}
		args = append(args, "--state", s.StatePath)
	}
	var stdin []byte
	if a.vars {
		vars := map[string]any{}
		for k, v := range s.Vars {
			vars[k] = v
		}
		for k, v := range c.vars {
			vars[k] = v
		}
		if len(vars) > 0 {
			js, err := json.Marshal(vars)
			if err != nil {
				return nil, &DamError{Command: cmdName, ExitCode: -1, Err: fmt.Errorf("encoding vars: %w", err)}
			}
			args = append(args, "--vars-json", "-")
			stdin = js
		}
	} else if len(c.vars) > 0 {
		return nil, &DamError{Command: cmdName, ExitCode: -1, Err: fmt.Errorf("this command takes no inputs (ExtraVars)")}
	}
	args = append(args, extra...)
	args = append(args, c.args...)
	return run(ctx, invocation{
		bin:     resolveBin(c.bin, s.Bin),
		dir:     dir,
		env:     s.env(),
		command: cmdName,
		args:    args,
		stdin:   stdin,
	}, c)
}

func joinWords(w []string) string { return strings.Join(w, " ") }

func repeat(flag string, vals []string) []string {
	var out []string
	for _, v := range vals {
		out = append(out, flag, v)
	}
	return out
}

func hasKey(k string) func(*Result) bool { return func(r *Result) bool { return r.has(k) } }

// PlanOptions are the flags of Plan.
type PlanOptions struct {
	// Out saves the plan to this file, for Apply's PlanFile.
	Out       string
	Targets   []string
	Replace   []string
	NoRefresh bool // --refresh=false
	Policy    []string
}

// Plan runs `dam plan --detailed-exitcode`. Changes (exit 2) are not an
// error: see HasChanges.
func (s *Stack) Plan(ctx context.Context, o PlanOptions, opts ...Option) (*PlanResult, error) {
	if err := rejectFlagValue("plan", "PlanOptions.Out", o.Out); err != nil {
		return nil, err
	}
	if err := rejectFlagValues("plan", "PlanOptions.Targets", o.Targets); err != nil {
		return nil, err
	}
	if err := rejectFlagValues("plan", "PlanOptions.Replace", o.Replace); err != nil {
		return nil, err
	}
	if err := rejectFlagValues("plan", "PlanOptions.Policy", o.Policy); err != nil {
		return nil, err
	}
	extra := []string{"--detailed-exitcode"}
	if o.Out != "" {
		extra = append(extra, "--out", o.Out)
	}
	extra = append(extra, repeat("--target", o.Targets)...)
	extra = append(extra, repeat("--replace", o.Replace)...)
	if o.NoRefresh {
		extra = append(extra, "--refresh=false")
	}
	extra = append(extra, repeat("--policy", o.Policy)...)
	env, err := s.exec(ctx, []string{"plan"}, argOpts{stackFile: true, state: true, vars: true}, extra, s.config(opts))
	return finish[PlanResult](env, err, nil)
}

// ApplyOptions are the flags of Apply.
type ApplyOptions struct {
	// PlanFile applies this saved plan (from Plan with Out) instead of the
	// stack. Inputs, targets and replacements are not passed then: the plan
	// records them, and ExtraVars, Targets or Replace is an error.
	PlanFile string
	Targets  []string
	Replace  []string
	Policy   []string
}

// Apply runs `dam apply STACK`, or `dam apply PLANFILE`.
func (s *Stack) Apply(ctx context.Context, o ApplyOptions, opts ...Option) (*ApplyResult, error) {
	c := s.config(opts)
	if err := rejectFlagValues("apply", "ApplyOptions.Policy", o.Policy); err != nil {
		return nil, err
	}
	var extra []string
	a := argOpts{stackFile: true, state: true, vars: true}
	if o.PlanFile != "" {
		if len(o.Targets) > 0 || len(o.Replace) > 0 || len(c.vars) > 0 {
			return nil, &DamError{
				Command:  "apply",
				ExitCode: -1,
				Err:      fmt.Errorf("Apply with PlanFile takes no ExtraVars, Targets or Replace: the saved plan records them"),
			}
		}
		if err := rejectFlagValue("apply", "ApplyOptions.PlanFile", o.PlanFile); err != nil {
			return nil, err
		}
		a.stackFile, a.vars = false, false
		extra = append(extra, o.PlanFile)
	} else {
		if err := rejectFlagValues("apply", "ApplyOptions.Targets", o.Targets); err != nil {
			return nil, err
		}
		if err := rejectFlagValues("apply", "ApplyOptions.Replace", o.Replace); err != nil {
			return nil, err
		}
	}
	extra = append(extra, repeat("--target", o.Targets)...)
	extra = append(extra, repeat("--replace", o.Replace)...)
	extra = append(extra, repeat("--policy", o.Policy)...)
	env, err := s.exec(ctx, []string{"apply"}, a, extra, c)
	return finish[ApplyResult](env, err, nil)
}

// DestroyOptions are the flags of Destroy.
type DestroyOptions struct {
	Targets []string
	Policy  []string
}

// Destroy runs `dam destroy`.
func (s *Stack) Destroy(ctx context.Context, o DestroyOptions, opts ...Option) (*DestroyResult, error) {
	if err := rejectFlagValues("destroy", "DestroyOptions.Targets", o.Targets); err != nil {
		return nil, err
	}
	if err := rejectFlagValues("destroy", "DestroyOptions.Policy", o.Policy); err != nil {
		return nil, err
	}
	extra := append(repeat("--target", o.Targets), repeat("--policy", o.Policy)...)
	env, err := s.exec(ctx, []string{"destroy"}, argOpts{stackFile: true, state: true, vars: true}, extra, s.config(opts))
	return finish[DestroyResult](env, err, nil)
}

// Refresh runs `dam refresh`.
func (s *Stack) Refresh(ctx context.Context, opts ...Option) (*RefreshResult, error) {
	env, err := s.exec(ctx, []string{"refresh"}, argOpts{stackFile: true, state: true, vars: true}, nil, s.config(opts))
	return finish[RefreshResult](env, err, nil)
}

// Outputs runs `dam output` (`--stack stackName` unless it is "").
// Result.Outputs maps name to value; sensitive outputs read "<sensitive>".
func (s *Stack) Outputs(ctx context.Context, stackName string, opts ...Option) (*OutputResult, error) {
	if err := rejectFlagValue("output", "stackName", stackName); err != nil {
		return nil, err
	}
	var extra []string
	if stackName != "" {
		extra = []string{"--stack", stackName}
	}
	env, err := s.exec(ctx, []string{"output"}, argOpts{state: true}, extra, s.config(opts))
	return finish[OutputResult](env, err, nil)
}

// StateList runs `dam state list`.
func (s *Stack) StateList(ctx context.Context, opts ...Option) (*StateListResult, error) {
	env, err := s.exec(ctx, []string{"state", "list"}, argOpts{state: true}, nil, s.config(opts))
	return finish[StateListResult](env, err, nil)
}

// Drift runs `dam drift`. Drift (exit 2) is not an error: see Drifted.
func (s *Stack) Drift(ctx context.Context, opts ...Option) (*DriftResult, error) {
	env, err := s.exec(ctx, []string{"drift"}, argOpts{stackFile: true, state: true, vars: true}, nil, s.config(opts))
	return finish[DriftResult](env, err, nil)
}

// PolicyCheck runs `dam policy check --policy P... [--plan F]`. A denial
// (exit 3) returns the report with OK false and a nil error.
func (s *Stack) PolicyCheck(ctx context.Context, policy []string, planFile string, opts ...Option) (*PolicyCheckResult, error) {
	if len(policy) == 0 {
		return nil, &DamError{Command: "policy check", ExitCode: -1, Err: fmt.Errorf("PolicyCheck requires at least one policy file")}
	}
	for _, p := range policy {
		if p == "" {
			return nil, &DamError{Command: "policy check", ExitCode: -1, Err: fmt.Errorf("PolicyCheck policy path must not be empty")}
		}
		if err := rejectFlagValue("policy check", "policy", p); err != nil {
			return nil, err
		}
	}
	if err := rejectFlagValue("policy check", "planFile", planFile); err != nil {
		return nil, err
	}
	extra := repeat("--policy", policy)
	if planFile != "" {
		extra = append(extra, "--plan", planFile)
	}
	env, err := s.exec(ctx, []string{"policy", "check"}, argOpts{stackFile: true, state: true, vars: true}, extra, s.config(opts))
	return finish[PolicyCheckResult](env, err, hasKey("denies"))
}

// CostOptions are the flags of Cost.
type CostOptions struct {
	Prices     string   // --prices (required)
	Ceiling    []string // --ceiling N or CLOUD=N
	Approved   string   // --approved
	Phase      string   // --phase
	MaxCeiling string   // --max-ceiling
	PlanFile   string   // --plan
}

// Cost runs `dam cost`. A failed gate (exit 1 with a report) returns the
// report with OK false and a nil error.
func (s *Stack) Cost(ctx context.Context, o CostOptions, opts ...Option) (*CostResult, error) {
	if o.Prices == "" {
		return nil, &DamError{Command: "cost", ExitCode: -1, Err: fmt.Errorf("Cost requires CostOptions.Prices")}
	}
	if err := rejectFlagValue("cost", "CostOptions.Prices", o.Prices); err != nil {
		return nil, err
	}
	if err := rejectFlagValues("cost", "CostOptions.Ceiling", o.Ceiling); err != nil {
		return nil, err
	}
	if err := rejectFlagValue("cost", "CostOptions.Approved", o.Approved); err != nil {
		return nil, err
	}
	if err := rejectFlagValue("cost", "CostOptions.Phase", o.Phase); err != nil {
		return nil, err
	}
	if err := rejectFlagValue("cost", "CostOptions.MaxCeiling", o.MaxCeiling); err != nil {
		return nil, err
	}
	if err := rejectFlagValue("cost", "CostOptions.PlanFile", o.PlanFile); err != nil {
		return nil, err
	}
	extra := []string{"--prices", o.Prices}
	extra = append(extra, repeat("--ceiling", o.Ceiling)...)
	if o.Approved != "" {
		extra = append(extra, "--approved", o.Approved)
	}
	if o.Phase != "" {
		extra = append(extra, "--phase", o.Phase)
	}
	if o.MaxCeiling != "" {
		extra = append(extra, "--max-ceiling", o.MaxCeiling)
	}
	if o.PlanFile != "" {
		extra = append(extra, "--plan", o.PlanFile)
	}
	env, err := s.exec(ctx, []string{"cost"}, argOpts{stackFile: true, state: true, vars: true}, extra, s.config(opts))
	return finish[CostResult](env, err, hasKey("currency"))
}

// TestOptions are the arguments of Test.
type TestOptions struct {
	Paths     []string // files or directories (default: Dir)
	Filter    string
	AllowReal bool
}

// Test runs `dam test` in Dir. Failing tests return the result with OK
// false and a nil error.
func (s *Stack) Test(ctx context.Context, o TestOptions, opts ...Option) (*TestResult, error) {
	if err := rejectFlagValues("test", "TestOptions.Paths", o.Paths); err != nil {
		return nil, err
	}
	if err := rejectFlagValue("test", "TestOptions.Filter", o.Filter); err != nil {
		return nil, err
	}
	extra := append([]string{}, o.Paths...)
	if o.Filter != "" {
		extra = append(extra, "--filter", o.Filter)
	}
	if o.AllowReal {
		extra = append(extra, "--allow-real")
	}
	env, err := s.exec(ctx, []string{"test"}, argOpts{}, extra, s.config(opts))
	return finish[TestResult](env, err, hasKey("passed"))
}

// Version runs `dam version`. The binary comes from the Bin option, else
// $DAM_BIN, else "dam" on PATH.
func Version(ctx context.Context, opts ...Option) (*VersionResult, error) {
	c := newConfig(opts)
	env, err := run(ctx, invocation{bin: resolveBin(c.bin), command: "version", args: append([]string{"version"}, c.args...)}, c)
	return finish[VersionResult](env, err, nil)
}

// SpeaksV1 reports whether the dam behind v lists the API versions this SDK
// speaks.
func (v *VersionResult) SpeaksV1() bool {
	return contains(v.API.Result, ResultSchema) && contains(v.API.Event, EventSchema)
}

func contains(xs []string, x string) bool {
	for _, y := range xs {
		if y == x {
			return true
		}
	}
	return false
}
