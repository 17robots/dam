package dam

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"sync"
	"syscall"
	"testing"
	"time"
)

// damBin finds the dam under test: $DAM_BIN, else ../../build/dam.
func damBin(t *testing.T) string {
	t.Helper()
	if b := os.Getenv("DAM_BIN"); b != "" {
		return b
	}
	b, err := filepath.Abs(filepath.Join("..", "..", "build", "dam"))
	if err != nil {
		t.Fatal(err)
	}
	if _, err := os.Stat(b); err != nil {
		t.Skipf("no dam binary: set DAM_BIN or build dam (%s missing)", b)
	}
	return b
}

const apiStack = `name = api
inputs {
  msg { type = string }
  n { type = int, default = 1 }
  tags { type = list, default = [] }
  pw { type = string, default = hunter2, sensitive = true }
}
resources {
  f { kind = local.file, path = "./out/f.txt", content = "${input.msg} ${input.n} ${input.tags}" }
  s { kind = local.file, path = "./out/s.txt", content = "${input.pw}" }
}
outputs {
  msg = "${input.msg}"
  path = "${ref.f.path}"
  secret = { value = "${input.pw}", sensitive = true }
}
`

const secret = "hunter2"

// apiFixture writes the api stack into a fresh temp dir.
func apiFixture(t *testing.T) *Stack {
	t.Helper()
	dir := t.TempDir()
	write(t, filepath.Join(dir, "stack.dcf"), apiStack)
	if err := os.Mkdir(filepath.Join(dir, "out"), 0o755); err != nil {
		t.Fatal(err)
	}
	return &Stack{File: "stack.dcf", Dir: dir, Bin: damBin(t), Vars: map[string]any{"msg": "hi"}}
}

func write(t *testing.T, path, content string) {
	t.Helper()
	if err := os.WriteFile(path, []byte(content), 0o644); err != nil {
		t.Fatal(err)
	}
}

// recorder collects events and fails the test if a secret shows up in one.
type recorder struct {
	mu     sync.Mutex
	events []Event
}

func (r *recorder) on(e Event) {
	r.mu.Lock()
	defer r.mu.Unlock()
	r.events = append(r.events, e)
}

func (r *recorder) types() []string {
	var out []string
	for _, e := range r.events {
		out = append(out, e.Type)
	}
	return out
}

func noSecret(t *testing.T, what string, raw []byte) {
	t.Helper()
	if strings.Contains(string(raw), secret) {
		t.Errorf("the secret is in %s: %s", what, raw)
	}
}

func ctxT(t *testing.T) context.Context {
	ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
	t.Cleanup(cancel)
	return ctx
}

func TestVersion(t *testing.T) {
	t.Parallel()
	v, err := Version(ctxT(t), Bin(damBin(t)))
	if err != nil {
		t.Fatal(err)
	}
	if !v.OK || v.Version == "" || v.DamVersion == "" || !v.SpeaksV1() {
		t.Fatalf("version: %+v", v)
	}
	if !contains(v.API.Result, "dam.result/v1") {
		t.Fatalf("api.result: %v", v.API.Result)
	}
}

func TestVersionFromEnv(t *testing.T) {
	t.Setenv("DAM_BIN", damBin(t))
	if _, err := Version(ctxT(t)); err != nil {
		t.Fatal(err)
	}
}

