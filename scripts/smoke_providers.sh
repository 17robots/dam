#!/usr/bin/env bash
# End-to-end checks of the provider plugins' contract with dam, and of the schemas
# they give dcf (no cloud account: tests/mock_cloud_api.py stands in for the APIs):
#
#   1. cloudflare/aws/gcp plugins: API errors fail the plan; only a definite
#      not-found reads as missing; failed deletes keep the object in state
#   2. podman: an unreachable podman is an error, never "object is gone"
#   3. aws.route53_record deletes really delete; unhandled deletes are errors
#   4. plugins keep tokens and request bodies out of curl's argv
#   5. `dam schemas` installs the built-in schemas and those of a third-party
#      dam-provider-* found on PATH; each plugin answers --schema
#   6. `dcf check` accepts typed, third-party and fallback kinds, locals and for_each,
#      and rejects a misspelled prop of a discovered kind
#   7. `dcf lsp` completes the props of the kind at hand, discovered kinds included
#   8. `dam tf-schema` runs tofu in a workspace of its own under $TMPDIR and removes it
#
# Usage: scripts/smoke_providers.sh [path/to/dam]
#   The plugins are taken from the dam binary's directory. Needs python3, curl and dcf.
set -euo pipefail
. "$(dirname "$0")/lib/common.sh"
smoke_init providers "${1:-}"
DCF_BIN="$(cd "$ROOT" && mise which dcf 2>/dev/null || command -v dcf)" || fail "needs dcf"
start_mock P_API cloud_api
P_CF="$(free_port)"
P_AWS="$(free_port)"
P_GCP="$(free_port)"
P_PODMAN="$(free_port)"

echo "==> 1. provider plugins: API errors are errors, only not-found is missing"
for p in cloudflare aws gcp; do
  [[ -x "$BIN_DIR/dam-provider-$p" ]] || fail "missing $BIN_DIR/dam-provider-$p (build the plugins next to dam)"
done
# The plugins run curl through a wrapper that records curl's argv and stdin
# (section 4 checks that no token or request body is in an argv).
fake_curl
PATH="$TMP/fakecurl:$PATH" start "$BIN_DIR/dam-provider-cloudflare" --port "$P_CF"
PATH="$TMP/fakecurl:$PATH" AWS_ACCESS_KEY_ID=AKIATEST AWS_SECRET_ACCESS_KEY=SECRETTEST AWS_SESSION_TOKEN=aws-sess-t0ken \
  start "$BIN_DIR/dam-provider-aws" --port "$P_AWS"
PATH="$TMP/fakecurl:$PATH" GOOGLE_OAUTH_ACCESS_TOKEN=gcp-t0ken start "$BIN_DIR/dam-provider-gcp" --port "$P_GCP"
wait_port "$P_CF"
wait_port "$P_AWS"
wait_port "$P_GCP"
API="http://127.0.0.1:$P_API"

# plugin_case NAME KIND ID PROPS NOT_FOUND_STATUS NOT_FOUND_BODY
plugin_case() {
  local name="$1" kind="$2" id="$3" props="$4" nf_status="$5" nf_body="$6" port="$7"
  local st="$TMP/p-$name.db" stack="$TMP/p-$name.dcf"
  cat >"$stack" <<EOF
name = fixes-$name
providers = [
  { kind = http, name = ${kind%%.*}, endpoint = "http://127.0.0.1:$port" }
]
resources {
  obj {
    kind = $kind
$props
  }
}
EOF
  ctl "$P_API" '{"status": 0}'
  expect_ok "imported 'obj'" "$DAM" import "$stack" obj "$id" --state "$st"
  expect_ok '1 unchanged' "$DAM" plan "$stack" --state "$st"
  for status in 500 503 403 429; do
    ctl "$P_API" "{\"status\": $status, \"body\": \"upstream says no\"}"
    expect_fail 'provider read failed' "$DAM" plan "$stack" --state "$st"
  done
  ctl "$P_API" "{\"status\": $nf_status, \"body\": \"$nf_body\"}"
  expect_ok '1 drift' "$DAM" plan "$stack" --state "$st"
  ctl "$P_API" '{"status": 503, "body": "down"}'
  expect_fail 'failed' "$DAM" destroy "$stack" --state "$st"
  expect_ok 'obj' "$DAM" state list --state "$st"
  ctl "$P_API" '{"status": 0}'
}
plugin_case cloudflare cloudflare.dns_record rec-1 "    zone_id = z1
    name = www.example.com
    type = A
    content = \"1.2.3.4\"
    api_token = cf-t0ken
    api_base = \"$API\"" 404 '{\"success\":false}' "$P_CF"
