package dam

import (
	"errors"
	"fmt"
	"strings"
)

var (
	// ErrNoResult: dam ended without printing a dam.result/v1 line (it
	// crashed, was killed, or is not dam).
	ErrNoResult = errors.New("dam printed no result")
	// ErrUnsupportedSchema: dam answered with a schema version this SDK does
	// not speak (dam is newer than the SDK).
	ErrUnsupportedSchema = errors.New("unsupported dam API schema")
)

// DamError is the error of a failed dam command.
//
// Err is the cause when there is one beyond the result: context.Canceled or
// context.DeadlineExceeded after a cancellation or timeout, ErrNoResult,
// ErrUnsupportedSchema, or the error starting the process. errors.Is sees
// through DamError to it.
type DamError struct {
	// Command is the dam command: "plan", "state list", ...
	Command string
	// Args are the arguments dam ran with (vars are sent over stdin via
	// --vars-json -, so Args does not contain raw input values).
	Args []string
	// ExitCode is the result's exit_code, else the process exit code (-1 when
	// it was killed by a signal or never started).
	ExitCode int
	// Result is the envelope of the result, nil when dam printed none.
	Result *Result
	// Diagnostics are the result's diagnostics.
	Diagnostics []Diagnostic
	// Stderr is the tail (last 64 KiB) of what dam wrote to stderr.
	Stderr string
	Err    error
}

func (e *DamError) Error() string {
	var b strings.Builder
	fmt.Fprintf(&b, "dam %s", e.Command)
	if e.Err != nil {
		fmt.Fprintf(&b, ": %v", e.Err)
	}
	if e.ExitCode >= 0 {
		fmt.Fprintf(&b, " (exit %d)", e.ExitCode)
	}
	var msgs []string
	for _, d := range e.Diagnostics {
		if d.Severity == "error" {
			msgs = append(msgs, d.Message)
		}
	}
	if len(msgs) > 0 {
		fmt.Fprintf(&b, ": %s", strings.Join(msgs, "; "))
	} else if e.Result == nil {
		if last := lastLine(e.Stderr); last != "" {
			fmt.Fprintf(&b, ": %s", last)
		}
	}
	return b.String()
}

func (e *DamError) Unwrap() error { return e.Err }

func lastLine(s string) string {
	s = strings.TrimRight(s, "\r\n")
	if i := strings.LastIndexByte(s, '\n'); i >= 0 {
		s = s[i+1:]
	}
	return strings.TrimSpace(s)
}
