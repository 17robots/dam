#!/usr/bin/env bash
# dam PostgreSQL remote state (--pg-url) against throwaway postgres:16 containers:
#
#   1. a password holding '@', ':', '/' and '%' (percent-encoded in the URL, as for
#      libpq) and an encoded database name connect: apply pushes the state, a plan
#      with no local copy pulls it (no changes), `dam state pull` reads it back;
#   2. the same password unencoded, a wrong password, a malformed escape and an
#      unknown sslmode fail, and no error prints the password;
#   3. sslmode against a second server that takes TLS connections only (hostssl), with
#      a certificate for "localhost" from a private CA: disable (in the URL or in
#      PGSSLMODE) is refused; no sslmode is prefer, as in libpq; prefer and require
#      connect without checking the certificate, require checks the chain once there
#      is a CA file; verify-ca checks the chain but not the host name; verify-full
#      checks both (against the CA file or the system roots); and against the first,
#      plaintext-only server, prefer (and no sslmode) falls back to plaintext while
#      require fails;
#   4. the CA file, as libpq finds it: PGSSLROOTCERT, else ~/.postgresql/root.crt;
#   5. the state lock (docs/state.md#locking): SIGINT mid-apply exits 130, pushes
#      what was applied and releases the lock; after SIGKILL the server ends the
#      session, the next run takes over the owner row it left and finds every wave
#      that finished; a live run's lock is refused; a session stuck holding the lock
#      for a run on another host is ended once that run's lease has expired, not
#      before; a run whose session the server ends (as a takeover does) starts no
#      further operation, pushes nothing and exits 1 at once; a 16 MB state pulled
#      over a slowed link (tests/slow_proxy.py) while the heartbeat runs comes
#      back whole.
#
# dam runs with HOME set to a directory of the suite's (so a ~/.postgresql/root.crt
# of your own does not count); podman keeps the real one.
#
# Needs podman and the postgres:16 image (DAM_PG_IMAGE overrides it; pulled if
# missing), and openssl for section 3. Without them it skips, unless DAM_PG_REQUIRE=1
# (CI), when it fails. Publishes the containers on free loopback ports.
#
# Usage: scripts/smoke_pg.sh [path/to/dam]
set -euo pipefail

missing() {
  if [[ "${DAM_PG_REQUIRE:-0}" == 1 ]]; then
    echo "FAIL: $1 not found (DAM_PG_REQUIRE=1)" >&2
    exit 1
  fi
  echo "skipped: $1 not found"
  exit 0
}
command -v podman >/dev/null 2>&1 || missing podman
. "$(dirname "$0")/lib/common.sh"
smoke_init pg "${1:-}"
IMG="${DAM_PG_IMAGE:-docker.io/library/postgres:16}"
CTR="dam-smoke-pg-$$-$RANDOM"
PORT="$(free_port)"
PASS='p@ss:w/rd%41-s3cret'
PASS_ENC='p%40ss%3Aw%2Frd%2541-s3cret'
DB='dam/state'
DB_ENC='dam%2Fstate'
URL="postgres://dam:$PASS_ENC@127.0.0.1:$PORT/$DB_ENC"

# wait_pg CTR PORT: until the server the image keeps (after its init scripts) takes a
# query over TCP, or 180 seconds pass. The init scripts run a temporary server on the
# Unix socket only, so a TCP connection that authenticates is the final server; with
# sslmode=prefer the same check suits the plaintext server and the TLS-only one
# (hostssl). No `podman logs | grep -q` here: under pipefail, grep exiting at the
# match makes podman logs fail with SIGPIPE whenever more lines follow.
wait_pg() {
  local deadline=$((SECONDS + 180))
  until podman exec -e PGPASSWORD="$PASS" "$1" \
    psql "host=127.0.0.1 port=5432 user=dam dbname=$DB sslmode=prefer connect_timeout=3" \
    -tAc 'SELECT 1' >/dev/null 2>&1; do
    if [[ $SECONDS -ge $deadline ]]; then
      podman logs "$1" >&2 || true
      fail "postgres in $1 did not take a query over TCP within 180s"
    fi
    sleep 0.5
  done
  wait_tcp "$2"
}

