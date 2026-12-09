#!/usr/bin/env bash
# The core smoke suite: the lifecycle every build must pass, with only the dam binary,
# python3 and the repository (release.yml runs it on each release build):
#
#   1. version, validate and graph of the examples
#   2. encrypted secrets
#   3-8. plan and apply with --vars-file and --var against an HTTP provider, outputs as
#      DCF, state that never shows a secret, an idempotent re-plan, drift detected and
#      repaired, a reverse-DAG destroy and the run history
#   9. cloud-init user data: cloud_config, file(), template(), locals, compress = gzip,
#      max_bytes, and file() confined to the project root
#
# Usage: scripts/smoke.sh [path/to/dam]   (default: build/dam)
# The other suites (README.md, "Development") cover the engine, state, policy, projects,
# providers and the 17robots tools in depth.
set -euo pipefail
. "$(dirname "$0")/lib/common.sh"
smoke_init smoke "${1:-}"
STATE_DB="$TMP/state.db"
cd "$ROOT"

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

echo "==> 3. plan & apply against an HTTP provider (tests/mock_provider.py)"
start_mock P_PROV provider

cat > "$TMP/vars.dcf" <<DCF
env = staging
base_dir = "$TMP/out"
DCF

cat > "$TMP/stack.dcf" <<DCF
name = smoke-iac

providers = [
  { kind = http, name = cloud, endpoint = "http://127.0.0.1:$P_PROV" }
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
"$DAM" plan "$TMP/stack.dcf" --vars-file "$TMP/vars.dcf" --var env=prod --state "$STATE_DB" | grep '5 create' >/dev/null
"$DAM" apply "$TMP/stack.dcf" --vars-file "$TMP/vars.dcf" --var env=prod --state "$STATE_DB"

grep -Eq 'vpc_id = cloud-vpc-[0-9]+' "$TMP/out/prod/nodes.dcf"
grep -q 'vm_ip = "10.0.1.42"' "$TMP/out/prod/nodes.dcf"
grep -q 'token=tok-super-secret' "$TMP/out/prod/token.txt"

echo "==> 5. verify outputs --dcf is valid DCF and state never leaks secrets"
"$DAM" output --dcf --state "$STATE_DB" > "$TMP/exported.dcf"
grep -q 'vm_ip = "10.0.1.42"' "$TMP/exported.dcf"
"$DAM" state list --state "$STATE_DB" | grep 'app_vm.*cloud.vm.*ready' >/dev/null
if "$DAM" state show token_file --state "$STATE_DB" | grep 'tok-super-secret' >/dev/null; then
  echo "secret value leaked into state show" >&2; exit 1
fi

echo "==> 6. idempotent plan (0 changes)"
"$DAM" plan "$TMP/stack.dcf" --vars-file "$TMP/vars.dcf" --var env=prod --state "$STATE_DB" | grep '0 create, 0 update, 0 drift, 0 destroy, 5 unchanged' >/dev/null

echo "==> 7. external drift detection & repair"
echo "drifted-content" > "$TMP/out/prod/token.txt"
"$DAM" refresh "$TMP/stack.dcf" --state "$STATE_DB" | grep '1 drifted' >/dev/null
"$DAM" plan "$TMP/stack.dcf" --vars-file "$TMP/vars.dcf" --var env=prod --state "$STATE_DB" | grep '1 drift' >/dev/null
"$DAM" apply "$TMP/stack.dcf" --vars-file "$TMP/vars.dcf" --var env=prod --state "$STATE_DB"
grep -q 'token=tok-super-secret' "$TMP/out/prod/token.txt"

echo "==> 8. reverse-DAG destroy"
"$DAM" destroy "$TMP/stack.dcf" --state "$STATE_DB" | grep 'destroyed 5 resource' >/dev/null
[[ ! -e "$TMP/out/prod" ]]
"$DAM" state list --state "$STATE_DB" | grep 'State is empty.' >/dev/null
"$DAM" history --state "$STATE_DB" | grep 'action=destroy' >/dev/null

echo "==> 9. cloud-init user data: cloud_config, file(), template(), locals"
CC="$TMP/cc"
CC_DB="$TMP/cc-state.db"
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
"$DAM" apply "$CC/stack.dcf" --state "$CC_DB" > "$TMP/cc-apply.log"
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
"$DAM" plan "$CC/stack.dcf" --state "$CC_DB" --var name=api > "$TMP/cc-plan.log"
grep -q 'content: 2 removed, 2 added (35 -> 35 lines)' "$TMP/cc-plan.log"
[[ "$(grep -c 'content: 2 removed, 2 added (35 -> 35 lines)' "$TMP/cc-plan.log")" == 2 ]]
grep -Eq '^ *- +NAME=web$' "$TMP/cc-plan.log"
grep -Eq '^ *\+ +NAME=api$' "$TMP/cc-plan.log"
grep -q 'content: <sensitive> -> <sensitive>' "$TMP/cc-plan.log"
if grep 'tok-super-secret' "$TMP/cc-plan.log" >/dev/null; then
  echo "secret value leaked into plan output" >&2; exit 1
fi
# max_bytes stops an oversized document; file() cannot leave the project root.
if "$DAM" plan "$CC/stack.dcf" --state "$CC_DB" --var limit=100B > "$TMP/cc-limit.log" 2>&1; then
  echo "max_bytes did not stop an oversized cloud-config" >&2; exit 1
fi
grep -q 'over its max_bytes (100 bytes)' "$TMP/cc-limit.log"
sed 's|parts/install.sh|../../../etc/passwd|' "$CC/lib/head.dcf" > "$CC/lib/head.dcf.new"
mv "$CC/lib/head.dcf.new" "$CC/lib/head.dcf"
if "$DAM" validate "$CC/stack.dcf" > "$TMP/cc-escape.log" 2>&1; then
  echo "file() read outside the project root" >&2; exit 1
fi
grep -q 'outside the project root' "$TMP/cc-escape.log"

echo "DAM SMOKE TEST PASSED!"
