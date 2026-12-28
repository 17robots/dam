#!/usr/bin/env bash
# Signals and stale locks (docs/state.md#locking, docs/automation.md#cancelling),
# offline, with local.exec resources that each take a second, against local
# state and tests/mock_s3.py:
#
#   1. SIGINT mid-apply: no new operation starts, the running one finishes, exit
#      130 with a run_interrupted event and an ok=false result (schema-checked);
#      the lock is released, the state holds exactly what was applied, and a
#      re-plan shows only the rest
#   2. a second SIGINT stops at once (forced) and still releases the lock;
#      SIGTERM with DAM_INTERRUPT_GRACE=0 exits 143 the same way
#   3. SIGINT mid-destroy: the deletes that finished are gone from state
#   4. SIGKILL leaves the lock with its owner; the next run on this host takes
#      it over (the owner is gone) and finishes; a live run's lock is refused;
#      of two runs started at once on a dead lock, exactly one takes it
#   5. a lock from another host on a local state file: refused, expired or not
#      (its lease is by that host's clock), as an older release's ownerless lock
#      is: both need force-unlock; the lease is renewed while a run lasts longer
#      than it
#   6. S3: the same for the lock object (SIGINT, SIGKILL then takeover, two runs
#      at once, an expired lease); with a remote backend the state is pushed after
#      each wave, so a SIGKILLed apply loses at most the operation in flight;
#      `dam state lock-test` checks If-Match
#   7. a holder stopped (SIGSTOP) past its lease while another host takes the lock
#      over and pushes: resumed, it starts no operation, pushes nothing, leaves the
#      new owner's lock alone and exits 1; a takeover on an endpoint that ignores
#      If-Match is refused, even a dead owner's on this host, which is taken over
#      after a settle when the If-Match probe cannot be written; leases are judged by the endpoint's clock (Date), and
#      without a Date header another host's lock is not taken over; a forced stop
#      pushes a state without the run's lock row; an endpoint that rejects
#      conditional requests gets a clear error, and DAM_S3_CONDITIONAL=off works
#      without them (with a warning); a holder whose upload is slow and whose
#      renewals fail never lands it after a takeover; a large state goes up in
#      parts while the lock is renewed; an upload whose answer was lost ends
#      well; a state changed under a run stops it
#   8. a command ending just as the forced stop begins prints one run_end and one
#      result; a signal that cut nothing short leaves the exit code alone
#
# PostgreSQL is in smoke_pg.sh, section 5.
#
# Usage: scripts/smoke_interrupt.sh [path/to/dam]   (needs python3 and curl)
set -euo pipefail
. "$(dirname "$0")/lib/common.sh"
smoke_init interrupt "${1:-}"
command -v python3 >/dev/null || skip "python3 not installed"
SCHEMAS="$ROOT/schemas/api"

# chain FILE NAME [STATE_BLOCK]: four local.exec resources, each a second long and
# each depending on the one before (one per wave), with a slow destroy too.
chain() {
  {
    printf 'name = %s\n%s\nresources {\n' "$2" "${3:-}"
    printf '  a { kind = local.exec, create_cmd = ["sh", "-c", "sleep 1; echo a"], destroy_cmd = ["sh", "-c", "sleep 1"] }\n'
    printf '  b { kind = local.exec, create_cmd = ["sh", "-c", "sleep 1; echo b-${ref.a.stdout}"], destroy_cmd = ["sh", "-c", "sleep 1"] }\n'
    printf '  c { kind = local.exec, create_cmd = ["sh", "-c", "sleep 1; echo c-${ref.b.stdout}"], destroy_cmd = ["sh", "-c", "sleep 1"] }\n'
    printf '  d { kind = local.exec, create_cmd = ["sh", "-c", "sleep 1; echo d-${ref.c.stdout}"], destroy_cmd = ["sh", "-c", "sleep 1"] }\n'
    printf '}\n'
  } >"$1"
}

# start_dam EVENTS CMD...: dam CMD in the background with its events in EVENTS,
# stdout in EVENTS.out and stderr in EVENTS.err; the PID in $DPID.
start_dam() {
  local ev="$1"
  shift
  : >"$ev"
  "$DAM" "$@" --output json --events-file "$ev" >"$ev.out" 2>"$ev.err" &
  DPID=$!
}

# wait_for PAT FILE: until FILE has a line matching PAT (10 seconds at most).
wait_for() {
  local i
  for i in $(seq 1 200); do
    if grep -qE -- "$1" "$2" 2>/dev/null; then return 0; fi
    sleep 0.05
  done
  cat "$2" >&2 || true
  fail "no /$1/ in $2"
}

# finish PID: waits for PID; its exit status in $rc.
finish() {
  rc=0
  wait "$1" 2>/dev/null || rc=$?
}

# lock_rows DB: how many state_lock rows the state file has.
lock_rows() { python3 -I -c 'import sqlite3,sys; print(sqlite3.connect(sys.argv[1]).execute("select count(*) from state_lock").fetchone()[0])' "$1"; }
# lock_field DB COLUMN
lock_field() { python3 -I -c 'import sqlite3,sys; r=sqlite3.connect(sys.argv[1]).execute("select %s from state_lock" % sys.argv[2]).fetchone(); print(r[0] if r else "")' "$1" "$2"; }
# state_addrs: the addresses `dam state list` shows, sorted, one line.
state_addrs() { "$DAM" state list "$@" 2>/dev/null | awk '{print $1}' | sort | tr '\n' ' '; }
# ended_ok EVENTS: the addresses with a successful resource_op_end, sorted, one line.
ended_ok() {
  python3 -I -c '
import json, sys
done = sorted(e["address"] for e in map(json.loads, open(sys.argv[1])) if e["type"] == "resource_op_end" and e["ok"])
print(" ".join(done) + (" " if done else ""))' "$1"
}
# unfinished EVENTS: operations that started and never ended.
unfinished() {
  python3 -I -c '
import json, sys
open_ops = set()
for e in map(json.loads, open(sys.argv[1])):
    if e["type"] == "resource_op_start": open_ops.add(e["address"])
    if e["type"] == "resource_op_end": open_ops.discard(e["address"])
print(" ".join(sorted(open_ops)))' "$1"
}
# check_api EVENTS: the events, then the result, validate against schemas/api;
# exactly one run_end and one result (the command's end has one owner).
check_api() {
  cat "$1" "$1.out" | python3 -I "$ROOT/scripts/lib/api_check.py" "$SCHEMAS" --result-last || fail "output of $1 breaks schemas/api"
  [[ "$(grep -c '"type":"run_end"' "$1")" == 1 ]] || fail "$1 has $(grep -c '"type":"run_end"' "$1") run_end events"
  [[ "$(grep -c '"schema":"dam.result/v1"' "$1.out")" == 1 ]] || fail "$1.out has $(grep -c '"schema":"dam.result/v1"' "$1.out") results"
}
# result_field EVENTS EXPR: a Python expression over the result `r`.
result_field() { python3 -I -c 'import json,sys; r=json.loads(open(sys.argv[2]).read().strip().splitlines()[-1]); print(eval(sys.argv[1]))' "$2" "$1.out"; }