on_exit 'podman rm -f "$CTR"'
podman run -d --name "$CTR" -p "127.0.0.1:$PORT:5432" \
  -e POSTGRES_USER=dam -e POSTGRES_PASSWORD="$PASS" -e POSTGRES_DB="$DB" \
  "$IMG" >/dev/null || fail "cannot start $IMG"
wait_pg "$CTR" "$PORT"

mkdir -p "$TMP/w"
cat >"$TMP/w/infra.dcf" <<EOF
name = pg-smoke
resources {
  f {
    kind = local.file
    path = "$TMP/w/out.txt"
    content = hello
  }
}
EOF
# The HOME dam sees (section 4 points it at directories holding a root.crt).
H="$TMP/home"
mkdir -p "$H"
w() { (cd "$TMP/w" && HOME="$H" "$DAM" "$@"); }

echo "==> 1. a password with '@', ':', '/' and '%' connects, percent-encoded"
expect_ok 'applied run 1 \(created 1' w apply infra.dcf --pg-url "$URL"
rows="$(podman exec "$CTR" psql -U dam -d "$DB" -tAc "SELECT count(*) FROM dam_remote_state WHERE stack_key = 'pg-smoke'")"
[[ "$rows" == 1 ]] || fail "apply did not push the state to postgres (rows: $rows)"
rm -rf "$TMP/w/.dam"
expect_ok '0 create, 0 update, 0 drift, 0 destroy, 1 unchanged' w plan infra.dcf --pg-url "$URL"
w state pull infra.dcf --pg-url "$URL" --out pulled.db >/dev/null 2>&1 || fail "state pull over --pg-url failed"
[[ -s "$TMP/w/pulled.db" ]] || fail "state pull wrote nothing"

echo "==> 2. unencoded, wrong, malformed, unknown sslmode: errors that never print the password"
for bad in "postgres://dam:$PASS@127.0.0.1:$PORT/$DB_ENC" \
  "postgres://dam:wrong-s3cret@127.0.0.1:$PORT/$DB_ENC" \
  "postgres://dam:p%4s3cret@127.0.0.1:$PORT/$DB_ENC" \
  "postgres://dam:p%zzs3cret@127.0.0.1:$PORT/$DB_ENC" \
  "$URL?sslmode=requir" \
  "$URL?sslmode=allow"; do
  expect_fail 'error:' w plan infra.dcf --pg-url "$bad"
  expect_no 's3cret' w plan infra.dcf --pg-url "$bad"
done
expect_fail 'invalid --pg-url: a malformed percent-escape in the password' w plan infra.dcf --pg-url "postgres://dam:p%4s3cret@127.0.0.1:$PORT/$DB_ENC"
expect_fail 'PostgreSQL authentication failed' w plan infra.dcf --pg-url "postgres://dam:wrong-s3cret@127.0.0.1:$PORT/$DB_ENC"
expect_fail 'invalid --pg-url: sslmode must be disable, prefer, require, verify-ca or verify-full' w plan infra.dcf --pg-url "$URL?sslmode=requir"
expect_fail 'invalid --pg-url: sslmode=allow is not supported' w plan infra.dcf --pg-url "$URL?sslmode=allow"

echo "==> 3. sslmode: what each mode checks, against a TLS-only server"
command -v openssl >/dev/null 2>&1 || missing openssl
T="$TMP/tls"
mkdir -p "$T"
ca() { # NAME: a self-signed CA in $T/NAME.pem and $T/NAME.key
  openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -days 2 \
    -keyout "$T/$1.key" -out "$T/$1.pem" -subj "/CN=dam smoke $1" \
    -addext basicConstraints=critical,CA:TRUE -addext keyUsage=critical,keyCertSign,cRLSign 2>/dev/null
}
ca ca
ca other
# The server's certificate names localhost only: 127.0.0.1 is a host name mismatch.
openssl req -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes \
  -keyout "$T/server.key" -out "$T/server.csr" -subj /CN=localhost 2>/dev/null