plugin_case aws aws.vpc vpc-1 "    cidr_block = \"10.0.0.0/16\"
    endpoint = \"$API\"" 400 '<Response><Errors><Error><Code>InvalidVpcID.NotFound</Code></Error></Errors></Response>' "$P_AWS"
plugin_case gcp gcp.network net-1 "    project = p1
    name = net-1
    api_base = \"$API\"" 404 '{}' "$P_GCP"

echo "==> 2. podman: an unreachable podman is an error, never 'object is gone'"
[[ -x "$BIN_DIR/dam-provider-podman" ]] || fail "missing $BIN_DIR/dam-provider-podman (build the plugins next to dam)"
mkdir -p "$TMP/fakepodman"
# Mode "down": the socket error podman prints when its service is unreachable.
# Mode "missing": podman's own not-found answers for each command.
cat >"$TMP/fakepodman/podman" <<EOF
#!/bin/sh
mode="\$(cat "$TMP/podman-mode")"
if [ "\$mode" = down ]; then
  echo 'Cannot connect to Podman. Please verify your connection to the Linux system using \`podman system connection list\`' >&2
  echo 'Error: unable to connect to Podman socket: failed to connect: dial unix /run/user/1000/podman/podman.sock: connect: no such file or directory' >&2
  exit 125
fi
case "\$1 \$2" in
  "network exists"|"volume exists"|"image exists") exit 1 ;;
  "container inspect") echo 'Error: no such container "x"' >&2; exit 125 ;;
  "network rm") echo 'Error: unable to find network with name or ID x: network not found' >&2; exit 1 ;;
  "volume rm") echo 'Error: no volume with name "x" found: no such volume' >&2; exit 1 ;;
  "rmi -f") echo 'Error: x: image not known' >&2; exit 1 ;;
  "rm -f") echo 'Error: no container with ID or name "x" found: no such container' >&2; exit 1 ;;
esac
exit 3
EOF
chmod +x "$TMP/fakepodman/podman"
echo down >"$TMP/podman-mode"
PATH="$TMP/fakepodman:$PATH" start "$BIN_DIR/dam-provider-podman" --port "$P_PODMAN"
wait_port "$P_PODMAN"
# podman_call OP KIND: prints "<http status> <body>"
podman_call() {
  curl -sS -o "$TMP/podman-body" -w '%{http_code}' -X POST "http://127.0.0.1:$P_PODMAN/$1" \
    -d "{\"kind\": \"$2\", \"provider_id\": \"x\", \"props\": {}}"
  printf ' %s\n' "$(cat "$TMP/podman-body")"
}
for kind in podman.container podman.network podman.volume podman.image; do
  for op in read delete; do
    out="$(podman_call "$op" "$kind")"
    [[ "$out" == 502* ]] || fail "podman down: $op $kind must fail, got: $out"
  done
done
echo missing >"$TMP/podman-mode"
for kind in podman.container podman.network podman.volume podman.image; do
  out="$(podman_call read "$kind")"
  [[ "$out" == 200*'"exists":false'* ]] || fail "podman missing: read $kind must report it gone, got: $out"
  out="$(podman_call delete "$kind")"
  [[ "$out" == 200* ]] || fail "podman missing: delete $kind must succeed, got: $out"
done

