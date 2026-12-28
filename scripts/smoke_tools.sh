#!/usr/bin/env bash
# The 17robots tools (dial, door, desk, draw) as first-class dam resources, end to end:
#
#   1. a zero-exec stack: dial server + transit key + PKI CA + scoped token + generated
#      secret, door gateway + target, desk control plane + agent + an applied workload
#      that reads its secret from dial; checks the services, that no sensitive input
#      reaches the state DB in plain text, an idempotent re-plan, that pki_ca's
#      replace_existing replaces only a CA with another common_name, and a clean destroy;
#   2. draw supply-chain gates (draw.image -> draw.sbom + draw.verify), including a
#      tampered SBOM showing as drift and both gates blocking (skipped without podman);
#   3. tool versions: pin, unpin (drift + upgrade), "installed" and a bad pin.
#
# Tools come from GitHub releases into a throwaway DAM_TOOLS_DIR. Set
# DAM_SMOKE_TOOLS=installed to use desk/dial/door/draw from PATH instead (offline);
# that also skips section 3. Needs curl and python3; sqlite3 enables the leak check.
#
# Usage: scripts/smoke_tools.sh [path/to/dam]   (default: build/dam; providers beside it)
set -euo pipefail

. "$(dirname "$0")/lib/common.sh"
smoke_init tools "${1:-}"
export PATH="$BIN_DIR:$PATH"
export DAM_TOOLS_DIR="$TMP/tools"
MODE="${DAM_SMOKE_TOOLS:-latest}"
if [ "$MODE" = installed ]; then VERSION_LINE='version = "installed"'; else VERSION_LINE=''; fi
destroy_stacks "$TMP/stack" "$TMP/draw" "$TMP/versions"
P_DIAL="$(free_port)"
P_DOOR="$(free_port)"
P_DOOR_TUN="$(free_port)"
P_DESK="$(free_port)"
P_APP="$(free_port)"
P_DIAL2="$(free_port)"
plan_changes() { dam plan ./infra.dcf | tail -1; }

# ---------------------------------------------------------------------------
echo "### 1. zero-exec stack (tools: $MODE)"
mkdir -p "$TMP/stack"; cd "$TMP/stack"
cat > demo_app.py << 'EOF'
from http.server import BaseHTTPRequestHandler, HTTPServer
import os, json, sys
class H(BaseHTTPRequestHandler):
    def do_GET(self):
        body = json.dumps({"app": "v019-demo", "has_secret": len(os.environ.get("DB_PASS", "")) >= 16}).encode()
        self.send_response(200); self.send_header("Content-Type", "application/json"); self.end_headers(); self.wfile.write(body)
    def log_message(self, *a): pass
