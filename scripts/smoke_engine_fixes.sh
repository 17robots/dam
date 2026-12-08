#!/usr/bin/env bash
# End-to-end regression checks for engine/state fixes that need live HTTP
# providers or remote state (the core unit tests cover the rest):
#
#   1. a failed provider read fails plan/apply (non-zero exit); refresh sends real props
#   2. malformed /create replies are rejected, nothing is recorded
#   3. create_before_destroy --replace whose old delete fails keeps a "deposed" record,
#      which later applies retry
#   4. orphans are deleted dependents-first (recorded edges, not address order)
#   5. S3 remote state is pushed after a partly failed apply; a 5xx/403 state GET fails
#   6. saved plans record --vars-file inputs, seal sensitive inputs, refuse changed actions
#   7. `dam import --generate` and state never show sensitive props
#   8. cloudflare/aws/gcp plugins: API errors fail the plan; only a definite
#      not-found reads as missing; failed deletes keep the object in state
#   9. unknown --target / --replace addresses are errors
#
# Usage: scripts/smoke_engine_fixes.sh [path/to/dam]
#   Provider plugins (dam-provider-cloudflare/aws/gcp) are taken from the dam
#   binary's directory. Needs python3 and curl.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
DAM="$(realpath "${1:-$ROOT/build/dam}")"
BIN_DIR="$(dirname "$DAM")"
TMP="$(mktemp -d /tmp/dam-engine-fixes.XXXXXX)"
PIDS=()

P_PROV=19731
P_S3=19732
P_API=19733
P_CF=19734
P_AWS=19735
P_GCP=19736

cleanup() {
  for p in "${PIDS[@]}"; do kill "$p" 2>/dev/null || true; done
  for p in "${PIDS[@]}"; do wait "$p" 2>/dev/null || true; done
  rm -rf "$TMP"
}
trap cleanup EXIT

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

# expect_fail PATTERN CMD...: CMD must exit non-zero and print PATTERN (ERE).
expect_fail() {
  local pat="$1"
  shift
  local out rc=0
  out="$("$@" 2>&1)" || rc=$?
  [[ $rc -ne 0 ]] || { echo "$out" >&2; fail "expected a non-zero exit from: $*"; }
  grep -E -- "$pat" >/dev/null <<<"$out" || { echo "$out" >&2; fail "output lacks /$pat/: $*"; }
}

# expect_ok PATTERN CMD...: CMD must succeed and print PATTERN (ERE).
expect_ok() {
  local pat="$1"
  shift
  local out rc=0
  out="$("$@" 2>&1)" || rc=$?
  [[ $rc -eq 0 ]] || { echo "$out" >&2; fail "exit $rc from: $*"; }
  grep -E -- "$pat" >/dev/null <<<"$out" || { echo "$out" >&2; fail "output lacks /$pat/: $*"; }
}

ctl() { curl -sS -X POST -d "$2" "http://127.0.0.1:$1/_ctl" >/dev/null; }

wait_port() {
  for _ in $(seq 1 100); do
    if curl -s -o /dev/null "http://127.0.0.1:$1/"; then return 0; fi
    sleep 0.05
  done
  fail "nothing listening on port $1"
}

start() {
  "$@" >"$TMP/server-$#-$RANDOM.log" 2>&1 &
  PIDS+=("$!")
}

start python3 "$ROOT/tests/mock_provider.py" "$P_PROV"
start python3 "$ROOT/tests/mock_s3.py" "$P_S3"
start python3 "$ROOT/tests/mock_cloud_api.py" "$P_API"
wait_port "$P_PROV"
wait_port "$P_S3"
wait_port "$P_API"

PROVIDERS="providers = [
  { kind = http, name = cloud, endpoint = \"http://127.0.0.1:$P_PROV\" }
]"

echo "==> 1. failed provider reads fail plan/apply; refresh sends real props"
ST1="$TMP/s1.db"
cat >"$TMP/s1.dcf" <<EOF
name = fixes-read
$PROVIDERS
inputs {
  tok { type = string, sensitive = true }
}
resources {
  vm {
    kind = cloud.vm
    token = "\${input.tok}"
    size = small
  }
}
EOF
"$DAM" apply "$TMP/s1.dcf" --var tok=r34l-t0ken --state "$ST1" >/dev/null
ctl "$P_PROV" '{"fail_read": true}'
expect_fail 'provider read failed.*503' "$DAM" plan "$TMP/s1.dcf" --var tok=r34l-t0ken --state "$ST1"
expect_fail 'provider read failed.*503' "$DAM" apply "$TMP/s1.dcf" --var tok=r34l-t0ken --state "$ST1"
expect_fail 'provider read failed' "$DAM" refresh "$TMP/s1.dcf" --state "$ST1"
ctl "$P_PROV" '{"fail_read": false}'
expect_ok 'refreshed 1 resource' "$DAM" refresh "$TMP/s1.dcf" --state "$ST1"
curl -sS "http://127.0.0.1:$P_PROV/_log" >"$TMP/log1.json"
python3 - "$TMP/log1.json" <<'PY'
import json, sys
reads = [e for e in json.load(open(sys.argv[1])) if e["op"] == "read"]
assert reads and reads[-1]["props"].get("token") == "r34l-t0ken", reads[-1]
PY
expect_ok '0 create, 0 update, 0 drift, 0 destroy, 1 unchanged' "$DAM" plan "$TMP/s1.dcf" --var tok=r34l-t0ken --state "$ST1"

