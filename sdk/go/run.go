package dam

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"time"
)

// The schema versions this SDK speaks.
const (
	ResultSchema = "dam.result/v1"
	EventSchema  = "dam.event/v1"
)

// DefaultGracePeriod is how long a cancelled dam has between SIGINT and
// SIGKILL.
const DefaultGracePeriod = 10 * time.Second

// interruptGraceEnv is dam's own grace after SIGINT, in seconds.
const interruptGraceEnv = "DAM_INTERRUPT_GRACE"

// cleanupGraceEnv is how long after SIGINT a `dam test` cleanup may run, in seconds.
const cleanupGraceEnv = "DAM_INTERRUPT_CLEANUP_GRACE"

// interruptGraceMargin is what the SDK leaves dam after its own grace: dam's
// forced stop (pushing the state and releasing the lock) takes at most 5 s.
const interruptGraceMargin = 6 * time.Second

const stderrTailMax = 64 << 10

// Option configures one call.
type Option func(*callConfig)

type callConfig struct {
	onEvent  func(Event)
	events   chan<- Event
	onStderr func(string)
	timeout  time.Duration
	grace    time.Duration
	args     []string
	vars     map[string]any
	bin      string
}

// OnEvent calls fn with each event as dam writes it, in order, while dam
// runs. fn runs on the goroutine reading dam's stdout (dam waits while it
// runs); it may run at the same time as an OnStderr callback.
func OnEvent(fn func(Event)) Option { return func(c *callConfig) { c.onEvent = fn } }

// EventChannel sends each event on ch as dam writes it. The send blocks (dam
// waits) until it is received or the call's context ends. The SDK never closes
// ch: close it yourself after the call returns.
func EventChannel(ch chan<- Event) Option { return func(c *callConfig) { c.events = ch } }

// OnStderr calls fn with each line dam writes to stderr (human log lines).
func OnStderr(fn func(line string)) Option { return func(c *callConfig) { c.onStderr = fn } }

// Timeout bounds the call; when it passes, dam is cancelled as if the
// context had been (SIGINT, then SIGKILL after the grace period) and the
// error wraps context.DeadlineExceeded.
func Timeout(d time.Duration) Option { return func(c *callConfig) { c.timeout = d } }

// GracePeriod sets how long a cancelled dam has after SIGINT before SIGKILL
// (default DefaultGracePeriod). On SIGINT dam lets the operations in flight
// finish for DAM_INTERRUPT_GRACE seconds, then records them, releases the
// state lock and prints its result; unless the environment sets
// DAM_INTERRUPT_GRACE, the SDK sets it to the grace period less 6 seconds
// (at least 0), so dam has time to do that before SIGKILL. It sets
// DAM_INTERRUPT_CLEANUP_GRACE (how long after the signal `dam test` may go on
// destroying what its runs made) the same way, so dam stops a cancelled
// test's cleanup and exits before SIGKILL rather than being killed in it.
// What the cleanup had not destroyed by then is left behind: give a test a
// grace period long enough for its teardown.
func GracePeriod(d time.Duration) Option { return func(c *callConfig) { c.grace = d } }

// ExtraArgs appends arguments to the dam command line.
func ExtraArgs(args ...string) Option {
	return func(c *callConfig) { c.args = append(c.args, args...) }
}

// ExtraVars merges inputs over the Stack's Vars for this call.
func ExtraVars(vars map[string]any) Option {
	return func(c *callConfig) {
		if c.vars == nil {
			c.vars = map[string]any{}
		}
		for k, v := range vars {
			c.vars[k] = v
		}
	}
}

// Bin sets the dam binary for this call (it overrides Stack.Bin).
func Bin(path string) Option { return func(c *callConfig) { c.bin = path } }

func newConfig(opts []Option) callConfig {
	return newConfigWithGrace(0, opts)
}

func newConfigWithGrace(baseGrace time.Duration, opts []Option) callConfig {
	g := DefaultGracePeriod
	if baseGrace > 0 {
		g = baseGrace
	}
	c := callConfig{grace: g}
	for _, o := range opts {
		o(&c)
	}
	return c
}

// resolveBin: explicit, else $DAM_BIN, else "dam" on PATH. A relative path
// containing a path separator is made absolute against the caller's working
// directory before cmd.Dir is set.
func resolveBin(explicit ...string) string {
	var bin string
	for _, b := range explicit {
		if b != "" {
			bin = b
			break
		}
	}
	if bin == "" {
		bin = os.Getenv("DAM_BIN")
	}
	if bin == "" {
		return "dam"
	}
	if filepath.Base(bin) != bin && !filepath.IsAbs(bin) {
		if abs, err := filepath.Abs(bin); err == nil {
			return abs
		}
	}
	return bin
}

