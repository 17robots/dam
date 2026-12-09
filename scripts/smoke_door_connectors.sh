#!/usr/bin/env bash
# dam + door connectors and TLS, end to end (needs door 0.4.0 or newer on Linux):
#
#   1. dam runs door.server with TLS (a self-signed certificate made here, on loopback) and
#      a connector port; its tls_pin output matches the certificate; a door.connector and a
#      door.target with `via` are created over the TLS API, checked with `ca` and `pin`;
#   2. the connector token reaches a downstream local.file only through the ephemeral
#      output: it is in neither dam's state DB, `dam state show` nor plan output;
#   3. `door connector run` with that token links in, and `door connect` reaches a local
#      TCP echo service through the connector;
#   4. a re-plan is clean; rotating the token (`rotate`) revokes the old one (its connector
#      exits 3) and the new one works; a wrong `pin` fails the apply;
#   5. destroying the connector revokes it on the gateway; an older door is refused
#      before it starts when TLS or connector props are set.
#   (4c, before 5) a door.token client token: minted with its roles (checked with /v1/whoami), kept
#      out of state, a description change is in place, a roles change replaces it (the
#      old token stops working), a token revoked on the gateway is minted again, and
#      destroying it revokes it.
#   (4d, door 0.6.0+) door.connector client-tunnel props: adding and changing `roles` is an
#      in-place update that keeps the token and the link, and a refreshing plan shows it as
#      one (`~ roles: ... -> ...`), never as drift; roles changed on the gateway read as drift
#      and the apply restores them; an unchanged stack plans clean; a `max_client_sessions`
#      the gateway does not have (door sets it only from door.dcf) fails the apply, naming
#      door.dcf.
#   (5b) against a mock door 0.5 gateway (connectors, no client tunnels), a door.connector
#      with `roles` or `max_client_sessions` fails before anything is created, and one
#      without them still works.
#
# Usage: scripts/smoke_door_connectors.sh [path/to/dam]   (providers beside dam)
#   DOOR_BIN=/path/to/door picks the door binary (default: `door` on PATH). Prints SKIP
#   and exits 0 when that door is older than 0.4.0 or the host isn't Linux.
#   Needs openssl, curl and python3.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
DAM_BIN="$(cd "$(dirname "${1:-$ROOT/build/dam}")" && pwd)/$(basename "${1:-$ROOT/build/dam}")"
export PATH="$(dirname "$DAM_BIN"):$PATH"
DOOR_BIN="${DOOR_BIN:-$(command -v door || true)}"
TMPD="$(mktemp -d "${TMPDIR:-/tmp}/dam-smoke-door-conn.XXXXXX")"
PIDS=""

P_API=19400
P_TUN=19402
P_CONN=19403
P_ECHO=19480
P_LISTEN=19481

fail() { echo "FAIL: $*" >&2; exit 1; }
skip() { echo "SKIP: $*"; rm -rf "$TMPD"; exit 0; }

[ "$(uname -s)" = Linux ] || skip "door serves TLS on Linux only"
[ -n "$DOOR_BIN" ] && [ -x "$DOOR_BIN" ] || skip "no door binary (set DOOR_BIN)"
DOOR_VER="$("$DOOR_BIN" version | awk '{print $2}' | sed 's/^v//')"
case "$DOOR_VER" in
  0.[0-3].*|0.[0-3]) skip "door $DOOR_VER is older than 0.4.0" ;;
esac
for t in openssl curl python3; do command -v "$t" >/dev/null 2>&1 || fail "needs $t"; done