func TestLifecycle(t *testing.T) {
	t.Parallel()
	ctx := ctxT(t)
	s := apiFixture(t)
	dir := s.Dir

	// plan with changes: exit 2 is ok.
	rec := &recorder{}
	plan, err := s.Plan(ctx, PlanOptions{}, OnEvent(rec.on))
	if err != nil {
		t.Fatal(err)
	}
	if !plan.OK || plan.ExitCode != 2 || !plan.HasChanges || plan.Create != 2 || len(plan.Resources) != 2 {
		t.Fatalf("plan: %+v", plan)
	}
	if plan.Resources[0].Action != "create" || plan.Resources[0].Address != "f" {
		t.Fatalf("plan resources: %+v", plan.Resources)
	}
	if !plan.Resources[1].Sensitive {
		t.Fatalf("s is sensitive: %+v", plan.Resources[1])
	}
	noSecret(t, "the plan result", plan.Raw)
	ts := rec.types()
	if ts[0] != EventRunStart || ts[len(ts)-1] != EventRunEnd || !contains(ts, EventResourcePlanned) || !contains(ts, EventSummary) {
		t.Fatalf("plan events: %v", ts)
	}

	// apply: outputs, op events, seq increasing, the secret nowhere.
	rec = &recorder{}
	var stderrLines []string
	apply, err := s.Apply(ctx, ApplyOptions{}, OnEvent(rec.on), OnStderr(func(l string) { stderrLines = append(stderrLines, l) }))
	if err != nil {
		t.Fatal(err)
	}
	if apply.Created != 2 || apply.RunID == 0 || apply.Stack != "api" {
		t.Fatalf("apply: %+v", apply)
	}
	want := map[string]any{"msg": "hi", "path": "./out/f.txt", "secret": "<sensitive>"}
	if fmt.Sprint(apply.Outputs) != fmt.Sprint(want) {
		t.Fatalf("apply outputs: %v", apply.Outputs)
	}
	noSecret(t, "the apply result", apply.Raw)
	starts, ends := map[string]Event{}, map[string]Event{}
	var last int64
	for _, e := range rec.events {
		noSecret(t, "an event", e.Raw)
		if e.Schema != EventSchema || e.Seq <= last || e.Time.IsZero() {
			t.Fatalf("event out of order or incomplete: %s", e.Raw)
		}
		last = e.Seq
		switch e.Type {
		case EventResourceOpStart:
			starts[e.Address] = e
		case EventResourceOpEnd:
			ends[e.Address] = e
		case EventOutputs:
			if e.Outputs["secret"] != "<sensitive>" {
				t.Fatalf("outputs event: %s", e.Raw)
			}
		}
	}
	for _, a := range []string{"f", "s"} {
		st, ok1 := starts[a]
		en, ok2 := ends[a]
		if !ok1 || !ok2 || st.Seq >= en.Seq || en.Op != "create" || !en.OK || st.Kind != "local.file" {
			t.Fatalf("op events of %s: %+v / %+v", a, st, en)
		}
	}
	for _, l := range stderrLines {
		if strings.Contains(l, secret) {
			t.Fatalf("the secret on stderr: %q", l)
		}
	}
	if b, _ := os.ReadFile(filepath.Join(dir, "out", "s.txt")); string(b) != secret {
		t.Fatalf("s.txt: %q", b)
	}

	// outputs
	outs, err := s.Outputs(ctx, "")
	if err != nil {
		t.Fatal(err)
	}
	if outs.Outputs["msg"] != "hi" || outs.Outputs["secret"] != "<sensitive>" || len(outs.Items) != 3 {
		t.Fatalf("outputs: %+v", outs)
	}
	noSecret(t, "the output result", outs.Raw)
	if outs, err = s.Outputs(ctx, "api"); err != nil || outs.Outputs["path"] != "./out/f.txt" {
		t.Fatalf("outputs --stack api: %v %+v", err, outs)
	}

	// state list
	sl, err := s.StateList(ctx)
	if err != nil {
		t.Fatal(err)
	}
	if len(sl.Resources) != 2 || sl.Resources[0].Address != "f" || sl.Resources[1].Address != "s" || sl.Resources[0].Status == "" {
		t.Fatalf("state list: %+v", sl.Resources)
	}

	// drift: none, then drift after changing a var (ok, drifted).
	d, err := s.Drift(ctx)
	if err != nil || d.Drifted || d.ExitCode != 0 || d.Unchanged != 2 {
		t.Fatalf("drift: %v %+v", err, d)
	}
	d, err = s.Drift(ctx, ExtraVars(map[string]any{"msg": "changed"}))
	if err != nil || !d.OK || !d.Drifted || d.ExitCode != 2 || d.Update != 1 {
		t.Fatalf("drift after a change: %v %+v", err, d)
	}

	// refresh
	r, err := s.Refresh(ctx)
	if err != nil || r.Checked != 2 || r.Drifted != 0 {
		t.Fatalf("refresh: %v %+v", err, r)
	}

	// plan --out, then apply the saved plan (no vars).
	s.Vars["msg"] = "bye"
	plan, err = s.Plan(ctx, PlanOptions{Out: "saved.plan"})
	if err != nil || !plan.HasChanges || plan.Update != 1 || plan.PlanFile != "saved.plan" {
		t.Fatalf("plan --out: %v %+v", err, plan)
	}
	apply, err = s.Apply(ctx, ApplyOptions{PlanFile: "saved.plan"})
	if err != nil || apply.Updated != 1 || apply.PlanFile != "saved.plan" || apply.Outputs["msg"] != "bye" {
		t.Fatalf("apply of the saved plan: %v %+v", err, apply)
	}
	if b, _ := os.ReadFile(filepath.Join(dir, "out", "f.txt")); string(b) != "bye 1 []" {
		t.Fatalf("f.txt after the saved plan: %q", b)
	}
	if _, err := s.Apply(ctx, ApplyOptions{PlanFile: "saved.plan"}, ExtraVars(map[string]any{"msg": "x"})); err == nil {
		t.Fatal("ExtraVars with a saved plan must be an error")
	}

	// destroy: files gone.
	ds, err := s.Destroy(ctx, DestroyOptions{})
	if err != nil || ds.Destroyed != 2 {
		t.Fatalf("destroy: %v %+v", err, ds)
	}
	if left, _ := os.ReadDir(filepath.Join(dir, "out")); len(left) != 0 {
		t.Fatalf("destroy left %v", left)
	}
}

func TestVarsListAndInt(t *testing.T) {
	t.Parallel()
	s := apiFixture(t)
	s.Vars = map[string]any{"msg": "hi", "n": 2, "tags": []string{"a", "b"}}
	plan, err := s.Plan(ctxT(t), PlanOptions{})
	if err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(strings.Join(plan.Resources[0].Diffs, "\n"), "hi 2 [a, b]") {
		t.Fatalf("diffs: %v", plan.Resources[0].Diffs)
	}
}

func TestEventChannel(t *testing.T) {
	t.Parallel()
	s := apiFixture(t)
	ch := make(chan Event)
	var got []string
	done := make(chan struct{})
	go func() {
		for e := range ch {
			got = append(got, e.Type)
		}
		close(done)
	}()
	_, err := s.Plan(ctxT(t), PlanOptions{}, EventChannel(ch))
	close(ch)
	<-done
	if err != nil {
		t.Fatal(err)
	}
	if len(got) < 3 || got[0] != EventRunStart || got[len(got)-1] != EventRunEnd {
		t.Fatalf("channel events: %v", got)
	}
}

