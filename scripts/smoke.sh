#!/usr/bin/env bash
set -euo pipefail

DAM="${1:-./build/dam}"
TMP_DIR="$(mktemp -d /tmp/dam-smoke.XXXXXX)"
STATE_DB="$TMP_DIR/state.db"
PROV_PID=""

cleanup() {
  if [[ -n "$PROV_PID" ]]; then
    kill "$PROV_PID" 2>/dev/null || true
    wait "$PROV_PID" 2>/dev/null || true
  fi
  rm -rf "$TMP_DIR"
}
trap cleanup EXIT

echo "==> 1. version / validate / graph"
"$DAM" version
"$DAM" validate examples/local_stack.dcf
"$DAM" validate examples/prod_stack.dcf
"$DAM" graph examples/local_stack.dcf | grep '1. root_dir' >/dev/null
"$DAM" graph examples/local_stack.dcf --dot | grep '"root_dir" -> "app_banner"' >/dev/null

echo "==> 2. encrypted secrets"
"$DAM" secret set deploy_token "tok-super-secret" --state "$STATE_DB"
"$DAM" secret list --state "$STATE_DB" | grep 'deploy_token' >/dev/null
GOT="$("$DAM" secret get deploy_token --state "$STATE_DB")"
[[ "$GOT" == "tok-super-secret" ]]

echo "==> 3. start live HTTP provider plugin (mock cloud provider)"
cat > "$TMP_DIR/mock_provider.py" <<'PY'
import http.server, json, sys

port = int(sys.argv[1])
store = {}
order_log = []

class Handler(http.server.BaseHTTPRequestHandler):
    def do_POST(self):
        length = int(self.headers.get("Content-Length", "0"))
        req = json.loads(self.rfile.read(length).decode() or "{}")
        addr = req.get("address", "")
        kind = req.get("kind", "")
        pid = req.get("provider_id", "")
        props = req.get("props", {})

        if self.path == "/create":
            new_id = f"{kind.replace('.', '-')}-{addr}-01"
            outs = {"id": new_id}
            if kind == "cloud.vpc":
                outs["cidr"] = props.get("cidr", "10.0.0.0/16")
            elif kind == "cloud.vm":
                outs["ip"] = "10.0.1.42"
                outs["vpc_id"] = props.get("vpc_id", "")
            store[new_id] = {"kind": kind, "props": props, "outputs": outs}
            order_log.append(("create", addr))
            self._send({"exists": True, "provider_id": new_id, "outputs": outs})
        elif self.path == "/read":
            item = store.get(pid)
            if not item:
                self._send({"exists": False, "drifted": True, "provider_id": pid, "outputs": {}})
            else:
                self._send({"exists": True, "drifted": False, "provider_id": pid, "outputs": item["outputs"]})
        elif self.path == "/update":
            item = store.get(pid, {"outputs": {"id": pid}})
            outs = item["outputs"]
            if kind == "cloud.vm":
                outs["vpc_id"] = props.get("vpc_id", "")
            store[pid] = {"kind": kind, "props": props, "outputs": outs}
            order_log.append(("update", addr))
            self._send({"exists": True, "provider_id": pid, "outputs": outs})
        elif self.path == "/delete":
            store.pop(pid, None)
            order_log.append(("delete", addr))
            self._send({"exists": False, "provider_id": pid, "outputs": {}})
        else:
            self._send({"error": f"unknown path {self.path}"}, 404)

    def _send(self, payload, status=200):
        body = json.dumps(payload).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, fmt, *args):
        pass

http.server.HTTPServer(("127.0.0.1", port), Handler).serve_forever()
PY

python3 "$TMP_DIR/mock_provider.py" 18921 &
PROV_PID=$!
# Wait until the mock accepts connections (a fixed sleep raced on slow macOS runners).
i=0
until curl -s -o /dev/null http://127.0.0.1:18921/; do
  i=$((i + 1))
  if [ "$i" -ge 100 ]; then echo "mock provider did not start" >&2; exit 1; fi
  sleep 0.1
done

cat > "$TMP_DIR/vars.dcf" <<DCF
env = staging
base_dir = "$TMP_DIR/out"
DCF

cat > "$TMP_DIR/stack.dcf" <<DCF
name = smoke-iac

