// Command lifecycle plans, applies, reads the outputs of and destroys a stack
// of one local file in a temporary directory, printing dam's events.
//
//	DAM_BIN=../../build/dam go run ./examples/lifecycle
package main

import (
	"context"
	"errors"
	"fmt"
	"log"
	"os"
	"path/filepath"
	"time"

	dam "github.com/17robots/dam/sdk/go"
)

const stack = `name = hello
inputs { greeting { type = string } }
resources {
  f { kind = local.file, path = "./hello.txt", content = "${input.greeting}" }
}
outputs { path = "${ref.f.path}" }
`

func main() {
	dir, err := os.MkdirTemp("", "dam-example-")
	if err != nil {
		log.Fatal(err)
	}
	defer os.RemoveAll(dir)
	if err := os.WriteFile(filepath.Join(dir, "hello.dcf"), []byte(stack), 0o644); err != nil {
		log.Fatal(err)
	}

	s := dam.NewStack(filepath.Join(dir, "hello.dcf"))
	s.Vars = map[string]any{"greeting": "hello from the Go SDK"}

	ctx, cancel := context.WithTimeout(context.Background(), time.Minute)
	defer cancel()
	events := dam.OnEvent(printEvent)

	plan, err := s.Plan(ctx, dam.PlanOptions{}, events)
	check(err)
	fmt.Printf("plan: %d to create, changes: %v\n\n", plan.Create, plan.HasChanges)

	apply, err := s.Apply(ctx, dam.ApplyOptions{}, events)
	check(err)
	fmt.Printf("apply: run %d created %d\n\n", apply.RunID, apply.Created)

	outs, err := s.Outputs(ctx, "")
	check(err)
	fmt.Printf("outputs: %v\n", outs.Outputs)
	content, _ := os.ReadFile(filepath.Join(dir, "hello.txt"))
	fmt.Printf("hello.txt: %q\n\n", content)

	d, err := s.Destroy(ctx, dam.DestroyOptions{}, events)
	check(err)
	fmt.Printf("destroy: %d destroyed\n", d.Destroyed)
}

func printEvent(e dam.Event) {
	switch e.Type {
	case dam.EventResourcePlanned:
		fmt.Printf("  [%d] %s %s: %s\n", e.Seq, e.Type, e.Address, e.Action)
	case dam.EventResourceOpStart:
		fmt.Printf("  [%d] %s %s %s\n", e.Seq, e.Op, e.Address, e.Kind)
	case dam.EventResourceOpEnd:
		fmt.Printf("  [%d] %s %s done ok=%v in %d ms\n", e.Seq, e.Op, e.Address, e.OK, e.DurationMS)
	case dam.EventDiagnostic:
		fmt.Printf("  [%d] %s: %s\n", e.Seq, e.Severity, e.Message)
	default:
		fmt.Printf("  [%d] %s\n", e.Seq, e.Type)
	}
}

func check(err error) {
	if err == nil {
		return
	}
	var de *dam.DamError
	if errors.As(err, &de) {
		for _, d := range de.Diagnostics {
			fmt.Fprintf(os.Stderr, "%s: %s\n", d.Severity, d.Message)
		}
	}
	log.Fatal(err)
}
