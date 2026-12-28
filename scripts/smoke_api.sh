#!/usr/bin/env bash
# The machine interface (docs/automation.md), offline, with local files only:
#
#   1. `dam version --output json` names the API schema versions
#   2. plan, apply, output, state list, drift, refresh and destroy each print one
#      dam.result/v1 object, after their dam.event/v1 lines with --events jsonl,
#      and every line validates against schemas/api; apply's resource operations
#      have start and end events with timings
#   3. sensitive values never appear in results or events
#   4. exit codes: 0, 1 with an error diagnostic, 2 with ok=true for changes
#      (plan --detailed-exitcode, drift), 2 for a usage error, 3 for a policy denial
#   5. --events-file: events to a file, stdout holds the result only, human text
#      goes to stderr
#   6. --vars-json inline, from a file and from stdin; a bad one is a usage error
#   7. policy and cost: their reports in the result and as events
#   8. dam test and dam project plan results; the legacy --json fields remain
#   9. the checker refuses output that breaks the schemas
#  10. a saved plan applies whatever its name; unknown flags are refused (exit 2);
#      `dam output --stack` of a stack the state lacks is an error
#
# Usage: scripts/smoke_api.sh [path/to/dam]   (needs python3)
set -euo pipefail

. "$(dirname "$0")/lib/common.sh"
smoke_init api "${1:-}"
command -v python3 >/dev/null || skip "python3 not installed"

W="$TMP/w"
mkdir -p "$W"
cd "$W"
SCHEMAS="$ROOT/schemas/api"
check() { python3 -I "$ROOT/scripts/lib/api_check.py" "$SCHEMAS" "$@"; }
# api RC_WANT CMD...: runs dam CMD with JSON and events on stdout; checks the exit
# code and every line; leaves stdout in $OUT and stderr in $ERR.
api() {
  local want="$1" rc=0
  shift
  "$DAM" "$@" --output json --events jsonl >"$TMP/out" 2>"$TMP/err" || rc=$?
  OUT="$(cat "$TMP/out")"
  ERR="$(cat "$TMP/err")"
  [[ $rc -eq $want ]] || { echo "$OUT" "$ERR" >&2; fail "exit $rc (want $want): dam $*"; }
  check --result-last <"$TMP/out" || { echo "$OUT" >&2; fail "output breaks schemas/api: dam $*"; }
  if grep -q hunter2 "$TMP/out"; then fail "a sensitive value in the output of: dam $*"; fi
  RESULT="$(tail -n 1 "$TMP/out")"
}
# field EXPR: a Python expression over the result `r`.
field() { python3 -I -c 'import json,sys; r=json.loads(sys.argv[2]); print(eval(sys.argv[1]))' "$1" "$RESULT"; }
has_event() { grep -q "\"type\":\"$1\"" <<<"$OUT" || { echo "$OUT" >&2; fail "no $1 event"; }; }

cat >stack.dcf <<'EOF'
name = api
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
EOF
mkdir -p out

echo "== 1. version"
api 0 version
[[ "$(field 'r["api"]["result"]')" == "['dam.result/v1']" ]] || fail "version api: $RESULT"
[[ "$(field 'r["api"]["event"]')" == "['dam.event/v1']" ]] || fail "version api: $RESULT"

echo "== 2-4. the lifecycle"
api 0 plan stack.dcf --var msg=hi
[[ "$(field 'r["create"], r["has_changes"], [x["action"] for x in r["resources"]]')" == "(2, True, ['create', 'create'])" ]] || fail "plan: $RESULT"
has_event resource_planned
has_event summary
api 2 plan stack.dcf --var msg=hi --detailed-exitcode
[[ "$(field 'r["ok"]')" == True ]] || fail "changes are not a failure: $RESULT"
api 0 apply stack.dcf --var msg=hi
[[ "$(field 'r["created"], r["outputs"]')" == "(2, {'msg': 'hi', 'path': './out/f.txt', 'secret': '<sensitive>'})" ]] || fail "apply: $RESULT"
for t in resource_op_start resource_op_end outputs run_start run_end; do has_event "$t"; done
python3 -I - "$TMP/out" <<'EOF' || fail "apply's operation events"
import json, sys
evs = [json.loads(l) for l in open(sys.argv[1]) if '"dam.event/v1"' in l]
ends = {e["address"]: e for e in evs if e["type"] == "resource_op_end"}
starts = {e["address"]: e for e in evs if e["type"] == "resource_op_start"}
assert set(ends) == set(starts) == {"f", "s"}, (starts, ends)
for a, e in ends.items():
    assert e["op"] == "create" and e["ok"] and e["duration_ms"] >= 0, e
    assert starts[a]["seq"] < e["seq"], (starts[a], e)