HTTPServer(("127.0.0.1", int(sys.argv[1])), H).serve_forever()
EOF
cat > cluster.dcf << EOF
name = "v019-demo"
namespace = "demo"
workloads {
  web {
    runtime = process
    cmd = "python3 $TMP/stack/demo_app.py $P_APP"
    port = $P_APP
    health = "/"
    env {
      DB_PASS = "dial://demo/db_pass"
    }
  }
}
EOF
cat > infra.dcf << 'EOF'
//@schema $dam/stack
name = "zero-exec-v019"
state = ".dam/state.db"
inputs {
  dial_root_token { default = "v019-dial-root"
    sensitive = true }
  desk_token { default = "v019-desk-tok"
    sensitive = true }
  door_token { default = "v019-door-tok"
    sensitive = true }
}
resources {
  dial {
    kind = "dial.server"
    @VERSION@
    port = @P_DIAL@
    ui = true
    auto_unseal_keyfile = ".dial/unseal.key"
    root_token = "${input.dial_root_token}"
    state = ".dial/vault.db"
  }
  desk_kms {
    kind = "dial.transit_key"
    depends_on = ["dial"]
    addr = "${ref.dial.addr}"
    token = "${input.dial_root_token}"
    name = "desk-root"
  }
  root_ca {
    kind = "dial.pki_ca"
    depends_on = ["dial"]
    addr = "${ref.dial.addr}"
    token = "${input.dial_root_token}"
    common_name = "v019-root-ca"
  }
  desk_dial_token {
    kind = "dial.token"
    depends_on = ["desk_kms"]
    addr = "${ref.dial.addr}"
    token = "${input.dial_root_token}"
    subject = "desk-cp"
    policies {
      transit = [read, write]
      kv = [read]
    }
  }
  db_pass {
    kind = "dial.kv_secret"
    depends_on = ["dial"]
    addr = "${ref.dial.addr}"
    token = "${input.dial_root_token}"
    namespace = "demo"
    path = "db_pass"
    generate = true
    length = 24
  }
  door {
    kind = "door.server"
    @VERSION@
    depends_on = ["root_ca"]
    port = @P_DOOR@
    tunnel_port = @P_DOOR_TUN@
    ui = true
    dial_addr = "${ref.dial.addr}"
    admin_token = "${input.door_token}"
    state = ".door/gateway.db"
  }
  web_target {
    kind = "door.target"
    depends_on = ["door"]
    server = "${ref.door.addr}"
    token = "${input.door_token}"
    name = "demo-web"
    protocol = "http"
    address = "127.0.0.1:@P_APP@"
    description = "Demo app managed by desk"
    allowed_roles = ["admin"]
    record_session = true
  }
  desk {
    kind = "desk.control_plane"
    @VERSION@
    depends_on = ["desk_dial_token"]
    port = @P_DESK@
    ui = true
    token = "${input.desk_token}"
    dial_addr = "${ref.dial.addr}"
    dial_token = "${ref.desk_dial_token.token}"
    dial_kms_key = "desk-root"
    state = ".desk/server.db"
  }
  worker {
    kind = "desk.agent"
    @VERSION@
    depends_on = ["desk"]
    name = "local-worker"
    server = "${ref.desk.addr}"
    token = "${input.desk_token}"
    labels { role = "demo" }
    dial_addr = "${ref.dial.addr}"
    dial_token = "${ref.desk_dial_token.token}"
    state = ".desk/agent.db"
  }
  apps {
    kind = "desk.apply"
    @VERSION@
    depends_on = ["worker", "db_pass"]
    manifest = "./cluster.dcf"
    server = "${ref.desk.addr}"
    token = "${input.desk_token}"
  }
}
outputs {
  dial_ui = "${ref.dial.ui_url}"
  door_ui = "${ref.door.ui_url}"
  desk_ui = "${ref.desk.ui_url}"
}
EOF
sed -i.bak -e "s|@VERSION@|$VERSION_LINE|" -e "s|@P_DIAL@|$P_DIAL|; s|@P_DOOR@|$P_DOOR|; s|@P_DOOR_TUN@|$P_DOOR_TUN|; s|@P_DESK@|$P_DESK|; s|@P_APP@|$P_APP|" infra.dcf && rm -f infra.dcf.bak

dam validate ./infra.dcf
dam apply --yes ./infra.dcf | tail -2
dam output
curl -fsS "http://127.0.0.1:$P_DIAL/v1/sys/health" >/dev/null || fail "dial not healthy"
curl -fsS -H "Authorization: Bearer v019-door-tok" "http://127.0.0.1:$P_DOOR/v1/targets" | grep demo-web >/dev/null || fail "door target missing"
curl -fsS "http://127.0.0.1:$P_DESK/api/v1/health" >/dev/null || fail "desk not healthy"
ok=0; out=""
for _ in $(seq 1 100); do
  if out=$(curl -fsS "http://127.0.0.1:$P_APP/" 2>/dev/null); then ok=1; break; fi
  sleep 0.2
done
[ $ok = 1 ] || fail "desk workload not serving"
echo "$out" | grep '"has_secret": true' >/dev/null || fail "workload did not get its dial secret: $out"
echo "workload: $out"
if command -v sqlite3 >/dev/null 2>&1; then
  # "./": sqlite3 3.55+ reads an argument starting with "." as a dot-command, and a
  # failed dump must not pass as "no plaintext tokens".
  dump="$(sqlite3 ./.dam/state.db .dump)" || fail "cannot dump the state DB"
  grep "CREATE TABLE" >/dev/null <<<"$dump" || fail "empty state DB dump"
  if grep "v019-dial-root\|v019-desk-tok\|v019-door-tok" >/dev/null <<<"$dump"; then
    fail "sensitive input stored in plain text"
  fi
  echo "state: no plaintext tokens"