printf 'subjectAltName=DNS:localhost\nbasicConstraints=CA:FALSE\nkeyUsage=digitalSignature\nextendedKeyUsage=serverAuth\n' >"$T/server.ext"
openssl x509 -req -in "$T/server.csr" -CA "$T/ca.pem" -CAkey "$T/ca.key" -CAcreateserial -days 2 \
  -extfile "$T/server.ext" -out "$T/server.pem" 2>/dev/null
printf 'local all all trust\nhostssl all all all scram-sha-256\nhostnossl all all all reject\n' >"$T/pg_hba.conf"
chmod 600 "$T/server.key"
CTR2="$CTR-tls"
PORT2="$(free_port)"
on_exit 'podman rm -f "$CTR2"'
# The key must belong to the postgres user inside the container: copy it in first.
podman run -d --name "$CTR2" -p "127.0.0.1:$PORT2:5432" \
  -e POSTGRES_USER=dam -e POSTGRES_PASSWORD="$PASS" -e POSTGRES_DB="$DB" \
  -v "$T:/tls-src:ro" --entrypoint sh "$IMG" -c '
    install -d -o postgres -m 700 /tls &&
    install -o postgres -m 600 /tls-src/server.pem /tls-src/server.key /tls-src/pg_hba.conf /tls/ &&
    exec docker-entrypoint.sh postgres -c ssl=on -c ssl_cert_file=/tls/server.pem \
      -c ssl_key_file=/tls/server.key -c hba_file=/tls/pg_hba.conf' >/dev/null || fail "cannot start $IMG with TLS"
wait_pg "$CTR2" "$PORT2"
BY_NAME="postgres://dam:$PASS_ENC@localhost:$PORT2/$DB_ENC"
BY_IP="postgres://dam:$PASS_ENC@127.0.0.1:$PORT2/$DB_ENC"
# rc ROOTCERT CMD...: CMD with PGSSLROOTCERT set to ROOTCERT ("" for none).
rc() { (if [[ -n "$1" ]]; then export PGSSLROOTCERT="$1"; else unset PGSSLROOTCERT; fi; "${@:2}"); }
ok() { expect_ok 'Plan: ' rc "$1" w plan infra.dcf --pg-url "$2"; }
no() { expect_fail "$1" rc "$2" w plan infra.dcf --pg-url "$3"; }
# hostnossl reject: a plaintext connection is refused, so each success below used TLS.
no 'PostgreSQL authentication failed' "" "$BY_NAME?sslmode=disable"
PGSSLMODE=disable no 'PostgreSQL authentication failed' "" "$BY_NAME"
PGSSLMODE=require no 'PostgreSQL authentication failed' "" "$BY_NAME?sslmode=disable"
PGSSLMODE=allow no 'PGSSLMODE=allow is not supported' "" "$BY_NAME"
# No sslmode is prefer: TLS here.
ok "" "$BY_NAME"
ok "" "$BY_NAME?sslmode=prefer"
ok "$T/other.pem" "$BY_NAME?sslmode=prefer"
# require: encryption only (the private CA is in no trust store), unless a CA file is named.
ok "" "$BY_IP?sslmode=require"
ok "$T/ca.pem" "$BY_IP?sslmode=require"
no 'the server certificate did not verify' "$T/other.pem" "$BY_NAME?sslmode=require"
no 'PGSSLROOTCERT=system needs sslmode=verify-full' system "$BY_NAME?sslmode=require"
# verify-ca: the chain against the CA file alone, not the name.
ok "$T/ca.pem" "$BY_IP?sslmode=verify-ca"
no 'the server certificate did not verify' "$T/other.pem" "$BY_NAME?sslmode=verify-ca"
no 'sslmode=verify-ca needs a CA file' "" "$BY_NAME?sslmode=verify-ca"
no 'PGSSLROOTCERT=system needs sslmode=verify-full' system "$BY_NAME?sslmode=verify-ca"
# verify-full: the chain and the name.
ok "$T/ca.pem" "$BY_NAME?sslmode=verify-full"
no 'the server certificate did not verify' "$T/ca.pem" "$BY_IP?sslmode=verify-full"
no 'the server certificate did not verify' "$T/other.pem" "$BY_NAME?sslmode=verify-full"
no 'the server certificate did not verify' "" "$BY_NAME?sslmode=verify-full"
no 'the server certificate did not verify' system "$BY_NAME?sslmode=verify-full"
no "cannot read PGSSLROOTCERT '$T/missing.pem'" "$T/missing.pem" "$BY_NAME?sslmode=verify-full"
# The plaintext-only server: prefer (the default too) falls back, require does not.
ok "" "$URL?sslmode=prefer"
ok "" "$URL"
no 'the server does not offer TLS' "" "$URL?sslmode=require"
no 'the server does not offer TLS' "$T/ca.pem" "$URL?sslmode=verify-full"