assert evs[0]["type"] == "run_start" and evs[-1]["type"] == "run_end"
EOF
grep -q hunter2 out/s.txt || fail "the sensitive value did not reach the file"
api 0 output
[[ "$(field 'r["outputs"]["secret"], r["items"][2]["sensitive"]')" == "('<sensitive>', True)" ]] || fail "output: $RESULT"
api 0 state list
[[ "$(field '[x["address"] for x in r["resources"]]')" == "['f', 's']" ]] || fail "state list: $RESULT"
api 0 drift stack.dcf --var msg=hi
api 2 drift stack.dcf --var msg=changed
[[ "$(field 'r["ok"], r["drifted"], r["update"]')" == "(True, True, 1)" ]] || fail "drift: $RESULT"
api 0 refresh stack.dcf
[[ "$(field 'r["checked"]')" == 2 ]] || fail "refresh: $RESULT"
api 1 plan missing.dcf
[[ "$(field 'r["ok"], r["diagnostics"][0]["severity"]')" == "(False, 'error')" ]] || fail "an error's diagnostic: $RESULT"
[[ "$(field 'r["diagnostics"][0]["message"]')" == "cannot read stack 'missing.dcf'" ]] || fail "diagnostic message: $RESULT"
grep -q '"type":"diagnostic"' <<<"$OUT" || fail "no diagnostic event"
# Default stack discovery finds ./stack.dcf when omitted; in an empty dir, missing stack is a usage error (exit 2, ok=false).
api 0 plan --var=msg=hi
mkdir -p empty_dir
(cd empty_dir && api 2 plan && [[ "$(field 'r["ok"]')" == False ]]) || fail "a usage error is not ok"

echo "== 5. --events-file"
"$DAM" plan stack.dcf --var msg=hi --output json --events-file "$TMP/ev.jsonl" >"$TMP/out" 2>"$TMP/err"
[[ "$(wc -l <"$TMP/out" | tr -d ' ')" == 1 ]] || fail "stdout holds more than the result: $(cat "$TMP/out")"
check --result-last <"$TMP/out" || fail "the result"
check <"$TMP/ev.jsonl" || fail "the events file"
grep -q '"type":"run_end"' "$TMP/ev.jsonl" || fail "no run_end in the events file"
# Text mode with an events file: the plan on stdout as before.
"$DAM" plan stack.dcf --var msg=x --events-file "$TMP/ev2.jsonl" >"$TMP/out" 2>"$TMP/err"
grep -q '~ f' "$TMP/out" || fail "the text plan left stdout: $(cat "$TMP/out")"
check <"$TMP/ev2.jsonl" || fail "the events file (text mode)"

echo "== 6. --vars-json"
api 2 drift stack.dcf --vars-json '{"msg": "hi", "n": 2, "tags": ["a", "b"]}'
[[ "$(field 'r["resources"][0]["diffs"]')" == *'hi 2 [a, b]'* ]] || fail "--vars-json values: $RESULT"
printf '{"msg": "hi"}' >vars.json
api 0 drift stack.dcf --vars-json @vars.json
echo '{"msg": "hi"}' | "$DAM" drift stack.dcf --vars-json - --output json >"$TMP/out" 2>/dev/null || fail "--vars-json from stdin"
# --var beats --vars-json.
api 0 drift stack.dcf --vars-json '{"msg": "other"}' --var msg=hi
api 2 plan stack.dcf --vars-json '[1]'
[[ "$(field 'r["diagnostics"][0]["message"]')" == "--vars-json must be a JSON object of input = value" ]] || fail "bad --vars-json: $RESULT"

echo "== 7. policy and cost"
cat >deny.policy.dcf <<'EOF'
rules {
  "no-f" {
    kinds = ["local.file"]
    forbid { path = "./out/f.txt" }
    message = "f is not allowed"
  }
}
EOF
api 3 policy check stack.dcf --policy deny.policy.dcf --var msg=hi
[[ "$(field 'r["ok"], r["denies"]')" == "(False, 1)" ]] || fail "policy check: $RESULT"
has_event policy_result
api 3 plan stack.dcf --var msg=hi --policy deny.policy.dcf
[[ "$(field 'r["policy"]["denies"]')" == 1 ]] || fail "plan --policy: $RESULT"
cat >prices.dcf <<'EOF'
prices {
  "local.file" { flat = 1.50 }
}
EOF
api 0 cost stack.dcf --prices prices.dcf --var msg=hi
has_event cost_result
api 1 cost stack.dcf --prices prices.dcf --var msg=hi --ceiling local=1
[[ "$(field 'r["ok"]')" == False ]] || fail "a failed cost gate is not ok: $RESULT"