echo "==> 3. deletes: Route53 records are really deleted; unhandled deletes are errors"
ST11="$TMP/s11.db"
cat >"$TMP/s11.dcf" <<EOF
name = fixes-r53
providers = [
  { kind = http, name = aws, endpoint = "http://127.0.0.1:$P_AWS" }
]
resources {
  www {
    kind = aws.route53_record
    zone_id = Z1
    name = www.example.com
    type = A
    value = "1.2.3.4"
    endpoint = "$API"
  }
}
EOF
r53() { curl -sS "$API/_r53"; }
ctl "$P_API" '{"status": 0}'
"$DAM" apply "$TMP/s11.dcf" --state "$ST11" >/dev/null
r53 | grep '"www.example.com."' >/dev/null || fail "route53 record not created: $(r53)"
expect_ok 'destroyed 1' "$DAM" destroy "$TMP/s11.dcf" --state "$ST11"
[[ "$(r53)" == "[]" ]] || fail "route53 destroy left the record behind: $(r53)"
# Already gone: the delete succeeds.
"$DAM" apply "$TMP/s11.dcf" --state "$ST11" >/dev/null
curl -sS -X POST "$API/_r53" >/dev/null
expect_ok 'destroyed 1' "$DAM" destroy "$TMP/s11.dcf" --state "$ST11"
# A failed delete keeps the record in state.
"$DAM" apply "$TMP/s11.dcf" --state "$ST11" >/dev/null
ctl "$P_API" '{"status": 503, "body": "down"}'
expect_fail 'failed' "$DAM" destroy "$TMP/s11.dcf" --state "$ST11"
expect_ok 'www' "$DAM" state list --state "$ST11"
ctl "$P_API" '{"status": 0}'
expect_ok 'destroyed 1' "$DAM" destroy "$TMP/s11.dcf" --state "$ST11"
[[ "$(r53)" == "[]" ]] || fail "route53 record left behind: $(r53)"

