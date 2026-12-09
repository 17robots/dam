#!/usr/bin/env bash
# End-to-end smoke of dam-provider-do against a stateful mock DigitalOcean API
# and Spaces (tests/mock_digitalocean.py). The stack follows a foundation +
# access + workload layout: project, VPC, tags, a baseline firewall with no
# inbound rules, two droplets with user_data, a firewall admitting inbound
# traffic only from a tag, a reserved IP and its assignment, a Spaces bucket
# and key, the project's resource assignment and an SSH key lookup.
#
#   1. plan, apply, a re-plan with 0 changes
#  1b. `dam state pull --redact` records the SSH key lookup (data source), whose
#      `token` is a `${secret.*}` as in real stacks, so `dam plan --state-file`
#      (no secrets, no credentials) of the unchanged stack is clean (the
#      droplets' ssh_keys come from the recorded fingerprint) and a real change
#      still diffs: a rule change, the looked-up key's fingerprint changed in
#      the account, or the lookup's name changed (each pulled again); pointing
#      the credential at another secret still uses the recording; without the
#      recorded data (--no-data, or other lookup props than were pulled) the
#      values read from it are not compared instead of showing as changes
#   2. a changed firewall rule is an in-place update (same firewall id)
#   3. changed user_data is planned as a replacement (`-/+`): prevent_destroy
#      and a `changes { forbid = ["replace"] }` policy refuse it,
#      create_before_destroy creates the new droplet first, otherwise the old
#      one is deleted first (new id; the reserved IP and project assignment
#      follow it)
#   4. a size change needs allow_resize; with it the droplet resizes in place
#   5. out-of-band changes (firewall rules, droplet name, bucket ACL, a URN
#      moved out of the project) show as drift and apply repairs them; a
#      droplet deleted out of band is recreated
#   6. 429 with Retry-After is retried; a 500 or an unreachable API fails the
#      plan (never "missing"); a failed delete keeps the object in state
#   7. destroy removes everything
#   8. auto-discovered dam-provider-do with credentials in sensitive props,
#      then with credentials in the environment (DIGITALOCEAN_*, DO_*, SPACES_*)
#   9. docs/policy.md's DigitalOcean guardrails (extracted from the doc) pass a
#      compliant stack, deny a world-open firewall, a VPC destroy and a VPC
#      replacement
#  10. no token, secret or user_data in curl's argv, the state or plan output
#
# Usage: scripts/smoke_digitalocean.sh [path/to/dam]
#   dam-provider-do is taken from the dam binary's directory. Sections 1-7
#   start it as an `http` provider with credentials in its environment;
#   section 8 lets dam auto-discover it. Needs python3 and curl.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
DAM_IN="${1:-$ROOT/build/dam}"
DAM="$(cd "$(dirname "$DAM_IN")" && pwd)/$(basename "$DAM_IN")"
BIN_DIR="$(dirname "$DAM")"
TMP="$(mktemp -d "${TMPDIR:-/tmp}/dam-do-smoke.XXXXXX")"
PIDS=()
P_API="${DAM_DO_SMOKE_PORT:-19761}"
P_DEAD="$((P_API + 1))"
P_PLUGIN="$((P_API + 2))"
P_PLUGIN_DEAD="$((P_API + 3))"
P_PLUGIN_ONCE="$((P_API + 4))"

TOKEN="do-t0ken-smoke-1234"
SPACES_AK="DO00SMOKEACCESSKEY"
SPACES_SK="spaces-s3cret-smoke-5678"
UD_WEB_1="#cloud-config ud-web-one-c0nfig"
UD_WEB_2="#cloud-config ud-web-two-c0nfig"
UD_WORKER="#cloud-config ud-worker-c0nfig"

cleanup() {
  for p in ${PIDS[@]+"${PIDS[@]}"}; do kill "$p" 2>/dev/null || true; done
  for p in ${PIDS[@]+"${PIDS[@]}"}; do wait "$p" 2>/dev/null || true; done
  rm -rf "$TMP"
}
trap cleanup EXIT

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

[[ -x "$BIN_DIR/dam-provider-do" ]] || fail "missing $BIN_DIR/dam-provider-do (build plugins/digitalocean next to dam)"

API="http://127.0.0.1:$P_API"
REAL_CURL="$(command -v curl)"
ctl() { "$REAL_CURL" -sS -X POST -d "$1" "$API/_ctl" >/dev/null; }
oob() { "$REAL_CURL" -sS -X POST -d "$1" "$API/_oob" >/dev/null; }
mock_state() { "$REAL_CURL" -sS "$API/_state"; }
# py EXPR: evaluates EXPR with `s` bound to the mock's state.
py() { mock_state | python3 -c "import json,sys; s=json.load(sys.stdin); print($1)"; }

python3 "$ROOT/tests/mock_digitalocean.py" "$P_API" "$TOKEN" "$SPACES_AK" "$SPACES_SK" &
PIDS+=($!)
for _ in $(seq 1 100); do
  if curl -s -o /dev/null "$API/_log"; then break; fi
  sleep 0.05
done
curl -s -o /dev/null "$API/_log" || fail "mock API did not start"

# The plugin runs curl through a wrapper that records curl's argv and stdin.
mkdir -p "$TMP/fakecurl" "$TMP/work"
cat >"$TMP/fakecurl/curl" <<EOF
#!/bin/sh
printf '%s\n' "\$*" >>"$TMP/curl-argv.log"
tee -a "$TMP/curl-stdin.log" | "$REAL_CURL" "\$@"
EOF
chmod +x "$TMP/fakecurl/curl"

export PATH="$TMP/fakecurl:$BIN_DIR:$PATH" NO_COLOR=1
# The SSH key lookup's token, as a `${secret.*}` from outside the state (as CI
# passes it); a snapshot plan runs without them.
export DAM_SECRET_do_token="$TOKEN" DAM_SECRET_do_token_b="$TOKEN"

# start_plugin PORT [VAR=value...]: dam-provider-do with the credentials in
# its environment (plus overrides).
start_plugin() {
  local port="$1"
  shift
  env DIGITALOCEAN_TOKEN="$TOKEN" SPACES_ACCESS_KEY_ID="$SPACES_AK" SPACES_SECRET_ACCESS_KEY="$SPACES_SK" \
    DO_API_ENDPOINT="$API" DO_SPACES_ENDPOINT="$API" DO_POLL_INTERVAL_MS=20 DO_MAX_RETRY_WAIT_SECS=2 \
    "$@" "$BIN_DIR/dam-provider-do" --port "$port" >/dev/null 2>&1 &
  PIDS+=($!)
  for _ in $(seq 1 100); do
    if "$REAL_CURL" -s -o /dev/null "http://127.0.0.1:$port/health"; then return 0; fi
    sleep 0.05
  done
  fail "dam-provider-do did not start on port $port"
}
start_plugin "$P_PLUGIN"
start_plugin "$P_PLUGIN_DEAD" DO_API_ENDPOINT="http://127.0.0.1:$P_DEAD"
start_plugin "$P_PLUGIN_ONCE" DO_MAX_ATTEMPTS=1
PROVIDER_URL="http://127.0.0.1:$P_PLUGIN"