func TestWorkspacesAndStatePath(t *testing.T) {
	t.Parallel()
	ctx := ctxT(t)
	s := apiFixture(t)
	a, b := *s, *s
	a.Workspace, b.Workspace = "a", "b"
	if _, err := a.Apply(ctx, ApplyOptions{}); err != nil {
		t.Fatal(err)
	}
	la, err := a.StateList(ctx)
	if err != nil || len(la.Resources) != 2 {
		t.Fatalf("workspace a: %v %+v", err, la)
	}
	lb, err := b.StateList(ctx)
	if err != nil || len(lb.Resources) != 0 {
		t.Fatalf("workspace b is not empty: %v %+v", err, lb)
	}
	if _, err := a.Destroy(ctx, DestroyOptions{}); err != nil {
		t.Fatal(err)
	}

	// --state PATH, relative to Dir.
	c := *s
	c.StatePath = "custom/x.db"
	if err := os.Mkdir(filepath.Join(s.Dir, "custom"), 0o755); err != nil {
		t.Fatal(err)
	}
	if _, err := c.Apply(ctx, ApplyOptions{}); err != nil {
		t.Fatal(err)
	}
	if _, err := os.Stat(filepath.Join(s.Dir, "custom", "x.db")); err != nil {
		t.Fatalf("--state not used: %v", err)
	}
	if l, err := c.StateList(ctx); err != nil || len(l.Resources) != 2 {
		t.Fatalf("state list --state: %v %+v", err, l)
	}
	if _, err := c.Destroy(ctx, DestroyOptions{}); err != nil {
		t.Fatal(err)
	}
}

func TestMissingStack(t *testing.T) {
	t.Parallel()
	s := &Stack{File: "missing.dcf", Dir: t.TempDir(), Bin: damBin(t)}
	rec := &recorder{}
	plan, err := s.Plan(ctxT(t), PlanOptions{}, OnEvent(rec.on))
	var de *DamError
	if !errors.As(err, &de) {
		t.Fatalf("want a DamError, got %v", err)
	}
	if de.ExitCode != 1 || de.Result == nil || de.Result.OK || de.Command != "plan" {
		t.Fatalf("DamError: %+v", de)
	}
	if len(de.Diagnostics) == 0 || de.Diagnostics[0].Severity != "error" || de.Diagnostics[0].Message != "cannot read stack 'missing.dcf'" {
		t.Fatalf("diagnostics: %+v", de.Diagnostics)
	}
	if !strings.Contains(de.Stderr, "cannot read stack") || !strings.Contains(err.Error(), "cannot read stack 'missing.dcf'") {
		t.Fatalf("stderr %q / error %q", de.Stderr, err)
	}
	if plan == nil || plan.OK {
		t.Fatalf("the typed result comes with the error: %+v", plan)
	}
	if !contains(rec.types(), EventDiagnostic) {
		t.Fatalf("no diagnostic event: %v", rec.types())
	}
}

func TestMissingBinary(t *testing.T) {
	t.Parallel()
	_, err := Version(ctxT(t), Bin(filepath.Join(t.TempDir(), "no-such-dam")))
	var de *DamError
	if !errors.As(err, &de) || de.Result != nil || de.ExitCode != -1 {
		t.Fatalf("want a DamError without a result: %v", err)
	}
}

const denyPolicy = `rules {
  "no-f" {
    kinds = ["local.file"]
    forbid { path = "./out/f.txt" }
    message = "f is not allowed"
  }
}
`

func TestPolicyCheckDenied(t *testing.T) {
	t.Parallel()
	s := apiFixture(t)
	write(t, filepath.Join(s.Dir, "deny.policy.dcf"), denyPolicy)
	var report *PolicyReport
	res, err := s.PolicyCheck(ctxT(t), []string{"deny.policy.dcf"}, "", OnEvent(func(e Event) {
		if e.Type == EventPolicyResult {
			var err error
			if report, err = e.PolicyReport(); err != nil {
				t.Error(err)
			}
		}
	}))
	if err != nil {
		t.Fatalf("a denial returns the report: %v", err)
	}
	if res.OK || res.ExitCode != 3 || res.Denies != 1 || len(res.Violations) != 1 || res.Violations[0].Rule != "no-f" {
		t.Fatalf("policy check: %+v", res)
	}
	if report == nil || report.OK || report.Denies != 1 {
		t.Fatalf("policy_result event: %+v", report)
	}

	// plan --policy: a denial is an error, with the report in Result.Policy.
	_, err = s.Plan(ctxT(t), PlanOptions{Policy: []string{"deny.policy.dcf"}})
	var de *DamError
	if !errors.As(err, &de) || de.ExitCode != 3 || de.Result.Policy == nil || de.Result.Policy.Denies != 1 {
		t.Fatalf("plan --policy: %v", err)
	}
}

func TestCost(t *testing.T) {
	t.Parallel()
	s := apiFixture(t)
	write(t, filepath.Join(s.Dir, "prices.dcf"), "prices {\n  \"local.file\" { flat = 1.50 }\n}\n")
	var sawEvent bool
	c, err := s.Cost(ctxT(t), CostOptions{Prices: "prices.dcf"}, OnEvent(func(e Event) {
		if e.Type == EventCostResult {
			r, err := e.CostReport()
			sawEvent = err == nil && r.Currency == "USD"
		}
	}))
	if err != nil {
		t.Fatal(err)
	}
	if !c.OK || c.Currency != "USD" || c.Total.Planned == nil || *c.Total.Planned != 3 || len(c.Resources) != 2 || !sawEvent {
		t.Fatalf("cost: %+v (event %v)", c, sawEvent)
	}
	// A failed gate returns the report.
	c, err = s.Cost(ctxT(t), CostOptions{Prices: "prices.dcf", Ceiling: []string{"local=1"}})
	if err != nil {
		t.Fatalf("a failed gate returns the report: %v", err)
	}
	if c.OK || c.ExitCode != 1 || len(c.Problems) == 0 || c.Clouds[0].OK {
		t.Fatalf("cost over the ceiling: %+v", c)
	}
	// A cost error without a report is an error.
	_, err = s.Cost(ctxT(t), CostOptions{Prices: "missing-prices.dcf"})
	var de *DamError
	if !errors.As(err, &de) {
		t.Fatalf("missing prices: want a DamError, got %v", err)
	}
}