echo "==> 4. the CA file: PGSSLROOTCERT, else ~/.postgresql/root.crt"
# home NAME [PEM]: a HOME with PEM as its .postgresql/root.crt (none without PEM).
home() {
  mkdir -p "$T/$1/.postgresql"
  [[ -z "${2:-}" ]] || cp "$T/$2.pem" "$T/$1/.postgresql/root.crt"
}
home h-ca ca
home h-other other
home h-dir
mkdir "$T/h-dir/.postgresql/root.crt"
# rh HOME_DIR CMD...: CMD with dam's HOME set to HOME_DIR and no PGSSLROOTCERT.
rh() { (H="$T/$1"; unset PGSSLROOTCERT; "${@:2}"); }
rh h-ca expect_ok 'Plan: ' w plan infra.dcf --pg-url "$BY_NAME?sslmode=verify-full"
rh h-ca expect_ok 'Plan: ' w plan infra.dcf --pg-url "$BY_IP?sslmode=verify-ca"
rh h-ca expect_fail 'the server certificate did not verify' w plan infra.dcf --pg-url "$BY_IP?sslmode=verify-full"
rh h-other expect_fail 'the server certificate did not verify' w plan infra.dcf --pg-url "$BY_NAME?sslmode=verify-full"
rh h-other expect_fail 'the server certificate did not verify' w plan infra.dcf --pg-url "$BY_NAME?sslmode=verify-ca"
# require checks the chain once root.crt exists, as in libpq; prefer never does.
rh h-other expect_fail 'the server certificate did not verify' w plan infra.dcf --pg-url "$BY_NAME?sslmode=require"
rh h-other expect_ok 'Plan: ' w plan infra.dcf --pg-url "$BY_NAME"
rh h-dir expect_fail "cannot read the root certificate '$T/h-dir/.postgresql/root.crt'" w plan infra.dcf --pg-url "$BY_NAME?sslmode=verify-full"
# PGSSLROOTCERT wins over root.crt.
H="$T/h-other" PGSSLROOTCERT="$T/ca.pem" expect_ok 'Plan: ' w plan infra.dcf --pg-url "$BY_NAME?sslmode=verify-full"
H="$T/h-ca" PGSSLROOTCERT="$T/other.pem" expect_fail 'the server certificate did not verify' w plan infra.dcf --pg-url "$BY_NAME?sslmode=verify-full"

