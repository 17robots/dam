"""Without the real dam: parsing, and a fake dam for the process edge cases."""

from __future__ import annotations

import os
import threading
import time
import unittest

from _support import TempDirCase, pid_gone

import dam_automation as dam
from dam_automation import (
    DamError,
    DamTimeoutError,
    DamVersionError,
    Event,
    PlanResult,
    ResourceOpEnd,
    Stack,
    Summary,
    parse_event,
)
from dam_automation._process import _Tail

EV = '{"schema":"dam.event/v1","seq":%d,"time":"2026-01-01T00:00:00Z","elapsed_ms":0,"type":"%s"}'
RESULT = (
    '{"schema":"dam.result/v1","command":"plan","ok":true,"exit_code":0,'
    '"dam_version":"9.9.9","duration_ms":1,"diagnostics":[],"stack":"x","create":1,'
    '"has_changes":true,"resources":[],"brand_new":42}'
)


class ParseTest(unittest.TestCase):
    def test_known_event(self) -> None:
        e = parse_event({
            "schema": "dam.event/v1", "seq": 4, "time": "t", "elapsed_ms": 3,
            "type": "resource_op_end", "stack": "s", "address": "a", "kind": "k",
            "op": "create", "ok": True, "duration_ms": 2, "extra": 1,
        })
        self.assertIsInstance(e, ResourceOpEnd)
        assert isinstance(e, ResourceOpEnd)
        self.assertEqual((e.seq, e.address, e.op, e.ok, e.duration_ms), (4, "a", "create", True, 2))
        self.assertIsNone(e.provider_id)
        self.assertEqual(e.get("extra"), 1)

    def test_unknown_event_type(self) -> None:
        e = parse_event({"schema": "dam.event/v1", "seq": 1, "time": "t",
                         "elapsed_ms": 0, "type": "brand_new", "x": 1})
        self.assertIs(type(e), Event)
        self.assertEqual(e.raw["x"], 1)

    def test_summary(self) -> None:
        e = parse_event({"schema": "dam.event/v1", "seq": 1, "time": "t",
                         "elapsed_ms": 0, "type": "summary", "stack": "s",
                         "phase": "plan", "create": 2, "has_changes": True})
        assert isinstance(e, Summary)
        self.assertEqual(e.counts, {"create": 2, "has_changes": True})

    def test_result_unknown_fields(self) -> None:
        import json
        r = PlanResult.from_dict(json.loads(RESULT))
        self.assertEqual(r.create, 1)
        self.assertEqual(r.update, 0)  # absent: default
        self.assertEqual(r.get("brand_new"), 42)

    def test_tail(self) -> None:
        t = _Tail(limit=10)
        for _ in range(5):
            t.add(b"abcdef\n")
        self.assertEqual(len(t.text().encode()), 10)
        self.assertTrue(t.text().endswith("abcdef\n"))
        t.add(b"x" * 50)
        self.assertEqual(t.text(), "x" * 10)