type invocation struct {
	bin     string
	dir     string
	env     []string // nil: the parent's
	command string   // "plan", "state list", ...
	args    []string // after the binary, without --output/--events
	stdin   []byte   // optional stdin payload (e.g. --vars-json -)
}

// testHookStarted, when set (tests), sees each dam process once it started.
var testHookStarted func(*os.Process)

// run runs dam, streams its events and returns the envelope of its result.
// With a result it also returns a *DamError, whose Err is the context's error
// when dam was cancelled; whether a result with ok=false is an error is the
// caller's call.
func run(ctx context.Context, inv invocation, c callConfig) (*Result, error) {
	if c.timeout > 0 {
		var cancel context.CancelFunc
		ctx, cancel = context.WithTimeout(ctx, c.timeout)
		defer cancel()
	}
	args := append(append([]string{}, inv.args...), "--output", "json", "--events", "jsonl")
	derr := func(err error, code int, stderr string) *DamError {
		return &DamError{Command: inv.command, Args: args, ExitCode: code, Stderr: stderr, Err: err}
	}
	if err := ctx.Err(); err != nil {
		return nil, derr(err, -1, "")
	}

	cmd := exec.CommandContext(ctx, inv.bin, args...)
	cmd.Dir = inv.dir
	cmd.Env = withInterruptGrace(inv.env, c.grace)
	if len(inv.stdin) > 0 {
		cmd.Stdin = bytes.NewReader(inv.stdin)
	}
	var cancelled atomic.Bool
	cmd.Cancel = func() error {
		cancelled.Store(true)
		if runtime.GOOS == "windows" {
			return cmd.Process.Kill()
		}
		return cmd.Process.Signal(os.Interrupt)
	}
	// After Cancel, wait this long, then SIGKILL and close the pipes.
	cmd.WaitDelay = c.grace
	if cmd.WaitDelay <= 0 {
		cmd.WaitDelay = time.Millisecond
	}

	p := &stdoutParser{ctx: ctx, cfg: &c}
	tail := &tailBuffer{max: stderrTailMax}
	var stderrMu sync.Mutex
	stdout := &lineWriter{fn: p.line}
	stderr := &lineWriter{fn: func(b []byte) {
		stderrMu.Lock()
		defer stderrMu.Unlock()
		tail.Write(b)
		tail.Write([]byte{'\n'})
		if c.onStderr != nil {
			c.onStderr(strings.TrimRight(string(b), "\r"))
		}
	}}
	cmd.Stdout = stdout
	cmd.Stderr = stderr

	if err := cmd.Start(); err != nil {
		return nil, derr(err, -1, "")
	}
	if testHookStarted != nil {
		testHookStarted(cmd.Process)
	}
	waitErr := cmd.Wait()
	stdout.flush()
	stderr.flush()
	stderrMu.Lock()
	tailStr := tail.String()
	stderrMu.Unlock()

	code := -1
	if cmd.ProcessState != nil {
		code = cmd.ProcessState.ExitCode()
	}
	if p.unknown != "" {
		return nil, derr(fmt.Errorf("%w: dam answered %q, this SDK speaks %s and %s (dam is newer than the SDK)",
			ErrUnsupportedSchema, p.unknown, ResultSchema, EventSchema), code, tailStr)
	}
	if p.result == nil {
		if err := ctx.Err(); err != nil {
			return nil, derr(err, code, tailStr)
		}
		cause := ErrNoResult
		if waitErr != nil {
			cause = fmt.Errorf("%w: %v", ErrNoResult, waitErr)
		}
		return nil, derr(cause, code, tailStr)
	}
	var res Result
	if err := json.Unmarshal(p.result, &res); err != nil {
		return nil, derr(fmt.Errorf("decoding the result: %w", err), code, tailStr)
	}
	res.Raw = p.result
	if res.Command == "" {
		res.Command = inv.command
	}
	var cause error
	if cancelled.Load() {
		cause = ctx.Err() // dam stopped on SIGINT and printed what it did
	}
	return &res, &DamError{
		Command:     res.Command,
		Args:        args,
		ExitCode:    res.ExitCode,
		Result:      &res,
		Diagnostics: res.Diagnostics,
		Stderr:      tailStr,
		Err:         cause,
	}
}

