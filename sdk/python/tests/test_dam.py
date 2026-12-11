"""Against the real dam binary (DAM_BIN, else ../../build/dam), local files only."""

from __future__ import annotations

import json
import os
import threading
import time
import unittest
from typing import Any, List

from _support import (
    API_STACK,
    DAM,
    DENY_POLICY,
    EXAMPLES_TESTING,
    PRICES,
    SECRET,
    SilentServer,
    TempDirCase,
    needs_dam,
    pid_gone,
)

import dam_automation as dam
from dam_automation import (
    DamCancelledError,
    DamError,
    DamTimeoutError,
    Event,
    PolicyDeniedError,
    ResourceOpEnd,
    ResourceOpStart,
    Stack,
)


class Recorder:
    def __init__(self) -> None:
        self.events: List[Event] = []
        self.stderr: List[str] = []

    def event(self, e: Event) -> None:
        self.events.append(e)

    def err(self, line: str) -> None:
        self.stderr.append(line)

    def types(self) -> List[str]:
        return [e.type for e in self.events]


@needs_dam
class DamTest(TempDirCase):
    def setUp(self) -> None:
        super().setUp()
        self.write("stack.dcf", API_STACK)
        os.makedirs(os.path.join(self.tmp, "out"))
        self.stack = Stack(
            os.path.join(self.tmp, "stack.dcf"), vars={"msg": "hi"}, dam_bin=DAM
        )

    def out(self, name: str) -> str:
        return os.path.join(self.tmp, "out", name)

    def assert_no_secret(self, *objs: Any) -> None:
        for o in objs:
            self.assertNotIn(SECRET, json.dumps(o))

    def test_version(self) -> None:
        v = dam.version(dam_bin=DAM)
        self.assertTrue(v.ok)
        self.assertEqual(v.command, "version")
        self.assertIn("dam.result/v1", v.api.result)
        self.assertIn("dam.event/v1", v.api.event)
        self.assertEqual(v.version, v.dam_version)

    def test_plan_with_changes(self) -> None:
        rec = Recorder()
        p = self.stack.plan(on_event=rec.event, on_stderr=rec.err)
        self.assertTrue(p.ok)
        self.assertEqual(p.exit_code, 2)
        self.assertTrue(p.has_changes)
        self.assertEqual(p.create, 2)
        self.assertEqual(p.stack, "api")
        self.assertEqual([r.action for r in p.resources], ["create", "create"])
        self.assertEqual([r.address for r in p.resources], ["f", "s"])
        self.assertTrue(p.resources[1].sensitive)
        self.assertIn("resource_planned", rec.types())
        self.assertIn("summary", rec.types())
        self.assertEqual(rec.types()[0], "run_start")
        self.assertEqual(rec.types()[-1], "run_end")
        self.assertEqual(p.raw["schema"], "dam.result/v1")
        self.assertFalse(os.path.exists(self.out("f.txt")))

    def test_apply_outputs_events_and_secrets(self) -> None:
        rec = Recorder()
        a = self.stack.apply(on_event=rec.event, on_stderr=rec.err)
        self.assertTrue(a.ok)
        self.assertEqual(a.created, 2)
        self.assertGreater(a.run_id, 0)
        self.assertEqual(
            a.outputs, {"msg": "hi", "path": "./out/f.txt", "secret": "<sensitive>"}
        )
        seqs = [e.seq for e in rec.events]
        self.assertEqual(seqs, sorted(seqs))
        self.assertEqual(len(set(seqs)), len(seqs))
        self.assertEqual(seqs[0], 1)
        starts = {e.address: e for e in rec.events if isinstance(e, ResourceOpStart)
                  and e.type == "resource_op_start"}
        ends = {e.address: e for e in rec.events if isinstance(e, ResourceOpEnd)}
        self.assertEqual(set(starts), {"f", "s"})
        self.assertEqual(set(ends), {"f", "s"})
        for addr, end in ends.items():
            self.assertEqual(end.op, "create")
            self.assertTrue(end.ok)
            self.assertGreaterEqual(end.duration_ms, 0)
            self.assertLess(starts[addr].seq, end.seq)
        outs = [e for e in rec.events if e.type == "outputs"]
        self.assertEqual(outs[0].get("outputs")["secret"], "<sensitive>")
        self.assert_no_secret(a.raw, *[e.raw for e in rec.events])
        self.assertNotIn(SECRET, "\n".join(rec.stderr))
        with open(self.out("f.txt")) as f:
            self.assertEqual(f.read(), "hi 1 []")
        with open(self.out("s.txt")) as f:
            self.assertEqual(f.read(), SECRET)  # it did reach the resource

        # outputs and state list
        self.assertEqual(self.stack.outputs()["secret"], "<sensitive>")
        o = self.stack.output(stack_name="api")
        self.assertEqual([(i.name, i.sensitive) for i in o.items],
                         [("msg", False), ("path", False), ("secret", True)])
        self.assert_no_secret(o.raw)
        sl = self.stack.state_list()
        self.assertEqual([r.address for r in sl.resources], ["f", "s"])
        self.assertEqual(sl.resources[0].kind, "local.file")
        self.assertEqual(sl.resources[0].provider_id, "./out/f.txt")

    def test_drift_and_refresh(self) -> None:
        self.stack.apply()
        d = self.stack.drift()
        self.assertTrue(d.ok)
        self.assertEqual(d.exit_code, 0)
        self.assertFalse(d.drifted)
        d = self.stack.drift(vars={"msg": "changed"})
        self.assertTrue(d.ok)
        self.assertEqual(d.exit_code, 2)
        self.assertTrue(d.drifted)
        self.assertEqual(d.update, 1)
        r = self.stack.refresh()
        self.assertTrue(r.ok)
        self.assertEqual(r.checked, 2)
        self.assertEqual(r.missing, 0)

    def test_saved_plan_then_apply(self) -> None:
        # dam knows a saved plan by its content, whatever its name.
        p = self.stack.plan(out="saved.plan")
        self.assertEqual(p.plan_file, "saved.plan")
        self.assertTrue(os.path.exists(os.path.join(self.tmp, "saved.plan")))
        a = self.stack.apply(plan_file="saved.plan")
        self.assertTrue(a.ok, a.diagnostics)
        self.assertEqual(a.plan_file, "saved.plan")
        self.assertEqual(a.created, 2)
        self.assertTrue(os.path.exists(self.out("f.txt")))
        with self.assertRaises(ValueError):
            self.stack.apply(plan_file="saved.plan", vars={"msg": "x"})

    def test_vars_list_and_int(self) -> None:
        p = self.stack.plan(vars={"n": 2, "tags": ["a", "b"]}, refresh=False)
        self.assertFalse(p.refreshed)
        self.assertIn('+ content = "hi 2 [a, b]"', p.resources[0].diffs)
        self.stack.apply(vars={"n": 2, "tags": ["a", "b"]})
        with open(self.out("f.txt")) as f:
            self.assertEqual(f.read(), "hi 2 [a, b]")

    def test_workspaces(self) -> None:
        a = Stack(os.path.join(self.tmp, "stack.dcf"), workspace="a",
                  vars={"msg": "hi"}, dam_bin=DAM)
        b = Stack(os.path.join(self.tmp, "stack.dcf"), workspace="b",
                  vars={"msg": "hi"}, dam_bin=DAM)
        a.apply()
        self.assertEqual(len(a.state_list().resources), 2)
        self.assertEqual(b.state_list().resources, [])
        self.assertTrue(os.path.isdir(os.path.join(self.tmp, ".dam", "workspaces", "a")))

    def test_state_path(self) -> None:
        s = Stack("stack.dcf", dir=self.tmp, vars={"msg": "hi"}, dam_bin=DAM,
                  state="custom.db")
        s.apply()
        self.assertTrue(os.path.exists(os.path.join(self.tmp, "custom.db")))
        self.assertEqual(len(s.state_list().resources), 2)
        self.assertEqual(self.stack.state_list().resources, [])  # default state

    def test_destroy(self) -> None:
        self.stack.apply()
        d = self.stack.destroy()
        self.assertTrue(d.ok)
        self.assertEqual(d.destroyed, 2)
        self.assertEqual(os.listdir(os.path.join(self.tmp, "out")), [])
        self.assertEqual(self.stack.state_list().resources, [])

    def test_error_missing_stack(self) -> None:
        rec = Recorder()
        s = Stack("missing.dcf", dir=self.tmp, dam_bin=DAM)
        with self.assertRaises(DamError) as cm:
            s.plan(on_event=rec.event)
        e = cm.exception
        self.assertEqual(e.exit_code, 1)
        self.assertEqual(e.command, "plan")
        self.assertIsNotNone(e.result)
        assert e.result is not None
        self.assertFalse(e.result.ok)
        self.assertEqual(e.diagnostics[0].severity, "error")
        self.assertEqual(e.diagnostics[0].message, "cannot read stack 'missing.dcf'")
        self.assertIn("cannot read stack", e.stderr)
        self.assertIn("cannot read stack", str(e))
        self.assertIn("diagnostic", rec.types())

    def test_usage_error(self) -> None:
        s = Stack(os.path.join(self.tmp, "stack.dcf"), dam_bin=DAM)
        with self.assertRaises(DamError) as cm:
            s.plan(extra_args=["--vars-json", "[1]"])
        e = cm.exception
        self.assertEqual(e.exit_code, 2)
        assert e.result is not None
        self.assertFalse(e.result.ok)  # exit 2 but not "changes"
        self.assertIn("--vars-json must be a JSON object", str(e))

    def test_policy_check_denial_is_returned(self) -> None:
        self.write("deny.policy.dcf", DENY_POLICY)
        rec = Recorder()
        r = self.stack.policy_check(["deny.policy.dcf"], on_event=rec.event)
        self.assertFalse(r.ok)
        self.assertEqual(r.exit_code, 3)
        self.assertEqual(r.denies, 1)
        self.assertEqual(r.violations[0]["rule"], "no-f")
        self.assertIn("policy_result", rec.types())

    def test_plan_policy_denial_raises(self) -> None:
        self.write("deny.policy.dcf", DENY_POLICY)
        with self.assertRaises(PolicyDeniedError) as cm:
            self.stack.plan(policy="deny.policy.dcf")
        e = cm.exception
        self.assertEqual(e.exit_code, 3)
        assert e.result is not None
        self.assertEqual((e.result.policy or {}).get("denies"), 1)

    def test_cost(self) -> None:
        self.write("prices.dcf", PRICES)
        rec = Recorder()
        c = self.stack.cost("prices.dcf", on_event=rec.event)
        self.assertTrue(c.ok)
        self.assertEqual(c.currency, "USD")
        self.assertIn("cost_result", rec.types())
        self.assertEqual(c.clouds[0]["cloud"], "local")
        self.assertAlmostEqual(float(c.total["planned"]), 3.0)
        # a failed gate is a report, not an error
        g = self.stack.cost("prices.dcf", ceiling={"local": 1})
        self.assertFalse(g.ok)
        self.assertEqual(g.exit_code, 1)
        self.assertEqual(g.currency, "USD")

    def test_dam_test(self) -> None:
        rec = Recorder()
        s = Stack(dir=EXAMPLES_TESTING, dam_bin=DAM)
        t = s.test(on_event=rec.event)
        self.assertTrue(t.ok, t.diagnostics)
        self.assertEqual((t.passed, t.failed), (5, 0))
        self.assertTrue(t.files and t.files[0].ok)
        self.assertIn("test_result", rec.types())
        # and by path, from elsewhere
        t2 = Stack(dir=self.tmp, dam_bin=DAM).test([EXAMPLES_TESTING])
        self.assertEqual(t2.passed, 5)

    def test_dam_test_none_found_raises(self) -> None:
        with self.assertRaises(DamError) as cm:
            Stack(dir=self.tmp, dam_bin=DAM).test()
        self.assertIn("no *.test.dcf", str(cm.exception))

    def test_stream(self) -> None:
        types = []
        with dam.stream(self.stack.apply) as run:
            for ev in run:
                types.append(ev.type)
        self.assertIsNotNone(run.result)
        assert run.result is not None
        self.assertEqual(run.result.created, 2)
        self.assertEqual(types[0], "run_start")
        self.assertEqual(types[-1], "run_end")
        self.assertIn("resource_op_end", types)

    def test_stream_error(self) -> None:
        s = Stack("missing.dcf", dir=self.tmp, dam_bin=DAM)
        run = dam.stream(s.plan)
        with self.assertRaises(DamError):
            for _ in run:
                pass

    def test_env_and_dam_bin_from_env(self) -> None:
        old = os.environ.get("DAM_BIN")
        os.environ["DAM_BIN"] = DAM or ""
        try:
            s = Stack(os.path.join(self.tmp, "stack.dcf"), vars={"msg": "hi"},
                      env={"DAM_WORKSPACE": "envws"})
            s.apply()
        finally:
            if old is None:
                del os.environ["DAM_BIN"]
            else:
                os.environ["DAM_BIN"] = old
        self.assertTrue(os.path.isdir(os.path.join(self.tmp, ".dam", "workspaces", "envws")))