func TestDamTest(t *testing.T) {
	t.Parallel()
	examples, err := filepath.Abs(filepath.Join("..", "..", "examples", "testing"))
	if err != nil {
		t.Fatal(err)
	}
	if _, err := os.Stat(examples); err != nil {
		t.Skipf("no %s", examples)
	}
	s := &Stack{Dir: t.TempDir(), Bin: damBin(t)}
	rec := &recorder{}
	res, err := s.Test(ctxT(t), TestOptions{Paths: []string{examples}}, OnEvent(rec.on))
	if err != nil {
		t.Fatal(err)
	}
	if !res.OK || res.Passed != 5 || res.Failed != 0 || len(res.Files) != 1 || len(res.Files[0].Runs) != 5 {
		t.Fatalf("test: %+v", res)
	}
	if !contains(rec.types(), EventTestResult) {
		t.Fatalf("no test_result event: %v", rec.types())
	}
}

// hangingServer accepts connections and never answers; it reports when a
// connection is closed by the other side.
func hangingServer(t *testing.T) (port int, closed <-chan struct{}) {
	t.Helper()
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	ch := make(chan struct{}, 16)
	var mu sync.Mutex
	var conns []net.Conn
	go func() {
		for {
			c, err := ln.Accept()
			if err != nil {
				return
			}
			mu.Lock()
			conns = append(conns, c)
			mu.Unlock()
			go func() {
				_, _ = io.Copy(io.Discard, c)
				ch <- struct{}{}
			}()
		}
	}()
	t.Cleanup(func() {
		ln.Close()
		mu.Lock()
		for _, c := range conns {
			c.Close()
		}
		mu.Unlock()
	})
	return ln.Addr().(*net.TCPAddr).Port, ch
}

func slowStack(t *testing.T) (*Stack, <-chan struct{}) {
	port, closed := hangingServer(t)
	dir := t.TempDir()
	write(t, filepath.Join(dir, "slow.dcf"), fmt.Sprintf(`name = slow
providers = [ { kind = http, name = slow, endpoint = "http://127.0.0.1:%d" } ]
data { x { kind = slow.thing } }
resources { f { kind = local.file, path = "./f.txt", content = "${data.x.id}" } }
`, port))
	return &Stack{File: filepath.Join(dir, "slow.dcf"), Bin: damBin(t)}, closed
}

// startedProcs captures the processes the SDK starts (testHookStarted is
// global, so the tests using it do not run in parallel).
func startedProcs(t *testing.T) func() []*os.Process {
	var mu sync.Mutex
	var procs []*os.Process
	testHookStarted = func(p *os.Process) {
		mu.Lock()
		procs = append(procs, p)
		mu.Unlock()
	}
	t.Cleanup(func() { testHookStarted = nil })
	return func() []*os.Process {
		mu.Lock()
		defer mu.Unlock()
		return procs
	}
}

func assertGone(t *testing.T, procs []*os.Process) {
	t.Helper()
	if len(procs) != 1 {
		t.Fatalf("want 1 process, got %d", len(procs))
	}
	if !processGone(procs[0].Pid) {
		t.Fatalf("dam (pid %d) is still there", procs[0].Pid)
	}
}

func TestTimeout(t *testing.T) {
	if runtime.GOOS == "windows" {
		t.Skip("signals")
	}
	s, closed := slowStack(t)
	procs := startedProcs(t)
	start := time.Now()
	rec := &recorder{}
	// A grace of 7 s gives dam DAM_INTERRUPT_GRACE=1: it waits 1 s for the hanging
	// read, then stops and prints its result.
	res, err := s.Plan(context.Background(), PlanOptions{}, Timeout(1500*time.Millisecond),
		GracePeriod(7*time.Second), OnEvent(rec.on))
	took := time.Since(start)
	var de *DamError
	if !errors.As(err, &de) || !errors.Is(err, context.DeadlineExceeded) {
		t.Fatalf("want a DamError wrapping DeadlineExceeded, got %v", err)
	}
	if res == nil || de.Result == nil || res.Interrupted == nil || res.Interrupted.Signal != "SIGINT" || res.ExitCode != 130 {
		t.Fatalf("want the interrupted result, got %+v (error %+v)", res, de)
	}
	if took > 5*time.Second {
		t.Fatalf("the timeout took %v (SIGINT did not stop dam?)", took)
	}
	if len(rec.events) == 0 || rec.events[0].Type != EventRunStart || !strings.Contains(fmt.Sprint(rec.types()), EventRunInterrupted) {
		t.Fatalf("events: %v", rec.types())
	}
	assertGone(t, procs())
	select {
	case <-closed:
	case <-time.After(2 * time.Second):
		t.Fatal("dam's connection to the provider stayed open")
	}
}