W="$TMP/w"
mkdir -p "$W"
cd "$W"
chain stack.dcf slow
DB="$W/.dam/state.db"

echo "==> 1. SIGINT mid-apply: the running operation finishes, nothing new starts, the lock is released"
start_dam "$TMP/e1" apply stack.dcf
wait_for '"type":"resource_op_end".*"address":"a"' "$TMP/e1"
kill -INT "$DPID"
finish "$DPID"
[[ "$rc" == 130 ]] || { cat "$TMP/e1.err" >&2; fail "SIGINT: exit $rc, want 130"; }
check_api "$TMP/e1"
grep -q '"type":"run_interrupted","signal":"SIGINT","stage":"stopping"' "$TMP/e1" || fail "no run_interrupted event"
[[ "$(result_field "$TMP/e1" 'r["ok"], r["exit_code"], r["interrupted"]')" == "(False, 130, {'signal': 'SIGINT', 'forced': False})" ]] || fail "the result does not say it was interrupted: $(cat "$TMP/e1.out")"
grep -q 'apply interrupted by SIGINT' "$TMP/e1.err" || fail "no clear message: $(cat "$TMP/e1.err")"
[[ -z "$(unfinished "$TMP/e1")" ]] || fail "operations left running: $(unfinished "$TMP/e1")"
[[ "$(lock_rows "$DB")" == 0 ]] || fail "the lock was left behind"
applied="$(ended_ok "$TMP/e1")"
[[ "$(state_addrs stack.dcf)" == "$applied" ]] || fail "state ($(state_addrs stack.dcf)) is not what was applied ($applied)"
n_applied="$(wc -w <<<"$applied" | tr -d ' ')"
[[ "$n_applied" -ge 1 && "$n_applied" -lt 4 ]] || fail "applied $n_applied of 4"
expect_ok "Plan: $((4 - n_applied)) create, 0 update, 0 drift, 0 destroy, $n_applied unchanged" "$DAM" plan stack.dcf
expect_ok 'created' "$DAM" apply --yes stack.dcf
expect_ok '0 create, 0 update, 0 drift, 0 destroy, 4 unchanged' "$DAM" plan stack.dcf

echo "==> 2. a second SIGINT stops at once; SIGTERM with DAM_INTERRUPT_GRACE=0 exits 143"
rm -rf .dam
start_dam "$TMP/e2" apply stack.dcf
wait_for '"type":"resource_op_start".*"address":"b"' "$TMP/e2"
kill -INT "$DPID"
wait_for '"type":"run_interrupted"' "$TMP/e2"
kill -INT "$DPID"
finish "$DPID"
[[ "$rc" == 130 ]] || fail "second SIGINT: exit $rc, want 130"
check_api "$TMP/e2"
grep -q '"stage":"forced"' "$TMP/e2" || fail "no forced run_interrupted event"
[[ "$(result_field "$TMP/e2" 'r["interrupted"]["forced"]')" == True ]] || fail "the result does not say forced"
[[ "$(lock_rows "$DB")" == 0 ]] || fail "a forced stop left the lock behind"
[[ "$(state_addrs stack.dcf)" == "a " ]] || fail "after a forced stop in b, state is '$(state_addrs stack.dcf)', want 'a '"
rm -rf .dam
export DAM_INTERRUPT_GRACE=0
start_dam "$TMP/e2t" apply stack.dcf
unset DAM_INTERRUPT_GRACE
wait_for '"type":"resource_op_start".*"address":"a"' "$TMP/e2t"
kill -TERM "$DPID"
finish "$DPID"
[[ "$rc" == 143 ]] || fail "SIGTERM: exit $rc, want 143"
check_api "$TMP/e2t"
[[ "$(result_field "$TMP/e2t" 'r["interrupted"]')" == "{'signal': 'SIGTERM', 'forced': True}" ]] || fail "SIGTERM result: $(cat "$TMP/e2t.out")"
[[ "$(lock_rows "$DB")" == 0 ]] || fail "SIGTERM left the lock behind"

echo "==> 3. SIGINT mid-destroy: what was deleted is gone from state, the rest stays"
rm -rf .dam
expect_ok 'created 4' "$DAM" apply --yes stack.dcf
start_dam "$TMP/e3" destroy stack.dcf
wait_for '"type":"resource_op_end".*"address":"d"' "$TMP/e3"
kill -INT "$DPID"
finish "$DPID"
[[ "$rc" == 130 ]] || fail "SIGINT during destroy: exit $rc"
check_api "$TMP/e3"
grep -q 'destroy interrupted by SIGINT' "$TMP/e3.err" || fail "no destroy message: $(cat "$TMP/e3.err")"
[[ "$(lock_rows "$DB")" == 0 ]] || fail "destroy left the lock behind"
deleted="$(ended_ok "$TMP/e3")"
left="$(state_addrs stack.dcf)"
for a in $deleted; do [[ " $left" != *" $a "* ]] || fail "$a was deleted but is still in state"; done
[[ "$(($(wc -w <<<"$deleted") + $(wc -w <<<"$left")))" == 4 ]] || fail "deleted '$deleted' + left '$left' is not the 4 resources"
out="$("$DAM" destroy --yes stack.dcf 2>&1)" || { echo "$out" >&2; fail "the S3 destroy after a forced stop failed"; }

echo "==> 4. SIGKILL leaves the lock; the next run on this host takes it over"
rm -rf .dam
start_dam "$TMP/e4" apply stack.dcf
wait_for '"type":"resource_op_start".*"address":"b"' "$TMP/e4"
kill -KILL "$DPID"
finish "$DPID"
[[ "$rc" == 137 ]] || fail "SIGKILL: exit $rc"
[[ "$(lock_rows "$DB")" == 1 ]] || fail "no lock left after SIGKILL"
[[ "$(lock_field "$DB" pid)" == "$DPID" && -n "$(lock_field "$DB" host)" && -n "$(lock_field "$DB" token)" ]] || fail "the lock does not name its owner"
[[ "$(lock_field "$DB" 'lease_until > acquired_at')" == 1 ]] || fail "the lock has no lease"
expect_ok "took over the state lock of dam-pid-$DPID on host .* process $DPID on this host is no longer running" "$DAM" apply --yes stack.dcf
expect_ok '0 create, 0 update, 0 drift, 0 destroy, 4 unchanged' "$DAM" plan stack.dcf
[[ "$(lock_rows "$DB")" == 0 ]] || fail "the lock was not released after the takeover run"
# A live run's lock is never taken.
start_dam "$TMP/e4l" destroy stack.dcf
wait_for '"type":"resource_op_start"' "$TMP/e4l"
expect_fail "state is locked by another dam process: dam-pid-$DPID .*is still running on this host" "$DAM" apply --yes stack.dcf
finish "$DPID"
[[ "$rc" == 0 ]] || fail "the destroy holding the lock failed ($rc)"
# Two runs at once on a dead lock: one takes it, the other is refused.
start_dam "$TMP/e4k" apply stack.dcf
wait_for '"type":"resource_op_start"' "$TMP/e4k"
kill -KILL "$DPID"
finish "$DPID"
("$DAM" apply --yes stack.dcf >"$TMP/r1" 2>&1; echo "rc=$?" >>"$TMP/r1") &
R1=$!
("$DAM" apply --yes stack.dcf >"$TMP/r2" 2>&1; echo "rc=$?" >>"$TMP/r2") &
R2=$!
wait "$R1" "$R2" || true
[[ "$(cat "$TMP/r1" "$TMP/r2" | grep -c 'took over the state lock')" == 1 ]] || { cat "$TMP/r1" "$TMP/r2" >&2; fail "not exactly one takeover"; }
[[ "$(cat "$TMP/r1" "$TMP/r2" | grep -c '^rc=0$')" == 1 ]] || { cat "$TMP/r1" "$TMP/r2" >&2; fail "not exactly one run succeeded"; }
grep -q 'state is locked by another dam process' "$TMP/r1" "$TMP/r2" || fail "the loser was not told the state is locked"
expect_ok '0 create, 0 update, 0 drift, 0 destroy, 4 unchanged' "$DAM" plan stack.dcf