# plugin_delete PORT JSON: the HTTP status of a direct /delete call
plugin_delete() {
  curl -sS -o /dev/null -w '%{http_code}' -X POST "http://127.0.0.1:$1/delete" -d "$2"
}
for req in \
  "$P_AWS {\"kind\": \"aws.bogus\", \"provider_id\": \"x\", \"props\": {\"endpoint\": \"$API\"}}" \
  "$P_AWS {\"kind\": \"aws.vpc\", \"provider_id\": \"\", \"props\": {\"endpoint\": \"$API\"}}" \
  "$P_AWS {\"kind\": \"aws.iam_role_policy\", \"provider_id\": \"p\", \"props\": {\"endpoint\": \"$API\"}}" \
  "$P_CF {\"kind\": \"cloudflare.bogus\", \"provider_id\": \"x\", \"props\": {\"api_token\": \"t\", \"zone_id\": \"z\", \"api_base\": \"$API\"}}" \
  "$P_GCP {\"kind\": \"gcp.bogus\", \"provider_id\": \"x\", \"props\": {\"api_base\": \"$API\"}}" \
  "$P_GCP {\"kind\": \"gcp.network\", \"provider_id\": \"\", \"props\": {\"api_base\": \"$API\"}}"; do
  code="$(plugin_delete "${req%% *}" "${req#* }")"
  [[ "$code" != 200 ]] || fail "delete must fail, got HTTP 200 for: $req"
done

echo "==> 4. provider plugins keep tokens and request bodies out of curl's argv"
[[ -s "$TMP/curl-argv.log" ]] || fail "the curl wrapper recorded nothing"
for secret in cf-t0ken gcp-t0ken aws-sess-t0ken Authorization 'Action=' '<ChangeResourceRecordSetsRequest'; do
  if grep -F -- "$secret" "$TMP/curl-argv.log" >/dev/null; then fail "'$secret' found in a curl argv"; fi
done
for secret in cf-t0ken gcp-t0ken aws-sess-t0ken 'Action=' '<Action>DELETE</Action>'; do
  grep -F -- "$secret" "$TMP/curl-stdin.log" >/dev/null || fail "'$secret' never reached curl (on stdin)"
done

mkdir -p "$TMP/home" "$TMP/bin" "$TMP/work"

# 1. Create a mock third-party provider plugin `dam-provider-acme` on PATH
cat > "$TMP/bin/dam-provider-acme" <<'EOF'
#!/usr/bin/env bash
if [[ "${1:-}" == "--schema" ]]; then
  cat <<'SCHEMA'
type AcmeWidget = {
  /// Custom third-party Acme Widget resource.
  kind: "acme.widget"
  /// Widget size in units.
  size?: u32 | string min 1
  /// Widget color label.
  color?: string min 1
}
SCHEMA
  exit 0
fi
exit 1
EOF
chmod +x "$TMP/bin/dam-provider-acme"

echo "==> 5. dam schemas: built-in and PATH-discovered provider schemas for dcf"
HOME="$TMP/home" PATH="$TMP/bin:$PATH" "$DAM" schemas | tee "$TMP/schemas.out"
grep -q "acme" "$TMP/schemas.out"
grep -q "AcmeWidget" "$TMP/home/.dam/schemas/resource.schema.dcf"
grep -q "resource_meta.schema.dcf" "$TMP/home/.dam/schemas/providers/acme.schema.dcf"

"$BIN_DIR/dam-provider-aws" --schema | grep 'kind: "aws.vpc"' >/dev/null
"$BIN_DIR/dam-provider-gcp" --schema | grep 'kind: "gcp.network"' >/dev/null
"$BIN_DIR/dam-provider-cloudflare" --schema | grep 'kind: "cloudflare.r2_bucket"' >/dev/null
"$BIN_DIR/dam-provider-podman" --schema | grep 'kind: "podman.container"' >/dev/null
"$BIN_DIR/dam-provider-ssh" --schema | grep 'kind: "ssh.desk_agent"' >/dev/null
"$BIN_DIR/dam-provider-draw" --schema | grep 'kind: "draw.image"' >/dev/null

echo "==> 6. dcf check: typed, third-party and fallback kinds; locals and for_each"
cat > "$TMP/work/good.dcf" <<'EOF'
//@schema $dam/stack
name = typed-demo

resources {
  vpc {
    kind = "aws.vpc"
    cidr_block = "10.0.0.0/16"
    enable_dns_hostnames = true
  }
  widget {
    kind = "acme.widget"
    size = 42
    color = "cobalt"
    depends_on = vpc
  }
  mystery {
    kind = "unregistered.thing"
    arbitrary = 123
  }
}
EOF
HOME="$TMP/home" "$DCF_BIN" check "$TMP/work/good.dcf"

cat > "$TMP/work/bad_acme.dcf" <<'EOF'
//@schema $dam/stack
name = bad-acme
resources {
  widget {
    kind = "acme.widget"
    siz = 42
  }
}
EOF
cat >"$TMP/work/locals_stack.dcf" <<'EOF'
//@schema $dam/stack
name = locals-smoke
locals {
  servers {
    web { size = "t3.small", port = 8080 }
    api { size = "t3.medium", port = 9090 }
  }
}
resources {
  server {
    kind = local.template_dcf
    for_each = $locals.servers
    path = "srv-${each.key}.dcf"
    data { name = "${each.key}", size = "${each.size}", port = "${each.port}" }
  }
  dns {
    kind = local.file
    for_each = $locals.servers
    path = "dns-${each.key}.txt"
    content = "${each.key}->${ref.server[${each.key}].path}"
  }
}
EOF
HOME="$TMP/home" "$DCF_BIN" check "$TMP/work/locals_stack.dcf"
if HOME="$TMP/home" "$DCF_BIN" check "$TMP/work/bad_acme.dcf" 2>/dev/null; then
  echo "FAIL: misspelled acme.widget field should have been rejected!" >&2
  exit 1
fi

echo "==> 7. dcf lsp: completion narrowed per kind (built-in aws.vpc, discovered acme.widget)"
# The interpreter itself, not a version manager's shim: with HOME moved, a
# shim (mise's) would look for its trusted configs under the new HOME.
PYTHON3="$(python3 -c 'import sys; print(sys.executable)')"
HOME="$TMP/home" DCF_BIN="$DCF_BIN" TMP_WORK="$TMP/work" "$PYTHON3" - <<'PY'
import json, os, subprocess
from pathlib import Path

dcf_bin = os.environ["DCF_BIN"]
work = Path(os.environ["TMP_WORK"])
stack_path = work / "lsp_demo.dcf"
stack_src = (
    '//@schema $dam/stack\n'
    'name = lsp-demo\n'
    'resources {\n'
    '  vpc {\n'
    '    kind = "aws.vpc"\n'
    '    \n'
    '  }\n'
    '  widget {\n'
    '    kind = "acme.widget"\n'
    '    \n'
    '  }\n'
    '}\n'
)
stack_path.write_text(stack_src, encoding="utf-8")
uri = stack_path.as_uri()

def send(p, obj):
    raw = json.dumps(obj).encode("utf-8")
    p.stdin.write(f"Content-Length: {len(raw)}\r\n\r\n".encode("ascii") + raw)
    p.stdin.flush()

def recv(p):
    cl = 0
    while True:
        line = p.stdout.readline().decode("ascii")
        if line in ("\r\n", "\n", ""):
            break
        if line.lower().startswith("content-length:"):
            cl = int(line.split(":", 1)[1].strip())
    return json.loads(p.stdout.read(cl).decode("utf-8"))

proc = subprocess.Popen([dcf_bin, "lsp"], stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
try:
    send(proc, {"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {"capabilities": {}}})
    assert recv(proc)["id"] == 1
    send(proc, {"jsonrpc": "2.0", "method": "initialized", "params": {}})
    send(proc, {"jsonrpc": "2.0", "method": "textDocument/didOpen", "params": {
        "textDocument": {"uri": uri, "languageId": "dcf", "version": 1, "text": stack_src}
    }})
    _ = recv(proc)  # publishDiagnostics

    # vpc (line 5) -> aws.vpc fields ONLY
    send(proc, {"jsonrpc": "2.0", "id": 2, "method": "textDocument/completion", "params": {
        "textDocument": {"uri": uri}, "position": {"line": 5, "character": 4}
    }})
    vpc_labels = {i["label"] for i in recv(proc)["result"]}
    assert "cidr_block" in vpc_labels and "enable_dns_hostnames" in vpc_labels, vpc_labels
    assert "size" not in vpc_labels and "ami" not in vpc_labels, vpc_labels

    # widget (line 9) -> dynamically discovered acme.widget fields + inherited meta fields ONLY
    send(proc, {"jsonrpc": "2.0", "id": 3, "method": "textDocument/completion", "params": {
        "textDocument": {"uri": uri}, "position": {"line": 9, "character": 4}
    }})
    acme_labels = {i["label"] for i in recv(proc)["result"]}
    assert {"size", "color", "for_each", "depends_on"}.issubset(acme_labels), acme_labels
    assert "cidr_block" not in acme_labels and "ami" not in acme_labels, acme_labels

    # kind = (line 4, col 11) -> includes BOTH built-in aws.vpc AND dynamic acme.widget!
    send(proc, {"jsonrpc": "2.0", "id": 4, "method": "textDocument/completion", "params": {
        "textDocument": {"uri": uri}, "position": {"line": 4, "character": 11}
    }})
    kinds = {i["label"] for i in recv(proc)["result"]}
    assert {"aws.vpc", "aws.ec2_instance", "local.file", "acme.widget"}.issubset(kinds), kinds

    send(proc, {"jsonrpc": "2.0", "id": 5, "method": "shutdown", "params": None})
    assert recv(proc)["id"] == 5
    send(proc, {"jsonrpc": "2.0", "method": "exit", "params": None})
    proc.wait(timeout=5)
    assert proc.returncode == 0
finally:
    if proc.poll() is None:
        proc.kill()
print("LSP dynamic per-kind autocomplete OK!")
PY

echo "==> 8. dam tf-schema: a workspace of its own under \$TMPDIR, removed afterwards"
# A stand-in tofu: `init` leaves a provider download behind and records the workspace,
# `providers schema -json` prints one resource type.
mkdir -p "$TMP/tf-tmp"
cat >"$TMP/fake-tofu" <<EOF
#!/bin/sh
dir="\${1#-chdir=}"
case "\$2" in
  init) mkdir -p "\$dir/.terraform/providers" && echo plugin >"\$dir/.terraform/providers/bin" && echo "\$dir" >"$TMP/tf-seen" ;;
  providers) echo '{"format_version":"1.0","provider_schemas":{"registry.opentofu.org/hashicorp/random":{"resource_schemas":{"random_pet":{"block":{"attributes":{"length":{"type":"number","optional":true}}}}}}}}' ;;
  *) exit 1 ;;
esac
EOF
chmod +x "$TMP/fake-tofu"
expect_ok "1 Terraform resource" env DAM_TF_BIN="$TMP/fake-tofu" TMPDIR="$TMP/tf-tmp" "$DAM" tf-schema hashicorp/random --out "$TMP/tf_random.schema.dcf"
grep -F 'kind: "tf.random_pet"' "$TMP/tf_random.schema.dcf" >/dev/null || fail "tf-schema did not write the random_pet kind"
[[ "$(cat "$TMP/tf-seen")" == "$TMP/tf-tmp/dam-tf-schema-random-"* ]] || fail "tf-schema did not work under TMPDIR: $(cat "$TMP/tf-seen")"
[[ -z "$(ls -A "$TMP/tf-tmp")" ]] || fail "tf-schema left its workspace behind: $(ls -A "$TMP/tf-tmp")"

echo "smoke_providers: all checks passed"