func TestCancel(t *testing.T) {
	if runtime.GOOS == "windows" {
		t.Skip("signals")
	}
	s, _ := slowStack(t)
	s.Env = map[string]string{"DAM_INTERRUPT_GRACE": "0"} // the caller's setting wins: dam stops at once
	procs := startedProcs(t)
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	// Cancel once dam has started (its first event).
	start := time.Now()
	res, err := s.Plan(ctx, PlanOptions{}, OnEvent(func(e Event) {
		if e.Type == EventRunStart {
			go func() { time.Sleep(300 * time.Millisecond); cancel() }()
		}
	}))
	if !errors.Is(err, context.Canceled) {
		t.Fatalf("want context.Canceled, got %v", err)
	}
	if res == nil || res.Interrupted == nil || res.OK {
		t.Fatalf("want the interrupted result, got %+v", res)
	}
	if took := time.Since(start); took > 5*time.Second {
		t.Fatalf("the cancel took %v", took)
	}
	assertGone(t, procs())
}

// fakeDam writes a shell script standing in for dam.
func fakeDam(t *testing.T, script string) string {
	t.Helper()
	if runtime.GOOS == "windows" {
		t.Skip("shell script")
	}
	p := filepath.Join(t.TempDir(), "dam")
	// Hold off forks while the file is open for writing: a child forked then
	// keeps it open until it execs, and exec of the script fails with "text
	// file busy".
	syscall.ForkLock.RLock()
	err := os.WriteFile(p, []byte("#!/bin/sh\n"+script), 0o755)
	syscall.ForkLock.RUnlock()
	if err != nil {
		t.Fatal(err)
	}
	return p
}

func TestGraceThenKill(t *testing.T) {
	// A dam that ignores SIGINT is killed after the grace period.
	bin := fakeDam(t, "trap '' INT\necho '{\"schema\":\"dam.event/v1\",\"seq\":1,\"type\":\"run_start\"}'\necho oops >&2\nexec sleep 30\n")
	procs := startedProcs(t)
	start := time.Now()
	_, err := Version(context.Background(), Bin(bin), Timeout(300*time.Millisecond), GracePeriod(300*time.Millisecond))
	took := time.Since(start)
	var de *DamError
	if !errors.As(err, &de) || !errors.Is(err, context.DeadlineExceeded) {
		t.Fatalf("want a DamError wrapping DeadlineExceeded, got %v", err)
	}
	if took < 550*time.Millisecond || took > 5*time.Second {
		t.Fatalf("took %v: want the timeout plus the grace period", took)
	}
	if de.ExitCode != -1 || !strings.Contains(de.Stderr, "oops") {
		t.Fatalf("DamError: %+v", de)
	}
	assertGone(t, procs())
}

// interruptedDam stands in for a dam that, on SIGINT, emits run_interrupted
// and prints an interrupted apply result (exit 130).
const interruptedDam = `sleep 30 </dev/null >/dev/null 2>&1 &
pid=$!
trap 'kill $pid
echo "{\"schema\":\"dam.event/v1\",\"seq\":2,\"type\":\"run_interrupted\",\"signal\":\"SIGINT\",\"stage\":\"stopping\",\"grace_ms\":$((DAM_INTERRUPT_GRACE * 1000))}"
echo "{\"schema\":\"dam.result/v1\",\"command\":\"apply\",\"ok\":false,\"exit_code\":130,\"dam_version\":\"x\",\"duration_ms\":1,\"diagnostics\":[],\"stack\":\"s\",\"created\":1,\"updated\":0,\"destroyed\":0,\"passed\":0,\"interrupted\":{\"signal\":\"SIGINT\",\"forced\":false}}"
exit 130' INT
echo '{"schema":"dam.event/v1","seq":1,"type":"run_start"}'
wait
`

func TestInterruptedResult(t *testing.T) {
	t.Parallel()
	bin := fakeDam(t, interruptedDam)
	s := &Stack{File: "s.dcf", Dir: t.TempDir(), Bin: bin}
	rec := &recorder{}
	res, err := s.Apply(context.Background(), ApplyOptions{}, Timeout(300*time.Millisecond), OnEvent(rec.on))
	var de *DamError
	if !errors.As(err, &de) || !errors.Is(err, context.DeadlineExceeded) {
		t.Fatalf("want a DamError wrapping DeadlineExceeded, got %v", err)
	}
	if res == nil || res.Created != 1 || res.Interrupted == nil || res.Interrupted.Signal != "SIGINT" || res.Interrupted.Forced {
		t.Fatalf("want the interrupted apply result, got %+v", res)
	}
	if de.Result == nil || de.Result.Interrupted == nil || de.ExitCode != 130 {
		t.Fatalf("DamError: %+v", de)
	}
	if len(rec.events) != 2 || rec.events[1].Type != EventRunInterrupted || rec.events[1].Stage != "stopping" || rec.events[1].GraceMS != 4000 {
		t.Fatalf("events: %+v", rec.events)
	}

	// A report the call returns (a test result) is an error when dam was cancelled.
	ctx, cancel := context.WithCancel(context.Background())
	time.AfterFunc(300*time.Millisecond, cancel)
	tr, err := s.Test(ctx, TestOptions{})
	if !errors.Is(err, context.Canceled) || tr == nil || tr.Interrupted == nil {
		t.Fatalf("want context.Canceled with the result, got %v, %+v", err, tr)
	}
}