providers = [
  { kind = http, name = cloud, endpoint = "http://127.0.0.1:18921" }
]

inputs {
  env { type = string, default = dev }
  base_dir { type = string }
}

resources {
  out_dir {
    kind = local.dir
    props {
      path = "\${input.base_dir}/\${input.env}"
    }
  }

  vpc {
    kind = cloud.vpc
    props {
      cidr = "10.42.0.0/16"
    }
  }

  app_vm {
    kind = cloud.vm
    props {
      vpc_id = "\${ref.vpc.id}"
      env = "\${input.env}"
    }
  }

  desk_inventory {
    kind = local.template_dcf
    props {
      path = "\${ref.out_dir.path}/nodes.dcf"
      data {
        env = "\${input.env}"
        vpc_id = "\${ref.vpc.id}"
        vm_ip = "\${ref.app_vm.ip}"
      }
    }
  }

  token_file {
    kind = local.file
    props {
      path = "\${ref.out_dir.path}/token.txt"
      content = "env=\${input.env} token=\${secret.deploy_token}"
    }
  }
}

outputs {
  env = "\${input.env}"
  vpc_id = "\${ref.vpc.id}"
  vm_ip = "\${ref.app_vm.ip}"
  nodes_file = "\${ref.desk_inventory.path}"
}
DCF

echo "==> 4. plan & apply (with --vars-file + --var override + HTTP provider)"
"$DAM" plan "$TMP_DIR/stack.dcf" --vars-file "$TMP_DIR/vars.dcf" --var env=prod --state "$STATE_DB" | grep '5 create' >/dev/null
"$DAM" apply "$TMP_DIR/stack.dcf" --vars-file "$TMP_DIR/vars.dcf" --var env=prod --state "$STATE_DB"

grep -q 'vpc_id = cloud-vpc-vpc-01' "$TMP_DIR/out/prod/nodes.dcf"
grep -q 'vm_ip = "10.0.1.42"' "$TMP_DIR/out/prod/nodes.dcf"
grep -q 'token=tok-super-secret' "$TMP_DIR/out/prod/token.txt"

echo "==> 5. verify outputs --dcf is valid DCF and state never leaks secrets"
"$DAM" output --dcf --state "$STATE_DB" > "$TMP_DIR/exported.dcf"
grep -q 'vm_ip = "10.0.1.42"' "$TMP_DIR/exported.dcf"
"$DAM" state list --state "$STATE_DB" | grep 'app_vm.*cloud.vm.*ready' >/dev/null
if "$DAM" state show token_file --state "$STATE_DB" | grep 'tok-super-secret' >/dev/null; then
  echo "secret value leaked into state show" >&2; exit 1
fi

echo "==> 6. idempotent plan (0 changes)"
"$DAM" plan "$TMP_DIR/stack.dcf" --vars-file "$TMP_DIR/vars.dcf" --var env=prod --state "$STATE_DB" | grep '0 create, 0 update, 0 drift, 0 destroy, 5 unchanged' >/dev/null

echo "==> 7. external drift detection & repair"
echo "drifted-content" > "$TMP_DIR/out/prod/token.txt"
"$DAM" refresh "$TMP_DIR/stack.dcf" --state "$STATE_DB" | grep '1 drifted' >/dev/null
"$DAM" plan "$TMP_DIR/stack.dcf" --vars-file "$TMP_DIR/vars.dcf" --var env=prod --state "$STATE_DB" | grep '1 drift' >/dev/null
"$DAM" apply "$TMP_DIR/stack.dcf" --vars-file "$TMP_DIR/vars.dcf" --var env=prod --state "$STATE_DB"
grep -q 'token=tok-super-secret' "$TMP_DIR/out/prod/token.txt"

echo "==> 8. reverse-DAG destroy"
"$DAM" destroy "$TMP_DIR/stack.dcf" --state "$STATE_DB" | grep 'destroyed 5 resource' >/dev/null
[[ ! -e "$TMP_DIR/out/prod" ]]
"$DAM" state list --state "$STATE_DB" | grep 'State is empty.' >/dev/null
"$DAM" history --state "$STATE_DB" | grep 'action=destroy' >/dev/null

echo "DAM SMOKE TEST PASSED!"
