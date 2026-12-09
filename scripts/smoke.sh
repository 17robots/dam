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

echo "==> 9. cloud-init user data: cloud_config, file(), template(), locals"
CC="$TMP_DIR/cc"
CC_DB="$TMP_DIR/cc-state.db"
mkdir -p "$CC/lib/parts"
# A part with shell expansions dam must leave alone, quotes, backslashes and a tab.
cat > "$CC/lib/parts/install.sh" <<'SH'
#!/bin/sh
set -eu
tool="$1"; version="$2"
asset="${tool}-${version}-linux.tar.gz"   # not a dam token
printf '%s\n' "${asset}" "$${PPID}" 'a\tb' "\"quoted\""
	echo "tab-indented: ok"
SH
printf 'NAME=${input.name}\nREBOOT=${locals.reboot}\nLITERAL=$${HOME}\n' > "$CC/lib/parts/env.tpl"
cat > "$CC/lib/head.dcf" <<'DCF'
// Shared by every host; file() and template() paths are relative to this file.
head {
  package_update = true
  timezone = "${input.tz}"
  packages = "${input.packages}"
  users = [
    { name = admin, groups = [sudo], shell = "/bin/bash", sudo = "ALL=(ALL) NOPASSWD:ALL", ssh_authorized_keys = [$locals.admin_key] }
  ]
  write_files = [
    { path = /usr/local/sbin/install-release, permissions = "0755", content = "${file('parts/install.sh')}" }
    { path = /etc/host.env, permissions = "0644", content = "${template('parts/env.tpl')}" }
    { path = /etc/apt/apt.conf.d/52reboot, content = "Unattended-Upgrade::Automatic-Reboot-Time \"${locals.reboot}\";\n" }
  ]
}
DCF
cat > "$CC/stack.dcf" <<'DCF'
name = cc-smoke
inputs {
  tz = "America/Toronto"
  name = web
  version = "0.6.0"
  packages { type = list, default = [curl, "ca-certificates"] }
  limit = 64KiB
}
locals {
  use lib/head.dcf
  admin_key = "ssh-ed25519 AAAAC3Nza admin@example"
  reboot = "04:00"
}
resources {
  user_data {
    kind = local.file
    path = user-data.yaml
    content {
      cloud_config = [
        $locals.head
        {
          users = [{ name = door, system = true, no_create_home = true }]
          write_files = [{ path = /etc/token, permissions = "0600", content = "${secret.deploy_token}\n" }]
          runcmd = [
            [/usr/local/sbin/install-release, door, "${input.version}"]
            [systemctl, enable, "--now", door.service]
          ]
        }
      ]
      max_bytes = "${input.limit}"
    }
    sensitive = [content]
  }
  public {
    kind = local.file
    path = public.yaml
    content.cloud_config = [$locals.head, { runcmd = [[echo, "${input.name}"]] }]
  }
  // The same document gzip-compressed: plans and state keep the text.
  packed {
    kind = local.file
    path = public.yaml.gz
    content {
      cloud_config = [$locals.head, { runcmd = [[echo, "${input.name}"]] }]
      compress = gzip
    }
  }
}
DCF
"$DAM" secret set deploy_token "tok-super-secret" --state "$CC_DB"
"$DAM" validate "$CC/stack.dcf"
"$DAM" apply "$CC/stack.dcf" --state "$CC_DB" > "$TMP_DIR/cc-apply.log"
head -n 1 "$CC/user-data.yaml" | grep -qx '#cloud-config'
grep -qF 'asset="${tool}-${version}-linux.tar.gz"   # not a dam token' "$CC/user-data.yaml"
grep -qF 'NAME=web' "$CC/user-data.yaml"
grep -qF 'LITERAL=${HOME}' "$CC/user-data.yaml"
grep -qF 'Automatic-Reboot-Time "04:00";' "$CC/user-data.yaml"
grep -qF 'tok-super-secret' "$CC/user-data.yaml"
if python3 -c 'import yaml' 2>/dev/null; then
  python3 - "$CC/user-data.yaml" "$CC/lib/parts/install.sh" <<'PY'