func TestInterruptGraceEnv(t *testing.T) {
	// The fake prints the DAM_INTERRUPT_GRACE and DAM_INTERRUPT_CLEANUP_GRACE it got.
	bin := fakeDam(t, `printf '{"schema":"dam.result/v1","command":"plan","ok":true,"exit_code":0,"dam_version":"x","duration_ms":0,"diagnostics":[],"g":"%s/%s"}\n' "$DAM_INTERRUPT_GRACE" "$DAM_INTERRUPT_CLEANUP_GRACE"`)
	grace := func(r *Result) string {
		var g string
		if _, err := r.Lookup("g", &g); err != nil {
			t.Fatal(err)
		}
		return g
	}
	s := &Stack{File: "x.dcf", Dir: t.TempDir(), Bin: bin}
	for _, c := range []struct {
		opts []Option
		env  map[string]string
		want string
	}{
		{nil, nil, "4/4"},
		{[]Option{GracePeriod(30 * time.Second)}, nil, "24/24"},
		{[]Option{GracePeriod(6500 * time.Millisecond)}, nil, "0/0"},
		{[]Option{GracePeriod(2500 * time.Millisecond)}, nil, "0/0"},
		{[]Option{GracePeriod(300 * time.Millisecond)}, nil, "0/0"},
		{nil, map[string]string{"DAM_INTERRUPT_GRACE": "5"}, "5/4"},
		{nil, map[string]string{"DAM_INTERRUPT_CLEANUP_GRACE": "300"}, "4/300"},
	} {
		s.Env = c.env
		res, err := s.Plan(ctxT(t), PlanOptions{}, c.opts...)
		if err != nil {
			t.Fatal(err)
		}
		if g := grace(&res.Result); g != c.want {
			t.Errorf("%+v: DAM_INTERRUPT_GRACE/DAM_INTERRUPT_CLEANUP_GRACE=%q, want %q", c, g, c.want)
		}
	}
	// Set in the parent's environment: left alone (Version passes the parent's).
	t.Setenv("DAM_INTERRUPT_GRACE", "3")
	v, err := Version(ctxT(t), Bin(bin))
	if err != nil {
		t.Fatal(err)
	}
	if g := grace(&v.Result); g != "3/4" {
		t.Errorf("parent env: DAM_INTERRUPT_GRACE/DAM_INTERRUPT_CLEANUP_GRACE=%q, want 3/4", g)
	}
}

func TestForwardCompatibleEvents(t *testing.T) {
	t.Parallel()
	bin := fakeDam(t, `echo 'not json'
echo '{"schema":"dam.event/v1","seq":1,"time":"2026-01-01T00:00:00Z","elapsed_ms":0,"type":"run_start","command":"version","new_field":{"x":1}}'
echo '{"schema":"dam.event/v1","seq":2,"time":"2026-01-01T00:00:00Z","elapsed_ms":0,"type":"brand_new","ok":"not a bool"}'
echo '{"schema":"other/v9","x":1}'
echo '{"schema":"dam.result/v1","command":"version","ok":true,"exit_code":0,"dam_version":"9.9.9","duration_ms":0,"version":"9.9.9","api":{"result":["dam.result/v1"],"event":["dam.event/v1"]},"diagnostics":[],"later":true}'
`)
	rec := &recorder{}
	v, err := Version(ctxT(t), Bin(bin), OnEvent(rec.on))
	if err != nil {
		t.Fatal(err)
	}
	if v.Version != "9.9.9" || fmt.Sprint(rec.types()) != "[run_start brand_new]" || rec.events[1].Seq != 2 {
		t.Fatalf("version %+v, events %v", v, rec.types())
	}
	var later bool
	if ok, err := v.Lookup("later", &later); !ok || err != nil || !later {
		t.Fatalf("Lookup: %v %v %v", ok, err, later)
	}
	var m map[string]any
	if err := rec.events[0].Decode(&m); err != nil || m["new_field"] == nil {
		t.Fatalf("Decode: %v %v", err, m)
	}
}

func TestNewerSchema(t *testing.T) {
	t.Parallel()
	bin := fakeDam(t, `echo '{"schema":"dam.result/v2","command":"version","ok":true}'`)
	_, err := Version(ctxT(t), Bin(bin))
	if !errors.Is(err, ErrUnsupportedSchema) || !strings.Contains(err.Error(), "newer") {
		t.Fatalf("want ErrUnsupportedSchema, got %v", err)
	}
}

func TestNoResult(t *testing.T) {
	t.Parallel()
	bin := fakeDam(t, "echo 'segfault' >&2\nexit 139\n")
	_, err := Version(ctxT(t), Bin(bin))
	var de *DamError
	if !errors.As(err, &de) || !errors.Is(err, ErrNoResult) || de.ExitCode != 139 || !strings.Contains(err.Error(), "segfault") {
		t.Fatalf("want ErrNoResult with stderr, got %v", err)
	}
}

func TestArgsAndEnv(t *testing.T) {
	t.Parallel()
	// The fake prints its arguments, stdin, cwd and workspace as the result.
	bin := fakeDam(t, `args=$(printf '%s' "$*" | sed 's/"/\\"/g')
stdin=$(cat | sed 's/"/\\"/g')
printf '{"schema":"dam.result/v1","command":"plan","ok":true,"exit_code":0,"dam_version":"x","duration_ms":0,"diagnostics":[],"args":"%s","stdin":"%s","cwd":"%s","ws":"%s","extra":"%s"}\n' "$args" "$stdin" "$(pwd)" "$DAM_WORKSPACE" "$EXTRA"`)
	dir := t.TempDir()
	s := &Stack{File: "x.dcf", Dir: dir, Bin: bin, Workspace: "w1", StatePath: "st.db",
		Vars: map[string]any{"a": 1}, Env: map[string]string{"EXTRA": "e"}}
	res, err := s.Plan(ctxT(t), PlanOptions{Targets: []string{"f"}, NoRefresh: true}, ExtraArgs("--lock-timeout", "5s"))
	if err != nil {
		t.Fatal(err)
	}
	var got struct{ Args, Stdin, Cwd, Ws, Extra string }
	if err := json.Unmarshal(res.Raw, &got); err != nil {
		t.Fatal(err)
	}
	wantArgs := `plan x.dcf --state st.db --vars-json - --detailed-exitcode --target f --refresh=false --lock-timeout 5s --output json --events jsonl`
	if got.Args != wantArgs || got.Stdin != `{"a":1}` || got.Ws != "w1" || got.Extra != "e" {
		t.Fatalf("got %+v\nwant args %s, stdin %s", got, wantArgs, `{"a":1}`)
	}
	if real, _ := filepath.EvalSymlinks(dir); got.Cwd != dir && got.Cwd != real {
		t.Fatalf("cwd %s, want %s", got.Cwd, dir)
	}
}