echo "==> 5. the lock: SIGINT, SIGKILL, a live run, a stuck session whose lease expired"
P5="$TMP/pgi"
mkdir -p "$P5"
{
  printf 'name = pg-chain\nresources {\n'
  printf '  a { kind = local.exec, create_cmd = ["sh", "-c", "sleep 1; echo a"], destroy_cmd = ["sh", "-c", "sleep 1"] }\n'
  printf '  b { kind = local.exec, create_cmd = ["sh", "-c", "sleep 1; echo b-${ref.a.stdout}"], destroy_cmd = ["sh", "-c", "sleep 1"] }\n'
  printf '  c { kind = local.exec, create_cmd = ["sh", "-c", "sleep 1; echo c-${ref.b.stdout}"], destroy_cmd = ["sh", "-c", "sleep 1"] }\n'
  printf '}\n'
} >"$P5/chain.dcf"
pq() { podman exec "$CTR" psql -U dam -d "$DB" -tAc "$1"; }
pi() { (cd "$P5" && HOME="$TMP/home" "$DAM" "$@" --pg-url "$URL"); }
# bg EVENTS CMD...: dam CMD in the background, its events in EVENTS; the PID in DPID.
bg() {
  local ev="$1"
  shift
  : >"$ev"
  (cd "$P5" && exec env HOME="$TMP/home" "$DAM" "$@" --pg-url "$URL" --output json --events-file "$ev" >"$ev.out" 2>"$ev.err") &
  DPID=$!
}
wait_ev() {
  local i
  for i in $(seq 1 200); do
    if grep -qE -- "$1" "$2" 2>/dev/null; then return 0; fi
    sleep 0.05
  done
  fail "no /$1/ in $2"
}
reap() {
  rc=0
  wait "$1" 2>/dev/null || rc=$?
}
ended() { grep -c '"type":"resource_op_end".*"ok":true' "$1" || true; }
lock_rows() { pq "SELECT count(*) FROM dam_state_locks WHERE stack_key = 'pg-chain'"; }
# fresh_plan: the plan line from the remote state alone (no local copy).
fresh_plan() { rm -rf "$P5/.dam" && pi plan chain.dcf 2>&1 | grep -E '^Plan:'; }

bg "$P5/e1" apply chain.dcf
wait_ev '"type":"resource_op_end".*"address":"a"' "$P5/e1"
kill -INT "$DPID"
reap "$DPID"
[[ "$rc" == 130 ]] || { cat "$P5/e1.err" >&2; fail "SIGINT: exit $rc, want 130"; }
grep -q '"type":"run_interrupted"' "$P5/e1" || fail "no run_interrupted event"
[[ "$(lock_rows)" == 0 ]] || fail "SIGINT left the owner row"
[[ "$(pq "SELECT count(*) FROM pg_locks WHERE locktype = 'advisory'")" == 0 ]] || fail "SIGINT left the advisory lock"
n="$(ended "$P5/e1")"
got="$(fresh_plan)"
[[ "$got" == "Plan: $((3 - n)) create, 0 update, 0 drift, 0 destroy, $n unchanged" ]] || fail "the remote state lacks the $n applied: $got"
expect_ok 'destroyed' pi destroy chain.dcf

bg "$P5/e2" apply chain.dcf
wait_ev '"type":"resource_op_end".*"ok":true' "$P5/e2"
sleep 0.3
kill -KILL "$DPID"
reap "$DPID"
[[ "$(pq "SELECT pid FROM dam_state_locks WHERE stack_key = 'pg-chain'")" == "$DPID" ]] || fail "no owner row naming the killed run"
done_before="$(ended "$P5/e2")"
rm -rf "$P5/.dam"
out="$(pi apply chain.dcf 2>&1)" || { echo "$out" >&2; fail "the apply after SIGKILL failed"; }
grep -qE "took over the PostgreSQL state lock of dam-pid-$DPID on host .*its session has ended" <<<"$out" || { echo "$out" >&2; fail "no takeover note"; }
grep -q "^Plan: $((3 - done_before)) create, 0 update, 0 drift, 0 destroy, $done_before unchanged" <<<"$out" || { echo "$out" >&2; fail "the remote state lacks the waves that finished before SIGKILL"; }
[[ "$(lock_rows)" == 0 ]] || fail "the apply left the owner row"