@needs_dam
class CancelTest(TempDirCase):
    def setUp(self) -> None:
        super().setUp()
        self.server = SilentServer()
        self.addCleanup(self.server.close)
        self.write(
            "slow.dcf",
            "name = slow\n"
            "providers = [ { kind = http, name = slow, endpoint = \"http://127.0.0.1:%d\" } ]\n"
            "data { x { kind = slow.thing } }\n"
            "resources { f { kind = local.file, path = \"./f.txt\", content = \"${data.x.id}\" } }\n"
            % self.server.port,
        )
        self.stack = Stack(os.path.join(self.tmp, "slow.dcf"), dam_bin=DAM)

    def test_timeout(self) -> None:
        rec = Recorder()
        t0 = time.monotonic()
        with self.assertRaises(DamTimeoutError) as cm:
            # grace_period 7 gives dam DAM_INTERRUPT_GRACE=1: it waits 1 s for the
            # hanging read, then stops and prints its result.
            self.stack.plan(timeout=1.5, grace_period=7, on_event=rec.event)
        took = time.monotonic() - t0
        e = cm.exception
        self.assertIsInstance(e, DamCancelledError)
        self.assertIsInstance(e, DamError)
        self.assertGreaterEqual(took, 1.4)
        self.assertLess(took, 6)
        self.assertIsNotNone(e.pid)
        assert e.pid is not None
        self.assertTrue(pid_gone(e.pid))
        self.assertEqual(e.exit_code, 130)
        assert e.result is not None and e.result.interrupted is not None
        self.assertEqual(e.result.interrupted.signal, "SIGINT")
        self.assertEqual(rec.types()[:1], ["run_start"])
        self.assertIn("run_interrupted", rec.types())
        self.assertIsInstance(e.stderr, str)

    def test_cancel(self) -> None:
        cancel = threading.Event()
        timer = threading.Timer(1.0, cancel.set)
        timer.start()
        self.addCleanup(timer.cancel)
        self.stack.env["DAM_INTERRUPT_GRACE"] = "0"  # the caller's wins: dam stops at once
        t0 = time.monotonic()
        with self.assertRaises(DamCancelledError) as cm:
            self.stack.plan(cancel=cancel)
        self.assertNotIsInstance(cm.exception, DamTimeoutError)
        self.assertLess(time.monotonic() - t0, 6)
        assert cm.exception.result is not None
        self.assertIsNotNone(cm.exception.result.interrupted)
        assert cm.exception.pid is not None
        self.assertTrue(pid_gone(cm.exception.pid))

    def test_stream_close_cancels(self) -> None:
        self.stack.env["DAM_INTERRUPT_GRACE"] = "0"
        t0 = time.monotonic()
        run = dam.stream(self.stack.plan)
        first = next(iter(run))
        self.assertEqual(first.type, "run_start")
        run.close()
        self.assertIsInstance(run.error, DamCancelledError)
        self.assertLess(time.monotonic() - t0, 6)


if __name__ == "__main__":
    unittest.main()