echo "== 8. test, project, legacy --json"
api 0 test "$ROOT/examples/testing"
[[ "$(field 'r["passed"], r["failed"]')" == "(5, 0)" ]] || fail "test: $RESULT"
has_event test_result
mkdir -p proj
cat >proj/a.dcf <<'EOF'
name = a
resources { f { kind = local.file, path = "./a.txt", content = a } }
outputs { id = "${ref.f.path}" }
EOF
cat >proj/b.dcf <<'EOF'
name = b
resources { g { kind = local.file, path = "./b.txt", content = "${stack.a.id}" } }
EOF
cat >proj/project.dcf <<'EOF'
name = p
stacks {
  a { path = a.dcf }
  b { path = b.dcf }
}
EOF
(cd proj && "$DAM" project apply a --output json >"$TMP/out" 2>"$TMP/err") || { cat "$TMP/err" >&2; fail "project apply a"; }
check --result-last <"$TMP/out" || fail "project apply result"
RESULT="$(tail -n 1 "$TMP/out")"
[[ "$(field '[(s["key"], s["ok"], s["created"]) for s in r["stacks"]]')" == "[('a', True, 1)]" ]] || fail "project apply: $RESULT"
(cd proj && "$DAM" project plan --detailed-exitcode --output json >"$TMP/out" 2>"$TMP/err") && fail "project plan with changes exits 0"
check --result-last <"$TMP/out" || fail "project plan result"
RESULT="$(tail -n 1 "$TMP/out")"
[[ "$(field 'r["ok"], r["exit_code"], [(s["key"], s["has_changes"]) for s in r["stacks"]]')" == "(True, 2, [('a', False), ('b', True)])" ]] || fail "project plan: $RESULT"
(cd proj && "$DAM" project destroy --yes >/dev/null 2>&1) || fail "project destroy"
expect_ok '^\{"schema":"dam.result/v1","command":"plan".*"stack":"api","create":0,"update":0,"move":0,"drift":0,"destroy":0,"unchanged":2,"has_changes":false' "$DAM" plan stack.dcf --var msg=hi --json

echo "== 9. the checker refuses broken output"
bad() { printf '%s\n' "$1" | check --result-last 2>/dev/null && fail "the checker took: $1"; true; }
bad '{"schema":"dam.result/v1","command":"plan","ok":true,"exit_code":0,"dam_version":"x","duration_ms":0}'
bad '{"schema":"dam.result/v1","command":"apply","ok":true,"exit_code":0,"dam_version":"x","duration_ms":0,"diagnostics":[]}'
bad '{"schema":"dam.event/v1","seq":1,"time":"2026-01-01T00:00:00Z","elapsed_ms":0,"type":"resource_op_end","stack":"s","address":"a","kind":"k","op":"create","ok":true}'
bad 'not json'

echo "== 10. saved plans by content, unknown flags, unknown stacks"
api 0 plan stack.dcf --var msg=saved --out saved.plan
api 0 apply saved.plan
[[ "$(field 'r["plan_file"], r["updated"]')" == "('saved.plan', 1)" ]] || fail "apply of saved.plan: $RESULT"
grep -q '^saved 1' out/f.txt || fail "the saved plan was not applied"
for cmd in "plan stack.dcf --no-such-flag" "plan stack.dcf --bogus x" "apply stack.dcf --dot" "state list --frob" "output --refresh=false" "test --nope"; do
  # shellcheck disable=SC2086
  api 2 $cmd
  [[ "$(field 'r["diagnostics"][0]["message"]')" == "dam "*": unknown flag '--"* ]] || fail "dam $cmd: $RESULT"
done
api 0 plan stack.dcf --var=msg=x --out=eq.plan
[[ "$(field 'r["plan_file"], r["update"]')" == "('eq.plan', 1)" ]] || fail "--var=/--out=: $RESULT"
rm -f eq.plan
api 2 plan stack.dcf --var=bad
[[ "$(field 'r["diagnostics"][0]["message"]')" == "dam plan: --var takes KEY=VALUE, got 'bad'" ]] || fail "--var=bad: $RESULT"
api 2 plan stack.dcf --destroy=true
[[ "$(field 'r["diagnostics"][0]["message"]')" == "dam plan: --destroy does not take a value (got '--destroy=true')" ]] || fail "--destroy=true: $RESULT"
api 1 output --stack nope
[[ "$(field 'r["diagnostics"][0]["message"]')" == "no stack 'nope' in this state" ]] || fail "output --stack nope: $RESULT"
api 0 output --stack api

api 0 destroy stack.dcf --var msg=hi
[[ -z "$(ls out)" ]] || fail "destroy left files"
echo "PASS: smoke_api"