cleanup() {
  for p in $PIDS; do kill "$p" 2>/dev/null || true; done
  for d in "$TMPD/stack" "$TMPD/old" "$TMPD/oldgw"; do
    [ -f "$d/infra.dcf" ] && (cd "$d" && dam destroy ./infra.dcf >/dev/null 2>&1) || true
  done
  for f in "$TMPD"/*/.dam/services/*.pid; do
    [ -f "$f" ] && kill "$(cut -d'|' -f1 "$f" 2>/dev/null)" 2>/dev/null || true
  done
  [ "${KEEP:-0}" = 1 ] && echo "kept $TMPD" || rm -rf "$TMPD"
}
trap cleanup EXIT

wait_port() {
  for _ in $(seq 1 100); do
    if python3 -c "import socket,sys; socket.create_connection(('127.0.0.1', int(sys.argv[1])), 0.2)" "$1" 2>/dev/null; then return 0; fi
    sleep 0.1
  done
  fail "nothing listening on port $1"
}

# A token value must appear nowhere in dam's state files.
assert_not_in_state() {
  local tok="$1" what="$2" f
  for f in .dam/state.db .dam/state.db-wal .dam/state.db-shm; do
    [ -f "$f" ] || continue
    if grep -a -F "$tok" "$f" >/dev/null; then fail "$what: the connector token is in $f in plain text"; fi
  done
}

api() { curl -fsS --cacert "$TMPD/stack/tls/cert.pem" -H "Authorization: Bearer $ADMIN" "https://127.0.0.1:$P_API$1"; }

echo "### door $DOOR_VER at $DOOR_BIN"
mkdir -p "$TMPD/stack/tls" "$TMPD/stack/secrets"
chmod 700 "$TMPD/stack/secrets"
cd "$TMPD/stack"
ADMIN="smoke-door-admin-$$"

openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes \
  -keyout tls/key.pem -out tls/cert.pem -days 2 -subj "/CN=127.0.0.1" \
  -addext "subjectAltName=IP:127.0.0.1" >/dev/null 2>&1 || fail "openssl could not make a certificate"
WANT_PIN="sha256:$(openssl x509 -in tls/cert.pem -pubkey -noout | openssl pkey -pubin -outform der | openssl dgst -sha256 -hex | awk '{print $NF}')"

cat > echo.py <<'EOF'
import socketserver, sys
class H(socketserver.BaseRequestHandler):
    def handle(self):
        while True:
            d = self.request.recv(4096)
            if not d:
                return
            self.request.sendall(d)
socketserver.ThreadingTCPServer.allow_reuse_address = True
socketserver.ThreadingTCPServer(("127.0.0.1", int(sys.argv[1])), H).serve_forever()
EOF
python3 echo.py "$P_ECHO" >/dev/null 2>&1 &
PIDS="$PIDS $!"
wait_port "$P_ECHO"

# write_stack ROTATE TARGET_PIN
write_stack() {
  cat > infra.dcf <<EOF
//@schema \$dam/stack
name = "door-connectors"
state = ".dam/state.db"
inputs {
  door_token { default = "$ADMIN"
    sensitive = true }
}
resources {
  door {
    kind = "door.server"
    bin = "$DOOR_BIN"
    port = $P_API
    tunnel_port = $P_TUN
    connector_port = $P_CONN
    tls_cert = "tls/cert.pem"
    tls_key = "tls/key.pem"
    admin_token = "\${input.door_token}"
    state = ".door/gateway.db"
  }
  vpc {
    kind = "door.connector"
    server = "\${ref.door.addr}"
    token = "\${input.door_token}"
    ca = "tls/cert.pem"
    name = "vpc-a"
    rotate = "$1"
$CONN_EXTRA
  }
  echo_tgt {
    kind = "door.target"
    depends_on = ["vpc"]
    server = "\${ref.door.addr}"
    token = "\${input.door_token}"
    pin = "$2"
    name = "echo"
    address = "127.0.0.1:$P_ECHO"
    via = ["vpc-a"]
  }
  conn_token {
    kind = "local.file"
    path = "secrets/vpc-a.token"
    content = "\${ref.vpc.token}"
  }
  ship {
    kind = "door.token"
    server = "\${ref.door.addr}"
    token = "\${input.door_token}"
    ca = "tls/cert.pem"
    subject = "log-shipper-a"
    roles = [$TOK_ROLES]
    ttl = "1h"
    description = "$TOK_DESC"
  }
  ship_token {
    kind = "local.file"
    path = "secrets/ship.token"
    content = "\${ref.ship.token}"
  }
}
outputs {
  door_addr = "\${ref.door.addr}"
  door_pin = "\${ref.door.tls_pin}"
  connector_gateway = "\${ref.door.connector_addr}"
}
EOF
}

TOK_ROLES='"log-shipper"'
TOK_DESC="shipper"
CONN_EXTRA=""
echo "### 1. TLS gateway, connector and via target"
write_stack 1 "\${ref.door.tls_pin}"
PLAN1="$(dam plan ./infra.dcf)" || { echo "$PLAN1" >&2; fail "first plan"; }
dam apply ./infra.dcf > apply1.log 2>&1 || { cat apply1.log >&2; fail "first apply"; }
dam output door_addr | grep -F "https://127.0.0.1:$P_API" >/dev/null || fail "door addr is not https"
dam output door_pin | grep -F "$WANT_PIN" >/dev/null || { dam output door_pin >&2; fail "tls_pin output is not the certificate's pin ($WANT_PIN)"; }
dam output connector_gateway | grep -F "127.0.0.1:$P_CONN" >/dev/null || fail "connector_addr output"
api /v1/connectors | grep -F '"name":"vpc-a"' >/dev/null || fail "connector vpc-a missing on the gateway"
api /v1/targets | grep -F '"via":"vpc-a"' >/dev/null || fail "target echo has no via"
if curl -fsS "http://127.0.0.1:$P_API/v1/health" >/dev/null 2>&1; then fail "the gateway still answers plain HTTP"; fi

echo "### 2. the connector token stays out of state and plan output"
[ -s secrets/vpc-a.token ] || fail "the token did not reach the downstream local.file"
TOK1="$(cat secrets/vpc-a.token)"
case "$TOK1" in dcn_*) ;; *) fail "unexpected token '$TOK1'" ;; esac
assert_not_in_state "$TOK1" "after the first apply"
for out in "$PLAN1" "$(cat apply1.log)" "$(dam state show conn_token)" "$(dam state show vpc)" "$(dam plan ./infra.dcf)"; do
  if printf '%s' "$out" | grep -F "$TOK1" >/dev/null; then fail "the connector token is in dam's output"; fi
done
grep -a -F 'content = "<ephemeral>"' .dam/state.db >/dev/null || fail "conn_token's content is not stored redacted"

echo "### 3. door connector run + door connect through it"
chmod 600 secrets/vpc-a.token
"$DOOR_BIN" connector run --gateway "127.0.0.1:$P_CONN" --token-file secrets/vpc-a.token \
  --allow "127.0.0.1:$P_ECHO" --ca tls/cert.pem > connector1.log 2>&1 &
CONN1=$!
PIDS="$PIDS $CONN1"
for _ in $(seq 1 100); do
  api /v1/connectors | grep -F '"connected":true' >/dev/null && break
  sleep 0.1
done
api /v1/connectors | grep -F '"connected":true' >/dev/null || { cat connector1.log >&2; fail "connector did not link in"; }
dam plan ./infra.dcf | tail -1 | grep -F "0 create, 0 update, 0 drift, 0 destroy" >/dev/null || { dam plan ./infra.dcf >&2; fail "re-plan is not clean"; }

DOOR_ADDR="https://127.0.0.1:$P_API" DOOR_TOKEN="$ADMIN" DOOR_CA="$TMPD/stack/tls/cert.pem" \
  "$DOOR_BIN" connect echo --listen-port "$P_LISTEN" > connect.log 2>&1 &
PIDS="$PIDS $!"
# `door connect` serves one client connection, so wait for its banner instead of probing the port.
for _ in $(seq 1 100); do
  grep -F "tunnel ready" connect.log >/dev/null 2>&1 && break
  sleep 0.1
done
grep -F "tunnel ready" connect.log >/dev/null || { cat connect.log >&2; fail "door connect did not open a tunnel"; }
GOT="$(python3 - "$P_LISTEN" <<'EOF'
import socket, sys
s = socket.create_connection(("127.0.0.1", int(sys.argv[1])), 5)
s.settimeout(5)
s.sendall(b"ping-through-connector\n")
buf = b""
while not buf.endswith(b"\n"):
    d = s.recv(4096)
    if not d:
        break
    buf += d
print(buf.decode().strip())
EOF
)" || true
[ "$GOT" = "ping-through-connector" ] || { cat connect.log connector1.log >&2; fail "door connect did not reach the echo service through the connector (got '$GOT')"; }
grep -F "open sid=" connector1.log >/dev/null || { cat connector1.log >&2; fail "the session did not go through the connector"; }

echo "### 4. rotate, and a wrong pin"
write_stack 2 "\${ref.door.tls_pin}"
dam plan ./infra.dcf | grep -F "vpc" | grep -E "replace|-/\+" >/dev/null || { dam plan ./infra.dcf >&2; fail "rotate does not plan a replacement"; }
dam apply ./infra.dcf > apply2.log 2>&1 || { cat apply2.log >&2; fail "rotate apply"; }
TOK2="$(cat secrets/vpc-a.token)"
[ "$TOK2" != "$TOK1" ] || fail "rotate kept the old token"
assert_not_in_state "$TOK2" "after rotate"
assert_not_in_state "$TOK1" "after rotate (old token)"
rc=0
for _ in $(seq 1 100); do kill -0 "$CONN1" 2>/dev/null || break; sleep 0.1; done
wait "$CONN1" 2>/dev/null || rc=$?
[ "$rc" = 3 ] || { cat connector1.log >&2; fail "the old connector did not exit 3 after its token was revoked (exit $rc)"; }

chmod 600 secrets/vpc-a.token
"$DOOR_BIN" connector run --gateway "127.0.0.1:$P_CONN" --token-file secrets/vpc-a.token \
  --allow "127.0.0.1:$P_ECHO" --pin "$WANT_PIN" > connector2.log 2>&1 &
CONN2=$!
PIDS="$PIDS $CONN2"
for _ in $(seq 1 100); do
  api /v1/connectors | grep -F '"connected":true' >/dev/null && break
  sleep 0.1
done
api /v1/connectors | grep -F '"connected":true' >/dev/null || { cat connector2.log >&2; fail "the rotated token does not link in"; }

# An in-place update (description) keeps the token dam stored: door shows it only once.
sed 's/^    name = "vpc-a"$/    name = "vpc-a"\
    description = "changed in place"/' infra.dcf > infra.tmp && mv infra.tmp infra.dcf
dam apply ./infra.dcf > apply_desc.log 2>&1 || { cat apply_desc.log >&2; fail "an in-place connector update failed"; }
grep -F "updated 1" apply_desc.log >/dev/null || { cat apply_desc.log >&2; fail "the description change was not an in-place update"; }
[ "$(cat secrets/vpc-a.token)" = "$TOK2" ] || fail "an in-place update changed the token file"
api /v1/connectors | grep -F '"connected":true' >/dev/null || fail "the connector dropped after an in-place update"

BAD_PIN="sha256:0000000000000000000000000000000000000000000000000000000000000000"
write_stack 2 "$BAD_PIN"
if dam apply ./infra.dcf > apply_badpin.log 2>&1; then fail "an apply with a wrong pin succeeded"; fi
grep -F "pin mismatch" apply_badpin.log >/dev/null || { cat apply_badpin.log >&2; fail "a wrong pin did not report a pin mismatch"; }
write_stack 2 "\${ref.door.tls_pin}"
dam apply ./infra.dcf > apply3.log 2>&1 || { cat apply3.log >&2; fail "apply after restoring the pin"; }

echo "### 4b. a stopped gateway is drift, not an error; the apply restarts it and keeps the token"
DOOR_PID="$(cut -d'|' -f1 .dam/services/door.pid)"
kill "$DOOR_PID"
for _ in $(seq 1 50); do kill -0 "$DOOR_PID" 2>/dev/null || break; sleep 0.1; done
PLAN_DOWN="$(dam plan ./infra.dcf 2>&1)" || { echo "$PLAN_DOWN" >&2; fail "plan failed while the gateway was down"; }
printf '%s\n' "$PLAN_DOWN" | grep -E "vpc: .*drift|drift.*vpc" >/dev/null || { echo "$PLAN_DOWN" >&2; fail "the connector does not show as drift while the gateway is down"; }
dam apply ./infra.dcf > apply_down.log 2>&1 || { cat apply_down.log >&2; fail "apply did not bring the gateway back"; }
[ "$(cat secrets/vpc-a.token)" = "$TOK2" ] || fail "restarting the gateway changed the connector token"
assert_not_in_state "$TOK2" "after the gateway restart"
for _ in $(seq 1 400); do
  api /v1/connectors 2>/dev/null | grep -F '"connected":true' >/dev/null && break
  sleep 0.1
done
api /v1/connectors | grep -F '"connected":true' >/dev/null || { cat connector2.log >&2; fail "the connector did not link in again after the gateway restart"; }

echo "### 4c. door.token client tokens"
whoami() { curl -sS -o /dev/null -w '%{http_code}' --cacert "$TMPD/stack/tls/cert.pem" -H "Authorization: Bearer $1" "https://127.0.0.1:$P_API/v1/whoami"; }
ST1="$(cat secrets/ship.token)"
[ -n "$ST1" ] || fail "the door.token did not reach the downstream local.file"
[ "$(whoami "$ST1")" = 200 ] || fail "the minted token is not accepted"
curl -fsS --cacert tls/cert.pem -H "Authorization: Bearer $ST1" "https://127.0.0.1:$P_API/v1/whoami" | grep -F '"subject":"log-shipper-a","roles":"log-shipper","admin":false' >/dev/null || fail "the token has the wrong subject or roles"
assert_not_in_state "$ST1" "door.token"
if dam state show ship | grep -F "$ST1" >/dev/null; then fail "the door.token value is in dam state show"; fi
TID1="$(dam state show ship | grep -oE 'dtok_[0-9a-f]+' | head -1)"
[ -n "$TID1" ] || { dam state show ship >&2; fail "no token id in state"; }
api /v1/tokens | grep -F "\"id\":\"$TID1\"" >/dev/null || fail "token $TID1 is not on the gateway"

TOK_DESC="shipper, renamed"
write_stack 2 "\${ref.door.tls_pin}"
dam apply ./infra.dcf > apply_tokdesc.log 2>&1 || { cat apply_tokdesc.log >&2; fail "description update"; }
grep -F "updated 1" apply_tokdesc.log >/dev/null || { cat apply_tokdesc.log >&2; fail "a description change was not one in-place update"; }
[ "$(cat secrets/ship.token)" = "$ST1" ] || fail "an in-place update changed the token"

TOK_ROLES='"log-shipper", "viewer"'
write_stack 2 "\${ref.door.tls_pin}"
dam plan ./infra.dcf | grep -F "ship" | grep -E "replace|-/\+" >/dev/null || { dam plan ./infra.dcf >&2; fail "a roles change does not plan a replacement"; }
dam apply ./infra.dcf > apply_tokroles.log 2>&1 || { cat apply_tokroles.log >&2; fail "roles change apply"; }
ST2="$(cat secrets/ship.token)"
[ "$ST2" != "$ST1" ] || fail "a roles change kept the old token"
[ "$(whoami "$ST1")" = 401 ] || fail "the replaced token still works"
curl -fsS --cacert tls/cert.pem -H "Authorization: Bearer $ST2" "https://127.0.0.1:$P_API/v1/whoami" | grep -F '"roles":"log-shipper,viewer"' >/dev/null || fail "the new token lacks its roles"
assert_not_in_state "$ST2" "door.token after replace"

TID2="$(dam state show ship | grep -oE 'dtok_[0-9a-f]+' | head -1)"
curl -fsS --cacert tls/cert.pem -H "Authorization: Bearer $ADMIN" -X POST -d '{}' "https://127.0.0.1:$P_API/v1/tokens/$TID2/revoke" >/dev/null || fail "revoking the token by hand"
dam plan ./infra.dcf | grep -F "ship" | grep -E "missing externally|recreate" >/dev/null || { dam plan ./infra.dcf >&2; fail "a revoked token does not plan a new one"; }
dam apply ./infra.dcf > apply_tokremint.log 2>&1 || { cat apply_tokremint.log >&2; fail "re-mint apply"; }
ST3="$(cat secrets/ship.token)"
[ "$ST3" != "$ST2" ] && [ "$(whoami "$ST3")" = 200 ] || fail "the token was not minted again"
dam plan ./infra.dcf | tail -1 | grep -F "0 create, 0 update, 0 drift, 0 destroy" >/dev/null || { dam plan ./infra.dcf >&2; fail "re-plan after re-mint is not clean"; }
dam destroy ./infra.dcf --target ship_token > destroy_tok0.log 2>&1 || { cat destroy_tok0.log >&2; fail "destroy --target ship_token"; }
dam destroy ./infra.dcf --target ship > destroy_tok.log 2>&1 || { cat destroy_tok.log >&2; fail "destroy --target ship"; }
[ "$(whoami "$ST3")" = 401 ] || fail "destroy did not revoke the token"

echo "### 4d. door.connector roles and max_client_sessions (door 0.6.0+)"
case "$DOOR_VER" in
  0.[45].*|0.[45]) echo "skipped: door $DOOR_VER has no client tunnels" ;;
  *)
    conn_field() { api /v1/connectors | python3 -c "import json,sys; c=[x for x in json.load(sys.stdin)['connectors'] if x['name']=='vpc-a'][0]; print(c[sys.argv[1]])" "$1"; }
    # expect_roles_update PLAN FROM TO: the plan updates vpc in place, shows the roles diff, and
    # reports no drift (nothing changed on the gateway).
    expect_roles_update() {
      printf '%s\n' "$1" | grep -F "~ vpc: update door.connector" >/dev/null || { echo "$1" >&2; fail "a roles change in the stack is not an in-place update of vpc"; }
      printf '%s\n' "$1" | grep -F -- "~ roles: $2 -> $3" >/dev/null || { echo "$1" >&2; fail "the plan does not show roles $2 -> $3"; }
      if printf '%s\n' "$1" | grep -E "drift on door|modified externally" >/dev/null; then echo "$1" >&2; fail "a roles change in the stack plans as drift"; fi
      printf '%s\n' "$1" | tail -1 | grep -F "0 create, 1 update, 0 drift, 0 destroy" >/dev/null || { echo "$1" >&2; fail "a roles change is not exactly one update"; }
    }
    expect_clean() {
      local out
      out="$(dam plan ./infra.dcf 2>&1)" || { echo "$out" >&2; fail "$1: plan failed"; }
      printf '%s\n' "$out" | tail -1 | grep -F "0 create, 0 update, 0 drift, 0 destroy" >/dev/null || { echo "$out" >&2; fail "$1: the plan is not clean"; }
    }
    CONN_EXTRA='    roles = ["siem-shipper"]'
    write_stack 2 "\${ref.door.tls_pin}"
    PLAN_R="$(dam plan ./infra.dcf)"
    if printf '%s\n' "$PLAN_R" | grep -F "vpc" | grep -E "replace|-/\+" >/dev/null; then echo "$PLAN_R" >&2; fail "adding roles plans a replacement"; fi
    dam apply ./infra.dcf > apply_roles1.log 2>&1 || { cat apply_roles1.log >&2; fail "adding roles"; }
    grep -F "updated 1" apply_roles1.log >/dev/null || { cat apply_roles1.log >&2; fail "adding roles was not one in-place update"; }
    [ "$(conn_field roles)" = "siem-shipper" ] || fail "the connector does not hold its roles (got '$(conn_field roles)')"
    [ "$(cat secrets/vpc-a.token)" = "$TOK2" ] || fail "a roles change changed the connector token"
    [ "$(conn_field connected)" = True ] || fail "the connector dropped after a roles change"
    dam state show vpc | grep -F "siem-shipper" >/dev/null || { dam state show vpc >&2; fail "the roles output is not in state"; }
    dam plan ./infra.dcf | tail -1 | grep -F "0 create, 0 update, 0 drift, 0 destroy" >/dev/null || { dam plan ./infra.dcf >&2; fail "re-plan after a roles change is not clean"; }

    CONN_EXTRA='    roles = ["metrics", "siem-shipper"]'
    write_stack 2 "\${ref.door.tls_pin}"
    # Changed in the stack (the gateway still holds what dam applied): an update, not drift.
    expect_roles_update "$(dam plan ./infra.dcf 2>&1)" '[siem-shipper]' '[metrics, siem-shipper]'
    dam apply ./infra.dcf > apply_roles2.log 2>&1 || { cat apply_roles2.log >&2; fail "changing roles"; }
    grep -F "updated 1" apply_roles2.log >/dev/null || { cat apply_roles2.log >&2; fail "changing roles was not one in-place update"; }
    [ "$(conn_field roles)" = "metrics,siem-shipper" ] || fail "changed roles (got '$(conn_field roles)')"
    expect_clean "after changing roles"

    # Changed on the gateway: drift, and the apply puts the declared roles back.
    curl -fsS --cacert tls/cert.pem -H "Authorization: Bearer $ADMIN" -X POST -d '{"roles":["other"]}' "https://127.0.0.1:$P_API/v1/connectors/vpc-a/roles" >/dev/null || fail "changing roles by hand"
    PLAN_D="$(dam plan ./infra.dcf 2>&1)" || true
    printf '%s\n' "$PLAN_D" | grep -F "! vpc: repair drift on door.connector (modified externally)" >/dev/null || { echo "$PLAN_D" >&2; fail "roles changed on the gateway are not drift"; }
    printf '%s\n' "$PLAN_D" | tail -1 | grep -F "0 create, 0 update, 1 drift, 0 destroy" >/dev/null || { echo "$PLAN_D" >&2; fail "roles changed on the gateway are not exactly one drift"; }
    dam apply ./infra.dcf > apply_roles3.log 2>&1 || { cat apply_roles3.log >&2; fail "restoring roles"; }
    [ "$(conn_field roles)" = "metrics,siem-shipper" ] || fail "the apply did not restore the roles (got '$(conn_field roles)')"
    [ "$(cat secrets/vpc-a.token)" = "$TOK2" ] || fail "restoring roles changed the connector token"
    expect_clean "after restoring roles"

    # door's default limit matches; any other value can only come from door.dcf.
    CONN_EXTRA='    roles = ["metrics", "siem-shipper"]
    max_client_sessions = 16'
    write_stack 2 "\${ref.door.tls_pin}"
    dam apply ./infra.dcf > apply_max1.log 2>&1 || { cat apply_max1.log >&2; fail "max_client_sessions = 16 (door's default)"; }
    expect_clean "after max_client_sessions = 16"
    CONN_EXTRA='    roles = []
    max_client_sessions = 8'
    write_stack 2 "\${ref.door.tls_pin}"
    if dam apply ./infra.dcf > apply_max2.log 2>&1; then fail "a max_client_sessions the gateway does not have was applied"; fi
    grep -F "door.dcf" apply_max2.log | grep -F "max_client_sessions = 8" >/dev/null || { cat apply_max2.log >&2; fail "no clear error for max_client_sessions"; }
    [ "$(conn_field roles)" = "metrics,siem-shipper" ] || fail "a failed max_client_sessions check still changed the roles"
    CONN_EXTRA='    roles = []'
    write_stack 2 "\${ref.door.tls_pin}"
    # Dropping every role (and the limit) in the stack: an update showing the roles diff.
    expect_roles_update "$(dam plan ./infra.dcf 2>&1)" '[metrics, siem-shipper]' '[]'
    dam apply ./infra.dcf > apply_roles4.log 2>&1 || { cat apply_roles4.log >&2; fail "roles = []"; }
    [ -z "$(conn_field roles)" ] || fail "roles = [] did not remove the roles (got '$(conn_field roles)')"
    expect_clean "after roles = []"
    CONN_EXTRA=""
    write_stack 2 "\${ref.door.tls_pin}"
    dam apply ./infra.dcf > apply_roles5.log 2>&1 || { cat apply_roles5.log >&2; fail "dropping the client props"; }
    dam plan ./infra.dcf | tail -1 | grep -F "0 create, 0 update, 0 drift, 0 destroy" >/dev/null || { dam plan ./infra.dcf >&2; fail "re-plan without the client props is not clean"; }
    ;;
esac

echo "### 5. destroy revokes; an older door is refused"
dam destroy ./infra.dcf --target vpc > destroy1.log 2>&1 || { cat destroy1.log >&2; fail "destroy --target vpc"; }
api /v1/connectors | grep -F '"status":"revoked"' >/dev/null || { api /v1/connectors >&2; fail "destroy did not revoke the connector"; }
rc=0
for _ in $(seq 1 100); do kill -0 "$CONN2" 2>/dev/null || break; sleep 0.1; done
wait "$CONN2" 2>/dev/null || rc=$?
[ "$rc" = 3 ] || { cat connector2.log >&2; fail "the connector did not exit 3 after destroy (exit $rc)"; }
dam destroy ./infra.dcf > destroy2.log 2>&1 || { cat destroy2.log >&2; fail "destroy"; }
if curl -ksS "https://127.0.0.1:$P_API/v1/health" >/dev/null 2>&1; then fail "door still runs after destroy"; fi

mkdir -p "$TMPD/old" && cd "$TMPD/old"
printf '#!/bin/sh\nif [ "$1" = version ]; then echo "door 0.3.1"; exit 0; fi\ntouch "%s/old/started"\nexec sleep 30\n' "$TMPD" > door-0.3.1
chmod 755 door-0.3.1
cat > infra.dcf <<EOF
name = "door-old"
state = ".dam/state.db"
resources {
  door {
    kind = "door.server"
    bin = "$TMPD/old/door-0.3.1"
    port = $P_API
    tls_cert = "c.pem"
    tls_key = "k.pem"
  }
}
EOF
if dam apply ./infra.dcf > apply_old.log 2>&1; then fail "door 0.3.1 was started with TLS props"; fi
grep -F "need door 0.4.0 or newer" apply_old.log >/dev/null || { cat apply_old.log >&2; fail "no clear error for an older door"; }
[ ! -e started ] || fail "the older door was started"

echo "### 5b. a door 0.5 gateway: client-tunnel props are refused before anything is created"
mkdir -p "$TMPD/oldgw" && cd "$TMPD/oldgw"
P_OLD=19490
cat > old_door.py <<'PYEOF'
import http.server, json, sys
created = []
class H(http.server.BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def send(self, code, obj):
        b = json.dumps(obj).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(b)))
        self.end_headers()
        self.wfile.write(b)
    def do_GET(self):
        if self.path == "/v1/health":
            return self.send(200, {"status": "ok", "tunnel_port": 9202, "connector_port": 9203, "tls": False, "dial_ca_configured": False})
        if self.path == "/v1/connectors":
            return self.send(200, {"connectors": [{"name": n, "status": "revoked" if r else "disconnected", "connected": False, "has_token": True, "revoked": r} for n, r in created]})
        self.send(404, {"error": "not found"})
    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers.get("Content-Length", 0))) or b"{}")
        if self.path == "/v1/connectors":
            with open("creates.log", "a") as f:
                f.write(json.dumps(body) + "\n")
            created.append((body["name"], False))
            return self.send(200, {"name": body["name"], "token": "dcn_" + "ab" * 32})
        if self.path.startswith("/v1/connectors/") and self.path.endswith("/revoke"):
            n = self.path.split("/")[3]
            created[:] = [(x, r or x == n) for x, r in created]
            return self.send(200, {"revoked": True, "name": n})
        self.send(404, {"error": "not found"})
http.server.HTTPServer(("127.0.0.1", int(sys.argv[1])), H).serve_forever()
PYEOF
python3 old_door.py "$P_OLD" >/dev/null 2>&1 &
PIDS="$PIDS $!"
wait_port "$P_OLD"
# write_old_stack EXTRA
write_old_stack() {
  cat > infra.dcf <<STACKEOF
name = "door-oldgw"
state = ".dam/state.db"
resources {
  vpc {
    kind = "door.connector"
    server = "http://127.0.0.1:$P_OLD"
    token = "admin"
    name = "vpc-old"
$1
  }
}
STACKEOF
}
write_old_stack '    roles = ["siem-shipper"]'
if dam apply ./infra.dcf > apply_oldgw1.log 2>&1; then fail "a connector with roles was created on a door 0.5 gateway"; fi
grep -F "need door 0.6.0 or newer" apply_oldgw1.log >/dev/null || { cat apply_oldgw1.log >&2; fail "no clear error for roles on an older gateway"; }
[ ! -e creates.log ] || { cat creates.log >&2; fail "the connector was created on the older gateway before the version check"; }
write_old_stack '    max_client_sessions = 16'
if dam apply ./infra.dcf > apply_oldgw2.log 2>&1; then fail "max_client_sessions was accepted by a door 0.5 gateway"; fi
grep -F "need door 0.6.0 or newer" apply_oldgw2.log >/dev/null || { cat apply_oldgw2.log >&2; fail "no clear error for max_client_sessions on an older gateway"; }
write_old_stack ''
dam apply ./infra.dcf > apply_oldgw3.log 2>&1 || { cat apply_oldgw3.log >&2; fail "a connector without client props on a door 0.5 gateway"; }
grep -F '"name": "vpc-old"' creates.log >/dev/null && ! grep -F '"roles"' creates.log >/dev/null || { cat creates.log >&2; fail "the connector was not created, or was sent roles"; }
dam plan ./infra.dcf | tail -1 | grep -F "0 create, 0 update, 0 drift, 0 destroy" >/dev/null || { dam plan ./infra.dcf >&2; fail "re-plan against the door 0.5 gateway is not clean"; }
dam destroy ./infra.dcf > destroy_oldgw.log 2>&1 || { cat destroy_oldgw.log >&2; fail "destroy against the door 0.5 gateway"; }

echo "PASS: door connectors and TLS"