# A request body over the plugins' 1 MiB limit gets a JSON 413 dam can show.
{ printf '{"props":{"user_data":"'; printf '%1228800s' '' | tr ' ' x; printf '"}}'; } >"$TMP/big.json"
code="$("$REAL_CURL" -s -o "$TMP/big.out" -w '%{http_code}' -X POST -H 'Content-Type: application/json' --data-binary @"$TMP/big.json" "$PROVIDER_URL/create")"
[[ "$code" == 413 ]] || fail "a 1.2 MiB request got HTTP $code, not 413"
grep -F 'limited to 1 MiB' "$TMP/big.out" >/dev/null || fail "the 413 does not explain the limit: $(cat "$TMP/big.out")"

cd "$TMP/work"
SSH_PORT=22
WEB_SIZE=s-1vcpu-1gb
ALLOW_RESIZE=false
UD_WEB="$UD_WEB_1"
WEB_LIFECYCLE=""
KEY_NAME=admin
KEY_SECRET=do_token

write_stack() {
  cat >stack.dcf <<EOF
name = do-smoke
providers {
  do = "$PROVIDER_URL"
}
inputs {
  ud_web { type = string, sensitive = true }
  ud_worker { type = string, sensitive = true }
}
data {
  admin_key { kind = do.ssh_key, name = $KEY_NAME, token = "\${secret.$KEY_SECRET}" }
}
resources {
  project {
    kind = do.project
    name = "cah-smoke"
    purpose = "Service or API"
    environment = Production
    description = "Managed by dam."
  }
  vpc {
    kind = do.vpc
    name = "foundation-nyc3-vpc"
    region = nyc3
    ip_range = "10.60.0.0/20"
  }
  baseline_tag { kind = do.tag, name = "cah-baseline-nyc3" }
  workload_tag { kind = do.tag, name = "cah-workload-nyc3" }
  baseline_fw {
    kind = do.firewall
    name = "foundation-nyc3-baseline"
    tags = ["\${ref.baseline_tag.name}"]
    outbound_rules = [
      { protocol = tcp, ports = "443", destination_addresses = ["0.0.0.0/0", "::/0"] },
      { protocol = tcp, ports = "80", destination_addresses = ["0.0.0.0/0", "::/0"] },
      { protocol = udp, ports = "53", destination_addresses = ["0.0.0.0/0", "::/0"] },
      { protocol = udp, ports = "123", destination_addresses = ["0.0.0.0/0", "::/0"] },
    ]
  }
  workload_fw {
    kind = do.firewall
    name = "workload-nyc3-host"
    tags = ["\${ref.workload_tag.name}"]
    inbound_rules = [
      { protocol = tcp, port_range = "$SSH_PORT", source_tags = ["\${ref.workload_tag.name}"] },
    ]
    outbound_rules = [
      { protocol = tcp, ports = "all", destination_tags = ["\${ref.workload_tag.name}"] },
    ]
  }
  web {
    kind = do.droplet
    $WEB_LIFECYCLE
    sensitive = [user_data]
    name = "workload-nyc3-docker"
    region = nyc3
    size = "$WEB_SIZE"
    allow_resize = $ALLOW_RESIZE
    image = "ubuntu-24-04-x64"
    vpc_uuid = "\${ref.vpc.id}"
    ssh_keys = ["\${data.admin_key.fingerprint}"]
    tags = ["\${ref.baseline_tag.name}", "\${ref.workload_tag.name}"]
    user_data = "\${input.ud_web}"
    monitoring = true
    ipv6 = false
    backups = false
  }
  worker {
    kind = do.droplet
    sensitive = [user_data]
    name = "access-nyc3-connector-a"
    region = nyc3
    size = s-1vcpu-1gb
    image = "ubuntu-24-04-x64"
    vpc_uuid = "\${ref.vpc.id}"
    ssh_keys = ["\${data.admin_key.fingerprint}"]
    tags = ["\${ref.baseline_tag.name}"]
    user_data = "\${input.ud_worker}"
    monitoring = true
    graceful_shutdown = true
  }
  edge_ip { kind = do.reserved_ip, region = nyc3 }
  edge_ip_assignment {
    kind = do.reserved_ip_assignment
    ip_address = "\${ref.edge_ip.ip_address}"
    droplet_id = "\${ref.web.id}"
  }
  state_bucket {
    kind = do.spaces_bucket
    name = "cah-smoke-state"
    region = nyc3
    acl = private
    versioning = true
    force_destroy = false
    lifecycle_rules = [
      { id = "expire-noncurrent-versions", enabled = true, prefix = "", noncurrent_version_expiration_days = 90, abort_incomplete_multipart_upload_days = 7 },
    ]
  }
  state_key {
    kind = do.spaces_key
    name = "cah-daemon"
    grants = [{ bucket = "\${ref.state_bucket.name}", permission = readwrite }]
  }
  workload_resources {
    kind = do.project_resources
    project = "\${ref.project.id}"
    resources = ["\${ref.web.urn}", "\${ref.worker.urn}", "\${ref.edge_ip.urn}", "\${ref.state_bucket.urn}"]
  }
  key_note {
    kind = local.file
    path = "./key-note.txt"
    content = "access=\${ref.state_key.access_key} secret=\${ref.state_key.secret_key}"
  }
}
outputs {
  web_private_ip = "\${ref.web.ipv4_address_private}"
  edge_ip = "\${ref.edge_ip.ip_address}"
  bucket_domain = "\${ref.state_bucket.bucket_domain_name}"
}
EOF
}

VARS=()
set_vars() { VARS=(--var "ud_web=$UD_WEB" --var "ud_worker=$UD_WORKER"); }
plan() { "$DAM" plan stack.dcf "${VARS[@]}" 2>&1; }
apply() { "$DAM" apply stack.dcf "${VARS[@]}" 2>&1; }
summary() { grep -E '^Plan:' <<<"$1" | tail -1; }
expect_summary() {
  local out="$1" want="$2" what="$3"
  grep -F -- "$want" >/dev/null <<<"$(summary "$out")" || { echo "$out" >&2; fail "$what: expected '$want', got '$(summary "$out")'"; }
}
idempotent() {
  local out
  out="$(plan)" || { echo "$out" >&2; fail "$1: re-plan failed"; }
  expect_summary "$out" "0 create, 0 update, 0 drift, 0 destroy" "$1: re-plan"
}
must_apply() {
  local out
  out="$(apply)" || { echo "$out" >&2; fail "$1: apply failed"; }
  echo "$out" >>"$TMP/all-output.log"
}

write_stack
set_vars

