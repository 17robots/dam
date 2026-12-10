#!/usr/bin/env python3
"""Plan, apply, read outputs and destroy a stack of one local file, printing dam's
events as they arrive.

    DAM_BIN=../../build/dam python3 examples/local_file.py

(DAM_BIN, else ``dam`` on PATH.) It works in a temporary directory and removes it.
"""

from __future__ import annotations

import os
import shutil
import sys
import tempfile

# Run from a checkout without installing: put ../src on the path.
sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "src"))

import dam_automation as dam  # noqa: E402

STACK = """\
name = hello
inputs {
  greeting { type = string }
  token { type = string, default = s3cret, sensitive = true }
}
resources {
  hello { kind = local.file, path = "./hello.txt", content = "${input.greeting}" }
}
outputs {
  path = "${ref.hello.path}"
  token = { value = "${input.token}", sensitive = true }
}
"""


def show(ev: dam.Event) -> None:
    if isinstance(ev, dam.ResourcePlanned):
        print("  [%d] plan   %-8s %s" % (ev.seq, ev.action, ev.address))
    elif isinstance(ev, dam.ResourceOpEnd):
        print("  [%d] done   %-8s %s ok=%s (%d ms)" % (ev.seq, ev.op, ev.address, ev.ok, ev.duration_ms))
    elif isinstance(ev, dam.ResourceOpStart) and ev.type == "resource_op_start":
        print("  [%d] start  %-8s %s" % (ev.seq, ev.op, ev.address))
    else:
        print("  [%d] %s" % (ev.seq, ev.type))


def main() -> int:
    v = dam.version()
    print("dam %s speaks %s" % (v.version, ", ".join(v.api.result + v.api.event)))

    work = tempfile.mkdtemp(prefix="dam-example-")
    try:
        with open(os.path.join(work, "hello.dcf"), "w") as f:
            f.write(STACK)
        stack = dam.Stack(os.path.join(work, "hello.dcf"), vars={"greeting": "hello, dam"})

        print("plan:")
        plan = stack.plan(on_event=show, timeout=60)
        print("  -> has_changes=%s create=%d" % (plan.has_changes, plan.create))

        print("apply (generator form):")
        with dam.stream(stack.apply, timeout=60) as run:
            for ev in run:
                show(ev)
        assert run.result is not None
        print("  -> created=%d outputs=%s" % (run.result.created, run.result.outputs))

        print("outputs:", stack.outputs())
        with open(os.path.join(work, "hello.txt")) as f:
            print("hello.txt:", f.read())

        print("destroy:")
        d = stack.destroy(on_event=show)
        print("  -> destroyed=%d" % d.destroyed)
    except dam.DamError as e:
        print("dam failed: %s" % e, file=sys.stderr)
        for diag in e.diagnostics:
            print("  %s: %s" % (diag.severity, diag.message), file=sys.stderr)
        return 1
    finally:
        shutil.rmtree(work, ignore_errors=True)
    return 0


if __name__ == "__main__":
    sys.exit(main())