echo "==> 5. another host's lock on a local state file needs force-unlock, as an ownerless one does"
sql() { python3 -I -c 'import sqlite3,sys; c=sqlite3.connect(sys.argv[1]); c.execute(sys.argv[2]); c.commit()' "$DB" "$1"; }
now="$(python3 -c 'import time; print(int(time.time()))')"
sql "INSERT INTO state_lock (id, holder, acquired_at, host, boot, pidns, pid, started, token, lease_until) VALUES (1, 'dam-pid-77', $((now - 600)), 'elsewhere', 'x', '', 77, '1', 'far-token', $((now + 600)))"
expect_fail 'locked by another dam process: dam-pid-77 on host elsewhere .*its lease runs until .*does not take over another host.s lock on a local state file.*force-unlock' "$DAM" apply --yes stack.dcf
# Its lease is by that host's clock, which this one cannot judge.
sql "UPDATE state_lock SET lease_until = $((now - 1))"
expect_fail 'locked by another dam process: dam-pid-77 on host elsewhere .*its lease expired at .*another host, whose clock .*force-unlock' "$DAM" apply --yes stack.dcf
sql "DELETE FROM state_lock"
sql "INSERT INTO state_lock (id, holder, acquired_at) VALUES (1, 'dam-pid-4242', 1)"
expect_fail 'locked by another dam process: dam-pid-4242 since 1970-01-01.*force-unlock' "$DAM" apply --yes stack.dcf
expect_ok 'force-unlocked state' "$DAM" state force-unlock stack.dcf
expect_ok '0 create' "$DAM" plan stack.dcf
# The heartbeat renews the lease (every sixth of it) while a run lasts.
cat >long.dcf <<'EOF'
name = long
resources {
  z { kind = local.exec, create_cmd = ["sh", "-c", "sleep 9; echo z"] }
}
EOF
export DAM_LOCK_LEASE=20
start_dam "$TMP/e5" apply long.dcf --state "$W/long.db"
unset DAM_LOCK_LEASE
wait_for '"type":"resource_op_start"' "$TMP/e5"
first_lease="$(lock_field "$W/long.db" lease_until)"
sleep 7
[[ "$(lock_field "$W/long.db" lease_until)" -gt "$first_lease" ]] || fail "the lease was not renewed during a long apply"
finish "$DPID"
[[ "$rc" == 0 ]] || fail "the long apply failed ($rc)"

echo "==> 6. S3: the lock object, after SIGINT and SIGKILL, for two runs at once and from another host"
start_mock P_S3 s3
export AWS_ACCESS_KEY_ID=AKIATEST AWS_SECRET_ACCESS_KEY=SECRETTEST
S3W="$TMP/s3"
mkdir -p "$S3W"
cd "$S3W"
chain stack.dcf slow-s3 "state {
  driver = s3
  bucket = st
  key = slow/state.db
  endpoint = \"http://127.0.0.1:$P_S3\"
}"
LOCK_URL="http://127.0.0.1:$P_S3/st/slow/state.db.lock"
has_lock() { curl -sS -f -o /dev/null "http://127.0.0.1:$P_S3/_has/st/slow/state.db.lock" 2>/dev/null; }
# A plan from the remote state alone (no local copy).
fresh_plan() { rm -rf "$S3W/.dam" && "$DAM" plan stack.dcf 2>&1 | grep -E '^Plan:'; }

start_dam "$TMP/s1" apply stack.dcf
wait_for '"type":"resource_op_end".*"address":"a"' "$TMP/s1"
kill -INT "$DPID"
finish "$DPID"
[[ "$rc" == 130 ]] || fail "S3 SIGINT: exit $rc"
check_api "$TMP/s1"
if has_lock; then fail "SIGINT left the S3 lock behind"; fi
n="$(wc -w <<<"$(ended_ok "$TMP/s1")" | tr -d ' ')"
[[ "$(fresh_plan)" == "Plan: $((4 - n)) create, 0 update, 0 drift, 0 destroy, $n unchanged" ]] || fail "the remote state does not hold the $n applied: $(fresh_plan)"

start_dam "$TMP/s2" apply stack.dcf
wait_for '"type":"resource_op_end".*"ok":true' "$TMP/s2"
sleep 0.3
kill -KILL "$DPID"
finish "$DPID"
has_lock || fail "no S3 lock left after SIGKILL"
curl -sS "$LOCK_URL" | grep -q "\"pid\":$DPID" || fail "the S3 lock does not name its owner"
# Pushed after each wave: the remote holds what finished before the kill, which
# the next run (with no local copy) plans from after taking over the lock.
done_before="$(($(wc -w <<<"$(ended_ok "$TMP/s2")") + n))"
rm -rf .dam
out="$("$DAM" apply --yes stack.dcf 2>&1)" || { echo "$out" >&2; fail "the apply after SIGKILL failed"; }
grep -qE "took over the S3 state lock s3://st/slow/state.db.lock of dam-pid-$DPID on host .*no longer running" <<<"$out" || { echo "$out" >&2; fail "no S3 takeover"; }
grep -q "^Plan: $((4 - done_before)) create, 0 update, 0 drift, 0 destroy, $done_before unchanged" <<<"$out" || { echo "$out" >&2; fail "after SIGKILL the remote state lacks the finished waves"; }
if has_lock; then fail "the takeover run left the S3 lock behind"; fi
[[ "$(fresh_plan)" == "Plan: 0 create, 0 update, 0 drift, 0 destroy, 4 unchanged" ]] || fail "the takeover run did not finish: $(fresh_plan)"

