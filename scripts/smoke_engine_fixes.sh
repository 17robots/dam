#!/usr/bin/env bash
# End-to-end regression checks for engine/state fixes that need live HTTP
# providers or remote state (the core unit tests cover the rest):
#
#   1. a failed provider read fails plan/apply (non-zero exit); refresh sends real props;
#      a declared credential (GET /info) can rotate without a planned change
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
#  10. podman: an unreachable podman is an error, never "object is gone"
#  11. aws.route53_record deletes really delete; unhandled deletes are errors
#  12. plugins keep tokens and request bodies out of curl's argv
#  13. S3 lock works for credentials without s3:ListBucket; `dam state lock-test`
#      passes on an endpoint that answers 412 and fails on one that ignores
#      If-None-Match, removing its temporary key either way
#  14. stacks sharing a state file keep their own outputs and rollbacks;
#      --target on an orphan destroys it
#  15. an ephemeral output (a one-time token) fed into another resource's props stays
#      out of state and plan output, and an in-place update of its producer that
#      returns no ephemeral outputs keeps it
#  16. nested references (`${ref.conn[${each.key}].token}`) validate, graph and apply
#  17. an output naming a `when = false` resource is absent in apply, `dam output`
#      and `dam output --dcf`; a stack reading that file gets its input default
#  18. list/map inputs and `validation` blocks in validate, plan, apply and cost
#  19. `dam plan --refresh=false` reads no provider and its saved plan can't be applied
#  20. S3 backend: --backend-config and DAM_STATE_S3_* overrides, `${secret.*}`
#      credentials and encryption key, none of them written to state or plans;
#      `dam state lock-test` resolves the backend the same way
#  21. a data source with `when = false` is not read; an output naming it is absent and
#      a resource that is on and names it is an error
#  22. `dam state pull --redact` writes a snapshot holding none of the stack's secrets;
#      `dam plan --state-file` plans from it with no credentials, backend, provider or
#      dial access (no diff when unchanged, the right diff for a config change, another
#      stack's outputs through `dam output --state-file`), and apply/push refuse it
#  23. `${ref.X.attr ?? fallback}`: the fallback while X (or a data source) is switched
#      off, the reference (edge, known after apply, sensitive) while it is on; typos and
#      malformed chains are still errors
#  24. input validation `distance { from, min, wrap = day }` between HH:MM times and
#      numbers, naming both inputs and the distance
#  25. list-valued tokens: a prop that is one `${...}` token takes a list input, a list
#      fallback (`?? []`) or a conditional (`${input.on ? [input.role] : []}`) as a typed
#      list; the conditional draws only the taken branch's edges; typed provider props
#      (door.connector roles) are schema-checked once the token resolves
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
P_PODMAN=19737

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
# The provider declares `token` a credential (GET /info): rotating it plans
# nothing, and the next real update sends the new value.
expect_ok '0 create, 0 update, 0 drift, 0 destroy, 1 unchanged' "$DAM" plan "$TMP/s1.dcf" --var tok=r0tated-t0ken --state "$ST1"
sed 's/size = small/size = large/' "$TMP/s1.dcf" >"$TMP/s1b.dcf"
out="$("$DAM" plan "$TMP/s1b.dcf" --var tok=r0tated-t0ken --state "$ST1" 2>&1)" || { echo "$out" >&2; fail "plan of a real update"; }
grep -E '0 create, 1 update' >/dev/null <<<"$out" || { echo "$out" >&2; fail "a size change is one update"; }
grep -F 'token' >/dev/null <<<"$out" && { echo "$out" >&2; fail "a credential shows in the plan's diff"; }
"$DAM" apply "$TMP/s1b.dcf" --var tok=r0tated-t0ken --state "$ST1" >/dev/null
curl -sS "http://127.0.0.1:$P_PROV/_log" >"$TMP/log1b.json"
python3 - "$TMP/log1b.json" <<'PY'
import json, sys
ups = [e for e in json.load(open(sys.argv[1])) if e["op"] == "update"]
assert ups and ups[-1]["props"].get("token") == "r0tated-t0ken", ups
PY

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
# dam state pull | push
(cd "$TMP/s3work" && expect_ok 'pulled s3://st/fixes/state.db to ' "$DAM" state pull stack.dcf --out "$TMP/pulled.db")
expect_ok 'second' "$DAM" state list --state "$TMP/pulled.db"
(cd "$TMP/s3work" && "$DAM" state pull stack.dcf --out -) >"$TMP/pulled-stdout.db"
cmp -s "$TMP/pulled.db" "$TMP/pulled-stdout.db" || fail "state pull --out - differs from state pull --out FILE"
cp "$TMP/pulled.db" "$TMP/stale.db"
"$DAM" state rm second --state "$TMP/pulled.db" >/dev/null
# The pulled copy descends from the remote: pushed, and the lock is released.
(cd "$TMP/s3work" && expect_ok 'pushed .*pulled.db \(1 resource\(s\)\) to s3://st/fixes/state.db' "$DAM" state push stack.dcf "$TMP/pulled.db")
if curl -sS -f -o /dev/null "http://127.0.0.1:$P_S3/_has/st/fixes/state.db.lock"; then fail "state push left the lock behind"; fi
(cd "$TMP/s3work" && expect_ok 'already matches' "$DAM" state push stack.dcf "$TMP/pulled.db")
(cd "$TMP/s3work" && expect_ok '1 create, 0 update' "$DAM" plan stack.dcf)
# A held lock stops a push.
curl -sS -X PUT --data-binary '{"holder":"someone-else"}' "http://127.0.0.1:$P_S3/st/fixes/state.db.lock" >/dev/null
(cd "$TMP/s3work" && expect_fail 'locked by someone-else' "$DAM" state push stack.dcf "$TMP/stale.db" --force)
curl -sS -X DELETE "http://127.0.0.1:$P_S3/st/fixes/state.db.lock" >/dev/null
# After another run the remote holds history stale.db lacks: --force needed.
(cd "$TMP/s3work" && expect_ok 'created 1' "$DAM" apply stack.dcf)
(cd "$TMP/s3work" && expect_fail 'is newer or from another history.*--force' "$DAM" state push stack.dcf "$TMP/stale.db")
(cd "$TMP/s3work" && expect_ok 'pushed ' "$DAM" state push stack.dcf "$TMP/stale.db" --force)
rm -rf "$TMP/s3work/.dam"
(cd "$TMP/s3work" && expect_ok '0 create, 0 update, 0 drift, 0 destroy, 2 unchanged' "$DAM" plan stack.dcf)
expect_fail 'no remote state backend' "$DAM" state pull "$TMP/s1.dcf"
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
# The plugins run curl through a wrapper that records curl's argv and stdin
# (section 12 checks that no token or request body is in an argv).
REAL_CURL="$(command -v curl)"
mkdir -p "$TMP/fakecurl"
cat >"$TMP/fakecurl/curl" <<EOF
#!/bin/sh
printf '%s\n' "\$*" >>"$TMP/curl-argv.log"
tee -a "$TMP/curl-stdin.log" | "$REAL_CURL" "\$@"
EOF
chmod +x "$TMP/fakecurl/curl"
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

echo "==> 9. unknown --target / --replace addresses are errors"
expect_fail "unknown --target address 'vmm'" "$DAM" plan "$TMP/s1.dcf" --var tok=r34l-t0ken --target vmm --state "$ST1"
expect_fail "unknown --replace address 'vmm'" "$DAM" apply "$TMP/s1.dcf" --var tok=r34l-t0ken --replace vmm --state "$ST1"

echo "==> 10. podman: an unreachable podman is an error, never 'object is gone'"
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

echo "==> 11. deletes: Route53 records are really deleted; unhandled deletes are errors"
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