fi
plan_changes | grep "0 create, 0 update, 0 drift, 0 destroy" >/dev/null || fail "re-plan not idempotent: $(plan_changes)"
# dial.pki_ca with replace_existing = true replaces only a CA whose common_name differs: an
# update that keeps the name adopts the CA, it never regenerates it.
ca_field() {
  curl -fsS -H "X-Vault-Token: v019-dial-root" "http://127.0.0.1:$P_DIAL/v1/pki/ca" |
    python3 -c 'import json,sys; print(json.load(sys.stdin)[sys.argv[1]])' "$1"
}
set_ca_props() { # COMMON_NAME TTL_DAYS
  python3 - "$1" "$2" << 'PY'
import re, sys
p = "infra.dcf"
s = open(p).read()
s = re.sub(r'common_name = "v019-root-ca[^"]*"(\n    replace_existing = true\n    ttl_days = \d+)?',
           'common_name = "%s"\n    replace_existing = true\n    ttl_days = %s' % (sys.argv[1], sys.argv[2]), s)
open(p, "w").write(s)
PY
}
fp1=$(ca_field fingerprint)
set_ca_props v019-root-ca 3000
dam apply --yes ./infra.dcf | tail -1
[ "$(ca_field fingerprint)" = "$fp1" ] || fail "replace_existing regenerated a CA that already had the wanted common_name"
set_ca_props v019-root-ca-2 3000
dam apply --yes ./infra.dcf | tail -1
[ "$(ca_field common_name)" = "v019-root-ca-2" ] || fail "replace_existing did not replace a CA with another common_name"
fp2=$(ca_field fingerprint)
[ "$fp2" != "$fp1" ] || fail "new common_name but the same CA"
set_ca_props v019-root-ca-2 3001
dam apply --yes ./infra.dcf | tail -1
[ "$(ca_field fingerprint)" = "$fp2" ] || fail "replace_existing regenerated the replacement CA on a later update"
echo "pki_ca replace_existing OK"
dam destroy --yes ./infra.dcf | tail -1
for p in "$P_DIAL" "$P_DOOR" "$P_DESK" "$P_APP"; do
  if curl -fsS --max-time 1 "http://127.0.0.1:$p/" >/dev/null 2>&1; then fail "port $p still listening after destroy"; fi
done
echo "stack OK"

# ---------------------------------------------------------------------------
echo "### 2. draw supply-chain gates"
if ! command -v podman >/dev/null 2>&1; then
  echo "skipped: podman not found"
else
  mkdir -p "$TMP/draw/keys" "$TMP/draw/ctx"; cd "$TMP/draw"; echo data > ctx/data.txt
  cat > app.dcf << 'EOF'
name = gate-demo
target = oci
tags = ["localhost/dam-gate-demo:v1"]
context = "./ctx"
sign = true
signing_key = "./keys/draw.key"
stages = [
  {
    name = runtime
    from = "docker.io/library/alpine:3.20"
    run = ["echo hi > /hello.txt"]
    cmd = ["/bin/sh", "-c", "cat /hello.txt"]
  }
]
EOF
  cat > infra.dcf << 'EOF'