# Two runs at once on a dead lock object.
start_dam "$TMP/s3k" destroy stack.dcf
wait_for '"type":"resource_op_start"' "$TMP/s3k"
kill -KILL "$DPID"
finish "$DPID"
mkdir -p "$TMP/s3b"
cp stack.dcf "$TMP/s3b/"
("$DAM" destroy --yes stack.dcf >"$TMP/q1" 2>&1; echo "rc=$?" >>"$TMP/q1") &
R1=$!
(cd "$TMP/s3b" && "$DAM" destroy --yes stack.dcf >"$TMP/q2" 2>&1; echo "rc=$?" >>"$TMP/q2") &
R2=$!
wait "$R1" "$R2" || true
[[ "$(cat "$TMP/q1" "$TMP/q2" | grep -c 'took over the S3 state lock')" == 1 ]] || { cat "$TMP/q1" "$TMP/q2" >&2; fail "not exactly one S3 takeover"; }
grep -q 'S3 remote state is locked by dam-pid-' "$TMP/q1" "$TMP/q2" || { cat "$TMP/q1" "$TMP/q2" >&2; fail "the loser was not told the S3 state is locked"; }
if has_lock; then fail "the S3 lock was left behind after the race"; fi

# Another host's lock object: its lease decides.
now="$(python3 -c 'import time; print(int(time.time()))')"
put_lock() { curl -sS -X PUT --data-binary "{\"holder\":\"dam-pid-77\",\"ts\":$((now - 600)),\"host\":\"elsewhere\",\"boot\":\"x\",\"pidns\":\"\",\"pid\":77,\"started\":\"1\",\"token\":\"far\",\"lease_until\":$1}" "$LOCK_URL" >/dev/null; }
put_lock $((now + 600))
expect_fail 'S3 remote state is locked by dam-pid-77 on host elsewhere .*its lease runs until' "$DAM" plan stack.dcf
put_lock $((now - 1))
expect_ok 'took over the S3 state lock .* of dam-pid-77 on host elsewhere .*its lease expired' "$DAM" plan stack.dcf
if has_lock; then fail "plan left the S3 lock behind"; fi
# lock-test: If-Match must refuse a stale version, as a takeover needs, and
# CompleteMultipartUpload too, as a state pushed in parts needs.
expect_ok 'stale If-Match: HTTP 412' "$DAM" state lock-test stack.dcf
expect_ok 'multipart: CompleteMultipartUpload honours If-Match' "$DAM" state lock-test stack.dcf
ctl "$P_S3" '{"complete_ignores_if_match": true}'
expect_ok 'multipart: the endpoint completed a multipart upload although its If-Match named a stale ETag; so dam pushes a state larger than DAM_S3_PART_SIZE in a single PUT' "$DAM" state lock-test stack.dcf
ctl "$P_S3" '{"complete_ignores_if_match": false}'
ctl "$P_S3" '{"ignore_if_match": true}'
expect_fail 'ignores If-Match' "$DAM" state lock-test stack.dcf
ctl "$P_S3" '{"ignore_if_match": false}'

echo "==> 7. S3: a run that lost its lock stops and pushes nothing; takeovers need If-Match and go by the endpoint's clock"
# remote_lock_rows URL: the state_lock rows in the (unencrypted) remote state at URL.
remote_lock_rows() {
  curl -sS "$1" | python3 -I -c '
import base64, os, sqlite3, sys, tempfile
raw = base64.b64decode(sys.stdin.buffer.read())
fd, path = tempfile.mkstemp()
os.write(fd, raw)
os.close(fd)
print(sqlite3.connect(path).execute("select count(*) from state_lock").fetchone()[0])
os.remove(path)'
}
# A holder stopped (SIGSTOP) past its lease; meanwhile another host takes the
# lock over and pushes. Resumed, the holder starts nothing and pushes nothing.
SW="$TMP/stall"
mkdir -p "$SW"
cd "$SW"
chain stack.dcf stall "state {
  driver = s3
  bucket = st
  key = stall/state.db
  endpoint = \"http://127.0.0.1:$P_S3\"
}"
STALL_LOCK="http://127.0.0.1:$P_S3/st/stall/state.db.lock"
STALL_STATE="http://127.0.0.1:$P_S3/st/stall/state.db"
export DAM_LOCK_LEASE=20
start_dam "$TMP/h1" apply stack.dcf
unset DAM_LOCK_LEASE
wait_for '"type":"resource_op_start".*"address":"b"' "$TMP/h1"
kill -STOP "$DPID"
sleep 21
now="$(python3 -c 'import time; print(int(time.time()))')"
curl -sS -X PUT --data-binary "{\"holder\":\"dam-pid-88\",\"ts\":$now,\"host\":\"taker\",\"boot\":\"y\",\"pidns\":\"\",\"pid\":88,\"started\":\"1\",\"token\":\"taker\",\"lease_until\":$((now + 600))}" "$STALL_LOCK" >/dev/null
curl -sS -X PUT --data-binary 'taker-state' "$STALL_STATE" >/dev/null
kill -CONT "$DPID"
finish "$DPID"
[[ "$rc" == 1 ]] || { cat "$TMP/h1.err" >&2; fail "the stalled run exited $rc, want 1"; }
check_api "$TMP/h1"
grep -qE 'could not renew its state lock in time|no longer this run' "$TMP/h1.err" || { cat "$TMP/h1.err" >&2; fail "the stalled run did not say it lost its lock"; }
if grep -qE '"type":"resource_op_start".*"address":"(c|d)"' "$TMP/h1"; then fail "the stalled run started an operation after it lost its lock"; fi
[[ "$(curl -sS "$STALL_STATE")" == taker-state ]] || fail "the stalled run overwrote the newer state"
curl -sS "$STALL_LOCK" | grep -q '"token":"taker"' || fail "the stalled run touched the new owner's lock"

# Takeover on an endpoint that ignores If-Match: refused; the probe object is gone.
cd "$S3W"
now="$(python3 -c 'import time; print(int(time.time()))')"
put_lock $((now - 1))
ctl "$P_S3" '{"ignore_if_match": true}'
expect_fail 'its lease expired .*but the endpoint ignores If-Match' "$DAM" plan stack.dcf
ctl "$P_S3" '{"ignore_if_match": false}'
if curl -sS "http://127.0.0.1:$P_S3/_keys" | grep -q 'probe'; then fail "the If-Match probe object was left behind"; fi
expect_ok 'took over the S3 state lock .*its lease expired' "$DAM" plan stack.dcf
# Leases go by the endpoint's clock (its Date header), not this host's.
put_lock $((now + 600))
ctl "$P_S3" '{"date_offset": 1200}'
expect_ok 'took over the S3 state lock .* of dam-pid-77 on host elsewhere .*its lease expired' "$DAM" plan stack.dcf
put_lock $((now - 1))
ctl "$P_S3" '{"date_offset": -1200}'
expect_fail 'S3 remote state is locked by dam-pid-77 on host elsewhere .*its lease runs until' "$DAM" plan stack.dcf
ctl "$P_S3" '{"date_offset": 0}'
curl -sS -X DELETE "$LOCK_URL" >/dev/null