echo "==> 12. provider plugins keep tokens and request bodies out of curl's argv"
[[ -s "$TMP/curl-argv.log" ]] || fail "the curl wrapper recorded nothing"
for secret in cf-t0ken gcp-t0ken aws-sess-t0ken Authorization 'Action=' '<ChangeResourceRecordSetsRequest'; do
  if grep -F -- "$secret" "$TMP/curl-argv.log" >/dev/null; then fail "'$secret' found in a curl argv"; fi
done
for secret in cf-t0ken gcp-t0ken aws-sess-t0ken 'Action=' '<Action>DELETE</Action>'; do
  grep -F -- "$secret" "$TMP/curl-stdin.log" >/dev/null || fail "'$secret' never reached curl (on stdin)"
done

echo "==> 13. S3 lock: credentials without s3:ListBucket (403 for a missing lock) still lock"
mkdir -p "$TMP/s3deny"
sed 's#key = fixes/state.db#key = fixes/deny.db#' "$TMP/s3work/stack.dcf" >"$TMP/s3deny/stack.dcf"
export AWS_ACCESS_KEY_ID=AKIATEST AWS_SECRET_ACCESS_KEY=SECRETTEST
ctl "$P_S3" '{"deny_missing": true}'
# A key's first run cannot tell "no state yet" from "denied" without ListBucket.
(cd "$TMP/s3deny" && expect_fail 's3:ListBucket' "$DAM" plan stack.dcf)
ctl "$P_S3" '{"deny_missing": false}'
(cd "$TMP/s3deny" && expect_ok 'created 2' "$DAM" apply stack.dcf)
ctl "$P_S3" '{"deny_missing": true}'
rm -rf "$TMP/s3deny/.dam"
(cd "$TMP/s3deny" && expect_ok '0 create, 0 update, 0 drift, 0 destroy, 2 unchanged' "$DAM" plan stack.dcf)
(cd "$TMP/s3deny" && expect_ok 'Apply complete|created 0' "$DAM" apply stack.dcf)
curl -sS -f -o /dev/null "http://127.0.0.1:$P_S3/_has/st/fixes/deny.db.lock" 2>/dev/null && fail "lock object left behind"
# A real lock still blocks, and names its holder.
curl -sS -X PUT -d '{"holder":"dam-pid-4242","ts":1}' "http://127.0.0.1:$P_S3/st/fixes/deny.db.lock" >/dev/null
(cd "$TMP/s3deny" && expect_fail 'locked by dam-pid-4242' "$DAM" plan stack.dcf)
curl -sS -X DELETE "http://127.0.0.1:$P_S3/st/fixes/deny.db.lock" >/dev/null
ctl "$P_S3" '{"deny_missing": false}'
keys_before="$(curl -sS "http://127.0.0.1:$P_S3/_keys")"
(cd "$TMP/s3deny" && expect_ok 'lock test PASSED' "$DAM" state lock-test stack.dcf)
(cd "$TMP/s3deny" && expect_ok 'existing object: HTTP 412 \(refused' "$DAM" state lock-test stack.dcf)
[[ "$(curl -sS "http://127.0.0.1:$P_S3/_keys")" == "$keys_before" ]] || fail "lock-test left its temporary key behind"
ctl "$P_S3" '{"ignore_if_none_match": true}'
(cd "$TMP/s3deny" && expect_fail 'lock test FAILED: the endpoint accepted a conditional PUT' "$DAM" state lock-test stack.dcf)
ctl "$P_S3" '{"ignore_if_none_match": false, "if_none_match_status": 501}'
(cd "$TMP/s3deny" && expect_fail 'HTTP 501.*not 412' "$DAM" state lock-test stack.dcf)
ctl "$P_S3" '{"if_none_match_status": 412}'
[[ "$(curl -sS "http://127.0.0.1:$P_S3/_keys")" == "$keys_before" ]] || fail "a failed lock-test left its temporary key behind"
(cd "$TMP/s3deny" && unset AWS_ACCESS_KEY_ID && expect_fail 'no S3 state credentials: .*AWS_ACCESS_KEY_ID' "$DAM" state lock-test stack.dcf)
expect_fail 'no S3 state backend' "$DAM" state lock-test "$TMP/s1.dcf"
unset AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY

echo "==> 14. stacks sharing a state file: outputs, rollback, --target on an orphan"
ST14="$TMP/s14.db"
for st in app infra; do
  cat >"$TMP/s14-$st.dcf" <<EOF
name = $st
resources {
  ${st}_dir {
    kind = local.dir
    path = "$TMP/s14-$st-dir"
  }
}
outputs {
  where = "\${ref.${st}_dir.path}"
}
EOF
done
"$DAM" apply "$TMP/s14-app.dcf" --state "$ST14" >/dev/null
"$DAM" apply "$TMP/s14-infra.dcf" --state "$ST14" >/dev/null
expect_ok "s14-app-dir" "$DAM" output where --stack app --state "$ST14"
expect_ok "s14-infra-dir" "$DAM" output where --stack infra --state "$ST14"
out="$("$DAM" output --state "$ST14")"
{ grep -F "# stack: app" >/dev/null <<<"$out" && grep -F "s14-infra-dir" >/dev/null <<<"$out"; } || fail "dam output must list both stacks: $out"
expect_fail "pick one with --stack" "$DAM" output --dcf --state "$ST14"
expect_ok 'destroyed 1' "$DAM" destroy "$TMP/s14-app.dcf" --state "$ST14"
expect_ok "s14-infra-dir" "$DAM" output where --stack infra --state "$ST14"
expect_ok "infra_dir" "$DAM" state list --state "$ST14"
# Rolling app back (its pre-destroy snapshot) restores app only.
expect_ok "rolled back" "$DAM" rollback --state "$ST14"
expect_ok "s14-app-dir" "$DAM" output where --stack app --state "$ST14"
expect_ok "s14-infra-dir" "$DAM" output where --stack infra --state "$ST14"
# --target naming an orphan destroys it.
mkdir -p "$TMP/s14-app-dir"
cat >"$TMP/s14-app2.dcf" <<EOF
name = app
resources {
  keep_dir {
    kind = local.dir
    path = "$TMP/s14-keep"
  }
}
EOF
expect_ok '- app_dir: destroy' "$DAM" plan "$TMP/s14-app2.dcf" --target app_dir --state "$ST14"
expect_ok 'destroyed 1' "$DAM" apply "$TMP/s14-app2.dcf" --target app_dir --state "$ST14"
[[ ! -d "$TMP/s14-app-dir" ]] || fail "--target on an orphan left it in place"
[[ ! -d "$TMP/s14-keep" ]] || fail "--target created an untargeted resource"
expect_ok "infra_dir" "$DAM" state list --state "$ST14"

echo "==> 15. ephemeral outputs flowing into props stay out of state; updates keep them"
ST15="$TMP/s15.db"
# write_s15 NAME: the producer's name (a change is an in-place update in the mock).
write_s15() {
  cat >"$TMP/s15.dcf" <<EOF
name = fixes-ephemeral
$PROVIDERS
resources {
  conn {
    kind = cloud.secret
    name = $1
  }
  vm {
    kind = cloud.vm
    user_data = "#!/bin/sh\nexport CONNECTOR_TOKEN=\${ref.conn.token}\n"
    note = "\${ref.conn.token}"
  }
}
outputs {
  tok = "\${ref.conn.token}"
}
EOF
}
write_s15 c1
"$DAM" apply "$TMP/s15.dcf" --state "$ST15" >"$TMP/s15-apply.log" 2>&1 || { cat "$TMP/s15-apply.log" >&2; fail "s15 apply"; }
curl -sS "http://127.0.0.1:$P_PROV/_log" >"$TMP/log15.json"
TOK15="$(python3 - "$TMP/log15.json" <<'PY'
import json, sys
creates = [e for e in json.load(open(sys.argv[1])) if e["op"] == "create" and e["address"] == "vm"]
note = creates[-1]["props"]["note"]
assert note.startswith("eph-s3cret-"), note
print(note)
PY
)"
# s15_no_token WHEN: the token is in no state file.
s15_no_token() {
  local f
  for f in "$ST15" "$ST15-wal"; do
    [[ -f "$f" ]] || continue
    if grep -a -F "$TOK15" "$f" >/dev/null; then fail "$1: the ephemeral token is in $f in plain text"; fi
  done
}
s15_no_token "after apply"
grep -a -F 'note = "<ephemeral>"' "$ST15" >/dev/null || fail "the consumer's props are not stored redacted"
for o in "$(cat "$TMP/s15-apply.log")" "$("$DAM" plan "$TMP/s15.dcf" --state "$ST15")" "$("$DAM" output --state "$ST15")"; do
  if grep -F "$TOK15" >/dev/null <<<"$o"; then fail "the ephemeral token is in dam's output: $o"; fi
done
# A new consumer, planned against the stored token, shows it masked.
sed 's/^resources {$/resources {\
  vm2 { kind = cloud.vm, note = "${ref.conn.token}" }/' "$TMP/s15.dcf" >"$TMP/s15-more.dcf"
expect_ok '\+ note = "<ephemeral>"' "$DAM" plan "$TMP/s15-more.dcf" --state "$ST15"
# The producer changes in place; its update returns no ephemeral outputs (like a
# connector whose token is shown only once), so dam must keep the stored token.
write_s15 c2
expect_ok 'updated 1' "$DAM" apply "$TMP/s15.dcf" --state "$ST15"
expect_ok '0 create, 0 update, 0 drift, 0 destroy, 2 unchanged' "$DAM" plan "$TMP/s15.dcf" --state "$ST15"
"$DAM" apply "$TMP/s15.dcf" --state "$ST15" --replace vm >"$TMP/s15-replace.log" 2>&1 || { cat "$TMP/s15-replace.log" >&2; fail "s15 replace after the producer's update"; }
curl -sS "http://127.0.0.1:$P_PROV/_log" >"$TMP/log15b.json"
python3 - "$TMP/log15b.json" "$TOK15" <<'PY'
import json, sys
creates = [e for e in json.load(open(sys.argv[1])) if e["op"] == "create" and e["address"] == "vm"]
assert len(creates) >= 2 and creates[-1]["props"]["note"] == sys.argv[2], creates[-1]
PY
s15_no_token "after the producer's update"

echo "==> 16. nested references validate, graph and apply"
mkdir -p "$TMP/s16"
cat >"$TMP/s16/stack.dcf" <<'EOF'
name = fixes-nested
inputs {
  which = b
}
resources {
  conn {
    kind = local.file
    for_each = [a, b]
    path = "out/conn-${each.key}.txt"
    content = "tok-${each.key}"
  }
  user {
    kind = local.file
    for_each = [a, b]
    path = "out/user-${each.key}.txt"
    content = "${ref.conn[${each.key}].sha256}"
  }
  one {
    kind = local.file
    path = "out/one.txt"
    content = "${ref.conn[${input.which}].path}"
  }
}
outputs {
  picked = "${ref.conn[${input.which}].path}"
}
EOF
(cd "$TMP/s16" && expect_ok "valid: stack 'fixes-nested'" "$DAM" validate stack.dcf)
(cd "$TMP/s16" && expect_ok 'conn -> user' "$DAM" graph stack.dcf)
(cd "$TMP/s16" && expect_ok 'created 5' "$DAM" apply stack.dcf --state s16.db)
[[ "$(cat "$TMP/s16/out/one.txt")" == "out/conn-b.txt" ]] || fail "nested input reference picked the wrong instance"
grep -E '^[0-9a-f]{64}$' "$TMP/s16/out/user-a.txt" >/dev/null || fail "nested each reference did not resolve"
(cd "$TMP/s16" && expect_ok 'picked = out/conn-b.txt' "$DAM" output --state s16.db)
sed 's/conn\[\${each.key}\]/conn[c]/' "$TMP/s16/stack.dcf" >"$TMP/s16/bad.dcf"
(cd "$TMP/s16" && expect_fail "references unknown resource 'conn\[c\]'" "$DAM" validate bad.dcf)

echo "==> 17. outputs of switched-off resources are absent"
mkdir -p "$TMP/s17"
cat >"$TMP/s17/up.dcf" <<'EOF'
name = fixes-up
inputs {
  on = false
}
resources {
  a {
    kind = local.file
    path = "out/a.txt"
    content = a
  }
  opt {
    kind = local.file
    when = "${input.on}"
    path = "out/opt.txt"
    content = o
  }
}
outputs {
  a_path = "${ref.a.path}"
  opt_path = "${ref.opt.path}"
}
EOF
cat >"$TMP/s17/down.dcf" <<'EOF'
name = fixes-down
inputs {
  a_path = none
  opt_path = none
}
resources {
  d {
    kind = local.file
    path = "out/down.txt"
    content = "${input.a_path} ${input.opt_path}"
  }
}
EOF
(cd "$TMP/s17" && expect_ok "valid: stack 'fixes-up'" "$DAM" validate up.dcf)
(cd "$TMP/s17" && expect_ok 'created 1' "$DAM" apply up.dcf --state up.db)
(cd "$TMP/s17" && expect_ok '# opt_path: absent' "$DAM" output --state up.db)
(cd "$TMP/s17" && expect_ok '# opt_path: absent' "$DAM" output opt_path --state up.db)
(cd "$TMP/s17" && "$DAM" output --dcf --state up.db) >"$TMP/s17/up.outputs.dcf"
grep '^opt_path' "$TMP/s17/up.outputs.dcf" >/dev/null && fail "dam output --dcf wrote the absent output"
grep '^// opt_path: absent' "$TMP/s17/up.outputs.dcf" >/dev/null || fail "dam output --dcf does not say opt_path is absent"
grep '^a_path = out/a.txt' "$TMP/s17/up.outputs.dcf" >/dev/null || fail "dam output --dcf lost a_path"
(cd "$TMP/s17" && expect_ok 'created 1' "$DAM" apply down.dcf --state down.db --vars-file up.outputs.dcf)
[[ "$(cat "$TMP/s17/out/down.txt")" == "out/a.txt none" ]] || fail "downstream did not get its default for the absent output: $(cat "$TMP/s17/out/down.txt")"
(cd "$TMP/s17" && expect_ok 'created 1' "$DAM" apply up.dcf --state up.db --var on=true)
(cd "$TMP/s17" && expect_ok 'opt_path = out/opt.txt' "$DAM" output --dcf --state up.db)

echo "==> 18. list/map inputs and validation blocks"
mkdir -p "$TMP/s18"
cat >"$TMP/s18/stack.dcf" <<'EOF'
name = fixes-valid
inputs {
  region {
    type = string
    default = tor1
    validation {
      condition { regex = "[a-z]{3}[0-9]" }
      message = "region must be a DigitalOcean region slug such as tor1"
    }
  }
  reserved {
    type = list
    default = ["192.168.1.0/24"]
  }
  vpc {
    type = string
    default = "10.20.0.0/16"
    validation = [
      {
        condition { cidr_within = ["10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16"], cidr_network = true, prefix_min = 16, prefix_max = 28 }
        message = "vpc must be a private /16 to /28 network address"
      }
      {
        condition { not { cidr_overlaps = "${input.reserved}" } }
        message = "vpc overlaps a reserved range"
      }
    ]
  }
  zones {
    type = list
    default = [a]
    validation {
      condition { min_length = 1, max_length = 2 }
      message = "zones must list one or two zones"
    }
  }
  tags {
    type = map
    default = { team = infra }
  }
}
resources {
  f {
    kind = local.file
    for_each = "${input.zones}"
    path = "out/${each.key}.txt"
    content = "${input.region} ${input.vpc} ${input.tags.team}"
  }
}
EOF
(cd "$TMP/s18" && expect_ok "valid: stack 'fixes-valid'" "$DAM" validate stack.dcf --var 'zones=[x, y]' --var 'tags={ team = web }')
(cd "$TMP/s18" && expect_fail "input 'region': region must be a DigitalOcean region slug" "$DAM" validate stack.dcf --var region=Toronto)
(cd "$TMP/s18" && expect_fail "input 'vpc': vpc overlaps a reserved range" "$DAM" plan stack.dcf --state s18.db --var vpc=192.168.0.0/16)
(cd "$TMP/s18" && expect_fail "input 'vpc': vpc must be a private" "$DAM" apply stack.dcf --state s18.db --var vpc=10.20.0.1/16)
(cd "$TMP/s18" && expect_fail "input 'zones': zones must list one or two zones" "$DAM" cost stack.dcf --prices "$ROOT/core/testdata/policy/prices.dcf" --var 'zones=[a, b, c]')
(cd "$TMP/s18" && expect_fail "input 'zones' expects type 'list'" "$DAM" validate stack.dcf --var zones=a)
(cd "$TMP/s18" && expect_ok 'created 2' "$DAM" apply stack.dcf --state s18.db --var 'zones=[x, y]' --var 'tags={ team = web }')
[[ "$(cat "$TMP/s18/out/y.txt")" == "tor1 10.20.0.0/16 web" ]] || fail "list/map inputs: $(cat "$TMP/s18/out/y.txt")"
[[ ! -e "$TMP/s18/out/a.txt" ]] || fail "a failed validation still applied"

echo "==> 19. plan --refresh=false reads no provider; its plan can't be applied"
ST19="$TMP/s19.db"
cat >"$TMP/s19.dcf" <<EOF
name = fixes-norefresh
$PROVIDERS
resources {
  vm {
    kind = cloud.vm
    size = small
  }
}
EOF
"$DAM" apply "$TMP/s19.dcf" --state "$ST19" >/dev/null
sed 's/size = small/size = large/' "$TMP/s19.dcf" >"$TMP/s19-big.dcf"
ctl "$P_PROV" '{"fail_read": true}'
expect_fail 'provider read failed' "$DAM" plan "$TMP/s19-big.dcf" --state "$ST19"
reads_before="$(curl -sS "http://127.0.0.1:$P_PROV/_log" | python3 -c 'import json,sys; print(sum(1 for e in json.load(sys.stdin) if e["op"] == "read"))')"
expect_ok 'not refreshed \(--refresh=false\)' "$DAM" plan "$TMP/s19-big.dcf" --state "$ST19" --refresh=false
expect_ok '"update":1,.*"refreshed":false' "$DAM" plan "$TMP/s19-big.dcf" --state "$ST19" --refresh=false --json
rc19=0
"$DAM" plan "$TMP/s19-big.dcf" --state "$ST19" --refresh=false --detailed-exitcode >/dev/null 2>&1 || rc19=$?
[[ $rc19 -eq 2 ]] || fail "--detailed-exitcode with --refresh=false: exit $rc19, want 2"
expect_ok 'saved unrefreshed plan' "$DAM" plan "$TMP/s19-big.dcf" --state "$ST19" --refresh=false --out "$TMP/s19.plan.json"
reads_after="$(curl -sS "http://127.0.0.1:$P_PROV/_log" | python3 -c 'import json,sys; print(sum(1 for e in json.load(sys.stdin) if e["op"] == "read"))')"
[[ "$reads_before" == "$reads_after" ]] || fail "--refresh=false read through the provider ($reads_before -> $reads_after)"
expect_fail 'made with --refresh=false .* can.t be applied' "$DAM" apply "$TMP/s19.plan.json" --state "$ST19"
expect_fail '--refresh takes true or false' "$DAM" plan "$TMP/s19-big.dcf" --state "$ST19" --refresh=no
ctl "$P_PROV" '{"fail_read": false}'
expect_ok '0 create, 0 update, 0 drift, 0 destroy, 1 unchanged' "$DAM" plan "$TMP/s19.dcf" --state "$ST19"

echo "==> 20. S3 backend settings from outside the stack; secret credentials"
mkdir -p "$TMP/s20"
cat >"$TMP/s20/stack.dcf" <<'EOF'
name = fixes-s3cfg
state {
  driver = s3
  bucket = wrong-bucket
  key = cfg/state.db
  region = us-east-1
  endpoint = "http://127.0.0.1:9"
  access_key = "${secret.state_ak}"
  secret_key = "${secret.state_sk}"
  encryption_key = "${secret.state_enc}"
}
resources {
  f {
    kind = local.file
    path = "out/f.txt"
    content = x
  }
}
EOF
last_key() { curl -sS "http://127.0.0.1:$P_S3/_last_key"; }
S3EP="http://127.0.0.1:$P_S3"
(cd "$TMP/s20" && expect_fail "cannot resolve secret 'state_ak' for state.access_key" env DAM_STATE_S3_ENDPOINT="$S3EP" "$DAM" plan stack.dcf --backend-config bucket=st)
(cd "$TMP/s20" && expect_fail "cannot resolve secret 'state_ak' for state.access_key" env DAM_STATE_S3_ENDPOINT="$S3EP" "$DAM" state lock-test stack.dcf --backend-config bucket=st)
export DAM_SECRET_STATE_AK=AK-FROM-STACK-SECRET DAM_SECRET_STATE_SK=sk-from-stack-s3cret DAM_SECRET_STATE_ENC=enc-passphrase-s3cret
# The stack's secrets win over the generic AWS_* variables (the AWS provider may use those).
(cd "$TMP/s20" && expect_ok 'created 1' env DAM_STATE_S3_ENDPOINT="$S3EP" DAM_STATE_S3_BUCKET=wrong-env-bucket AWS_ACCESS_KEY_ID=AK-AWS AWS_SECRET_ACCESS_KEY=x "$DAM" apply stack.dcf --backend-config bucket=st)
[[ "$(last_key)" == "AK-FROM-STACK-SECRET" ]] || fail "state credentials: used $(last_key), want the stack's secret"
curl -sS -f -o /dev/null "$S3EP/_has/st/cfg/state.db" || fail "--backend-config bucket did not win over DAM_STATE_S3_BUCKET"
curl -sS "$S3EP/st/cfg/state.db" | grep '^dam-s3-v1:' >/dev/null || fail "encryption_key secret did not encrypt the state"
(cd "$TMP/s20" && expect_ok '0 create, 0 update, 0 drift, 0 destroy, 1 unchanged' env DAM_STATE_S3_ENDPOINT="$S3EP" DAM_STATE_S3_BUCKET=st DAM_STATE_S3_ACCESS_KEY_ID=AK-DEDICATED DAM_STATE_S3_SECRET_ACCESS_KEY=y "$DAM" plan stack.dcf --out plan.json)
[[ "$(last_key)" == "AK-DEDICATED" ]] || fail "DAM_STATE_S3_ACCESS_KEY_ID did not win: $(last_key)"
(cd "$TMP/s20" && expect_ok 'force-unlocked remote S3 state s3://st/moved.db' env DAM_STATE_S3_ENDPOINT="$S3EP" "$DAM" state force-unlock stack.dcf --backend-config bucket=st --backend-config key=moved.db)
# lock-test resolves the backend as plan/apply do: the stack's endpoint (port 9) and
# bucket are overridden by DAM_STATE_S3_* and --backend-config, and its secrets are the credentials.
s3keys_before="$(curl -sS "$S3EP/_keys")"
(cd "$TMP/s20" && expect_ok "lock test on $S3EP \(s3://st/cfg/state\.db\.locktest-" env DAM_STATE_S3_ENDPOINT="$S3EP" DAM_STATE_S3_BUCKET=wrong-env-bucket AWS_ACCESS_KEY_ID=AK-AWS AWS_SECRET_ACCESS_KEY=x "$DAM" state lock-test stack.dcf --backend-config bucket=st)
[[ "$(last_key)" == "AK-FROM-STACK-SECRET" ]] || fail "lock-test credentials: used $(last_key), want the stack's secret"
(cd "$TMP/s20" && expect_ok "lock test PASSED" env DAM_STATE_S3_ENDPOINT="$S3EP" DAM_STATE_S3_BUCKET=st DAM_STATE_S3_KEY=env/key.db DAM_STATE_S3_ACCESS_KEY_ID=AK-DEDICATED DAM_STATE_S3_SECRET_ACCESS_KEY=y "$DAM" state lock-test stack.dcf)
[[ "$(last_key)" == "AK-DEDICATED" ]] || fail "lock-test: DAM_STATE_S3_ACCESS_KEY_ID did not win: $(last_key)"
(cd "$TMP/s20" && expect_ok "s3://st/flag/key\.db\.locktest-" env DAM_STATE_S3_ENDPOINT="$S3EP" DAM_STATE_S3_BUCKET=st DAM_STATE_S3_KEY=env/key.db "$DAM" state lock-test stack.dcf --backend-config key=flag/key.db)
[[ "$(curl -sS "$S3EP/_keys")" == "$s3keys_before" ]] || fail "lock-test left a temporary key behind"
(cd "$TMP/s20" && expect_fail "unknown --backend-config key 'bukket'" "$DAM" state lock-test stack.dcf --backend-config bukket=st)
expect_fail '--backend-config applies to the S3 state backend' "$DAM" state lock-test "$TMP/s19.dcf" --backend-config bucket=st
(cd "$TMP/s20" && expect_fail "can't set access_key" "$DAM" plan stack.dcf --backend-config access_key=AKIA)
(cd "$TMP/s20" && expect_fail "unknown --backend-config key 'bukket'" "$DAM" plan stack.dcf --backend-config bukket=st)
expect_fail '--backend-config applies to the S3 state backend' "$DAM" plan "$TMP/s19.dcf" --state "$ST19" --backend-config bucket=st
for f in "$TMP"/s20/.dam/* "$TMP/s20/plan.json"; do
  [[ -f "$f" ]] || continue
  if grep -a -E 'AK-FROM-STACK-SECRET|sk-from-stack-s3cret|enc-passphrase-s3cret|AK-DEDICATED' "$f" >/dev/null; then fail "a state credential was written to $f"; fi
done
curl -sS "$S3EP/st/cfg/state.db" | grep -a -E 'sk-from-stack-s3cret|enc-passphrase-s3cret' >/dev/null && fail "a state credential reached the remote state"
unset DAM_SECRET_STATE_AK DAM_SECRET_STATE_SK DAM_SECRET_STATE_ENC
printf 'name = lit\nstate {\n  driver = s3\n  bucket = b\n  access_key = AKIALITERAL\n  secret_key = x\n}\n' >"$TMP/s20/literal.dcf"
expect_fail 'state.access_key must be a \$\{secret.NAME\} reference' "$DAM" validate "$TMP/s20/literal.dcf"

echo "==> 21. a data source whose when is false is not read; references to it act like those to a switched-off resource"
ST21="$TMP/s21.db"
s21_stack() {
  # $1: the `when` line of twin_vm (empty: none)
  cat <<EOF
name = fixes-data-when
$PROVIDERS
inputs {
  twin = false
}
data {
  ami {
    kind = cloud.ssm_parameter
    when = "\${input.twin}"
    name = /aws/service/ami
  }
}
resources {
  f {
    kind = local.file
    path = "$TMP/s21-f.txt"
    content = x
  }
  twin_vm {
    kind = cloud.vm
    $1
    image = "\${data.ami.id}"
  }
}
outputs {
  ami = "\${data.ami.id}"
}
EOF
}
s21_stack 'when = "${input.twin}"' >"$TMP/s21.dcf"
s21_stack '' >"$TMP/s21-bad.dcf"
data_reads() { curl -sS "http://127.0.0.1:$P_PROV/_log" | python3 -c 'import json,sys; print(sum(1 for e in json.load(sys.stdin) if e["op"] == "read" and e["address"] == "data.ami"))'; }
ctl "$P_PROV" '{"fail_read": false}'
reads21="$(data_reads)"
expect_ok 'valid' "$DAM" validate "$TMP/s21.dcf"
expect_ok '1 create' "$DAM" plan "$TMP/s21.dcf" --state "$ST21"
expect_ok 'created 1' "$DAM" apply "$TMP/s21.dcf" --state "$ST21"
[[ "$(data_reads)" == "$reads21" ]] || fail "a data source with when = false was read"
expect_ok '# ami: absent \(it names a resource or data source switched off' "$DAM" output ami --state "$ST21"
# With the twin on it is read (the mock answers "not found", so the plan itself may fail).
"$DAM" plan "$TMP/s21.dcf" --state "$ST21" --var twin=true >/dev/null 2>&1 || true
[[ "$(data_reads)" != "$reads21" ]] || fail "a data source with when = true was not read"
# A resource that is on may not read it while it is off.
expect_fail "resource 'twin_vm' references 'data.ami', which is switched off" "$DAM" validate "$TMP/s21-bad.dcf"
expect_fail "resource 'twin_vm' references 'data.ami', which is switched off" "$DAM" plan "$TMP/s21-bad.dcf" --state "$ST21"

echo "==> 22. redacted state snapshots: trusted pull, plan without credentials, apply refuses"
S3EP="http://127.0.0.1:$P_S3"
mkdir -p "$TMP/s22"
s22_state() {
  # $1: the state key, $2: the local copy
  cat <<EOF
state {
  driver = s3
  path = "$2"
  bucket = st
  key = $1
  region = us-east-1
  endpoint = "$S3EP"
  access_key = "\${secret.state_ak}"
  secret_key = "\${secret.state_sk}"
  encryption_key = "\${secret.state_enc}"
}
EOF
}
cat >"$TMP/s22/up.dcf" <<EOF
name = fixes-snap
$(s22_state snap/up.db .dam/up.db)
$PROVIDERS
inputs {
  db_password { default = "pw-s3cret-input", sensitive = true }
  svc_token = "svc-tok3n-literal1"
}
resources {
  vm {
    kind = cloud.vm
    size = small
    token = "\${secret.vm_token}"
    admin_password = "literal-adm1n-s3cret"
  }
  key {
    kind = cloud.secret
    name = k
  }
  app {
    kind = cloud.vm
    size = small
    conn = "Bearer \${ref.key.token}"
    host = "\${ref.vm.id}"
  }
  svc {
    kind = cloud.svc
    api_token = "\${input.svc_token}"
  }
  db {
    kind = cloud.db
    name = main
    password = "\${input.db_password}"
  }
}
outputs {
  vm_id = "\${ref.vm.id}"
  api_token = "\${input.svc_token}"
  db_pw = "\${input.db_password}"
}
EOF
cat >"$TMP/s22/down.dcf" <<EOF
name = fixes-snap-down
$(s22_state snap/down.db .dam/down.db)
$PROVIDERS
inputs {
  vm_id { type = string }
  api_token { type = string, sensitive = true }
}
resources {
  peer {
    kind = cloud.vm
    upstream = "\${input.vm_id}"
    auth = "\${input.api_token}"
  }
}
EOF
S22_SECRETS='vm-tok3n-s3cret|literal-adm1n-s3cret|svc-tok3n-literal1|pw-s3cret-input|eph-s3cret-|AK-SNAP-TRUSTED|sk-snap-s3cret|enc-snap-s3cret'
# The trusted job: state credentials, the state key and the stack's secrets.
s22_trusted() {
  (cd "$TMP/s22" && env DAM_SECRET_STATE_AK=AK-SNAP-TRUSTED DAM_SECRET_STATE_SK=sk-snap-s3cret DAM_SECRET_STATE_ENC=enc-snap-s3cret DAM_SECRET_VM_TOKEN=vm-tok3n-s3cret "$DAM" "$@")
}
s22_trusted apply up.dcf >/dev/null || fail "s22: trusted apply of up.dcf failed"
s22_trusted output --dcf --stack fixes-snap --state .dam/up.db >"$TMP/s22/up-real.dcf"
s22_trusted apply down.dcf --vars-file up-real.dcf >/dev/null || fail "s22: trusted apply of down.dcf failed"
(cd "$TMP/s22" && expect_ok 'wrote redacted snapshot of s3://st/snap/up.db .*serial 1.* -> up.snap.json' env DAM_SECRET_STATE_AK=AK-SNAP-TRUSTED DAM_SECRET_STATE_SK=sk-snap-s3cret DAM_SECRET_STATE_ENC=enc-snap-s3cret "$DAM" state pull up.dcf --redact --out up.snap.json)
s22_trusted state pull down.dcf --redact --out - >"$TMP/s22/down.snap.json" 2>/dev/null || fail "s22: pull --redact --out - failed"
if curl -s -f -o /dev/null "$S3EP/_has/st/snap/up.db.lock"; then fail "state pull --redact left the lock behind"; fi
for f in "$TMP/s22/up.snap.json" "$TMP/s22/down.snap.json"; do
  if grep -a -E "$S22_SECRETS" "$f"; then fail "a secret value is in the redacted snapshot $f"; fi
  grep -q '<redacted>' "$f" || fail "$f redacts nothing"
done
grep -q '"credential":true' "$TMP/s22/up.snap.json" || fail "the snapshot did not record the provider's credential props"
expect_fail 'redacted state snapshot.*can.t be pushed' s22_trusted state push up.dcf up.snap.json
expect_fail '--redact needs --out' s22_trusted state pull up.dcf --redact

# The untrusted job: a fresh checkout, no credentials, no state, no secrets.
# DIAL_ADDR points at the mock S3, so a dial lookup would show in its count.
mkdir -p "$TMP/s22pr/home"
cp "$TMP/s22/up.dcf" "$TMP/s22/down.dcf" "$TMP/s22/up.snap.json" "$TMP/s22/down.snap.json" "$TMP/s22pr/"
s22_pr() { (cd "$TMP/s22pr" && env -i PATH="$PATH" HOME="$TMP/s22pr/home" DIAL_ADDR="$S3EP" DIAL_TOKEN=pr-token "$DAM" "$@"); }
prov_ops() { curl -sS "http://127.0.0.1:$P_PROV/_log" | python3 -c 'import json,sys; print(len(json.load(sys.stdin)))'; }
s3_before="$(curl -sS "$S3EP/_count")"
ops_before="$(prov_ops)"
gets_before="$(curl -sS "http://127.0.0.1:$P_PROV/_gets")"
out22="$(s22_pr plan up.dcf --state-file up.snap.json --refresh=false 2>&1)" || { echo "$out22" >&2; fail "snapshot plan failed"; }
grep -E "Snapshot plan: against a redacted state snapshot \(stack 'fixes-snap', workspace 'default', serial 1, taken " <<<"$out22" >/dev/null || { echo "$out22" >&2; fail "the plan does not say it is a snapshot plan from serial 1"; }
grep -E 'Plan: 0 create, 0 update, 0 drift, 0 destroy, 5 unchanged' <<<"$out22" >/dev/null || { echo "$out22" >&2; fail "an unchanged stack shows a diff against its snapshot"; }
grep -E 'snapshot plan from serial 1 .*Plan in a trusted job before applying' <<<"$out22" >/dev/null || fail "the snapshot note is missing"
rc22=0
s22_pr plan up.dcf --state-file up.snap.json --detailed-exitcode >/dev/null 2>&1 || rc22=$?
[[ $rc22 -eq 0 ]] || fail "--detailed-exitcode on an unchanged snapshot plan: exit $rc22, want 0"
# A config change shows as its diff; a changed literal the snapshot redacted shows through the props hash.
sed '0,/^    size = small$/s//    size = large/' "$TMP/s22pr/up.dcf" >"$TMP/s22pr/up-big.dcf"
out22="$(s22_pr plan up-big.dcf --state-file up.snap.json 2>&1)" || { echo "$out22" >&2; fail "snapshot plan of a changed stack failed"; }
grep -E '~ vm: update cloud.vm' <<<"$out22" >/dev/null && grep -E '~ size: small -> large' <<<"$out22" >/dev/null || { echo "$out22" >&2; fail "the size change is not shown"; }
grep -E 'Plan: 0 create, 1 update, 0 drift, 0 destroy, 4 unchanged' <<<"$out22" >/dev/null || { echo "$out22" >&2; fail "snapshot plan of one change"; }
if grep -a -E "$S22_SECRETS" <<<"$out22"; then fail "a secret value is in the snapshot plan output"; fi
sed 's/svc-tok3n-literal1/svc-tok3n-rotated2/' "$TMP/s22pr/up.dcf" >"$TMP/s22pr/up-rot.dcf"
expect_ok '~ api_token: <redacted> -> \(changed; the snapshot redacts the old value\)' s22_pr plan up-rot.dcf --state-file up.snap.json
# A saved snapshot plan is for review only.
expect_ok 'saved snapshot plan -> plan.json' s22_pr plan up-big.dcf --state-file up.snap.json --out plan.json
grep -q '"format":"dam-plan/v2+snapshot"' "$TMP/s22pr/plan.json" || fail "the saved plan is not marked as a snapshot plan"
expect_ok '"update":1,.*"refreshed":false,"snapshot":true,"snapshot_serial":1' s22_pr plan up-big.dcf --state-file up.snap.json --json
# Cross-stack: the upstream snapshot's outputs feed the downstream plan.
s22_pr output --dcf --stack fixes-snap --state-file up.snap.json >"$TMP/s22pr/up-out.dcf" 2>/dev/null || fail "dam output --state-file failed"
grep -q '^api_token = "<redacted>"' "$TMP/s22pr/up-out.dcf" || { cat "$TMP/s22pr/up-out.dcf" >&2; fail "the snapshot's api_token output is not redacted"; }
grep -q '^vm_id = ' "$TMP/s22pr/up-out.dcf" || fail "the snapshot's vm_id output is missing"
expect_ok 'Plan: 0 create, 0 update, 0 drift, 0 destroy, 1 unchanged' s22_pr plan down.dcf --state-file down.snap.json --vars-file up-out.dcf
# Nothing outside the process was contacted: no S3 (state or dial), no provider, no local state.
[[ "$(curl -sS "$S3EP/_count")" == "$s3_before" ]] || fail "a snapshot plan reached S3 or dial ($s3_before -> $(curl -sS "$S3EP/_count") requests)"
[[ "$(prov_ops)" == "$ops_before" ]] || fail "a snapshot plan called the provider"
[[ "$(curl -sS "http://127.0.0.1:$P_PROV/_gets")" == "$gets_before" ]] || fail "a snapshot plan contacted the provider (/info or /health)"
[[ ! -e "$TMP/s22pr/.dam" ]] || fail "a snapshot plan created local state"
# Apply refuses a snapshot plan, a snapshot, and --state-file.
expect_fail 'made with --state-file, against a redacted state snapshot \(serial 1\), and can.t be applied' s22_pr apply plan.json
expect_fail 'is a redacted state snapshot .* can.t be applied' s22_pr apply up.snap.json
expect_fail '--state-file .* is only for `dam plan` and `dam output`' s22_pr apply up.dcf --state-file up.snap.json
expect_fail '--state-file .* is only for' s22_pr destroy up.dcf --state-file up.snap.json
# A snapshot is checked: the right stack, an intact digest, no live refresh, no backend.
expect_fail "was pulled for stack 'fixes-snap', not 'fixes-snap-down'" s22_pr plan down.dcf --state-file up.snap.json --vars-file up-out.dcf
sed 's/"serial":1/"serial":2/' "$TMP/s22pr/up.snap.json" >"$TMP/s22pr/tampered.json"
expect_fail 'digest mismatch' s22_pr plan up.dcf --state-file tampered.json
expect_fail 'can.t be combined with --refresh=true' s22_pr plan up.dcf --state-file up.snap.json --refresh=true
expect_fail '--state-file plans without the state backend; --backend-config does not apply' s22_pr plan up.dcf --state-file up.snap.json --backend-config bucket=st

echo "==> 23. reference fallbacks (??) for switched-off resources and data sources"
ST23="$TMP/s23.db"
cat >"$TMP/s23.dcf" <<EOF
name = fixes-fallback
$PROVIDERS
inputs {
  log_shipping = false
}
data {
  ami {
    kind = cloud.ssm_parameter
    when = "\${input.log_shipping}"
    name = /aws/service/ami
  }
}
resources {
  shipper_token {
    kind = cloud.secret
    when = "\${input.log_shipping}"
    name = shipper
  }
  conn {
    kind = cloud.vm
    for_each = [a, b]
    user_data = """
      #!/bin/sh
      echo 'SHIPPER_TOKEN=\${ref.shipper_token.token ?? ""}' > /etc/connector.env
      """
    note = "\${ref.shipper_token.token ?? ''}"
    image = "\${data.ami.id ?? 'img-default'}"
  }
}
outputs {
  tok = "\${ref.shipper_token.token ?? 'off'}"
}
EOF
reads23="$(data_reads)"
expect_ok 'valid: .* 1 edge' "$DAM" validate "$TMP/s23.dcf"
expect_ok 'shipper_token -> conn' "$DAM" graph "$TMP/s23.dcf"
expect_ok "\+ note = \"\"" "$DAM" plan "$TMP/s23.dcf" --state "$ST23"
expect_ok 'created 2' "$DAM" apply "$TMP/s23.dcf" --state "$ST23"
[[ "$(data_reads)" == "$reads23" ]] || fail "a switched-off data source behind ?? was read"
curl -sS "http://127.0.0.1:$P_PROV/_log" >"$TMP/log23.json"
python3 - "$TMP/log23.json" <<'PY'
import json, sys
creates = {e["address"]: e["props"] for e in json.load(open(sys.argv[1])) if e["op"] == "create" and e["address"].startswith("conn[")}
p = creates["conn[a]"]
assert p["note"] == "" and p["image"] == "img-default", p
assert p["user_data"] == "#!/bin/sh\necho 'SHIPPER_TOKEN=' > /etc/connector.env", p["user_data"]
PY
expect_ok '^tok = off' "$DAM" output --state "$ST23"
# Switched on: the reference is known after apply in the plan, then the real
# (ephemeral) token reaches the consumers and stays out of state and output.
ctl "$P_PROV" '{"fail_read": false}'
"$DAM" plan "$TMP/s23.dcf" --state "$ST23" --var log_shipping=true --refresh=false >"$TMP/s23-plan.txt" 2>&1 || { cat "$TMP/s23-plan.txt" >&2; fail "s23 plan"; }
for pat in 'note: "" -> "<known after apply: ref.shipper_token.token>"' \
  "+ echo 'SHIPPER_TOKEN=<known after apply: ref.shipper_token.token>' > /etc/connector.env" \
  'user_data: 1 removed, 1 added (2 -> 2 lines)' \
  'image: img-default -> "<known after data read: data.ami.id>"'; do
  grep -F -- "$pat" "$TMP/s23-plan.txt" >/dev/null || { cat "$TMP/s23-plan.txt" >&2; fail "s23 plan lacks $pat"; }
done
printf 'name = fixes-fallback\n%s\ninputs {\n  log_shipping = false\n}\nresources {\n  shipper_token {\n    kind = cloud.secret\n    when = "${input.log_shipping}"\n    name = shipper\n  }\n  conn {\n    kind = cloud.vm\n    for_each = [a, b]\n    note = "${ref.shipper_token.token ?? '"''"'}"\n  }\n}\noutputs {\n  tok = "${ref.shipper_token.token ?? '"'off'"'}"\n}\n' "$PROVIDERS" >"$TMP/s23-res.dcf"
expect_ok 'created 1, updated 2' "$DAM" apply "$TMP/s23-res.dcf" --state "$ST23" --var log_shipping=true
curl -sS "http://127.0.0.1:$P_PROV/_log" >"$TMP/log23b.json"
TOK23="$(python3 - "$TMP/log23b.json" <<'PY'
import json, sys
ups = [e for e in json.load(open(sys.argv[1])) if e["op"] == "update" and e["address"] == "conn[b]"]
note = ups[-1]["props"]["note"]
assert note.startswith("eph-s3cret-"), ups[-1]
print(note)
PY
)"
for f in "$ST23" "$ST23-wal"; do
  [[ -f "$f" ]] || continue
  if grep -a -F "$TOK23" "$f" >/dev/null; then fail "the token behind ?? is in $f in plain text"; fi
done
expect_ok '^tok = "<sensitive>"' "$DAM" output --state "$ST23"
expect_ok '3 unchanged' "$DAM" plan "$TMP/s23-res.dcf" --state "$ST23" --var log_shipping=true
# Back off: the consumers get the fallback again and the token is destroyed.
expect_ok 'note: "<ephemeral>" -> ""' "$DAM" plan "$TMP/s23-res.dcf" --state "$ST23"
expect_ok 'updated 2, destroyed 1' "$DAM" apply "$TMP/s23-res.dcf" --state "$ST23"
# A typo is not a switched-off resource; `??` follows only a reference; a fallback must be a value.
sed 's/ref\.shipper_token\.token ?? '"''"'/ref.shiper_token.token ?? '"''"'/' "$TMP/s23-res.dcf" >"$TMP/s23-typo.dcf"
expect_fail "resource 'conn' references unknown resource 'shiper_token'" "$DAM" validate "$TMP/s23-typo.dcf"
expect_fail "references unknown resource 'shiper_token'" "$DAM" plan "$TMP/s23-typo.dcf" --state "$ST23"
sed 's/ref\.shipper_token\.token ?? '"''"'/input.log_shipping ?? '"''"'/' "$TMP/s23-res.dcf" >"$TMP/s23-bad.dcf"
expect_fail 'invalid `\?\?` in .*follows a reference' "$DAM" validate "$TMP/s23-bad.dcf"
sed "s/ref\.shipper_token\.token ?? 'off'/ref.shipper_token.token ?? off/" "$TMP/s23-res.dcf" >"$TMP/s23-bad2.dcf"
expect_fail "output 'tok': invalid .*invalid fallback 'off'" "$DAM" validate "$TMP/s23-bad2.dcf"
# Without ??, the error names the fallback form.
sed "s/ref\.shipper_token\.token ?? ''/ref.shipper_token.token/" "$TMP/s23-res.dcf" >"$TMP/s23-plain.dcf"
expect_fail "which is switched off .*ATTR \?\? ''" "$DAM" plan "$TMP/s23-plain.dcf" --state "$ST23"

echo "==> 24. input validation: distance between HH:MM times and numbers"
cat >"$TMP/s24.dcf" <<'EOF'
name = fixes-distance
inputs {
  reboot_time_b = "04:00"
  reboot_time_a {
    type = string
    default = "03:00"
    validation {
      condition { distance { from = "${input.reboot_time_b}", min = 30, wrap = day } }
      message = "the connectors must reboot at least 30 minutes apart"
    }
  }
  port_b = 9010
  port_a {
    type = int
    default = 9000
    validation {
      condition { distance { from = "${input.port_b}", min = 10 } }
      message = "gateway ports must be 10 apart"
    }
  }
}
EOF
expect_ok 'valid' "$DAM" validate "$TMP/s24.dcf"
expect_ok 'valid' "$DAM" validate "$TMP/s24.dcf" --var reboot_time_a=23:50 --var reboot_time_b=00:20
expect_fail "input 'reboot_time_a': the connectors must reboot at least 30 minutes apart \(input 'reboot_time_a' and input 'reboot_time_b' are 20 minutes apart across midnight; needs at least 30\)" "$DAM" validate "$TMP/s24.dcf" --var reboot_time_a=23:50 --var reboot_time_b=00:10
expect_fail "input 'port_a' and input 'port_b' are 3 apart; needs at least 10" "$DAM" plan "$TMP/s24.dcf" --state "$TMP/s24.db" --var port_b=9003
expect_fail "input 'reboot_time_a': .*the value is not a number or an HH:MM time" "$DAM" validate "$TMP/s24.dcf" --var reboot_time_a=25:00
sed 's/min = 30, wrap = day/min = 30, wrap = week/' "$TMP/s24.dcf" >"$TMP/s24-bad.dcf"
expect_fail "input 'reboot_time_a'.*\`wrap\` takes day" "$DAM" validate "$TMP/s24-bad.dcf"

echo "==> 25. list-valued tokens and conditionals"
ST25="$TMP/s25.db"
cat >"$TMP/s25.dcf" <<EOF
name = fixes-cond
$PROVIDERS
inputs {
  log_shipping = false
  log_role = log-shipper
  extra = [base]
}
resources {
  shipper {
    kind = cloud.vm
    when = "\${input.log_shipping}"
    name = shipper
  }
  conn {
    kind = cloud.vm
    for_each = [a, b]
    roles = "\${input.log_shipping ? [input.log_role] : []}"
    shipper_ids = "\${input.log_shipping ? [ref.shipper.id] : []}"
    fallback_ids = "\${ref.shipper.id ?? []}"
    tags = "\${input.extra}"
    mode = "\${input.log_shipping ? 'ship' : 'quiet'}-\${each.key}"
  }
}
EOF
# As written both branches count (one edge); expanded, only the taken one.
expect_ok 'valid: .* 1 edge' "$DAM" validate "$TMP/s25.dcf"
expect_ok 'shipper -> conn' "$DAM" graph "$TMP/s25.dcf"
expect_ok '\+ roles = \[\]' "$DAM" plan "$TMP/s25.dcf" --state "$ST25"
expect_ok 'created 2' "$DAM" apply "$TMP/s25.dcf" --state "$ST25"
curl -sS "http://127.0.0.1:$P_PROV/_log" >"$TMP/log25.json"
python3 - "$TMP/log25.json" <<'PY'
import json, sys
creates = {e["address"]: e["props"] for e in json.load(open(sys.argv[1])) if e["op"] == "create" and e["address"].startswith("conn[")}
p = creates["conn[a]"]
assert p["roles"] == [] and p["shipper_ids"] == [] and p["fallback_ids"] == [] and p["tags"] == ["base"], p
assert p["mode"] == "quiet-a", p
PY
"$DAM" plan "$TMP/s25.dcf" --state "$ST25" --var log_shipping=true --refresh=false >"$TMP/s25-plan.txt" 2>&1 || { cat "$TMP/s25-plan.txt" >&2; fail "s25 plan"; }
for pat in '~ roles: [] -> [log-shipper]' '~ shipper_ids: [] -> ["<known after apply' '~ mode: quiet-a -> ship-a'; do
  grep -F -- "$pat" "$TMP/s25-plan.txt" >/dev/null || { cat "$TMP/s25-plan.txt" >&2; fail "s25 plan lacks $pat"; }
done
expect_ok 'created 1, updated 2' "$DAM" apply "$TMP/s25.dcf" --state "$ST25" --var log_shipping=true
curl -sS "http://127.0.0.1:$P_PROV/_log" >"$TMP/log25b.json"
python3 - "$TMP/log25b.json" <<'PY'
import json, sys
log = json.load(open(sys.argv[1]))
ups = {e["address"]: e["props"] for e in log if e["op"] == "update" and e["address"].startswith("conn[")}
p = ups["conn[b]"]
assert p["roles"] == ["log-shipper"] and p["mode"] == "ship-b", p
assert len(p["shipper_ids"]) == 1 and p["shipper_ids"][0].startswith("cloud-vm-") and p["fallback_ids"] == p["shipper_ids"][0], p
PY
expect_ok '3 unchanged' "$DAM" plan "$TMP/s25.dcf" --state "$ST25" --var log_shipping=true
# door.connector roles is a typed list: the token is checked once it resolves.
cat >"$TMP/s25-door.dcf" <<'EOF'
name = fixes-cond-door
inputs {
  log_shipping = false
  log_role = log-shipper
}
resources {
  connector {
    kind = door.connector
    name = conn-a
    roles = "${input.log_shipping ? [input.log_role] : []}"
  }
}
EOF
expect_ok 'valid' "$DAM" validate "$TMP/s25-door.dcf"
expect_ok 'valid' "$DAM" validate "$TMP/s25-door.dcf" --var log_shipping=true
expect_ok '\+ roles = \[\]' "$DAM" plan "$TMP/s25-door.dcf" --state "$TMP/s25-door.db" --refresh=false
expect_ok '\+ roles = \[log-shipper\]' "$DAM" plan "$TMP/s25-door.dcf" --state "$TMP/s25-door.db" --refresh=false --var log_shipping=true
sed 's/\[input.log_role\] : \[\]/input.log_role : []/' "$TMP/s25-door.dcf" >"$TMP/s25-door-bad.dcf"
expect_ok 'valid' "$DAM" validate "$TMP/s25-door-bad.dcf"
expect_fail "resource 'connector' \(door.connector\): roles: expected list.*once its tokens resolve" "$DAM" validate "$TMP/s25-door-bad.dcf" --var log_shipping=true
expect_fail "resource 'connector' \(door.connector\): roles: expected list" "$DAM" plan "$TMP/s25-door-bad.dcf" --state "$TMP/s25-door.db" --refresh=false --var log_shipping=true
# A list literal only as a prop's whole value; a condition must be a bool.
sed "s/name = conn-a/name = \"c-\${input.log_shipping ? ['x'] : []}\"/" "$TMP/s25-door.dcf" >"$TMP/s25-door-text.dcf"
expect_fail "must be a prop's whole value" "$DAM" validate "$TMP/s25-door-text.dcf"
sed 's/input.log_shipping ? \[input.log_role\]/input.log_role ? [input.log_role]/' "$TMP/s25-door.dcf" >"$TMP/s25-door-cond.dcf"
expect_fail "the condition 'input.log_role' of .* must be a bool \(true or false\), got 'log-shipper'" "$DAM" plan "$TMP/s25-door-cond.dcf" --state "$TMP/s25-door.db" --refresh=false

echo "DAM ENGINE FIXES E2E PASSED!"