echo "==> 2. malformed create replies are rejected"
ST2="$TMP/s2.db"
cat >"$TMP/s2.dcf" <<EOF
name = fixes-malformed
$PROVIDERS
resources {
  box {
    kind = cloud.box
    size = 1
  }
}
EOF
for reply in '{}' '[]' 'null' '{"exists": false, "provider_id": "x"}' '{"provider_id": ""}'; do
  ctl "$P_PROV" "$(python3 -c 'import json,sys; print(json.dumps({"create_reply": sys.argv[1]}))' "$reply")"
  expect_fail 'malformed provider response' "$DAM" apply "$TMP/s2.dcf" --state "$ST2"
  expect_ok 'State is empty' "$DAM" state list --state "$ST2"
done
ctl "$P_PROV" '{"create_reply": null}'

echo "==> 3. create_before_destroy replace with a failing old delete keeps a deposed record"
ST3="$TMP/s3.db"
cat >"$TMP/s3.dcf" <<EOF
name = fixes-cbd
$PROVIDERS
resources {
  web {
    kind = cloud.web
    lifecycle { create_before_destroy = true }
    size = 2
  }
}
EOF
"$DAM" apply "$TMP/s3.dcf" --state "$ST3" >/dev/null
ctl "$P_PROV" '{"fail_delete": ["web"]}'
expect_fail "deleting the old one .* failed.*kept in state as 'web#deposed-" "$DAM" apply "$TMP/s3.dcf" --replace web --state "$ST3"
expect_ok 'web#deposed-.*deposed' "$DAM" state list --state "$ST3"
expect_ok 'destroy deposed' "$DAM" plan "$TMP/s3.dcf" --state "$ST3"
expect_fail "destroy orphan 'web#deposed-" "$DAM" apply "$TMP/s3.dcf" --state "$ST3"
ctl "$P_PROV" '{"fail_delete": []}'
expect_ok 'destroyed 1' "$DAM" apply "$TMP/s3.dcf" --state "$ST3"
if "$DAM" state list --state "$ST3" | grep deposed >/dev/null; then fail "deposed record not cleaned up"; fi

echo "==> 4. orphans are deleted dependents first"
ST4="$TMP/s4.db"
cat >"$TMP/s4.dcf" <<EOF
name = fixes-orphans
$PROVIDERS
resources {
  zz_net {
    kind = cloud.net
    cidr = "10.0.0.0/16"
  }
  aa_app {
    kind = cloud.app
    net_id = "\${ref.zz_net.id}"
  }
}
EOF
cat >"$TMP/s4b.dcf" <<EOF
name = fixes-orphans
$PROVIDERS
resources {
  other {
    kind = cloud.other
    x = 1
  }
}
EOF
"$DAM" apply "$TMP/s4.dcf" --state "$ST4" >/dev/null
# Address order would delete zz_net first, while aa_app still uses it.
expect_ok 'destroyed 2' "$DAM" apply "$TMP/s4b.dcf" --state "$ST4"
curl -sS "http://127.0.0.1:$P_PROV/_log" >"$TMP/log4.json"
python3 - "$TMP/log4.json" <<'PY'
import json, sys
dels = [e["address"] for e in json.load(open(sys.argv[1])) if e["op"] == "delete" and e["address"] in ("aa_app", "zz_net")]
assert dels == ["aa_app", "zz_net"], dels
PY

echo "==> 5. S3 remote state: pushed after a partial failure; GET errors are not 'no state'"
mkdir -p "$TMP/s3work"
cat >"$TMP/s3work/stack.dcf" <<EOF
name = fixes-s3
state {
  driver = s3
  bucket = st
  key = fixes/state.db
  region = us-east-1
  endpoint = "http://127.0.0.1:$P_S3"
}
$PROVIDERS
resources {
  first {
    kind = cloud.thing
    n = 1
  }
  second {
    kind = cloud.thing
    n = "\${ref.first.id}"
  }
}
EOF
export AWS_ACCESS_KEY_ID=AKIATEST AWS_SECRET_ACCESS_KEY=SECRETTEST
ctl "$P_PROV" '{"fail_create": ["second"]}'
(cd "$TMP/s3work" && expect_fail "create 'second'" "$DAM" apply stack.dcf)
curl -sS -f -o /dev/null "http://127.0.0.1:$P_S3/_has/st/fixes/state.db" || fail "partly failed apply did not push state to S3"
rm -rf "$TMP/s3work/.dam"
ctl "$P_PROV" '{"fail_create": []}'
(cd "$TMP/s3work" && expect_ok 'created 1, updated 0' "$DAM" apply stack.dcf)
ctl "$P_S3" '{"fail_get": 500}'
(cd "$TMP/s3work" && expect_fail 'S3 remote state' "$DAM" plan stack.dcf)
ctl "$P_S3" '{"fail_get": 403}'
(cd "$TMP/s3work" && expect_fail 'S3 remote state' "$DAM" apply stack.dcf)
ctl "$P_S3" '{"fail_get": 0}'
rm -rf "$TMP/s3work/.dam"
(cd "$TMP/s3work" && expect_ok '0 create, 0 update, 0 drift, 0 destroy, 2 unchanged' "$DAM" plan stack.dcf)
unset AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY

