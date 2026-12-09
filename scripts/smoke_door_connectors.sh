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
  for d in "$TMPD/stack" "$TMPD/old"; do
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

echo "PASS: door connectors and TLS"