bg "$P5/e3" destroy chain.dcf
wait_ev '"type":"resource_op_start"' "$P5/e3"
expect_fail "locked by another dam run: dam-pid-$DPID on host .*is still running on this host" pi apply chain.dcf
reap "$DPID"
[[ "$rc" == 0 ]] || { cat "$P5/e3.err" >&2; fail "the destroy holding the lock failed ($rc)"; }

# A session stuck holding the lock (in pg_sleep, so idle_session_timeout spares it)
# for a run on another host. LID is dam's advisory lock ID for the stack.
LID="$(python3 -c 'import sys
h = 0xcbf29ce484222325
for b in sys.argv[1].encode():
    h = ((h ^ b) * 0x100000001b3) & 0xffffffffffffffff
print(h & 0x7fffffffffffffff)' pg-chain)"
now="$(python3 -c 'import time; print(int(time.time()))')"
# stuck LEASE_UNTIL: that session in the background, its psql's PID in SPID.
stuck() {
  local i
  podman exec "$CTR" psql -U dam -d "$DB" -tA -c "SELECT pg_advisory_lock($LID)" \
    -c "INSERT INTO dam_state_locks (stack_key, holder, host, boot, pidns, pid, started, token, acquired_at, lease_until, dam_version, backend_pid) VALUES ('pg-chain', 'dam-pid-77', 'elsewhere', 'x', '', 77, '1', 'far', $((now - 600)), $1, '', pg_backend_pid()) ON CONFLICT (stack_key) DO UPDATE SET holder = EXCLUDED.holder, host = EXCLUDED.host, pid = EXCLUDED.pid, token = EXCLUDED.token, lease_until = EXCLUDED.lease_until, backend_pid = EXCLUDED.backend_pid" \
    -c "SELECT pg_sleep(60)" >/dev/null 2>&1 &
  SPID=$!
  for i in $(seq 1 100); do
    [[ "$(pq "SELECT count(*) FROM dam_state_locks WHERE token = 'far' AND lease_until = $1")" == 1 ]] && return 0
    sleep 0.1
  done
  fail "the stuck session did not take the lock"
}
unstick() { pq "SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE query LIKE '%pg_sleep(60)%' AND pid <> pg_backend_pid()" >/dev/null; }
stuck $((now + 600))
expect_fail 'locked by another dam run: dam-pid-77 on host elsewhere .*its lease runs until' pi apply chain.dcf
unstick
reap "$SPID"
stuck $((now - 1))
expect_ok 'took over the PostgreSQL state lock of dam-pid-77 on host elsewhere .*its lease expired at' pi apply chain.dcf
reap "$SPID"
[[ "$(lock_rows)" == 0 ]] || fail "the owner row was left behind"
expect_ok 'destroyed' pi destroy chain.dcf

# A run whose session the server ends (as a takeover does) stops at once: it
# starts no further operation, pushes nothing and exits 1.
{
  printf 'name = pg-slow\nresources {\n'
  printf '  a { kind = local.exec, create_cmd = ["sh", "-c", "sleep 1; echo a"] }\n'
  printf '  b { kind = local.exec, create_cmd = ["sh", "-c", "sleep 3; echo b-${ref.a.stdout}"] }\n'
  printf '  c { kind = local.exec, create_cmd = ["sh", "-c", "sleep 1; echo c-${ref.b.stdout}"] }\n'
  printf '}\n'
} >"$P5/slow.dcf"
bg "$P5/e4" apply slow.dcf
wait_ev '"type":"resource_op_start".*"address":"b"' "$P5/e4"
pushed="$(pq "SELECT md5(db_b64) FROM dam_remote_state WHERE stack_key = 'pg-slow'")"
pq "SELECT pg_terminate_backend(backend_pid::int) FROM dam_state_locks WHERE stack_key = 'pg-slow'" >/dev/null
t0="$(date +%s)"
reap "$DPID"
[[ "$rc" == 1 ]] || { cat "$P5/e4.err" >&2; fail "a run whose session ended exited $rc, want 1"; }
(($(date +%s) - t0 <= 8)) || fail "a run whose session ended took $(($(date +%s) - t0))s to stop"
grep -q 'session holding the state lock has ended' "$P5/e4.err" || { cat "$P5/e4.err" >&2; fail "the run did not say its session ended"; }
if grep -q '"type":"resource_op_start".*"address":"c"' "$P5/e4"; then fail "a run whose session ended started another operation"; fi
[[ "$(pq "SELECT md5(db_b64) FROM dam_remote_state WHERE stack_key = 'pg-slow'")" == "$pushed" ]] || fail "a run whose session ended pushed its state"
out="$(pi destroy slow.dcf 2>&1)" || { echo "$out" >&2; fail "the destroy after an ended session failed"; }
grep -q 'its session has ended' <<<"$out" || { echo "$out" >&2; fail "no takeover of the ended session's lock"; }