# A forced stop pushes a state without the run's lock row, and drops the lock.
out="$("$DAM" apply --yes stack.dcf 2>&1)" || { echo "$out" >&2; fail "the S3 apply failed"; }
[[ "$(remote_lock_rows "http://127.0.0.1:$P_S3/st/slow/state.db")" == 0 ]] || fail "the pushed state carries a lock row"
start_dam "$TMP/h3" destroy stack.dcf
wait_for '"type":"resource_op_end".*"ok":true' "$TMP/h3"
kill -INT "$DPID"
wait_for '"type":"run_interrupted"' "$TMP/h3"
kill -INT "$DPID"
finish "$DPID"
[[ "$rc" == 130 ]] || fail "forced S3 destroy: exit $rc"
check_api "$TMP/h3"
if has_lock; then fail "a forced stop left the S3 lock behind"; fi
[[ "$(remote_lock_rows "http://127.0.0.1:$P_S3/st/slow/state.db")" == 0 ]] || fail "the pushed state carries a lock row"
out="$("$DAM" destroy --yes stack.dcf 2>&1)" || { echo "$out" >&2; fail "the S3 destroy after a forced stop failed"; }
[[ "$(remote_lock_rows "http://127.0.0.1:$P_S3/st/slow/state.db")" == 0 ]] || fail "the pushed state carries a lock row"

# A dead owner's lock on this host: on an endpoint that ignores If-Match it is
# not taken over either (two runs here could both win); when the If-Match probe
# cannot be written, it is, after a settle and a second read, with a warning;
# another host's lock never is then.
start_dam "$TMP/h4" apply stack.dcf
wait_for '"type":"resource_op_start"' "$TMP/h4"
kill -KILL "$DPID"
finish "$DPID"
ctl "$P_S3" '{"ignore_if_match": true}'
expect_fail 'no longer running, but the endpoint ignores If-Match' "$DAM" plan stack.dcf
ctl "$P_S3" '{"ignore_if_match": false, "deny_probe": true}'
out="$("$DAM" plan stack.dcf 2>&1)" || { echo "$out" >&2; fail "a dead owner's lock was not taken over without the probe"; }
if ! grep -q 'If-Match support is unverified' <<<"$out" || ! grep -q 'took over the S3 state lock .*no longer running' <<<"$out"; then
  echo "$out" >&2
  fail "no unverified-takeover warning"
fi
now="$(python3 -c 'import time; print(int(time.time()))')"
put_lock $((now - 1))
expect_fail 'its lease expired .*did not take the probe object .*HTTP 403' "$DAM" plan stack.dcf
ctl "$P_S3" '{"deny_probe": false}'
curl -sS -X DELETE "$LOCK_URL" >/dev/null
# Another host's lease needs the endpoint's clock: no Date header, no takeover.
now="$(python3 -c 'import time; print(int(time.time()))')"
put_lock $((now - 1))
ctl "$P_S3" '{"no_date": true}'
expect_fail 'its lease expired .* by this host.s clock, but the endpoint sends no Date header' "$DAM" plan stack.dcf
ctl "$P_S3" '{"no_date": false}'
curl -sS -X DELETE "$LOCK_URL" >/dev/null
# lock-test covers the conditional DELETE that releases the lock.
expect_ok 'conditional DELETE with a stale If-Match: HTTP 412' "$DAM" state lock-test stack.dcf
# An endpoint that rejects conditional requests: a clear error, and an opt-out.
ctl "$P_S3" '{"reject_conditional": 501}'
expect_fail 'rejected a conditional PUT \(If-None-Match\) \(HTTP 501\).*DAM_S3_CONDITIONAL=off' "$DAM" plan stack.dcf
expect_fail 'rejected a conditional' "$DAM" state lock-test stack.dcf
if has_lock; then fail "a rejected lock create left a lock"; fi
out="$(DAM_S3_CONDITIONAL=off "$DAM" destroy --yes stack.dcf 2>&1)" || { echo "$out" >&2; fail "DAM_S3_CONDITIONAL=off: the destroy failed"; }
grep -q 'warning: DAM_S3_CONDITIONAL=off: dam sends no If-Match' <<<"$out" || { echo "$out" >&2; fail "DAM_S3_CONDITIONAL=off ran without a warning"; }
if has_lock; then fail "DAM_S3_CONDITIONAL=off left the lock behind"; fi
now="$(python3 -c 'import time; print(int(time.time()))')"
put_lock $((now - 1))
expect_fail 'with DAM_S3_CONDITIONAL=off dam takes over no lock by its lease' env DAM_S3_CONDITIONAL=off "$DAM" plan stack.dcf
ctl "$P_S3" '{"reject_conditional": 0}'
curl -sS -X DELETE "$LOCK_URL" >/dev/null

# s3stack DIR KEY: a one-resource stack on the mock in DIR/stack.dcf (its
# state is about 100 KB).
s3stack() {
  mkdir -p "$1"
  cat >"$1/stack.dcf" <<EOF2
name = $(basename "$1")
state {
  driver = s3
  bucket = st
  key = $2
  endpoint = "http://127.0.0.1:$P_S3"
}
resources {
  s { kind = local.exec, create_cmd = ["sh", "-c", "echo s"] }
}
EOF2
}
# A holder whose upload is slow and whose renewals fail: its upload is cut off
# at its fence, before another run can take the lock over, so it never lands
# after the taker has pulled. (Uploading about 100 KB at 4 KB/s takes 25 s; the fence
# of a 20 s lease passes within 15 s, the lease within 20.)
FN="$TMP/fenced"
s3stack "$FN" fenced/state.db
FN_STATE="http://127.0.0.1:$P_S3/st/fenced/state.db"
ctl "$P_S3" '{"upload_rate": 4000}'
: >"$TMP/f1"
(cd "$FN" && DAM_LOCK_LEASE=20 exec "$DAM" apply --yes stack.dcf --output json --events-file "$TMP/f1" >"$TMP/f1.out" 2>"$TMP/f1.err") &
DPID=$!
wait_for '"type":"resource_op_end"' "$TMP/f1"
ctl "$P_S3" '{"fail_lock_key": "AKIATEST"}'
t0=$SECONDS
sleep 21
now="$(python3 -c 'import time; print(int(time.time()))')"
curl -sS -X PUT --data-binary "{\"holder\":\"dam-pid-88\",\"ts\":$now,\"host\":\"taker\",\"boot\":\"y\",\"pidns\":\"\",\"pid\":88,\"started\":\"1\",\"token\":\"taker\",\"lease_until\":$((now + 600))}" "http://127.0.0.1:$P_S3/st/fenced/state.db.lock" >/dev/null
pulled="$(curl -sS -o /dev/null -w '%{http_code}' "$FN_STATE")"
sleep $((40 - (SECONDS - t0)))
finish "$DPID"
ctl "$P_S3" '{"upload_rate": 0, "fail_lock_key": ""}'
[[ "$rc" == 1 ]] || { cat "$TMP/f1.err" >&2; fail "the fenced holder exited $rc, want 1"; }
[[ "$pulled" == 404 && "$(curl -sS -o /dev/null -w '%{http_code}' "$FN_STATE")" == 404 ]] || fail "the fenced holder's upload landed after the takeover"
curl -sS -X DELETE "http://127.0.0.1:$P_S3/st/fenced/state.db.lock" >/dev/null

# A large state over a slow link with a healthy lease: it goes up in parts (32
# KB here), each ended by the fence, while the lock is renewed between them, so
# an upload longer than the fence (about 17 s at 6 KB/s) still lands.
LG="$TMP/large"
s3stack "$LG" large/state.db
ctl "$P_S3" '{"upload_rate": 6000}'
before="$(curl -sS "http://127.0.0.1:$P_S3/_multipart" | python3 -I -c 'import json,sys; print(json.load(sys.stdin)["completed"])')"
out="$(cd "$LG" && DAM_LOCK_LEASE=20 DAM_S3_PART_SIZE=32768 DAM_S3_PART_SIZE_UNSAFE=1 "$DAM" apply --yes stack.dcf 2>&1)" || { echo "$out" >&2; fail "an apply with a slow multipart upload failed"; }
ctl "$P_S3" '{"upload_rate": 0}'
if grep -qiE 'lock|renew' <<<"$out"; then echo "$out" >&2; fail "an apply with slow state uploads had lock trouble"; fi
curl -sS "http://127.0.0.1:$P_S3/_multipart" | python3 -I -c '
import json, sys
m = json.load(sys.stdin)
sys.exit(0 if m["completed"] >= int(sys.argv[1]) + 2 and m["open"] == 0 else 1)' "$before" || fail "the large state did not go up in parts: $(curl -sS "http://127.0.0.1:$P_S3/_multipart")"
[[ "$(cd "$LG" && rm -rf .dam && "$DAM" plan stack.dcf 2>&1 | grep -E '^Plan:')" == "Plan: 0 create, 0 update, 0 drift, 0 destroy, 1 unchanged" ]] || fail "the multipart upload did not land"

# Parts: at least 5 MiB unless DAM_S3_PART_SIZE_UNSAFE=1 (so this 100 KB state
# goes up in one PUT); an S3 error that is not about conditions does not
# suggest DAM_S3_CONDITIONAL=off; and on an endpoint whose
# CompleteMultipartUpload ignores If-Match, a large state goes up in one PUT.
mp_completed() { curl -sS "http://127.0.0.1:$P_S3/_multipart" | python3 -I -c 'import json,sys; print(json.load(sys.stdin)["completed"])'; }
s3stack "$TMP/parts" parts/state.db
before="$(mp_completed)"
out="$(cd "$TMP/parts" && DAM_S3_PART_SIZE=32768 "$DAM" apply --yes stack.dcf 2>&1)" || { echo "$out" >&2; fail "an apply with a small DAM_S3_PART_SIZE failed"; }
grep -q 'warning: DAM_S3_PART_SIZE=32768 is below 5242880 bytes' <<<"$out" || { echo "$out" >&2; fail "no warning for a part size below 5 MiB"; }
[[ "$(mp_completed)" == "$before" ]] || fail "a part size below 5 MiB was used"
ctl "$P_S3" '{"min_part_size": 65536}'
s3stack "$TMP/small" small/state.db
out="$(cd "$TMP/small" && DAM_S3_PART_SIZE=32768 DAM_S3_PART_SIZE_UNSAFE=1 "$DAM" apply --yes stack.dcf 2>&1)" && { echo "$out" >&2; fail "parts the endpoint refused were pushed"; }
ctl "$P_S3" '{"min_part_size": 0}'
grep -q 'cannot push the state to s3://st/small/state.db: HTTP 400 (EntityTooSmall: ' <<<"$out" || { echo "$out" >&2; fail "no EntityTooSmall error"; }
if grep -q 'DAM_S3_CONDITIONAL' <<<"$out"; then echo "$out" >&2; fail "EntityTooSmall suggested DAM_S3_CONDITIONAL=off"; fi
curl -sS -X DELETE "http://127.0.0.1:$P_S3/st/small/state.db.lock" >/dev/null
ctl "$P_S3" '{"complete_ignores_if_match": true}'
s3stack "$TMP/mpno" mpno/state.db
out="$(cd "$TMP/mpno" && DAM_S3_PART_SIZE=32768 DAM_S3_PART_SIZE_UNSAFE=1 "$DAM" apply --yes stack.dcf 2>&1)" || { echo "$out" >&2; fail "an apply on an endpoint whose completions ignore If-Match failed"; }
ctl "$P_S3" '{"complete_ignores_if_match": false}'
[[ "$(grep -c 'completed a multipart upload although its If-Match named a stale ETag; so dam does not rely on a conditional multipart upload there, and pushes the state' <<<"$out")" == 1 ]] || { echo "$out" >&2; fail "no single warning about completions that ignore If-Match"; }
[[ "$(cd "$TMP/mpno" && rm -rf .dam && "$DAM" plan stack.dcf 2>&1 | grep -E '^Plan:')" == "Plan: 0 create, 0 update, 0 drift, 0 destroy, 1 unchanged" ]] || fail "the single-PUT fallback did not land"

# A holder's last state write that S3 commits after the holder gave up on it
# (it had the whole request): a run that takes the expired lock over waits
# first, so it plans on that write (late_holder S: committed S seconds after
# it arrived). late1 is the state with a, late2 with a and b.
LT="$TMP/late"
LATE_URL="http://127.0.0.1:$P_S3/st/late/state.db"
mkdir -p "$LT"
late_stack() {
  {
    printf 'name = late\nstate {\n  driver = s3\n  bucket = st\n  key = late/state.db\n  endpoint = "http://127.0.0.1:%s"\n}\n' "$P_S3"
    printf 'data {\n  x { kind = local.exec, cmd = "%s" }\n}\n' "$1"
    printf 'resources {\n  a { kind = local.exec, create_cmd = ["sh", "-c", "echo a"] }\n'
    if [[ "$2" == ab ]]; then printf '  b { kind = local.exec, create_cmd = ["sh", "-c", "echo b"] }\n'; fi
    printf '}\n'
  } >"$LT/stack.dcf"
}
late_stack 'echo x' a
(cd "$LT" && "$DAM" apply --yes stack.dcf >/dev/null 2>&1) || fail "late: the first apply failed"
curl -sS -o "$TMP/late1" "$LATE_URL"
late_stack 'echo x' ab
(cd "$LT" && "$DAM" apply --yes stack.dcf >/dev/null 2>&1) || fail "late: the second apply failed"
curl -sS -o "$TMP/late2" "$LATE_URL"
late_holder() {
  curl -sS -X PUT --data-binary @"$TMP/late1" "$LATE_URL" >/dev/null
  local now etag
  now="$(python3 -c 'import time; print(int(time.time()))')"
  curl -sS -X PUT --data-binary "{\"holder\":\"dam-pid-66\",\"ts\":$((now - 600)),\"host\":\"elsewhere\",\"boot\":\"x\",\"pidns\":\"\",\"pid\":66,\"started\":\"1\",\"token\":\"late\",\"lease_until\":$((now - 1))}" "$LATE_URL.lock" >/dev/null
  etag="$(curl -sS -D - -o /dev/null "$LATE_URL" | tr -d '\r' | awk 'tolower($1) == "etag:" { print $2 }')"
  ctl "$P_S3" "{\"commit_delay\": $1}"
  curl -sS -m 1 -X PUT -H "If-Match: $etag" --data-binary @"$TMP/late2" "$LATE_URL" >/dev/null 2>&1 || true
  ctl "$P_S3" '{"commit_delay": 0}'
}
late_holder 5
(cd "$LT" && rm -rf .dam && DAM_LOCK_LEASE=20 "$DAM" apply --yes stack.dcf --output json --events-file "$TMP/l1" >"$TMP/l1.out" 2>"$TMP/l1.err") || { cat "$TMP/l1.err" >&2; fail "late: the taker failed"; }
grep -q 'waiting 15s for a state write it may still have in flight' "$TMP/l1.err" || { cat "$TMP/l1.err" >&2; fail "late: the taker did not wait"; }
if grep -q '"type":"resource_op_start"' "$TMP/l1"; then cat "$TMP/l1.err" >&2; fail "late: the taker planned on the state from before the holder's last write"; fi
# Committed after the taker pulled (it waits 15 s, then reads data for 4 s):
# the taker starts no operation on the copy it pulled.
late_stack 'sleep 4; echo x' ab
late_holder 18
(cd "$LT" && rm -rf .dam && DAM_LOCK_LEASE=20 "$DAM" apply --yes stack.dcf --output json --events-file "$TMP/l2" >"$TMP/l2.out" 2>"$TMP/l2.err") && fail "late: a taker whose pulled state was overwritten went on"
grep -q 'was changed by something other than this run while it held the lock' "$TMP/l2.err" || { cat "$TMP/l2.err" >&2; fail "late: no error for a state written after the pull"; }
if grep -q '"type":"resource_op_start"' "$TMP/l2"; then cat "$TMP/l2.err" >&2; fail "late: the taker started an operation on the state it pulled before the late write"; fi
cmp -s <(curl -sS "$LATE_URL") "$TMP/late2" || fail "late: the holder's late write was overwritten"
if curl -sS -f -o /dev/null "http://127.0.0.1:$P_S3/_has/st/late/state.db.lock" 2>/dev/null; then fail "late: the stopped taker left its lock"; fi
# A holder on this host that died (SIGKILL) with a state write S3 had fully
# received: the next run waits a few seconds before it takes the dead
# holder's lock over and pulls, so it plans on that write.
late_stack 'sleep 30; echo x' a
curl -sS -X PUT --data-binary @"$TMP/late1" "$LATE_URL" >/dev/null
(cd "$LT" && rm -rf .dam && exec "$DAM" apply --yes stack.dcf >/dev/null 2>&1) &
DPID=$!
for _ in $(seq 1 200); do curl -sS -f -o /dev/null "http://127.0.0.1:$P_S3/_has/st/late/state.db.lock" 2>/dev/null && break; sleep 0.05; done
kill -KILL "$DPID"
finish "$DPID"
etag="$(curl -sS -D - -o /dev/null "$LATE_URL" | tr -d '\r' | awk 'tolower($1) == "etag:" { print $2 }')"
ctl "$P_S3" '{"commit_delay": 3}'
curl -sS -m 1 -X PUT -H "If-Match: $etag" --data-binary @"$TMP/late2" "$LATE_URL" >/dev/null 2>&1 || true
ctl "$P_S3" '{"commit_delay": 0}'
late_stack 'echo x' ab
(cd "$LT" && rm -rf .dam && "$DAM" apply --yes stack.dcf --output json --events-file "$TMP/l3" >"$TMP/l3.out" 2>"$TMP/l3.err") || { cat "$TMP/l3.err" >&2; fail "late: the run after a dead holder failed"; }
grep -q "dam-pid-$DPID .*no longer running; waiting 5s for a state write it may have left in flight" "$TMP/l3.err" || { cat "$TMP/l3.err" >&2; fail "late: no wait before taking over a dead holder's lock"; }
if grep -q '"type":"resource_op_start"' "$TMP/l3"; then cat "$TMP/l3.err" >&2; fail "late: the run planned on the state from before the dead holder's last write"; fi

# A holder killed in the middle of a slow state upload: its state writes reset
# on close, so the kernel does not deliver the rest of the body after it died
# (it would land well after the next run took the lock over and pulled).
s3stack "$TMP/killed" killed/state.db
ctl "$P_S3" '{"upload_rate": 4000}'
: >"$TMP/k1"
(cd "$TMP/killed" && DAM_LOCK_LEASE=50 exec "$DAM" apply --yes stack.dcf --output json --events-file "$TMP/k1" >/dev/null 2>&1) &
DPID=$!
wait_for '"type":"resource_op_end"' "$TMP/k1"
sleep 3
kill -KILL "$DPID"
finish "$DPID"
t0=$SECONDS
out="$(cd "$TMP/killed" && rm -rf .dam && "$DAM" plan stack.dcf 2>&1)" || { echo "$out" >&2; fail "the plan after a holder killed mid-upload failed"; }
grep -q '^Plan: 1 create' <<<"$out" || { echo "$out" >&2; fail "the plan after a holder killed mid-upload did not start from no state"; }
sleep $((30 - (SECONDS - t0)))
ctl "$P_S3" '{"upload_rate": 0}'
[[ "$(curl -sS -o /dev/null -w '%{http_code}' "http://127.0.0.1:$P_S3/st/killed/state.db")" == 404 ]] || fail "a killed holder's state upload landed after it died"

# A state that cannot be sent before the lease fence (a single PUT, as the
# endpoint's CompleteMultipartUpload ignores If-Match) fails with why, the
# rate it reached and a lease to set; that lease then works.
s3stack "$TMP/fence" fence/state.db
ctl "$P_S3" '{"upload_rate": 6000, "complete_ignores_if_match": true}'
out="$(cd "$TMP/fence" && DAM_LOCK_LEASE=20 DAM_S3_PART_SIZE=32768 DAM_S3_PART_SIZE_UNSAFE=1 "$DAM" apply --yes stack.dcf 2>&1)" && { echo "$out" >&2; fail "a push longer than the fence succeeded"; }
grep -q 'the state upload (.*) could not be sent before the lease fence: it had [0-9]*s, .*(DAM_LOCK_LEASE=20); at the .*/s it reached, it needs about [0-9]*s, so set DAM_LOCK_LEASE=[0-9]* or more, or use an endpoint that passes the multipart check of `dam state lock-test`' <<<"$out" || { echo "$out" >&2; fail "no fence error with a lease to set"; }
want="$(grep -o 'set DAM_LOCK_LEASE=[0-9]*' <<<"$out" | head -n 1 | cut -d= -f2)"
curl -sS -X DELETE "http://127.0.0.1:$P_S3/st/fence/state.db.lock" >/dev/null
out="$(cd "$TMP/fence" && DAM_LOCK_LEASE="$want" DAM_S3_PART_SIZE=32768 DAM_S3_PART_SIZE_UNSAFE=1 "$DAM" apply --yes stack.dcf 2>&1)" || { echo "$out" >&2; fail "the suggested DAM_LOCK_LEASE=$want did not let the push finish"; }
ctl "$P_S3" '{"upload_rate": 0, "complete_ignores_if_match": false}'

# The check before each wave rides out transient errors (backing off), and
# stops only when it reaches the lease fence without an answer.
mkdir -p "$TMP/heads"
chain "$TMP/heads/stack.dcf" heads "state {
  driver = s3
  bucket = st
  key = heads/state.db
  endpoint = \"http://127.0.0.1:$P_S3\"
}"
ctl "$P_S3" '{"fail_head": 5}'
out="$(cd "$TMP/heads" && "$DAM" apply --yes stack.dcf 2>&1)" || { echo "$out" >&2; fail "transient HEAD errors stopped a run"; }
ctl "$P_S3" '{"fail_head": 100000}'
t0=$SECONDS
out="$(cd "$TMP/heads" && DAM_LOCK_LEASE=20 "$DAM" destroy --yes stack.dcf 2>&1)" && { echo "$out" >&2; fail "a run went on without the remote state confirmed"; }
ctl "$P_S3" '{"fail_head": 0}'
grep -q 'cannot confirm that the remote state s3://st/heads/state.db is still the copy this run has: no answer to [0-9]* tries over [0-9]*s, up to the lease fence' <<<"$out" || { echo "$out" >&2; fail "no error for a state that could not be confirmed"; }
(( SECONDS - t0 <= 25 )) || fail "the unconfirmed state check ran past the fence ($((SECONDS - t0))s)"

# A state changed while this run holds the lock by something other than a dam
# run (no takeover): the run stops at its next push, as when its lock is lost,
# and does not overwrite it.
FS="$TMP/foreign"
mkdir -p "$FS"
cd "$FS"
chain stack.dcf foreign "state {
  driver = s3
  bucket = st
  key = foreign/state.db
  endpoint = \"http://127.0.0.1:$P_S3\"
}"
start_dam "$TMP/g1" apply stack.dcf
wait_for '"type":"resource_op_start".*"address":"b"' "$TMP/g1"
curl -sS -X PUT --data-binary 'changed-by-hand' "http://127.0.0.1:$P_S3/st/foreign/state.db" >/dev/null
finish "$DPID"
[[ "$rc" == 1 ]] || { cat "$TMP/g1.err" >&2; fail "a run whose state was changed under it exited $rc, want 1"; }
grep -q 'was changed by something other than this run while it held the lock' "$TMP/g1.err" || { cat "$TMP/g1.err" >&2; fail "no error for a state changed under the run"; }
if grep -qE '"type":"resource_op_start".*"address":"(c|d)"' "$TMP/g1"; then fail "a run whose state was changed under it went on"; fi
[[ "$(curl -sS "http://127.0.0.1:$P_S3/st/foreign/state.db")" == changed-by-hand ]] || fail "the run overwrote a state changed under it"
if curl -sS -f -o /dev/null "http://127.0.0.1:$P_S3/_has/st/foreign/state.db.lock" 2>/dev/null; then fail "the stopped run left its lock"; fi

# A state upload that landed but whose answer was lost: the run reads the
# state back, sees its own upload, and carries on.
DR="$TMP/dropput"
mkdir -p "$DR"
cd "$DR"
chain stack.dcf dropput "state {
  driver = s3
  bucket = st
  key = dropput/state.db
  endpoint = \"http://127.0.0.1:$P_S3\"
}"
ctl "$P_S3" '{"drop_put": 1}'
out="$("$DAM" apply --yes stack.dcf 2>&1)" || { echo "$out" >&2; fail "an apply whose first upload answer was lost failed"; }
[[ "$(rm -rf .dam && "$DAM" plan stack.dcf 2>&1 | grep -E '^Plan:')" == "Plan: 0 create, 0 update, 0 drift, 0 destroy, 4 unchanged" ]] || fail "the remote state lacks the apply after a lost upload answer"
ctl "$P_S3" '{"drop_put": 0}'

echo "==> 8. one result when the command ends as the forced stop begins; exit codes a signal did not cause"
cd "$W"
cat >race.dcf <<'EOF2'
name = race
resources {
  r { kind = local.exec, create_cmd = ["sh", "-c", "sleep 1; echo r"] }
}
EOF2
export DAM_INTERRUPT_GRACE=1
for i in 1 2 3 4; do
  rm -f "$W/race.db"
  start_dam "$TMP/f$i" apply race.dcf --state "$W/race.db"
  wait_for '"type":"resource_op_start"' "$TMP/f$i"
  kill -INT "$DPID"
  finish "$DPID"
  [[ "$rc" == 0 || "$rc" == 130 ]] || fail "race $i: exit $rc"
  check_api "$TMP/f$i"
  [[ "$(lock_rows "$W/race.db")" == 0 ]] || fail "race $i left the lock behind"
done
unset DAM_INTERRUPT_GRACE
# The signal came while the last operation ran, and that operation failed: the
# apply was not cut short, so it exits 1 (the failure), not 130.
cat >failing.dcf <<'EOF2'
name = failing
resources {
  x { kind = local.exec, create_cmd = ["sh", "-c", "sleep 1.5; exit 3"] }
}
EOF2
start_dam "$TMP/x1" apply failing.dcf --state "$W/failing.db"
wait_for '"type":"resource_op_start"' "$TMP/x1"
kill -INT "$DPID"
finish "$DPID"
[[ "$rc" == 1 ]] || { cat "$TMP/x1.err" >&2; fail "a failed apply that a signal did not cut short exited $rc, want 1"; }
check_api "$TMP/x1"
[[ "$(result_field "$TMP/x1" 'r["exit_code"], r.get("interrupted")')" == "(1, None)" ]] || fail "result: $(cat "$TMP/x1.out")"
grep -q '"type":"run_interrupted"' "$TMP/x1" || fail "no run_interrupted event"
grep -q 'apply failed' "$TMP/x1.err" || fail "no apply failure message: $(cat "$TMP/x1.err")"
# A consumer that cancels as soon as it reads run_start: dam already watches
# signals by then, so it stops gracefully (run_interrupted and a result), never
# dies of the signal; and the forced stop's result never races the command's
# own diagnostics (it crashed in about one try in fifty before).
rm -f "$W/race.db"
DAM_INTERRUPT_GRACE=0 python3 -I - "$DAM" "$W/race.db" <<'PY2' || fail "a SIGINT right after run_start was not handled"
import json, signal, subprocess, sys
for i in range(200):
    p = subprocess.Popen([sys.argv[1], "plan", "race.dcf", "--state", sys.argv[2], "--events", "jsonl"],
                         stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True)
    first = p.stdout.readline()
    assert '"type":"run_start"' in first, first
    p.send_signal(signal.SIGINT)
    rest = p.stdout.read().splitlines()
    rc = p.wait()
    if rc not in (0, 2, 130) or not rest or "exit_code" not in json.loads(rest[-1]):
        sys.exit("try %d: exit %d, output %r" % (i, rc, rest[-3:]))
PY2

echo "PASS: smoke_interrupt"