echo "==> 6. saved plans record and seal their inputs"
ST6="$TMP/s6.db"
cat >"$TMP/s6.dcf" <<EOF
name = fixes-plan
inputs {
  env { type = string, default = dev }
  tok { type = string, sensitive = true }
}
resources {
  f {
    kind = local.file
    path = "$TMP/s6-out.txt"
    content = "\${input.env}:\${input.tok}:\${secret.api}"
  }
}
EOF
printf 'env = prod\n' >"$TMP/s6-vars.dcf"
"$DAM" secret set api api-v1 --state "$ST6"
"$DAM" plan "$TMP/s6.dcf" --vars-file "$TMP/s6-vars.dcf" --var tok=pl4n-s3cret --state "$ST6" --out "$TMP/plan.json" >/dev/null
if grep 'pl4n-s3cret' "$TMP/plan.json" >/dev/null; then fail "sensitive --var stored in plaintext in the saved plan"; fi
printf 'env = staging\n' >"$TMP/s6-vars.dcf"
expect_fail 'already records' "$DAM" apply "$TMP/plan.json" --vars-file "$TMP/s6-vars.dcf" --state "$ST6"
"$DAM" apply "$TMP/plan.json" --state "$ST6" >/dev/null
[[ "$(cat "$TMP/s6-out.txt")" == "prod:pl4n-s3cret:api-v1" ]] || fail "saved plan applied with different inputs: $(cat "$TMP/s6-out.txt")"
printf 'env = prod\n' >"$TMP/s6-vars.dcf"
"$DAM" plan "$TMP/s6.dcf" --vars-file "$TMP/s6-vars.dcf" --var tok=other --state "$ST6" --out "$TMP/plan2.json" >/dev/null
"$DAM" secret set api api-v2 --state "$ST6"
expect_fail 'saved plan no longer matches' "$DAM" apply "$TMP/plan2.json" --state "$ST6"

echo "==> 7. import --generate and state stay redacted"
ST7="$TMP/s7.db"
printf 'live' >"$TMP/s7-file.txt"
cat >"$TMP/s7.dcf" <<EOF
name = fixes-import
inputs {
  tok { type = string, sensitive = true }
}
resources {
  cfg {
    kind = local.file
    path = "$TMP/s7-file.txt"
    content = "tok=\${input.tok}"
  }
}
EOF
out="$("$DAM" import "$TMP/s7.dcf" cfg "$TMP/s7-file.txt" --generate --var tok=imp0rt-s3cret --state "$ST7")"
if grep 'imp0rt-s3cret' >/dev/null <<<"$out"; then fail "import --generate printed a secret"; fi
if "$DAM" state show cfg --state "$ST7" | grep 'imp0rt-s3cret' >/dev/null; then fail "import wrote a secret into state"; fi

echo "==> 8. provider plugins: API errors are errors, only not-found is missing"
for p in cloudflare aws gcp; do
  [[ -x "$BIN_DIR/dam-provider-$p" ]] || fail "missing $BIN_DIR/dam-provider-$p (build the plugins next to dam)"
done
start "$BIN_DIR/dam-provider-cloudflare" --port "$P_CF"
AWS_ACCESS_KEY_ID=AKIATEST AWS_SECRET_ACCESS_KEY=SECRETTEST start "$BIN_DIR/dam-provider-aws" --port "$P_AWS"
GOOGLE_OAUTH_ACCESS_TOKEN=gcp-token start "$BIN_DIR/dam-provider-gcp" --port "$P_GCP"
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
    api_token = cf-token
    api_base = \"$API\"" 404 '{\"success\":false}' "$P_CF"
plugin_case aws aws.vpc vpc-1 "    cidr_block = \"10.0.0.0/16\"
    endpoint = \"$API\"" 400 '<Response><Errors><Error><Code>InvalidVpcID.NotFound</Code></Error></Errors></Response>' "$P_AWS"
plugin_case gcp gcp.network net-1 "    project = p1
    name = net-1
    api_base = \"$API\"" 404 '{}' "$P_GCP"

echo "==> 9. unknown --target / --replace addresses are errors"
expect_fail "unknown --target address 'vmm'" "$DAM" plan "$TMP/s1.dcf" --var tok=r34l-t0ken --target vmm --state "$ST1"
expect_fail "unknown --replace address 'vmm'" "$DAM" apply "$TMP/s1.dcf" --var tok=r34l-t0ken --replace vmm --state "$ST1"

echo "DAM ENGINE FIXES E2E PASSED!"