# A large state pulled while the heartbeat runs (a 20-second lease renews every
# few seconds), through a proxy that slows the server's answers so the pull
# takes longer than a renewal interval: the pull has the session to itself, and
# the state comes back whole.
expect_ok 'created 3' pi apply chain.dcf
pq "SELECT db_b64 FROM dam_remote_state WHERE stack_key = 'pg-chain'" >"$P5/small.b64"
python3 -I - "$P5/small.b64" "$P5/big.sql" "$P5/big.md5" <<'PY'
import base64, hashlib, os, sqlite3, sys, tempfile
raw = base64.b64decode(open(sys.argv[1]).read().strip())
fd, path = tempfile.mkstemp()
os.write(fd, raw)
os.close(fd)
blob = os.urandom(12 * 1024 * 1024)
c = sqlite3.connect(path)
c.execute("CREATE TABLE ballast (b BLOB)")
c.execute("INSERT INTO ballast VALUES (?)", (blob,))
c.commit()
c.close()
b64 = base64.b64encode(open(path, "rb").read()).decode()
os.remove(path)
open(sys.argv[2], "w").write("UPDATE dam_remote_state SET db_b64 = '%s' WHERE stack_key = 'pg-chain';\n" % b64)
open(sys.argv[3], "w").write(hashlib.md5(blob).hexdigest())
PY
podman exec -i "$CTR" psql -q -U dam -d "$DB" <"$P5/big.sql" >/dev/null
PROXY="$(free_port)"
start python3 "$ROOT/tests/slow_proxy.py" "$PROXY" "$PORT" 1500000
wait_tcp "$PROXY"
SLOW_URL="postgres://dam:$PASS_ENC@127.0.0.1:$PROXY/$DB_ENC"
rm -rf "$P5/.dam"
out="$(cd "$P5" && DAM_LOCK_LEASE=20 HOME="$TMP/home" "$DAM" apply --yes chain.dcf --pg-url "$SLOW_URL" 2>&1)" || { echo "$out" >&2; fail "an apply pulling a large state over a slow link failed"; }
grep -q '0 create, 0 update, 0 drift, 0 destroy, 3 unchanged' <<<"$out" || { echo "$out" >&2; fail "the large state was not read whole"; }
pq "SELECT db_b64 FROM dam_remote_state WHERE stack_key = 'pg-chain'" | python3 -I -c '
import base64, hashlib, os, sqlite3, sys, tempfile
raw = base64.b64decode(sys.stdin.read().strip())
fd, path = tempfile.mkstemp()
os.write(fd, raw)
os.close(fd)
print(hashlib.md5(sqlite3.connect(path).execute("SELECT b FROM ballast").fetchone()[0]).hexdigest())
os.remove(path)' >"$P5/after.md5"
[[ "$(cat "$P5/big.md5")" == "$(cat "$P5/after.md5")" ]] || fail "the large state did not round-trip intact"
[[ "$(lock_rows)" == 0 ]] || fail "the apply over the slow link left the owner row"
expect_ok 'destroyed' pi destroy chain.dcf

echo "smoke_pg: all checks passed"