// withInterruptGrace returns env (nil: the parent's) with DAM_INTERRUPT_GRACE and
// DAM_INTERRUPT_CLEANUP_GRACE (how long after the signal a `dam test` cleanup may
// run) each set to the grace period less interruptGraceMargin, unless env sets it
// already: dam then finishes, cleanup and forced stop included, before SIGKILL.
func withInterruptGrace(env []string, grace time.Duration) []string {
	if env == nil {
		env = os.Environ()
	}
	secs := int64((grace - interruptGraceMargin) / time.Second)
	if secs < 0 {
		secs = 0
	}
	out := env[:len(env):len(env)]
	for _, name := range []string{interruptGraceEnv, cleanupGraceEnv} {
		set := false
		for _, kv := range env {
			if strings.HasPrefix(kv, name+"=") {
				set = true
				break
			}
		}
		if !set {
			out = append(out, name+"="+strconv.FormatInt(secs, 10))
		}
	}
	return out
}

// stdoutParser sorts stdout lines into events and the result.
type stdoutParser struct {
	ctx     context.Context
	cfg     *callConfig
	result  []byte
	unknown string
}

func (p *stdoutParser) line(b []byte) {
	b = bytes.TrimSpace(b)
	if len(b) == 0 || b[0] != '{' {
		return // not ours: --output json puts only events and the result on stdout
	}
	var head struct {
		Schema string `json:"schema"`
	}
	if json.Unmarshal(b, &head) != nil {
		return
	}
	switch head.Schema {
	case ResultSchema:
		p.result = append([]byte(nil), b...)
	case EventSchema:
		p.deliver(b)
	default:
		if strings.HasPrefix(head.Schema, "dam.result/") || strings.HasPrefix(head.Schema, "dam.event/") {
			if p.unknown == "" {
				p.unknown = head.Schema
			}
		}
	}
}

func (p *stdoutParser) deliver(b []byte) {
	if p.cfg.onEvent == nil && p.cfg.events == nil {
		return
	}
	raw := append([]byte(nil), b...)
	var ev Event
	if err := json.Unmarshal(raw, &ev); err != nil {
		// A field whose type this SDK does not expect: keep the base.
		var base struct {
			Seq       int64  `json:"seq"`
			ElapsedMS int64  `json:"elapsed_ms"`
			Type      string `json:"type"`
		}
		_ = json.Unmarshal(raw, &base)
		ev = Event{Schema: EventSchema, Seq: base.Seq, ElapsedMS: base.ElapsedMS, Type: base.Type}
	}
	ev.Raw = raw
	if p.cfg.onEvent != nil {
		p.cfg.onEvent(ev)
	}
	if p.cfg.events != nil {
		select {
		case p.cfg.events <- ev:
		case <-p.ctx.Done():
		}
	}
}

// lineWriter calls fn once per complete line written to it.
type lineWriter struct {
	buf []byte
	fn  func([]byte)
}

func (w *lineWriter) Write(b []byte) (int, error) {
	w.buf = append(w.buf, b...)
	for {
		i := bytes.IndexByte(w.buf, '\n')
		if i < 0 {
			break
		}
		w.fn(w.buf[:i])
		w.buf = w.buf[i+1:]
	}
	if len(w.buf) == 0 {
		w.buf = nil
	}
	return len(b), nil
}

func (w *lineWriter) flush() {
	if len(w.buf) > 0 {
		w.fn(w.buf)
		w.buf = nil
	}
}

// tailBuffer keeps the last max bytes written.
type tailBuffer struct {
	max int
	b   []byte
}

func (t *tailBuffer) Write(p []byte) {
	t.b = append(t.b, p...)
	if len(t.b) > 2*t.max {
		t.b = append([]byte(nil), t.b[len(t.b)-t.max:]...)
	}
}

func (t *tailBuffer) String() string {
	if len(t.b) > t.max {
		return string(t.b[len(t.b)-t.max:])
	}
	return string(t.b)
}

// finish decodes raw into the command's result type. A result with ok=false
// is a *DamError unless accept says it is a report to return (and dam was not
// cancelled); the typed result is returned with the error too.
func finish[T any, PT interface {
	*T
	base() *Result
}](env *Result, runErr error, accept func(*Result) bool) (PT, error) {
	if env == nil {
		return nil, runErr
	}
	out := PT(new(T))
	if err := json.Unmarshal(env.Raw, out); err != nil {
		var de *DamError
		if errors.As(runErr, &de) {
			de.Err = fmt.Errorf("decoding the %s result: %w", env.Command, err)
			return nil, de
		}
		return nil, err
	}
	*out.base() = *env
	var de *DamError
	stopped := errors.As(runErr, &de) && de.Err != nil
	if env.OK || (accept != nil && accept(env) && !stopped) {
		return out, nil
	}
	if de, ok := runErr.(*DamError); ok {
		de.Result = out.base()
		return out, de
	}
	return out, runErr
}