class FakeDamTest(TempDirCase):
    def stack(self, body: str) -> Stack:
        self.write("s.dcf", "name = s\n")
        return Stack(os.path.join(self.tmp, "s.dcf"), dam_bin=self.fake_dam(body))

    def test_args_env_and_cwd(self) -> None:
        s = self.stack(
            """
            import json, os, sys
            sys.stderr.write("args=" + json.dumps(sys.argv[1:]) + "\\n")
            sys.stderr.write("stdin=" + sys.stdin.read() + "\\n")
            sys.stderr.write("cwd=" + os.getcwd() + "\\n")
            sys.stderr.write("ws=" + os.environ.get("DAM_WORKSPACE", "") + "\\n")
            sys.stderr.write("foo=" + os.environ.get("FOO", "") + "\\n")
            print('%s')
            """ % RESULT
        )
        s.workspace = "w1"
        s.env = {"FOO": "bar"}
        s.vars = {"msg": "hi", "n": 1}
        s.state = "st.db"
        lines = []
        r = s.plan(out="p.json", targets=["a", "b"], refresh=False,
                   vars={"n": 2, "tags": ["x"]}, on_stderr=lines.append,
                   extra_args=["--lock-timeout", "5"])
        self.assertEqual(r.dam_version, "9.9.9")
        import json
        args = json.loads(lines[0][len("args="):])
        self.assertEqual(args[:3], ["plan", "s.dcf", "--detailed-exitcode"])
        self.assertEqual(args[-4:], ["--output", "json", "--events", "jsonl"])
        pairs = [args[i:i + 2] for i in range(len(args) - 1)]
        for pair in (["--out", "p.json"], ["--target", "a"], ["--target", "b"],
                     ["--state", "st.db"], ["--vars-json", "-"], ["--lock-timeout", "5"]):
            self.assertIn(pair, pairs)
        self.assertIn("--refresh=false", args)
        vj = json.loads(lines[1][len("stdin="):])
        self.assertEqual(vj, {"msg": "hi", "n": 2, "tags": ["x"]})
        self.assertEqual(lines[2], "cwd=" + os.path.realpath(self.tmp))
        self.assertEqual(lines[3], "ws=w1")
        self.assertEqual(lines[4], "foo=bar")

    def test_saved_plan_gets_no_vars(self) -> None:
        s = self.stack(
            """
            import json, sys
            sys.stderr.write(json.dumps(sys.argv[1:]) + "\\n")
            print('{"schema":"dam.result/v1","command":"apply","ok":true,"exit_code":0,"dam_version":"x","duration_ms":0,"diagnostics":[]}')
            """
        )
        s.vars = {"msg": "hi"}
        lines = []
        s.apply(plan_file="p.json", on_stderr=lines.append)
        self.assertNotIn("--vars-json", lines[0])
        self.assertIn('"apply", "p.json"', lines[0])

    def test_unknown_result_schema(self) -> None:
        s = self.stack(
            """
            print('{"schema":"dam.result/v2","command":"plan","ok":true}')
            """
        )
        with self.assertRaises(DamVersionError) as cm:
            s.plan()
        self.assertIn("dam.result/v2", str(cm.exception))
        self.assertIn("newer", str(cm.exception))

    def test_unknown_events_and_noise_are_ignored(self) -> None:
        s = self.stack(
            """
            print('%s')
            print('%s')
            print('not json')
            print('{"schema":"other/v1"}')
            print('%s')
            """ % (EV % (1, "run_start"), EV % (2, "brand_new_type"), RESULT)
        )
        evs = []
        r = s.plan(on_event=evs.append)
        self.assertTrue(r.ok)
        self.assertEqual([e.type for e in evs], ["run_start", "brand_new_type"])

    def test_crash_without_result(self) -> None:
        s = self.stack(
            """
            import sys
            print('%s', flush=True)
            sys.stderr.write("panic: boom\\n")
            sys.exit(7)
            """ % (EV % (1, "run_start"))
        )
        with self.assertRaises(DamError) as cm:
            s.plan()
        e = cm.exception
        self.assertIsNone(e.result)
        self.assertEqual(e.exit_code, 7)
        self.assertIn("panic: boom", e.stderr)
        self.assertIn("panic: boom", str(e))
        self.assertIn("no result", str(e))

    def test_relative_dam_bin_is_from_callers_cwd(self) -> None:
        self.write("s.dcf", "name = s\n")
        fake = self.fake_dam("print('%s')\n" % RESULT)
        rel = os.path.relpath(fake, os.getcwd())
        self.assertIn(os.sep, rel)
        r = Stack(os.path.join(self.tmp, "s.dcf"), dam_bin=rel).plan()
        self.assertTrue(r.ok)

    def test_missing_binary(self) -> None:
        s = Stack("s.dcf", dir=self.tmp, dam_bin=os.path.join(self.tmp, "nope"))
        with self.assertRaises(DamError) as cm:
            s.plan()
        self.assertIn("binary not found", str(cm.exception))
        self.assertIsInstance(cm.exception.__cause__, FileNotFoundError)

    def test_missing_cwd(self) -> None:
        fake = self.fake_dam("print('%s')\n" % RESULT)
        s = Stack("s.dcf", dir=os.path.join(self.tmp, "no-such-dir"), dam_bin=fake)
        with self.assertRaises(DamError) as cm:
            s.plan()
        self.assertIn("working directory does not exist", str(cm.exception))
        self.assertIsInstance(cm.exception.__cause__, FileNotFoundError)

    def test_vars_stdin_not_in_error_argv(self) -> None:
        s = self.stack(
            """
            import sys
            _ = sys.stdin.read()
            print('{"schema":"dam.result/v1","command":"plan","ok":false,"exit_code":1,"dam_version":"x","duration_ms":0,"diagnostics":[{"severity":"error","message":"boom"}]}')
            sys.exit(1)
            """
        )
        s.vars = {"secret": "top-secret-pw"}
        with self.assertRaises(DamError) as cm:
            s.plan()
        argv_str = " ".join(cm.exception.argv)
        self.assertIn("--vars-json -", argv_str)
        self.assertNotIn("top-secret-pw", argv_str)
        self.assertNotIn("top-secret-pw", str(cm.exception))

    def test_flag_injection_rejected(self) -> None:
        s = Stack("s.dcf", dir=self.tmp, dam_bin=os.path.join(self.tmp, "nope"))
        bad_calls = [
            lambda: Stack("--evil.dcf", dir=self.tmp).plan(),
            lambda: Stack("s.dcf", dir=self.tmp, state="--evil").plan(),
            lambda: s.plan(out="--evil"),
            lambda: s.plan(targets=["--evil"]),
            lambda: s.plan(replace=["-r"]),
            lambda: s.plan(policy=["--events-file=/tmp/x"]),
            lambda: s.apply(plan_file="--evil"),
            lambda: s.destroy(targets=["--evil"]),
            lambda: s.output(stack_name="--evil"),
            lambda: s.policy_check(["--evil"]),
            lambda: s.policy_check([]),
            lambda: s.policy_check(["p.dcf"], plan_file="--evil"),
            lambda: s.cost("--evil"),
            lambda: s.cost(""),
            lambda: s.cost("p.dcf", ceiling="-5"),
            lambda: s.cost("p.dcf", ceiling=-5),
            lambda: s.cost("p.dcf", ceiling={"--evil": 10}),
            lambda: s.cost("p.dcf", ceiling={"aws": -1}),
            lambda: s.cost("p.dcf", approved="--evil"),
            lambda: s.cost("p.dcf", phase="--evil"),
            lambda: s.cost("p.dcf", max_ceiling="-1"),
            lambda: s.cost("p.dcf", plan_file="--evil"),
            lambda: s.test(["--allow-real"]),
            lambda: s.test(filter="--allow-real"),
        ]
        for fn in bad_calls:
            with self.assertRaises(ValueError):
                fn()

    def test_cost_max_ceiling_and_plan_file(self) -> None:
        s = self.stack(
            """
            import json, sys
            sys.stderr.write(json.dumps(sys.argv[1:]) + "\\n")
            print('{"schema":"dam.result/v1","command":"cost","ok":true,"exit_code":0,"dam_version":"x","duration_ms":0,"diagnostics":[],"currency":"USD","limit_source":"flag","problems":["p1"]}')
            """
        )
        lines = []
        r = s.cost("prices.dcf", ceiling=["aws=10", "gcp=20"], max_ceiling=50,
                   plan_file="saved.plan", on_stderr=lines.append)
        import json
        args = json.loads(lines[0])
        pairs = [args[i:i + 2] for i in range(len(args) - 1)]
        self.assertIn(["--ceiling", "aws=10"], pairs)
        self.assertIn(["--ceiling", "gcp=20"], pairs)
        self.assertIn(["--max-ceiling", "50"], pairs)
        self.assertIn(["--plan", "saved.plan"], pairs)
        self.assertEqual(r.limit_source, "flag")
        self.assertEqual(r.problems, ["p1"])

    def test_result_extra_fields(self) -> None:
        p = PlanResult.from_dict({
            "schema": "dam.result/v1", "command": "plan", "ok": True, "exit_code": 2,
            "destroy_plan": True, "snapshot": True, "snapshot_serial": 4, "snapshot_digest": "abc",
        })
        self.assertTrue(p.destroy_plan)
        self.assertTrue(p.snapshot)
        self.assertEqual(p.snapshot_serial, 4)
        self.assertEqual(p.snapshot_digest, "abc")

        pol = dam.PolicyCheckResult.from_dict({
            "schema": "dam.result/v1", "command": "policy check", "ok": True, "exit_code": 0,
            "checked_resources": 3, "checked_rules": 2, "plan_checked": True,
            "checked_changes": 1, "change_rules_skipped": 0,
        })
        self.assertEqual(pol.checked_resources, 3)
        self.assertEqual(pol.checked_rules, 2)
        self.assertTrue(pol.plan_checked)
        self.assertEqual(pol.checked_changes, 1)
        self.assertEqual(pol.change_rules_skipped, 0)

    def test_early_stdio_close_respects_timeout(self) -> None:
        s = self.stack(
            """
            import os, sys, time
            sys.stdout.close()
            sys.stderr.close()
            os.close(1)
            os.close(2)
            time.sleep(30)
            """
        )
        t0 = time.monotonic()
        with self.assertRaises(DamTimeoutError):
            s.plan(timeout=0.3, grace_period=0.2)
        self.assertLess(time.monotonic() - t0, 5)

    def test_noisy_grandchild_does_not_hang(self) -> None:
        s = self.stack(
            """
            import subprocess, sys
            subprocess.Popen(
                [sys.executable, "-c", "import time, sys\\nfor _ in range(400):\\n  sys.stdout.write('noise\\\\n')\\n  sys.stdout.flush()\\n  time.sleep(0.01)"],
                close_fds=False,
            )
            print('%s', flush=True)
            """ % RESULT
        )
        t0 = time.monotonic()
        r = s.plan()
        self.assertTrue(r.ok)
        self.assertLess(time.monotonic() - t0, 5)

    def test_stray_stdout_is_bounded(self) -> None:
        from dam_automation import _process
        fake = self.fake_dam(
            """
            for i in range(1500):
                print("stray line %%d" %% i)
            print('%s')
            """ % RESULT
        )
        out = _process.run([fake])
        self.assertLessEqual(len(out.stray_stdout), _process._STRAY_MAX_LINES)

    def test_sigint_ignored_then_killed(self) -> None:
        s = self.stack(
            """
            import signal, sys, time
            signal.signal(signal.SIGINT, signal.SIG_IGN)
            print('%s', flush=True)
            time.sleep(30)
            """ % (EV % (1, "run_start"))
        )
        cancel = threading.Event()
        t0 = time.monotonic()
        with self.assertRaises(dam.DamCancelledError) as cm:
            # cancel once the handler is installed (the first event says so)
            s.plan(cancel=cancel, on_event=lambda e: cancel.set(), grace_period=0.5)
        took = time.monotonic() - t0
        e = cm.exception
        self.assertLess(took, 5)
        self.assertEqual(e.exit_code, -9)  # SIGKILL after the grace period
        assert e.pid is not None
        self.assertTrue(pid_gone(e.pid))

    def test_timeout_sigint_stops_it(self) -> None:
        s = self.stack(
            """
            import time
            print('%s', flush=True)
            time.sleep(30)
            """ % (EV % (1, "run_start"))
        )
        with self.assertRaises(DamTimeoutError) as cm:
            s.plan(timeout=0.5, grace_period=5)
        self.assertEqual(cm.exception.exit_code, -2)  # Python dies of SIGINT

    def test_interrupted_result(self) -> None:
        # A dam that stops cleanly on SIGINT: event, result with interrupted, exit 130.
        s = self.stack(
            """
            import os, signal, sys, time
            def stop(*_):
                g = int(os.environ["DAM_INTERRUPT_GRACE"]) * 1000
                print('{"schema":"dam.event/v1","seq":2,"time":"","elapsed_ms":0,'
                      '"type":"run_interrupted","signal":"SIGINT","stage":"stopping",'
                      '"grace_ms":%%d}' %% g)
                print('{"schema":"dam.result/v1","command":"apply","ok":false,'
                      '"exit_code":130,"dam_version":"x","duration_ms":1,"diagnostics":[],'
                      '"stack":"s","created":1,"updated":0,"destroyed":0,"passed":0,'
                      '"interrupted":{"signal":"SIGINT","forced":false}}', flush=True)
                sys.exit(130)
            signal.signal(signal.SIGINT, stop)
            print('%s', flush=True)
            time.sleep(30)
            """ % (EV % (1, "run_start"))
        )
        events = []
        with self.assertRaises(DamTimeoutError) as cm:
            s.apply(timeout=0.5, on_event=events.append)
        e = cm.exception
        self.assertEqual(e.exit_code, 130)
        self.assertIsInstance(e.result, dam.ApplyResult)
        assert isinstance(e.result, dam.ApplyResult)
        self.assertEqual(e.result.created, 1)
        self.assertEqual(e.result.interrupted, dam.Interrupted(signal="SIGINT", forced=False))
        self.assertEqual([ev.type for ev in events], ["run_start", "run_interrupted"])
        ri = events[1]
        assert isinstance(ri, dam.RunInterrupted)
        self.assertEqual((ri.signal, ri.stage, ri.grace_ms), ("SIGINT", "stopping", 4000))

        # A report the call returns (a test result) is an error when cancelled.
        cancel = threading.Event()
        with self.assertRaises(dam.DamCancelledError) as cm2:
            s.test(cancel=cancel, on_event=lambda e: cancel.set())
        self.assertNotIsInstance(cm2.exception, DamTimeoutError)
        assert cm2.exception.result is not None
        self.assertIsNotNone(cm2.exception.result.interrupted)

    def test_interrupt_grace_env(self) -> None:
        s = self.stack(
            """
            import os
            print('{"schema":"dam.result/v1","command":"plan","ok":true,"exit_code":0,'
                  '"dam_version":"x","duration_ms":0,"diagnostics":[],"g":"%s","c":"%s"}'
                  % (os.environ.get("DAM_INTERRUPT_GRACE", ""),
                     os.environ.get("DAM_INTERRUPT_CLEANUP_GRACE", "")))
            """
        )
        saved = os.environ.pop("DAM_INTERRUPT_GRACE", None)
        try:
            self.assertEqual(s.plan().get("g"), "4")
            self.assertEqual(s.plan(grace_period=30).get("g"), "24")
            self.assertEqual(s.plan(grace_period=6.5).get("g"), "0")
            self.assertEqual(s.plan(grace_period=2.5).get("g"), "0")
            self.assertEqual(s.plan(grace_period=0.3).get("g"), "0")
            s.env = {"DAM_INTERRUPT_GRACE": "5"}
            self.assertEqual(s.plan().get("g"), "5")
            s.env = {}
            self.assertEqual(s.plan().get("c"), "4")
            self.assertEqual(s.plan(grace_period=30).get("c"), "24")
            s.env = {"DAM_INTERRUPT_GRACE": "5"}
            self.assertEqual(s.plan().get("c"), "4")
            s.env = {"DAM_INTERRUPT_CLEANUP_GRACE": "300"}
            self.assertEqual(s.plan().get("c"), "300")
            s.env = {}
            os.environ["DAM_INTERRUPT_GRACE"] = "4"
            self.assertEqual(s.plan().get("g"), "4")
        finally:
            if saved is None:
                os.environ.pop("DAM_INTERRUPT_GRACE", None)
            else:
                os.environ["DAM_INTERRUPT_GRACE"] = saved

    def test_callback_error_stops_dam(self) -> None:
        s = self.stack(
            """
            import time
            print('%s', flush=True)
            time.sleep(30)
            """ % (EV % (1, "run_start"))
        )

        def boom(e: Event) -> None:
            raise RuntimeError("callback failed")

        t0 = time.monotonic()
        with self.assertRaises(RuntimeError):
            s.plan(on_event=boom, grace_period=2)
        self.assertLess(time.monotonic() - t0, 5)

    def test_stderr_tail_is_bounded(self) -> None:
        s = self.stack(
            """
            import sys
            for i in range(3000):
                sys.stderr.write("line %05d %s\\n" % (i, "x" * 60))
            sys.exit(1)
            """
        )
        with self.assertRaises(DamError) as cm:
            s.plan()
        tail = cm.exception.stderr
        self.assertLessEqual(len(tail.encode()), 64 * 1024)
        self.assertIn("line 02999", tail)
        self.assertNotIn("line 00000", tail)

    def test_needs_stack_file(self) -> None:
        with self.assertRaises(ValueError):
            Stack(dir=self.tmp).plan()


if __name__ == "__main__":
    unittest.main()