import sys, yaml
text, part = open(sys.argv[1]).read(), open(sys.argv[2]).read()
doc = yaml.safe_load(text)
assert doc["package_update"] is True and doc["timezone"] == "America/Toronto", doc
assert doc["packages"] == ["curl", "ca-certificates"], doc["packages"]
assert [u["name"] for u in doc["users"]] == ["admin", "door"], doc["users"]
assert doc["users"][0]["ssh_authorized_keys"] == ["ssh-ed25519 AAAAC3Nza admin@example"]
files = {f["path"]: f for f in doc["write_files"]}
assert files["/usr/local/sbin/install-release"]["content"] == part, "file() part is not verbatim"
assert files["/usr/local/sbin/install-release"]["permissions"] == "0755"
assert files["/etc/host.env"]["content"] == "NAME=web\nREBOOT=04:00\nLITERAL=${HOME}\n"
assert files["/etc/apt/apt.conf.d/52reboot"]["content"] == 'Unattended-Upgrade::Automatic-Reboot-Time "04:00";\n'
assert files["/etc/token"]["content"] == "tok-super-secret\n"
assert doc["runcmd"] == [["/usr/local/sbin/install-release", "door", "0.6.0"],
                         ["systemctl", "enable", "--now", "door.service"]], doc["runcmd"]
print("    user-data parses as YAML and matches")
PY
else
  echo "    (python3 has no yaml module: structural checks only)"
fi
# The secret never reaches state or plan output; the public copy diffs by line.
if "$DAM" state show user_data --state "$CC_DB" | grep 'tok-super-secret' >/dev/null; then
  echo "secret value leaked into state show" >&2; exit 1
fi
# compress = gzip: the file is the gzip of the same text, and deterministic.
[[ "$(od -An -tx1 -N4 "$CC/public.yaml.gz" | tr -d ' ')" == 1f8b0800 ]]
gzip -dc "$CC/public.yaml.gz" | cmp - "$CC/public.yaml"
"$DAM" plan "$CC/stack.dcf" --state "$CC_DB" | grep '0 create, 0 update, 0 drift, 0 destroy, 3 unchanged' >/dev/null
"$DAM" plan "$CC/stack.dcf" --state "$CC_DB" --var name=api > "$TMP_DIR/cc-plan.log"
grep -q 'content: 2 removed, 2 added (35 -> 35 lines)' "$TMP_DIR/cc-plan.log"
[[ "$(grep -c 'content: 2 removed, 2 added (35 -> 35 lines)' "$TMP_DIR/cc-plan.log")" == 2 ]]
grep -Eq '^ *- +NAME=web$' "$TMP_DIR/cc-plan.log"
grep -Eq '^ *\+ +NAME=api$' "$TMP_DIR/cc-plan.log"
grep -q 'content: <sensitive> -> <sensitive>' "$TMP_DIR/cc-plan.log"
if grep 'tok-super-secret' "$TMP_DIR/cc-plan.log" >/dev/null; then
  echo "secret value leaked into plan output" >&2; exit 1
fi
# max_bytes stops an oversized document; file() cannot leave the project root.
if "$DAM" plan "$CC/stack.dcf" --state "$CC_DB" --var limit=100B > "$TMP_DIR/cc-limit.log" 2>&1; then
  echo "max_bytes did not stop an oversized cloud-config" >&2; exit 1
fi
grep -q 'over its max_bytes (100 bytes)' "$TMP_DIR/cc-limit.log"
sed 's|parts/install.sh|../../../etc/passwd|' "$CC/lib/head.dcf" > "$CC/lib/head.dcf.new"
mv "$CC/lib/head.dcf.new" "$CC/lib/head.dcf"
if "$DAM" validate "$CC/stack.dcf" > "$TMP_DIR/cc-escape.log" 2>&1; then
  echo "file() read outside the project root" >&2; exit 1
fi
grep -q 'outside the project root' "$TMP_DIR/cc-escape.log"

echo "DAM SMOKE TEST PASSED!"