echo "==> 1. plan, apply, re-plan"
out="$(plan)" || { echo "$out" >&2; fail "first plan failed"; }
echo "$out" >>"$TMP/all-output.log"
expect_summary "$out" "14 create, 0 update, 0 drift, 0 destroy" "first plan"
"$REAL_CURL" -sS "$API/_log" | grep -F 'GET /v2/account/keys?page=3' >/dev/null || fail "the SSH key lookup did not follow pagination to page 3"
must_apply "first apply"
[[ "$(py 'len(s["droplets"])')" == 2 ]] || fail "expected 2 droplets"
[[ "$(py 'sorted(d["status"] for d in s["droplets"].values())')" == "['active', 'active']" ]] || fail "droplets not active"
WEB_ID="$(py '[k for k,d in s["droplets"].items() if d["name"]=="workload-nyc3-docker"][0]')"
[[ "$(py "s['droplets']['$WEB_ID']['user_data']")" == "$UD_WEB_1" ]] || fail "web user_data did not reach the API"
[[ "$(py "s['droplets']['$WEB_ID']['vpc_uuid'] in s['vpcs']")" == True ]] || fail "web is not in the VPC"
BASE_FW="$(py '[k for k,f in s["firewalls"].items() if f["name"]=="foundation-nyc3-baseline"][0]')"
WL_FW="$(py '[k for k,f in s["firewalls"].items() if f["name"]=="workload-nyc3-host"][0]')"
[[ "$(py "len(s['firewalls']['$BASE_FW']['inbound_rules'])")" == 0 ]] || fail "baseline firewall has inbound rules"
[[ "$(py "s['firewalls']['$WL_FW']['inbound_rules'][0]['sources']")" == "{'tags': ['cah-workload-nyc3']}" ]] || fail "workload inbound rule is not tag-only"
EDGE_IP="$(py 'list(s["reserved_ips"])[0]')"
[[ "$(py "s['reserved_ips']['$EDGE_IP']['droplet_id']")" == "$WEB_ID" ]] || fail "reserved IP not assigned to web"
PROJ="$(py '[k for k,p in s["projects"].items() if p["name"]=="cah-smoke"][0]')"
[[ "$(py "sorted(s['project_resources']['$PROJ'])" | tr -d "'[] ")" == *"do:droplet:$WEB_ID"* ]] || fail "web not assigned to the project"
[[ "$(py "len(s['project_resources']['$PROJ'])")" == 4 ]] || fail "expected 4 project resources"
[[ "$(py 's["buckets"]["cah-smoke-state"]["versioning"]')" == Enabled ]] || fail "bucket versioning not enabled"
py 's["buckets"]["cah-smoke-state"]["lifecycle"]' | grep -F '<NoncurrentDays>90</NoncurrentDays>' >/dev/null || fail "bucket lifecycle not set"
[[ "$(py 'list(s["spaces_keys"].values())[0]["grants"]')" == "[{'bucket': 'cah-smoke-state', 'permission': 'readwrite'}]" ]] || fail "spaces key grant"
grep -F 'secret=mock-spaces-s3cret-' key-note.txt >/dev/null || fail "the ephemeral secret_key did not reach a dependent resource"
"$DAM" output edge_ip | grep -F "$EDGE_IP" >/dev/null || fail "edge_ip output"
idempotent "after the first apply"

echo "==> 1b. snapshot plans use the data sources the pull recorded"
"$DAM" state pull stack.dcf --redact --out "$TMP/snap.json" "${VARS[@]}" >"$TMP/pull.out" 2>&1 || { cat "$TMP/pull.out" >&2; fail "state pull --redact"; }
grep -F 'warning' "$TMP/pull.out" >/dev/null && { cat "$TMP/pull.out" >&2; fail "the pull warned"; }
FP="aa:bb:cc:dd:04"  # tests/mock_digitalocean.py: the fifth key, admin
python3 - "$TMP/snap.json" "$FP" <<'PY' || fail "the snapshot does not record the SSH key lookup"
import json, sys
snap = json.load(open(sys.argv[1]))
assert snap["format"] == "dam-state-snapshot/v2", snap["format"]
data = {d["name"]: d for d in snap["body"]["data"]}
d = data["admin_key"]
assert d["kind"] == "do.ssh_key" and d["props_hash"], d
# Only the attribute the stack reads is kept.
assert d["outputs_dcf"].strip() == 'fingerprint = "%s"' % sys.argv[2] or d["outputs_dcf"].strip() == "fingerprint = %s" % sys.argv[2], d["outputs_dcf"]
PY
for secret in "$TOKEN" "$SPACES_SK" ud-web-one ud-worker mock-spaces-s3cret; do
  if grep -F -- "$secret" "$TMP/snap.json" >/dev/null; then fail "'$secret' found in the snapshot"; fi
done
reqs_before="$("$REAL_CURL" -sS "$API/_log" | python3 -c 'import json,sys; print(len(json.load(sys.stdin)))')"
snap_plan() { env -u DIGITALOCEAN_TOKEN -u DAM_SECRET_do_token -u DAM_SECRET_do_token_b "$DAM" plan "$1" --state-file "$2" "${VARS[@]}" 2>&1; }
# pull OUT: a redacted snapshot of the current stack.dcf, which must record
# every data source (no warning).
pull() {
  "$DAM" state pull stack.dcf --redact --out "$1" "${VARS[@]}" >"$TMP/pull.out" 2>&1 || { cat "$TMP/pull.out" >&2; fail "state pull --redact ($1)"; }
  grep -F 'warning' "$TMP/pull.out" >/dev/null && { cat "$TMP/pull.out" >&2; fail "the pull warned ($1)"; }
  grep -F '"name":"admin_key"' "$1" >/dev/null || fail "the pull did not record the SSH key lookup ($1)"
  for secret in "$TOKEN" "$SPACES_SK" ud-web-one ud-worker mock-spaces-s3cret; do
    if grep -F -- "$secret" "$1" >/dev/null; then fail "'$secret' found in the snapshot $1"; fi
  done
}
# expect_ssh_keys_change OUT FROM TO: the droplets' ssh_keys change shows.
expect_ssh_keys_change() {
  local out="$1"
  grep -F -- '-/+ web: replace do.droplet (ssh_keys forces replacement)' >/dev/null <<<"$out" || { echo "$out" >&2; fail "the snapshot plan does not replace web for its new ssh_keys"; }
  grep -F -- '-/+ worker: replace do.droplet (ssh_keys forces replacement)' >/dev/null <<<"$out" || { echo "$out" >&2; fail "the snapshot plan does not replace worker for its new ssh_keys"; }
  grep -F -- "$2" >/dev/null <<<"$out" && grep -F -- "$3" >/dev/null <<<"$out" || { echo "$out" >&2; fail "the snapshot plan does not show ssh_keys $2 -> $3"; }
  grep -F 'known after data read' >/dev/null <<<"$out" && { echo "$out" >&2; fail "the snapshot plan did not use the recorded lookup"; }
  return 0
}
out="$(snap_plan stack.dcf "$TMP/snap.json")" || { echo "$out" >&2; fail "snapshot plan failed"; }
echo "$out" >>"$TMP/all-output.log"
expect_summary "$out" "0 create, 0 update, 0 drift, 0 destroy" "snapshot plan of the unchanged stack"
if grep -F 'known after data read' <<<"$out" >/dev/null; then echo "$out" >&2; fail "the snapshot plan did not use the recorded fingerprint"; fi
[[ "$("$REAL_CURL" -sS "$API/_log" | python3 -c 'import json,sys; print(len(json.load(sys.stdin)))')" == "$reqs_before" ]] || fail "the snapshot plan called the API"
# A real change still diffs (the rule change of section 2).
SSH_PORT=2222
write_stack
out="$(snap_plan stack.dcf "$TMP/snap.json")" || { echo "$out" >&2; fail "snapshot plan of a rule change failed"; }
expect_summary "$out" "0 create, 1 update, 0 drift, 0 destroy" "snapshot plan of a rule change"
grep -E '~ workload_fw: update do\.firewall' >/dev/null <<<"$out" || { echo "$out" >&2; fail "the snapshot plan does not show the rule change"; }
SSH_PORT=22
write_stack
# Without recorded data the values read from it are unknown: not compared, never a change.
"$DAM" state pull stack.dcf --redact --no-data --out "$TMP/snap-nodata.json" "${VARS[@]}" >/dev/null 2>&1 || fail "state pull --redact --no-data"
out="$(snap_plan stack.dcf "$TMP/snap-nodata.json")" || { echo "$out" >&2; fail "snapshot plan without data failed"; }
expect_summary "$out" "0 create, 0 update, 0 drift, 0 destroy" "snapshot plan without recorded data"
grep -E 'web: unchanged \(.*not compared' >/dev/null <<<"$out" || { echo "$out" >&2; fail "web is not marked as not compared"; }
# A lookup with other props than were recorded is not used either.
KEY_NAME=other
write_stack
out="$(snap_plan stack.dcf "$TMP/snap.json")" || { echo "$out" >&2; fail "snapshot plan with other lookup props failed"; }
expect_summary "$out" "0 create, 0 update, 0 drift, 0 destroy" "snapshot plan with other lookup props"
grep -F 'known after data read' >/dev/null <<<"$out" && { echo "$out" >&2; fail "an unknown data value shows as a change"; }
grep -E 'web: unchanged \(.*not compared' >/dev/null <<<"$out" || { echo "$out" >&2; fail "web is not marked as not compared (other lookup props)"; }
KEY_NAME=admin
# The credential is left out of what the snapshot matches: pointing it at
# another secret still uses the recorded lookup.
KEY_SECRET=do_token_b
write_stack
out="$(snap_plan stack.dcf "$TMP/snap.json")" || { echo "$out" >&2; fail "snapshot plan with another credential secret failed"; }
expect_summary "$out" "0 create, 0 update, 0 drift, 0 destroy" "snapshot plan with another credential secret"
grep -E 'known after data read|(web|worker): unchanged \(.*not compared' >/dev/null <<<"$out" && { echo "$out" >&2; fail "another credential secret dropped the recorded lookup"; }
KEY_SECRET=do_token
write_stack
# The looked-up key changed in the account (a new fingerprint): the next
# pull records it, and the snapshot plan shows the droplets' new ssh_keys.
oob '{"kind": "ssh_key", "id": "4004", "set": {"fingerprint": "aa:bb:cc:dd:99"}}'
pull "$TMP/snap-fp.json"
grep -F 'aa:bb:cc:dd:99' "$TMP/snap-fp.json" >/dev/null || fail "the pull did not record the new fingerprint"
out="$(snap_plan stack.dcf "$TMP/snap-fp.json")" || { echo "$out" >&2; fail "snapshot plan after a fingerprint change failed"; }
expect_ssh_keys_change "$out" "$FP" "aa:bb:cc:dd:99"
oob '{"kind": "ssh_key", "id": "4004", "set": {"fingerprint": "aa:bb:cc:dd:04"}}'
# The lookup's own (non-secret) props changed: another key name, pulled with
# that stack, shows as the droplets' new ssh_keys too.
KEY_NAME=deploy
write_stack
pull "$TMP/snap-deploy.json"
out="$(snap_plan stack.dcf "$TMP/snap-deploy.json")" || { echo "$out" >&2; fail "snapshot plan of another lookup name failed"; }
expect_ssh_keys_change "$out" "$FP" "aa:bb:cc:dd:03"
KEY_NAME=admin
write_stack
# Back to the unchanged stack: clean against the first snapshot again.
out="$(snap_plan stack.dcf "$TMP/snap.json")" || { echo "$out" >&2; fail "snapshot plan of the restored stack failed"; }
expect_summary "$out" "0 create, 0 update, 0 drift, 0 destroy" "snapshot plan of the restored stack"

echo "==> 2. a changed firewall rule is an in-place update"
SSH_PORT=2222
write_stack
out="$(plan)" || { echo "$out" >&2; fail "plan after a rule change"; }
expect_summary "$out" "0 create, 1 update, 0 drift, 0 destroy" "firewall rule change"
grep -E '~ workload_fw: update do\.firewall' >/dev/null <<<"$out" || { echo "$out" >&2; fail "the rule change is not an update of workload_fw"; }
must_apply "rule change"
[[ "$(py "s['firewalls']['$WL_FW']['inbound_rules'][0]['ports']")" == 2222 ]] || fail "rule not updated in place"
idempotent "after the rule change"

echo "==> 3. changed user_data replaces the droplet (-/+), guarded by prevent_destroy and change policies"
UD_WEB="$UD_WEB_2"
set_vars
out="$(plan)" || { echo "$out" >&2; fail "plan after a user_data change"; }
expect_summary "$out" "0 create, 1 update, 0 drift, 0 destroy" "user_data change"
grep -F -- '-/+ web: replace do.droplet (user_data forces replacement)' >/dev/null <<<"$out" || { echo "$out" >&2; fail "user_data change is not planned as a replacement of web"; }
grep -F "ud-web-two" >/dev/null <<<"$out" && fail "the plan printed user_data"
# prevent_destroy refuses the replacement in plan and apply.
WEB_LIFECYCLE="lifecycle { prevent_destroy = true }"
write_stack
out="$(plan)" && { echo "$out" >&2; fail "plan replaced a prevent_destroy droplet"; }
grep -F "refusing to replace 'web': lifecycle.prevent_destroy is true (user_data forces replacement)" >/dev/null <<<"$out" || { echo "$out" >&2; fail "prevent_destroy error"; }
out="$(apply)" && { echo "$out" >&2; fail "apply replaced a prevent_destroy droplet"; }
[[ "$(py "'$WEB_ID' in s['droplets']")" == True ]] || fail "prevent_destroy: the droplet was deleted"
# A change policy that forbids replacements denies it.
WEB_LIFECYCLE=""
write_stack
printf '%s\n' 'changes { forbid = ["replace"] }' >"$TMP/replace.policy.dcf"
rc=0
out="$("$DAM" plan stack.dcf "${VARS[@]}" --policy "$TMP/replace.policy.dcf" 2>&1)" || rc=$?
[[ "$rc" == 3 ]] || { echo "$out" >&2; fail "plan --policy with a forbidden replace exited $rc, want 3"; }
grep -F '[DENY] changes (do.droplet @ web [replace])' >/dev/null <<<"$out" || { echo "$out" >&2; fail "the change rule did not name the replacement"; }
rc=0
out="$("$DAM" apply stack.dcf "${VARS[@]}" --policy "$TMP/replace.policy.dcf" 2>&1)" || rc=$?
[[ "$rc" == 3 ]] || { echo "$out" >&2; fail "apply --policy with a forbidden replace exited $rc, want 3"; }
[[ "$(py "'$WEB_ID' in s['droplets']")" == True ]] || fail "policy: the droplet was deleted"
# create_before_destroy: the new droplet exists before the old one is deleted.
WEB_LIFECYCLE="lifecycle { create_before_destroy = true }"
write_stack
out="$(plan)" || { echo "$out" >&2; fail "plan with create_before_destroy"; }
grep -F -- '-/+ web: replace do.droplet (user_data forces replacement; create_before_destroy)' >/dev/null <<<"$out" || { echo "$out" >&2; fail "create_before_destroy replacement not shown"; }
"$REAL_CURL" -sS -X POST "$API/_log" >/dev/null
must_apply "user_data change"
# droplet_order OLD_ID: "create-first" or "delete-first" from the mock's request log.
droplet_order() {
  "$REAL_CURL" -sS "$API/_log" | python3 -c '
import json, sys
log = [l.split("?")[0] for l in json.load(sys.stdin)]
c = log.index("POST /v2/droplets") if "POST /v2/droplets" in log else -1
d = log.index("DELETE /v2/droplets/" + sys.argv[1]) if ("DELETE /v2/droplets/" + sys.argv[1]) in log else -1
print("missing" if c < 0 or d < 0 else ("create-first" if c < d else "delete-first"))' "$1"
}
[[ "$(droplet_order "$WEB_ID")" == create-first ]] || fail "create_before_destroy did not create the new droplet first ($(droplet_order "$WEB_ID"))"
NEW_WEB="$(py '[k for k,d in s["droplets"].items() if d["name"]=="workload-nyc3-docker"][0]')"
[[ "$NEW_WEB" != "$WEB_ID" ]] || fail "user_data change did not replace the droplet"
[[ "$(py "'$WEB_ID' in s['droplets']")" == False ]] || fail "the old droplet was not deleted"
[[ "$(py "s['droplets']['$NEW_WEB']['user_data']")" == "$UD_WEB_2" ]] || fail "new droplet lacks the new user_data"
[[ "$(py "s['reserved_ips']['$EDGE_IP']['droplet_id']")" == "$NEW_WEB" ]] || fail "reserved IP did not follow the new droplet"
py "s['project_resources']['$PROJ']" | grep -F "do:droplet:$NEW_WEB" >/dev/null || fail "project assignment did not follow the new droplet"
WEB_ID="$NEW_WEB"
WEB_LIFECYCLE=""
write_stack
idempotent "after the replacement"
# Without create_before_destroy the old droplet goes first.
WORKER_OLD="$(py '[k for k,d in s["droplets"].items() if d["name"]=="access-nyc3-connector-a"][0]')"
# The new worker user_data is 60 KiB: over the plugins' old 16 KiB request
# limit, under DigitalOcean's 64 KiB.
UD_WORKER="#cloud-config ud-worker-c0nfig-2
#$(printf '%61440s' '' | tr ' ' x)"
set_vars
out="$(plan)" || { echo "$out" >&2; fail "plan after a worker user_data change"; }
grep -F -- '-/+ worker: replace do.droplet (user_data forces replacement)' >/dev/null <<<"$out" || { echo "$out" >&2; fail "worker replacement not shown"; }
"$REAL_CURL" -sS -X POST "$API/_log" >/dev/null
must_apply "worker user_data change"
[[ "$(droplet_order "$WORKER_OLD")" == delete-first ]] || fail "a replacement without create_before_destroy did not delete first ($(droplet_order "$WORKER_OLD"))"
[[ "$(py "'$WORKER_OLD' in s['droplets']")" == False ]] || fail "the old worker was not deleted"
[[ "$(py '[len(d["user_data"]) for d in s["droplets"].values() if d["name"]=="access-nyc3-connector-a"][0]')" == "${#UD_WORKER}" ]] || fail "the 60 KiB worker user_data did not reach the API whole"
idempotent "after the worker replacement"
# Over 64 KiB, the limit the plugin declares in /info stops the plan, and
# the plugin refuses it at create too.
UD_WORKER_OK="$UD_WORKER"
UD_WORKER="#cloud-config
#$(printf '%66000s' '' | tr ' ' x)"
set_vars
out="$(plan 2>&1)" && { echo "$out" >&2; fail "plan accepted a 64 KiB+ user_data"; }
grep -F "resource 'worker' (do.droplet): user_data is 66015 bytes; the" >/dev/null <<<"$out" || { echo "$out" >&2; fail "the user_data limit error"; }
grep -F "accepts at most 65536 bytes" >/dev/null <<<"$out" || { echo "$out" >&2; fail "the user_data limit error lacks the limit"; }
grep -F "xxxxxxxx" >/dev/null <<<"$out" && fail "the limit error printed user_data"
python3 -c 'import json; print(json.dumps({"address": "big", "kind": "do.droplet", "props": {"name": "big", "region": "nyc3", "size": "s-1vcpu-1gb", "image": "ubuntu-24-04-x64", "token": "t", "user_data": "x" * 65537}}))' >"$TMP/big_ud.json"
code="$("$REAL_CURL" -s -o "$TMP/big_ud.out" -w '%{http_code}' -X POST -H 'Content-Type: application/json' --data-binary @"$TMP/big_ud.json" "$PROVIDER_URL/create")"
[[ "$code" == 400 ]] || fail "a 64 KiB+ user_data create got HTTP $code, not 400: $(cat "$TMP/big_ud.out")"
grep -F 'DigitalOcean accepts at most 65536 bytes' "$TMP/big_ud.out" >/dev/null || fail "the plugin's user_data limit error: $(cat "$TMP/big_ud.out")"
UD_WORKER="$UD_WORKER_OK"
set_vars
idempotent "after the refused user_data"
# compress = gzip: DigitalOcean takes user_data as text, so the plugin
# declares no binary props and dam refuses it at plan time; the plugin refuses
# a request that names one anyway.
mkdir -p "$TMP/gz"
cat >"$TMP/gz/stack.dcf" <<EOF
name = do-gzip
providers {
  do = "$PROVIDER_URL"
}
resources {
  gz {
    kind = do.droplet
    token = "do-test-token"
    name = gz
    region = nyc3
    size = s-1vcpu-1gb
    image = "ubuntu-24-04-x64"
    user_data { cloud_config { runcmd = [[echo, hi]] }, compress = gzip }
  }
}
EOF
rc=0
out="$("$DAM" plan "$TMP/gz/stack.dcf" --state "$TMP/gz/state.db" 2>&1)" || rc=$?
[[ "$rc" != 0 ]] || { echo "$out" >&2; fail "plan accepted compress = gzip on a droplet"; }
grep -F "resource 'gz' (do.droplet): user_data has compress = gzip, but the do provider takes user_data only as text" >/dev/null <<<"$out" || { echo "$out" >&2; fail "the compress refusal"; }
code="$("$REAL_CURL" -s -o "$TMP/gz.out" -w '%{http_code}' -X POST -H 'Content-Type: application/json' --data-binary '{"address":"gz","kind":"do.droplet","props":{"name":"gz","region":"nyc3","size":"s-1vcpu-1gb","image":"ubuntu-24-04-x64","token":"t","user_data":"H4sIAAAAAAAC/w=="},"binary_props":["user_data"]}' "$PROVIDER_URL/create")"
[[ "$code" == 400 ]] || fail "a binary user_data create got HTTP $code, not 400: $(cat "$TMP/gz.out")"
grep -F 'takes no binary props' "$TMP/gz.out" >/dev/null || fail "the plugin's binary refusal: $(cat "$TMP/gz.out")"

echo "==> 4. a size change needs allow_resize"
WEB_SIZE=s-2vcpu-4gb
write_stack
out="$(apply)" && { echo "$out" >&2; fail "a resize without allow_resize succeeded"; }
grep -F 'allow_resize' >/dev/null <<<"$out" || { echo "$out" >&2; fail "resize error does not mention allow_resize"; }
ALLOW_RESIZE=true
write_stack
must_apply "resize"
[[ "$(py "s['droplets']['$WEB_ID']['size_slug']")" == s-2vcpu-4gb ]] || fail "not resized in place"
[[ "$(py "s['droplets']['$WEB_ID']['status']")" == active ]] || fail "not powered on after the resize"
idempotent "after the resize"

echo "==> 5. out-of-band changes show as drift"
oob "{\"kind\":\"firewall\",\"id\":\"$BASE_FW\",\"set\":{\"inbound_rules\":[{\"protocol\":\"tcp\",\"ports\":\"22\",\"sources\":{\"addresses\":[\"0.0.0.0/0\"]}}]}}"
oob "{\"kind\":\"droplet\",\"id\":\"$WEB_ID\",\"set\":{\"name\":\"renamed-in-console\"}}"
oob '{"kind":"bucket","id":"cah-smoke-state","set":{"acl":"public-read"}}'
oob "{\"kind\":\"project_resources\",\"id\":\"$PROJ\",\"remove\":\"do:floatingip:$EDGE_IP\"}"
out="$(plan)" || { echo "$out" >&2; fail "plan after out-of-band changes"; }
expect_summary "$out" "0 create, 0 update, 4 drift, 0 destroy" "out-of-band changes"
for addr in baseline_fw web state_bucket workload_resources; do
  grep -E "! $addr: repair drift" >/dev/null <<<"$out" || { echo "$out" >&2; fail "$addr drift not shown"; }
done
"$DAM" drift stack.dcf "${VARS[@]}" --json >"$TMP/drift.json" 2>&1 && fail "dam drift exited 0 with drift"
must_apply "drift repair"
[[ "$(py "len(s['firewalls']['$BASE_FW']['inbound_rules'])")" == 0 ]] || fail "baseline inbound rule not removed"
[[ "$(py "s['droplets']['$WEB_ID']['name']")" == workload-nyc3-docker ]] || fail "droplet name not repaired"
[[ "$(py 's["buckets"]["cah-smoke-state"]["acl"]')" == private ]] || fail "bucket ACL not repaired"
py "s['project_resources']['$PROJ']" | grep -F "do:floatingip:$EDGE_IP" >/dev/null || fail "project assignment not repaired"
idempotent "after the drift repair"
WORKER_ID="$(py '[k for k,d in s["droplets"].items() if d["name"]=="access-nyc3-connector-a"][0]')"
"$REAL_CURL" -sS -X DELETE -H "Authorization: Bearer $TOKEN" "$API/v2/droplets/$WORKER_ID" >/dev/null
out="$(plan)" || { echo "$out" >&2; fail "plan after an out-of-band delete"; }
grep -E '! worker: recreate do\.droplet \(missing externally\)' >/dev/null <<<"$out" || { echo "$out" >&2; fail "a deleted droplet is not recreated"; }
must_apply "recreate"
idempotent "after the recreate"

echo "==> 6. API errors are errors, 429 is retried"
ctl '{"rate_limit": 2, "retry_after": 1}'
"$REAL_CURL" -sS -X POST "$API/_log" >/dev/null
idempotent "with 429 answers"
[[ "$("$REAL_CURL" -sS "$API/_log" | python3 -c 'import json,sys; print(len(json.load(sys.stdin)))')" -gt 2 ]] || fail "no retries seen"
ctl '{"fail_status": 500, "fail_count": -1, "fail_methods": ["GET"], "fail_prefix": "/v2/"}'
out="$(plan)" && { echo "$out" >&2; fail "a plan during an API outage succeeded"; }
grep -F 'HTTP 500' >/dev/null <<<"$out" || { echo "$out" >&2; fail "outage error lacks the HTTP status"; }
grep -E 'recreate|missing externally' >/dev/null <<<"$out" && fail "an outage was read as a missing object"
ctl '{"fail_status": 503, "fail_count": -1, "fail_methods": ["GET"], "fail_prefix": "/cah-smoke-state"}'
out="$(plan)" && { echo "$out" >&2; fail "a plan during a Spaces outage succeeded"; }
ctl '{"fail_status": 0}'
PROVIDER_URL="http://127.0.0.1:$P_PLUGIN_DEAD"
write_stack
out="$(plan)" && { echo "$out" >&2; fail "a plan against an unreachable API succeeded"; }
grep -F 'API unreachable' >/dev/null <<<"$out" || { echo "$out" >&2; fail "unreachable API error"; }
PROVIDER_URL="http://127.0.0.1:$P_PLUGIN_ONCE"
write_stack
ctl '{"rate_limit": 1, "retry_after": 1}'
out="$(plan)" && { echo "$out" >&2; fail "a plan that stays rate limited succeeded"; }
grep -F 'HTTP 429' >/dev/null <<<"$out" || { echo "$out" >&2; fail "rate limit error"; }
ctl '{"rate_limit": 0}'
PROVIDER_URL="http://127.0.0.1:$P_PLUGIN"
write_stack
idempotent "after the outages"

# Every kind, straight at the plugin: a failing read or delete is an error
# (never "gone" or "deleted"), and a definite 404 is "gone" / a successful delete.
plugin_call() { "$REAL_CURL" -sS -o "$TMP/pc.out" -w '%{http_code}' -X POST -d "$2" "http://127.0.0.1:$P_PLUGIN/$1"; }
VPC_ID="$(py 'list(s["vpcs"])[0]')"
KEY_AK="$(py 'list(s["spaces_keys"])[0]')"
# kind id read-prefix delete-method delete-prefix missing-id
CASES=(
  "do.droplet $WEB_ID /v2/droplets DELETE /v2/droplets 999999"
  "do.firewall $WL_FW /v2/firewalls DELETE /v2/firewalls nope"
  "do.vpc $VPC_ID /v2/vpcs DELETE /v2/vpcs nope"
  "do.tag cah-workload-nyc3 /v2/tags DELETE /v2/tags nope-tag"
  "do.project $PROJ /v2/projects DELETE /v2/projects nope"
  "do.project_resources $PROJ|r=do:floatingip:$EDGE_IP /v2/projects POST /v2/projects/default nope|r=do:droplet:999999"
  "do.reserved_ip $EDGE_IP /v2/reserved_ips DELETE /v2/reserved_ips 198.51.100.1"
  "do.reserved_ip_assignment $EDGE_IP /v2/reserved_ips POST /v2/reserved_ips 198.51.100.1"
  "do.spaces_key $KEY_AK /v2/spaces/keys DELETE /v2/spaces/keys NOPE"
  "do.spaces_bucket cah-smoke-state@nyc3 /cah-smoke-state DELETE /cah-smoke-state nope-bucket@nyc3"
)
for c in "${CASES[@]}"; do
  read -r kind id rpre dmeth dpre missing <<<"$c"
  req="{\"kind\":\"$kind\",\"provider_id\":\"$id\",\"props\":{}}"
  ctl "{\"fail_status\": 500, \"fail_count\": -1, \"fail_methods\": [\"GET\"], \"fail_prefix\": \"$rpre\"}"
  code="$(plugin_call read "$req")"
  ctl '{"fail_status": 0}'
  [[ "$code" == 502 ]] || { cat "$TMP/pc.out" >&2; fail "$kind: a failing read answered HTTP $code"; }
  ctl "{\"fail_status\": 500, \"fail_count\": -1, \"fail_methods\": [\"$dmeth\"], \"fail_prefix\": \"$dpre\"}"
  code="$(plugin_call delete "$req")"
  ctl '{"fail_status": 0}'
  [[ "$code" != 200 ]] || { cat "$TMP/pc.out" >&2; fail "$kind: a failing delete answered HTTP 200"; }
  code="$(plugin_call read "$req")"
  [[ "$code" == 200 ]] && grep -F '"exists":true' "$TMP/pc.out" >/dev/null || { cat "$TMP/pc.out" >&2; fail "$kind: the object is gone after a failed delete"; }
  gone="{\"kind\":\"$kind\",\"provider_id\":\"$missing\",\"props\":{}}"
  code="$(plugin_call read "$gone")"
  [[ "$code" == 200 ]] && grep -F '"exists":false' "$TMP/pc.out" >/dev/null || { cat "$TMP/pc.out" >&2; fail "$kind: a missing object did not read as gone"; }
  code="$(plugin_call delete "$gone")"
  [[ "$code" == 200 ]] || { cat "$TMP/pc.out" >&2; fail "$kind: deleting a missing object answered HTTP $code"; }
done
for bad in '{"kind":"do.bogus","provider_id":"x","props":{}}' '{"kind":"do.droplet","provider_id":"","props":{}}'; do
  for verb in read delete update; do
    code="$(plugin_call "$verb" "$bad")"
    [[ "$code" == 400 ]] || { cat "$TMP/pc.out" >&2; fail "$verb of $bad answered HTTP $code"; }
  done
done
idempotent "after the per-kind checks"

echo "==> 7. destroy"
ctl '{"fail_status": 500, "fail_count": -1, "fail_methods": ["DELETE"], "fail_prefix": "/v2/firewalls"}'
out="$("$DAM" destroy stack.dcf "${VARS[@]}" 2>&1)" && { echo "$out" >&2; fail "destroy with failing deletes succeeded"; }
"$DAM" state list 2>&1 | grep -E 'baseline_fw' >/dev/null || fail "a firewall whose delete failed left the state"
ctl '{"fail_status": 0}'
out="$("$DAM" destroy stack.dcf "${VARS[@]}" 2>&1)" || { echo "$out" >&2; fail "destroy failed"; }
echo "$out" >>"$TMP/all-output.log"
[[ "$(py 'len(s["droplets"]) + len(s["vpcs"]) + len(s["firewalls"]) + len(s["tags"]) + len(s["reserved_ips"]) + len(s["spaces_keys"]) + len(s["buckets"])')" == 0 ]] || { mock_state >&2; fail "destroy left objects behind"; }
[[ "$(py 'sorted(p["name"] for p in s["projects"].values())')" == "['default']" ]] || fail "project not deleted"
[[ "$(py 'sum(len(v) for v in s["project_resources"].values())')" == 0 ]] || fail "project resources left behind"

echo "==> 8. auto-discovered plugin, credentials from sensitive inputs"
mkdir -p "$TMP/auto"
cd "$TMP/auto"
cat >secrets.dcf <<EOF
do_token = "$TOKEN"
spaces_key = "$SPACES_AK"
spaces_secret = "$SPACES_SK"
EOF
cat >stack.dcf <<EOF
name = do-auto
inputs {
  do_token { type = string, sensitive = true }
  spaces_key { type = string, sensitive = true }
  spaces_secret { type = string, sensitive = true }
}
data {
  admin_key { kind = do.ssh_key, name = admin, token = "\${input.do_token}", endpoint = "$API" }
}
resources {
  tag {
    kind = do.tag
    name = "auto-\${data.admin_key.id}"
    token = "\${input.do_token}"
    endpoint = "$API"
  }
  bucket {
    kind = do.spaces_bucket
    name = "cah-auto-bucket"
    region = ams3
    spaces_access_key_id = "\${input.spaces_key}"
    spaces_secret_access_key = "\${input.spaces_secret}"
    spaces_endpoint = "$API"
  }
}
EOF
out="$("$DAM" apply stack.dcf --vars-file secrets.dcf 2>&1)" || { echo "$out" >&2; fail "auto-discovered apply failed"; }
echo "$out" >>"$TMP/all-output.log"
[[ "$(py '"auto-4004" in s["tags"] and "cah-auto-bucket" in s["buckets"]')" == True ]] || fail "auto-discovered plugin did not create the tag and bucket"
out="$("$DAM" plan stack.dcf --vars-file secrets.dcf 2>&1)" || { echo "$out" >&2; fail "auto-discovered re-plan failed"; }
expect_summary "$out" "0 create, 0 update, 0 drift, 0 destroy" "auto-discovered re-plan"
out="$("$DAM" destroy stack.dcf --vars-file secrets.dcf 2>&1)" || { echo "$out" >&2; fail "auto-discovered destroy failed"; }
[[ "$(py 'len(s["tags"]) + len(s["buckets"])')" == 0 ]] || fail "auto-discovered destroy left objects"
for f in .dam/state.db*; do
  for secret in "$TOKEN" "$SPACES_SK"; do
    if grep -a -F -- "$secret" "$f" >/dev/null; then fail "'$secret' found in $f (auto-discovered)"; fi
  done
done

echo "==> 8b. auto-discovered plugin, credentials from the environment"
mkdir -p "$TMP/auto-env"
cd "$TMP/auto-env"
cat >stack.dcf <<EOF
name = do-auto-env
data {
  admin_key { kind = do.ssh_key, name = admin }
}
resources {
  tag { kind = do.tag, name = "env-\${data.admin_key.id}" }
  bucket { kind = do.spaces_bucket, name = "cah-env-bucket", region = ams3 }
}
EOF
do_env() {
  env DIGITALOCEAN_TOKEN="$TOKEN" DO_API_ENDPOINT="$API" SPACES_ACCESS_KEY_ID="$SPACES_AK" SPACES_SECRET_ACCESS_KEY="$SPACES_SK" \
    DO_SPACES_ENDPOINT="$API" DO_POLL_INTERVAL_MS=20 "$@"
}
out="$("$DAM" apply stack.dcf 2>&1)" && { echo "$out" >&2; fail "apply without credentials succeeded"; }
grep -F 'needs a DigitalOcean API token' >/dev/null <<<"$out" || { echo "$out" >&2; fail "missing-token error"; }
out="$(do_env "$DAM" apply stack.dcf 2>&1)" || { echo "$out" >&2; fail "auto-discovered apply with environment credentials failed"; }
echo "$out" >>"$TMP/all-output.log"
[[ "$(py '"env-4004" in s["tags"] and "cah-env-bucket" in s["buckets"]')" == True ]] || fail "environment credentials did not reach the auto-discovered plugin"
out="$(do_env "$DAM" destroy stack.dcf 2>&1)" || { echo "$out" >&2; fail "auto-discovered destroy with environment credentials failed"; }
[[ "$(py 'len(s["tags"]) + len(s["buckets"])')" == 0 ]] || fail "environment-credential destroy left objects"
for f in .dam/state.db*; do
  for secret in "$TOKEN" "$SPACES_SK"; do
    if grep -a -F -- "$secret" "$f" >/dev/null; then fail "'$secret' found in $f (environment credentials)"; fi
  done
done
cd "$TMP/work"

echo "==> 9. the docs/policy.md DigitalOcean guardrails, on a DigitalOcean stack"
mkdir -p "$TMP/policy-ex"
cd "$TMP/policy-ex"
# The worked example's policy, exactly as docs/policy.md shows it.
python3 - "$ROOT/docs/policy.md" >guardrails.dcf <<'PY'
import re, sys
doc = open(sys.argv[1]).read()
sec = doc[doc.index("## Worked example: firewall and destroy guardrails"):]
print(re.search(r"```dcf\n(.*?)```", sec, re.S).group(1), end="")
PY
grep -F '"protect-network-and-data"' guardrails.dcf >/dev/null || fail "could not extract the guardrails from docs/policy.md"
EXTRA_IN=""
EXTRA_OUT=""
VPC_REGION=nyc3
WITH_DATA=true
write_access() {
  {
    cat <<EOF
name = access
providers {
  do = "$PROVIDER_URL"
}
resources {
  vpc { kind = do.vpc, name = "access-vpc", region = $VPC_REGION }
  connector_tag { kind = do.tag, name = "access-connector" }
  connector_firewall {
    kind = do.firewall
    name = "access-connector"
    tags = ["\${ref.connector_tag.name}"]
    inbound_rules = [
      { protocol = tcp, ports = "22", source_tags = ["\${ref.connector_tag.name}"] },
      $EXTRA_IN
    ]
    outbound_rules = [
      { protocol = tcp, ports = "443", destination_addresses = ["0.0.0.0/0", "::/0"] },
      { protocol = udp, ports = "53", destination_addresses = ["0.0.0.0/0", "::/0"] },
      $EXTRA_OUT
    ]
  }
EOF
    if [[ "$WITH_DATA" == true ]]; then
      echo '  scratch_bucket { kind = do.spaces_bucket, name = "access-scratch", region = nyc3 }'
    fi
    echo '}'
  } >stack.dcf
}
write_access
"$DAM" validate stack.dcf >/dev/null || { "$DAM" validate stack.dcf >&2; fail "the guardrail example stack does not validate"; }
out="$("$DAM" policy check stack.dcf --policy guardrails.dcf 2>&1)" || { echo "$out" >&2; fail "the guardrails deny a compliant stack"; }
grep -F 'policy check PASSED' >/dev/null <<<"$out" || { echo "$out" >&2; fail "policy check did not pass"; }
grep -F 'note: 1 change rule(s) skipped' >/dev/null <<<"$out" || { echo "$out" >&2; fail "the change rule was not reported as skipped"; }
EXTRA_IN='{ protocol = tcp, ports = "80", source_addresses = ["0.0.0.0/0"] },'
EXTRA_OUT='{ protocol = udp, ports = "1-65535", destination_addresses = ["0.0.0.0/0"] },'
write_access
rc=0
out="$("$DAM" policy check stack.dcf --policy guardrails.dcf 2>&1)" || rc=$?
[[ "$rc" == 3 ]] || { echo "$out" >&2; fail "policy check of a world-open firewall exited $rc, want 3"; }
for want in 'inbound-not-world-open (do.firewall @ connector_firewall inbound_rules[1])' \
  'inbound-tag-scoped (do.firewall @ connector_firewall inbound_rules[1])' \
  'outbound-access (do.firewall @ connector_firewall outbound_rules[2])'; do
  grep -F "[DENY] $want" >/dev/null <<<"$out" || { echo "$out" >&2; fail "missing violation: $want"; }
done
grep -F 'inbound_rules[0]' >/dev/null <<<"$out" && { echo "$out" >&2; fail "the tag-scoped SSH rule was flagged"; }
EXTRA_IN=""
EXTRA_OUT=""
write_access
out="$("$DAM" apply stack.dcf --policy guardrails.dcf 2>&1)" || { echo "$out" >&2; fail "apply of the compliant access stack failed"; }
# Removing the VPC is refused; the allowlisted scratch bucket may go.
WITH_DATA=false
write_access_no_vpc() { grep -v 'kind = do.vpc' stack.dcf >stack.tmp && mv stack.tmp stack.dcf; }
write_access
write_access_no_vpc
rc=0
out="$("$DAM" plan stack.dcf --policy guardrails.dcf --out p.json 2>&1)" || rc=$?
[[ "$rc" == 3 ]] || { echo "$out" >&2; fail "plan removing the VPC exited $rc, want 3"; }
grep -F '[DENY] protect-network-and-data (do.vpc @ vpc [destroy])' >/dev/null <<<"$out" || { echo "$out" >&2; fail "VPC destroy not denied"; }
grep -F 'scratch_bucket' >/dev/null <<<"$(grep -F DENY <<<"$out")" && { echo "$out" >&2; fail "the allowlisted scratch bucket was denied"; }
[[ ! -e p.json ]] || fail "a denied plan was saved"
# A provider-declared replacement (a VPC moved to another region) is denied too.
WITH_DATA=true
VPC_REGION=sfo3
write_access
rc=0
out="$("$DAM" plan stack.dcf --policy guardrails.dcf 2>&1)" || rc=$?
[[ "$rc" == 3 ]] || { echo "$out" >&2; fail "plan replacing the VPC exited $rc, want 3"; }
grep -F -- '-/+ vpc: replace do.vpc (region forces replacement)' >/dev/null <<<"$out" || { echo "$out" >&2; fail "the region change is not a replacement"; }
grep -F '[DENY] protect-network-and-data (do.vpc @ vpc [replace])' >/dev/null <<<"$out" || { echo "$out" >&2; fail "VPC replacement not denied"; }
VPC_REGION=nyc3
write_access
out="$("$DAM" destroy stack.dcf 2>&1)" || { echo "$out" >&2; fail "destroy of the access stack failed"; }
cd "$TMP/work"

echo "==> 10. secrets stay out of curl's argv, the state and the output"
[[ -s "$TMP/curl-argv.log" ]] || fail "the curl wrapper recorded nothing"
for secret in "$TOKEN" "$SPACES_SK" Authorization ud-web-one ud-web-two ud-worker '"name"'; do
  if grep -F -- "$secret" "$TMP/curl-argv.log" >/dev/null; then fail "'$secret' found in a curl argv"; fi
done
for secret in "$TOKEN" ud-web-two; do
  grep -F -- "$secret" "$TMP/curl-stdin.log" >/dev/null || fail "'$secret' never reached curl (on stdin)"
done
grep -F 'AWS4-HMAC-SHA256 Credential=DO00SMOKEACCESSKEY/' "$TMP/curl-stdin.log" >/dev/null || fail "Spaces requests were not signed on stdin"
for f in .dam/state.db*; do
  for secret in "$TOKEN" "$SPACES_SK" ud-web-one ud-web-two ud-worker mock-spaces-s3cret; do
    if grep -a -F -- "$secret" "$f" >/dev/null; then fail "'$secret' found in $f"; fi
  done
done
for secret in "$TOKEN" "$SPACES_SK" ud-web-one ud-web-two ud-worker mock-spaces-s3cret; do
  if grep -F -- "$secret" "$TMP/all-output.log" >/dev/null; then fail "'$secret' found in dam's output"; fi
done

echo "PASS: dam-provider-do smoke"