func TestVarsStdinNotInDamErrorArgs(t *testing.T) {
	t.Parallel()
	bin := fakeDam(t, `cat >/dev/null
printf '{"schema":"dam.result/v1","command":"plan","ok":false,"exit_code":1,"dam_version":"x","duration_ms":0,"diagnostics":[{"severity":"error","message":"boom"}]}\n'
exit 1`)
	s := &Stack{File: "x.dcf", Dir: t.TempDir(), Bin: bin, Vars: map[string]any{"secret": "super-secret-value"}}
	_, err := s.Plan(ctxT(t), PlanOptions{})
	var de *DamError
	if !errors.As(err, &de) {
		t.Fatalf("want *DamError, got %v", err)
	}
	joined := strings.Join(de.Args, " ")
	if !strings.Contains(joined, "--vars-json -") {
		t.Fatalf("expected --vars-json - in args, got %v", de.Args)
	}
	if strings.Contains(joined, "super-secret-value") || strings.Contains(err.Error(), "super-secret-value") {
		t.Fatalf("secret leaked into DamError: args=%v err=%v", de.Args, err)
	}
}

func TestFlagInjectionRejected(t *testing.T) {
	t.Parallel()
	ctx := ctxT(t)
	s := &Stack{File: "x.dcf", Dir: t.TempDir(), Bin: "/nonexistent/dam"}

	cases := []struct {
		name string
		fn   func() error
	}{
		{"stack file", func() error { _, err := (&Stack{File: "--evil.dcf", Dir: s.Dir, Bin: s.Bin}).Plan(ctx, PlanOptions{}); return err }},
		{"state path", func() error { _, err := (&Stack{File: "x.dcf", Dir: s.Dir, Bin: s.Bin, StatePath: "--evil"}).Plan(ctx, PlanOptions{}); return err }},
		{"plan out", func() error { _, err := s.Plan(ctx, PlanOptions{Out: "--evil"}); return err }},
		{"plan target", func() error { _, err := s.Plan(ctx, PlanOptions{Targets: []string{"--evil"}}); return err }},
		{"plan replace", func() error { _, err := s.Plan(ctx, PlanOptions{Replace: []string{"-r"}}); return err }},
		{"plan policy", func() error { _, err := s.Plan(ctx, PlanOptions{Policy: []string{"--events-file=/tmp/x"}}); return err }},
		{"apply planfile", func() error { _, err := s.Apply(ctx, ApplyOptions{PlanFile: "--evil"}); return err }},
		{"apply target", func() error { _, err := s.Apply(ctx, ApplyOptions{Targets: []string{"--evil"}}); return err }},
		{"destroy target", func() error { _, err := s.Destroy(ctx, DestroyOptions{Targets: []string{"--evil"}}); return err }},
		{"outputs stack", func() error { _, err := s.Outputs(ctx, "--evil"); return err }},
		{"policy check policy", func() error { _, err := s.PolicyCheck(ctx, []string{"--evil"}, ""); return err }},
		{"policy check plan", func() error { _, err := s.PolicyCheck(ctx, []string{"p.dcf"}, "--evil"); return err }},
		{"cost prices", func() error { _, err := s.Cost(ctx, CostOptions{Prices: "--evil"}); return err }},
		{"cost ceiling", func() error { _, err := s.Cost(ctx, CostOptions{Prices: "p.dcf", Ceiling: []string{"-5"}}); return err }},
		{"cost approved", func() error { _, err := s.Cost(ctx, CostOptions{Prices: "p.dcf", Approved: "--evil"}); return err }},
		{"cost phase", func() error { _, err := s.Cost(ctx, CostOptions{Prices: "p.dcf", Phase: "--evil"}); return err }},
		{"cost max ceiling", func() error { _, err := s.Cost(ctx, CostOptions{Prices: "p.dcf", MaxCeiling: "-1"}); return err }},
		{"cost plan", func() error { _, err := s.Cost(ctx, CostOptions{Prices: "p.dcf", PlanFile: "--evil"}); return err }},
		{"test paths", func() error { _, err := s.Test(ctx, TestOptions{Paths: []string{"--allow-real"}}); return err }},
		{"test filter", func() error { _, err := s.Test(ctx, TestOptions{Filter: "--allow-real"}); return err }},
	}
	for _, tc := range cases {
		err := tc.fn()
		if err == nil || !strings.Contains(err.Error(), "must not start with '-'") {
			t.Errorf("%s: want flag-rejection error, got %v", tc.name, err)
		}
	}
}