//@schema $dam/stack
name = "draw-gates"
state = ".dam/state.db"
resources {
  app_image {
    kind = "draw.image"
    @VERSION@
    recipe = "./app.dcf"
    remove_on_destroy = true
  }
  app_sbom {
    kind = "draw.sbom"
    @VERSION@
    depends_on = ["app_image"]
    recipe = "./app.dcf"
    out = "./sbom/app.cdx.json"
    deny_pkgs = ["openssl-legacy"]
    max_components = 500
  }
  app_verify {
    kind = "draw.verify"
    @VERSION@
    depends_on = ["app_image"]
    artifact = "./.draw/gate-demo.sig.json"
    public_key = "./keys/draw.key.pub"
  }
}
outputs {
  sbom = "${ref.app_sbom.path}"
  components = "${ref.app_sbom.components}"
  digest = "${ref.app_verify.digest}"
}
EOF
  sed -i.bak "s|@VERSION@|$VERSION_LINE|" infra.dcf && rm -f infra.dcf.bak
  dam validate ./infra.dcf
  dam apply ./infra.dcf | tail -1
  plan_changes | grep "0 create, 0 update, 0 drift, 0 destroy" >/dev/null || fail "draw re-plan not idempotent"
  echo " " >> sbom/app.cdx.json
  dam plan ./infra.dcf | grep "app_sbom" >/dev/null || fail "tampered SBOM not detected"
  dam apply ./infra.dcf | tail -1
  cp keys/draw.key.pub keys/good.pub
  sed -e 's/gate-demo/other/; s#./keys/draw.key#./keys/other.key#' app.dcf > other.dcf
  dam_draw="$(command -v draw || find "$DAM_TOOLS_DIR/draw" -path '*/draw' -type f 2>/dev/null | sort | tail -1)"
  # A real signed build creates a second key pair; a dry run no longer signs (draw 0.11+).
  "$dam_draw" build other.dcf >/dev/null 2>&1 || true
  podman rmi -f localhost/dam-other:v1 >/dev/null 2>&1 || true
  [ -f keys/other.key.pub ] || fail "draw did not create a second signing key"
  cp keys/other.key.pub keys/draw.key.pub
  out=$(dam apply --yes ./infra.dcf --replace app_verify 2>&1 || true)
  echo "$out" | grep "draw verify failed" >/dev/null || fail "verify gate did not block a wrong key"
  cp keys/good.pub keys/draw.key.pub
  sed -i.bak 's/max_components = 500/max_components = 1/' infra.dcf
  out=$(dam apply --yes ./infra.dcf 2>&1 || true)
  echo "$out" | grep "draw sbom failed" >/dev/null || fail "sbom gate did not block"
  sed -i.bak 's/max_components = 1/max_components = 500/' infra.dcf && rm -f infra.dcf.bak
  dam destroy ./infra.dcf | tail -1
  echo "draw gates OK"
fi

# ---------------------------------------------------------------------------
echo "### 3. tool versions"
if [ "$MODE" = installed ]; then
  echo "skipped: DAM_SMOKE_TOOLS=installed"
else
  mkdir -p "$TMP/versions"; cd "$TMP/versions"
  stack() {
    cat > infra.dcf << EOF
//@schema \$dam/stack
name = "tools-smoke"
state = ".dam/state.db"
resources {
  dial {
    kind = "dial.server"
    port = $P_DIAL2
    dev = true
    $1
  }
}
EOF
  }
  # The binary path is the first word of the args, which pgrep -l does not print.
  # shellcheck disable=SC2009
  running() { ps -eo args | grep -E "^[^ ]*dial server .*$P_DIAL2" | grep -v grep | awk '{print $1}' | head -1; }
  latest=$(curl -fsSI https://github.com/17robots/dial/releases/latest | tr -d '\r' | sed -n 's#^[Ll]ocation: .*/tag/v##p')
  [ -n "$latest" ] || fail "cannot look up the latest dial release"
  older=$(curl -fsSL "https://api.github.com/repos/17robots/dial/releases?per_page=5" | python3 -c 'import json,sys; t=[r["tag_name"].lstrip("v") for r in json.load(sys.stdin)]; print(t[1] if len(t)>1 else t[0])')
  stack "version = \"$older\""; dam apply --yes ./infra.dcf | tail -1
  running | grep "/dial/$older/dial" >/dev/null || fail "pinned $older is not the running binary: $(running)"
  stack ""
  dam plan ./infra.dcf | grep "dial" >/dev/null || fail "unpinning did not show drift"
  dam apply ./infra.dcf | tail -1
  running | grep "/dial/$latest/dial" >/dev/null || fail "latest $latest is not the running binary: $(running)"
  plan_changes | grep "0 create, 0 update, 0 drift, 0 destroy" >/dev/null || fail "versions re-plan not idempotent"
  stack 'version = "0.0.1"'
  out=$(dam apply --yes ./infra.dcf 2>&1 || true)
  echo "$out" | grep "unavailable" >/dev/null || fail "bad pin did not fail clearly: $out"
  stack ""; dam destroy --yes ./infra.dcf | tail -1
  echo "versions OK ($older -> $latest)"
fi

echo "smoke_tools: all checks passed"