func TestResolveBinRelative(t *testing.T) {
	if runtime.GOOS == "windows" {
		t.Skip("shell script")
	}
	// Create a fake dam relative to caller's cwd, and a decoy ./dam in stack dir.
	realBin := fakeDam(t, `printf '{"schema":"dam.result/v1","command":"plan","ok":true,"exit_code":0,"dam_version":"real","duration_ms":0,"diagnostics":[]}\n'`)
	cwd, err := os.Getwd()
	if err != nil {
		t.Fatal(err)
	}
	rel, err := filepath.Rel(cwd, realBin)
	if err != nil {
		t.Fatal(err)
	}
	stackDir := t.TempDir()
	decoy := filepath.Join(stackDir, "dam")
	write(t, decoy, "#!/bin/sh\necho decoy >&2\nexit 99\n")
	if err := os.Chmod(decoy, 0o755); err != nil {
		t.Fatal(err)
	}

	s := &Stack{File: "x.dcf", Dir: stackDir, Bin: rel}
	res, err := s.Plan(ctxT(t), PlanOptions{})
	if err != nil {
		t.Fatalf("relative Bin failed: %v", err)
	}
	if res.DamVersion != "real" {
		t.Fatalf("ran wrong binary: %+v", res)
	}
}

func TestStackGracePeriodAndValidation(t *testing.T) {
	t.Parallel()
	ctx := ctxT(t)
	bin := fakeDam(t, `printf '{"schema":"dam.result/v1","command":"plan","ok":true,"exit_code":0,"dam_version":"x","duration_ms":0,"diagnostics":[],"g":"%s"}\n' "$DAM_INTERRUPT_GRACE"`)
	s := &Stack{File: "x.dcf", Dir: t.TempDir(), Bin: bin, GracePeriod: 20 * time.Second}
	res, err := s.Plan(ctx, PlanOptions{})
	if err != nil {
		t.Fatal(err)
	}
	var g string
	if _, err := res.Lookup("g", &g); err != nil || g != "14" {
		t.Fatalf("Stack.GracePeriod=20s: got DAM_INTERRUPT_GRACE=%q (err=%v), want 14", g, err)
	}
	// Per-call GracePeriod overrides Stack.GracePeriod.
	res, err = s.Plan(ctx, PlanOptions{}, GracePeriod(30*time.Second))
	if err != nil {
		t.Fatal(err)
	}
	if _, err := res.Lookup("g", &g); err != nil || g != "24" {
		t.Fatalf("override GracePeriod=30s: got DAM_INTERRUPT_GRACE=%q (err=%v), want 24", g, err)
	}

	// Apply rejects Targets and Replace alongside PlanFile.
	if _, err := s.Apply(ctx, ApplyOptions{PlanFile: "p.plan", Targets: []string{"a"}}); err == nil {
		t.Fatal("Apply with PlanFile + Targets must fail")
	}
	if _, err := s.Apply(ctx, ApplyOptions{PlanFile: "p.plan", Replace: []string{"a"}}); err == nil {
		t.Fatal("Apply with PlanFile + Replace must fail")
	}

	// PolicyCheck rejects empty policy; Cost rejects empty Prices.
	if _, err := s.PolicyCheck(ctx, nil, ""); err == nil {
		t.Fatal("PolicyCheck with empty policy must fail")
	}
	if _, err := s.Cost(ctx, CostOptions{}); err == nil {
		t.Fatal("Cost with empty Prices must fail")
	}
}

func TestSummaryEventAndDestroyPlanFields(t *testing.T) {
	t.Parallel()
	rawEv := `{"schema":"dam.event/v1","seq":5,"time":"2026-01-01T00:00:00Z","elapsed_ms":10,"type":"summary","stack":"s","phase":"plan","run_id":7,"created":1,"updated":2,"destroyed":3,"checked":4,"drifted":5,"missing":6,"create":7,"update":8,"move":9,"drift":10,"destroy":11,"unchanged":12,"has_changes":true}`
	var ev Event
	if err := json.Unmarshal([]byte(rawEv), &ev); err != nil {
		t.Fatal(err)
	}
	if ev.RunID != 7 || ev.Created != 1 || ev.Updated != 2 || ev.Destroyed != 3 ||
		ev.Checked != 4 || ev.Drifted != 5 || ev.Missing != 6 ||
		ev.Create != 7 || ev.Update != 8 || ev.Move != 9 || ev.Drift != 10 ||
		ev.Destroy != 11 || ev.Unchanged != 12 || !ev.HasChanges {
		t.Fatalf("summary event fields mismatch: %+v", ev)
	}
	rawPlan := `{"schema":"dam.result/v1","command":"plan","ok":true,"exit_code":2,"dam_version":"x","duration_ms":1,"diagnostics":[],"stack":"s","destroy_plan":true,"has_changes":true,"destroy":1}`
	var pr PlanResult
	if err := json.Unmarshal([]byte(rawPlan), &pr); err != nil {
		t.Fatal(err)
	}
	if !pr.DestroyPlan {
		t.Fatalf("expected DestroyPlan=true, got %+v", pr)
	}
}

func TestDirAndFile(t *testing.T) {
	if runtime.GOOS == "windows" {
		t.Skip("unix paths")
	}
	for _, c := range []struct{ file, dir, wantDir, wantFile string }{
		{"infra/web.dcf", "", "infra", "web.dcf"},
		{"web.dcf", "", ".", "web.dcf"},
		{"/abs/web.dcf", "", "/abs", "/abs/web.dcf"},
		{"stacks/web.dcf", "/repo", "/repo", "stacks/web.dcf"},
	} {
		d, f := (&Stack{File: c.file, Dir: c.dir}).dirAndFile()
		if d != c.wantDir || f != c.wantFile {
			t.Errorf("%+v: got %s %s", c, d, f)
		}
	}
}
