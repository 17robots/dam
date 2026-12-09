#!/usr/bin/env bash
# End-to-end checks for projects (`dam project`, docs/projects.md) against a
# mock HTTP provider and a mock S3 state backend:
#
#   1. validate and graph: the run order comes from `${stack.K.O}` and `after`;
#      a cycle, an unknown stack or output and a typo in the project file are errors
#   2. policy and cost read stack references from `mock_outputs`; the cost gate
#      covers the enabled stacks, a disabled one is not priced, `max_ceiling` (and
#      --max-ceiling) caps the approval, a --var STACK:k=v switches one stack
#   3. a stack whose upstream was never applied fails with the reason; apply runs
#      the stacks in order and each reads its upstream's outputs from remote state
#   4. plan reports each stack; a change upstream shows; sensitive and absent
#      outputs are errors where a stack reads them
#   5. saved plans (plan --out, apply --plans) apply while the upstream outputs they
#      read are unchanged, and are refused once an upstream was applied since
#   6. `state pull --redact` writes snapshots and redacted vars; `plan --state-dir`
#      plans every stack from them with no credentials, S3, dial or provider access
#   7. `output --dcf` is a vars file for single-stack commands; the S3 lock test
#   8. destroy runs in reverse order, refuses to strand a dependent stack, and the
#      policy's change rules can deny it
#   9. a project's named input types (and a stack's `types { use ... }`), its
#      shared state block (a key per stack, a per-stack override, a stack's own
#      block winning; found by single-stack commands from the stack file, with
#      --backend-config, DAM_STATE_S3_*, snapshots and the lock test), and named
#      cost phases in one approved file (cost.phase, --phase, the old separate files)
#
# Usage: scripts/smoke_project.sh [path/to/dam]   (needs python3 and curl)
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
DAM="$(realpath "${1:-$ROOT/build/dam}")"
TMP="$(mktemp -d /tmp/dam-project.XXXXXX)"
PIDS=()
P_PROV=19761
P_S3=19762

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

# expect_rc RC PATTERN CMD...: CMD must exit RC and print PATTERN (ERE).
expect_rc() {
  local want="$1" pat="$2"
  shift 2
  local out rc=0
  out="$("$@" 2>&1)" || rc=$?
  [[ $rc -eq $want ]] || { echo "$out" >&2; fail "exit $rc (want $want) from: $*"; }
  grep -E -- "$pat" >/dev/null <<<"$out" || { echo "$out" >&2; fail "output lacks /$pat/: $*"; }
}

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
wait_port "$P_PROV"
wait_port "$P_S3"
S3EP="http://127.0.0.1:$P_S3"

W="$TMP/lab"
mkdir -p "$W/stacks" "$W/policy" "$W/config"
state() {
  # $1: the stack's key in the bucket and its local copy
  cat <<EOF
state {
  driver = s3
  path = ".dam/$1.db"
  bucket = st
  key = "proj/$1.db"
  region = us-east-1
  endpoint = "$S3EP"
  access_key = "\${secret.state_ak}"
  secret_key = "\${secret.state_sk}"
  encryption_key = "\${secret.state_enc}"
}
providers = [
  { kind = http, name = cloud, endpoint = "http://127.0.0.1:$P_PROV" }
]
EOF
}
cat >"$W/stacks/net.dcf" <<EOF
name = proj-net
$(state net)
inputs {
  size = small
  tier = bronze
  db_password { default = "pw-pr0ject-s3cret", sensitive = true }
}
resources {
  netvm { kind = cloud.vm, size = "\${input.size}", tier = "\${input.tier}" }
  offvm { kind = cloud.vm, when = false, size = small }
}
outputs {
  net_id = "\${ref.netvm.id}"
  tier = "\${input.tier}"
  region = tor1
  db_pw = "\${input.db_password}"
  off_id = "\${ref.offvm.id}"
}
EOF
# app reads net's outputs: as a prop, and as an input's default (which keeps
# the input's validation and can still be set by hand).
cat >"$W/stacks/app.dcf" <<EOF
name = proj-app
$(state app)
inputs {
  size = small
  region {
    default = "\${stack.net.region}"
    validation { condition { in = [tor1, nyc3] }, message = "region must be tor1 or nyc3" }
  }
}
resources {
  appvm {
    kind = cloud.vm
    size = "\${input.size}"
    upstream = "\${stack.net.net_id}"
    tier = "\${stack.net.tier}"
    region = "\${input.region}"
  }
}
outputs {
  app_id = "\${ref.appvm.id}"
}
EOF
cat >"$W/stacks/extra.dcf" <<EOF
name = proj-extra
$(state extra)
inputs {
  extra_on { type = bool, default = false }
}
resources {
  big { kind = cloud.vm, size = large }
}
EOF
cat >"$W/policy/guard.dcf" <<'EOF'
rules {
  "no-huge" {
    kinds = ["cloud.vm"]
    forbid { size = huge }
    message = "no huge VMs"
  }
  "keep-net" {
    kinds = ["cloud.vm"]
    stacks = ["proj-net"]
    changes { forbid = ["destroy"] }
    message = "the network is not torn down without a reviewed change"
  }
}
teardown_stacks = []
EOF
cat >"$W/policy/prices.dcf" <<'EOF'
currency = USD
prices {
  "cloud.vm" { by = size, table { small = 5.00, large = 20.00, huge = 30.00 } }
}
EOF
cat >"$W/policy/approved.dcf" <<'EOF'
ceiling = 15.00
clouds { cloud { approved = 12.00 } }
EOF
cat >"$W/policy/big.dcf" <<'EOF'
ceiling = 50.00
clouds { cloud { approved = 50.00 } }
EOF
cat >"$W/config/site.vars.dcf" <<'EOF'
tier = silver
db_password = "pw-s1te-s3cret"
EOF
# app is declared first: the order comes from what it reads, not the file.
cat >"$W/project.dcf" <<'EOF'
//@schema $dam/project
name = lab
vars_files = [config/site.vars.dcf]
policy = [policy/guard.dcf]
cost { prices = policy/prices.dcf, approved = policy/approved.dcf, max_ceiling = 60 }
stacks {
  app { path = stacks/app.dcf }
  net {
    path = stacks/net.dcf
    mock_outputs { net_id = mock-net, tier = mock, region = tor1 }
  }
  extra { path = stacks/extra.dcf, after = [app], enabled = "${var.extra_on}" }
}
EOF

SECRETS='pw-pr0ject-s3cret|pw-s1te-s3cret|AK-PROJ-TRUSTED|sk-proj-s3cret|enc-proj-s3cret'
lab() { (cd "$W" && env DAM_SECRET_STATE_AK=AK-PROJ-TRUSTED DAM_SECRET_STATE_SK=sk-proj-s3cret DAM_SECRET_STATE_ENC=enc-proj-s3cret "$DAM" "$@"); }
prov_log() { curl -sS "http://127.0.0.1:$P_PROV/_log"; }

echo "==> 1. validate and graph: order from references and after; cycles and typos"
expect_ok "valid: project 'lab' \(3 stack\(s\); order: net, app, extra \(disabled\)\)" lab project validate
expect_ok "after net: reads (net_id, tier, region|region, net_id, tier|.*region.*)" lab project graph
expect_ok '"net" -> "app"' lab project graph --dot
sed 's/^  app { path = stacks\/app.dcf }/  app { path = stacks\/app.dcf }\n  loop { path = stacks\/net.dcf, after = [extra] }/; s/after = \[app\]/after = [app, loop]/' "$W/project.dcf" >"$W/cycle.dcf"
sed -i 's/^name = proj-net$/name = proj-net/' "$W/cycle.dcf"
cp "$W/stacks/net.dcf" "$W/stacks/loop.dcf"
sed -i 's/^name = proj-net$/name = proj-loop/; s/path = stacks\/net.dcf, after = \[extra\]/path = stacks\/loop.dcf, after = [extra]/' "$W/cycle.dcf" "$W/stacks/loop.dcf"
expect_fail "depend on each other in a cycle: loop \(after extra\), extra \(after loop\)" lab project validate --project cycle.dcf
sed 's/stack.net.net_id/stack.nett.net_id/' "$W/stacks/app.dcf" >"$W/stacks/app-typo.dcf"
sed 's#stacks/app.dcf#stacks/app-typo.dcf#' "$W/project.dcf" >"$W/typo1.dcf"
expect_fail "stack 'app' \(stacks/app-typo.dcf\) reads \\$\{stack.nett.net_id\}, but the project has no stack 'nett' \(its stacks: app, net, extra\)" lab project validate --project typo1.dcf
sed 's/stack.net.net_id/stack.net.netid/' "$W/stacks/app.dcf" >"$W/stacks/app-typo.dcf"
expect_fail "declares no output 'netid'" lab project validate --project typo1.dcf
sed 's/after = \[app\]/afterr = [app]/' "$W/project.dcf" >"$W/typo2.dcf"
expect_fail "stacks.extra: unknown field 'afterr'" lab project validate --project typo2.dcf
expect_fail "cannot read project file 'nope.dcf'" lab project validate --project nope.dcf
expect_fail "project 'lab' has no stack 'web' \(its stacks: app, net, extra\)" lab project plan web
expect_fail "no stack of the project declares input 'colour'" lab project validate --var colour=red

echo "==> 2. policy and cost from mock_outputs; the cost gate, max_ceiling, scoped --var"
expect_ok "==> app: policy check" lab project policy
expect_rc 3 "no huge VMs" lab project policy --var app:size=huge
expect_ok "==> cost gate: net, app \(not priced, disabled: extra\)" lab project cost
expect_ok "total: .*10.00" lab project cost
expect_fail "cloud" lab project cost --var extra_on=true
expect_ok "hard ceiling 60" lab project cost --approved policy/big.dcf --var extra_on=true
expect_fail "the approved ceiling 50.00 is above the hard ceiling 40.00" lab project cost --approved policy/big.dcf --max-ceiling 40
expect_ok "cost gate PASSED" lab project cost --approved policy/big.dcf --max-ceiling 1000
sed 's/max_ceiling = 60/max_ceiling = 45/' "$W/project.dcf" >"$W/low.dcf"
expect_fail "above the hard ceiling 45.00" lab project cost --project low.dcf --approved policy/big.dcf --max-ceiling 1000
expect_fail "above the hard ceiling 45.00" lab project cost --project low.dcf --approved policy/big.dcf
expect_ok "==> cost gate: app" lab project cost app
expect_fail "--max-ceiling limits an approved ceiling" "$DAM" cost "$W/stacks/extra.dcf" --prices "$W/policy/prices.dcf" --max-ceiling 10
expect_fail "above the hard ceiling 25.00 \(--max-ceiling\)" "$DAM" cost "$W/stacks/extra.dcf" --prices "$W/policy/prices.dcf" --ceiling 30 --max-ceiling 25
# A reference with no mock is an error where it is needed, naming the fix.
sed 's/mock_outputs { net_id = mock-net, tier = mock, region = tor1 }/mock_outputs { tier = mock, region = tor1 }/' "$W/project.dcf" >"$W/nomock.dcf"
expect_fail "stacks.net.mock_outputs has no 'net_id'; add it, or pass --var stack.net.net_id=VALUE" lab project cost --project nomock.dcf

echo "==> 3. never-applied upstream fails with the reason; apply runs in order"
expect_fail "\\$\{stack.net.(net_id|tier|region)\} has no value: stack 'net' has no state yet \(s3://st/proj/net.db\); apply it first" lab project plan app
expect_fail "the cost gate failed; nothing was applied" lab project apply --var extra_on=true
out="$(lab project apply 2>&1)" || { echo "$out" >&2; fail "project apply failed"; }
grep -E '^==> net: applied$' <<<"$out" >/dev/null && grep -E '^==> app: applied$' <<<"$out" >/dev/null || { echo "$out" >&2; fail "apply summary"; }
grep -E '^==> extra: skipped \(disabled: extra_on is false\)$' <<<"$out" >/dev/null || { echo "$out" >&2; fail "extra should be skipped"; }
[[ "$(grep -n '==> net: apply' <<<"$out" | cut -d: -f1)" -lt "$(grep -n '==> app: apply' <<<"$out" | cut -d: -f1)" ]] || fail "net must apply before app"
net_id="$(lab project output net 2>/dev/null | sed -n 's/^net_id = "\{0,1\}\([^"]*\)"\{0,1\}$/\1/p')"
[[ -n "$net_id" ]] || fail "project output shows no net_id"
prov_log | python3 -c '
import json,sys
want=sys.argv[1]
app=[e for e in json.load(sys.stdin) if e["op"]=="create" and "upstream" in e["props"]]
assert app and app[0]["props"]["upstream"]==want and app[0]["props"]["tier"]=="silver" and app[0]["props"]["region"]=="tor1", app
' "$net_id" || fail "app did not get net's outputs from its state"
if prov_log | grep -E 'mock-net'; then fail "an apply used a mock output"; fi

echo "==> 4. plan per stack; upstream changes; sensitive and absent outputs"
expect_ok "==> net: no changes" lab project plan
expect_ok "==> app: no changes" lab project plan
expect_rc 2 "==> net: changes" lab project plan --var net:size=large --approved policy/big.dcf --detailed-exitcode
expect_fail "the cost gate failed; nothing was planned" lab project plan --var net:size=large
expect_rc 3 "==> app: DENIED by policy" lab project plan --var app:size=huge --approved policy/big.dcf
cat >"$W/stacks/peek.dcf" <<EOF
name = proj-peek
$(state peek)
inputs {
  pw { default = "\${stack.net.db_pw}", sensitive = true }
}
resources {
  p { kind = cloud.vm, pw = "\${input.pw}", gone = "\${stack.net.off_id}" }
}
EOF
cat >"$W/peek.dcf" <<'EOF'
name = peek
stacks {
  net { path = stacks/net.dcf }
  peek { path = stacks/peek.dcf }
}
EOF
expect_fail "output 'db_pw' of stack 'net' is sensitive, and a stack reference never carries a sensitive value" lab project plan peek --project peek.dcf --vars-file config/site.vars.dcf
expect_fail "output 'off_id' of stack 'net' is absent" lab project plan peek --project peek.dcf --var peek:pw=x

echo "==> 5. saved plans apply while their upstream outputs hold"
expect_ok "saved verified plan -> plans/app.plan.json" lab project plan app --out plans
expect_ok "==> app: applied" lab project apply app --plans plans
expect_ok "saved verified plan -> plans/app.plan.json" lab project plan app --var app:size=large --approved policy/big.dcf --out plans
expect_ok "==> net: applied" lab project apply net --var tier=gold
expect_fail "read \\$\{stack.net.tier\} = silver, and it is gold now \(stack 'net' was applied since\); plan again" lab project apply app --plans plans
expect_fail "saved plans already record their --var" lab project apply app --plans plans --var tier=x
expect_ok "==> app: applied" lab project apply
expect_ok "==> app: no changes" lab project plan

echo "==> 6. redacted snapshots; snapshot plans with no credentials"
expect_ok "wrote 2 snapshot\(s\) and the redacted vars" lab project state pull --redact --out snaps
expect_ok "==> extra: skipped" lab project state pull --redact --out snaps
for f in "$W"/snaps/*; do
  if grep -a -E "$SECRETS" "$f"; then fail "a secret value is in $f"; fi
done
grep -q '^db_password = "<redacted>"' "$W/snaps/vars.dcf" || { cat "$W/snaps/vars.dcf" >&2; fail "db_password is not redacted in vars.dcf"; }
grep -q '^tier = silver' "$W/snaps/vars.dcf" || fail "vars.dcf lacks tier"
[[ -f "$W/snaps/net.snapshot.json" && -f "$W/snaps/app.snapshot.json" && ! -e "$W/snaps/extra.snapshot.json" ]] || fail "snapshot files"
# The pull request job: a fresh checkout and the snapshots; nothing else.
PR="$TMP/pr"
mkdir -p "$PR/home"
cp -r "$W/stacks" "$W/policy" "$W/project.dcf" "$W/snaps" "$PR/"
pr() { (cd "$PR" && env -i PATH="$PATH" HOME="$PR/home" DIAL_ADDR="$S3EP" DIAL_TOKEN=pr-token "$DAM" "$@"); }
s3_before="$(curl -sS "$S3EP/_count")"
gets_before="$(curl -sS "http://127.0.0.1:$P_PROV/_gets")"
ops_before="$(prov_log | python3 -c 'import json,sys; print(len(json.load(sys.stdin)))')"
out="$(pr project plan --state-dir snaps 2>&1)" || { echo "$out" >&2; fail "snapshot plan failed"; }
for want in '^==> net: no changes$' '^==> app: no changes$' '^==> extra: skipped \(disabled: extra_on is false\)$' "Snapshot plan: against a redacted state snapshot \(stack 'proj-app'"; do
  grep -E "$want" <<<"$out" >/dev/null || { echo "$out" >&2; fail "snapshot plan lacks /$want/"; }
done
if grep -a -E "$SECRETS" <<<"$out"; then fail "a secret value is in the snapshot plan output"; fi
sed -i 's/^    tier = "\${stack.net.tier}"$/    tier = "\${stack.net.tier}-2"/' "$PR/stacks/app.dcf"
expect_rc 2 "==> app: changes" pr project plan --state-dir snaps --detailed-exitcode
expect_ok "~ tier: silver -> silver-2" pr project plan --state-dir snaps
expect_rc 3 "==> app: DENIED by policy" pr project plan --state-dir snaps --var app:size=huge --approved policy/big.dcf
expect_fail "--state-dir plans from redacted snapshots without the state backend or providers; --backend-config" pr project plan --state-dir snaps --backend-config bucket=x
mkdir -p "$PR/half" && cp "$PR/snaps/app.snapshot.json" "$PR/snaps/vars.dcf" "$PR/half/"
expect_ok "==> app: skipped \(no snapshot of net, whose outputs it reads\)" pr project plan --state-dir half
expect_fail "--state-dir is for dam project plan" pr project apply --state-dir snaps
[[ "$(curl -sS "$S3EP/_count")" == "$s3_before" ]] || fail "a snapshot plan reached S3 or dial"
[[ "$(curl -sS "http://127.0.0.1:$P_PROV/_gets")" == "$gets_before" ]] || fail "a snapshot plan contacted the provider"
[[ "$(prov_log | python3 -c 'import json,sys; print(len(json.load(sys.stdin)))')" == "$ops_before" ]] || fail "a snapshot plan called the provider"
[[ ! -e "$PR/.dam" ]] || fail "a snapshot plan created local state"

echo "==> 7. output --dcf as a vars file; the S3 lock test"
lab project output --dcf >"$W/refs.dcf" 2>/dev/null || fail "project output --dcf"
grep -q "^stack.net.tier = silver" "$W/refs.dcf" || { cat "$W/refs.dcf" >&2; fail "refs.dcf lacks net's tier"; }
grep -q "^// stack.net.db_pw: sensitive (not shown)" "$W/refs.dcf" || fail "a sensitive output must not be shown"
grep -q "^// stack.net.off_id: absent" "$W/refs.dcf" || fail "the absent output must be a comment"
expect_ok "0 create, 0 update, 0 drift, 0 destroy, 1 unchanged" lab plan stacks/app.dcf --vars-file refs.dcf
expect_fail "\\$\{stack.net.region\} has no value: run the stack in its project" lab plan stacks/app.dcf
expect_ok "lock test PASSED" lab project state lock-test

echo "==> 8. destroy: reverse order, dependents first, policy change rules"
expect_fail "stack 'app' depends on 'net' and still has resources; destroy it first" lab project destroy net
out="$(lab project destroy 2>&1)" && { echo "$out" >&2; fail "the keep-net rule should deny the destroy of net"; }
grep -E '^==> app: destroyed$' <<<"$out" >/dev/null && grep -E "^==> net: DENIED by policy \(exit 3\), nothing destroyed$" <<<"$out" >/dev/null || { echo "$out" >&2; fail "destroy summary"; }
grep -q 'keep-net' <<<"$out" || { echo "$out" >&2; fail "the denial does not name the rule"; }
sed -i 's/^teardown_stacks = \[\]/teardown_stacks = ["proj-net"]/' "$W/policy/guard.dcf"
expect_ok "==> net: destroyed" lab project destroy
prov_log | python3 -c '
import json,sys
d=[e["address"] for e in json.load(sys.stdin) if e["op"]=="delete"]
assert d.index("appvm") < d.index("netvm"), d
' || fail "app must be destroyed before net"
if lab project output 2>&1 | grep -E '^(net_id|app_id) = '; then fail "outputs left after destroy"; fi

echo "==> 9. project types, the project's state block, cost phases"
W2="$TMP/shared"
mkdir -p "$W2/.git" "$W2/stacks/net" "$W2/stacks/app" "$W2/stacks/own" "$W2/stacks/lib" "$W2/policy/phases"
cat >"$W2/project.dcf" <<EOF
//@schema \$dam/project
name = shared
types {
  vm_size {
    description = "a VM size"
    validation { condition { in = [small, large] }, message = "must be small or large" }
  }
}
// key and path default to shared/<stack key>.db and .dam/<stack key>.db.
state {
  driver = s3
  bucket = st
  region = us-east-1
  endpoint = "$S3EP"
  access_key = "\${secret.state_ak}"
  secret_key = "\${secret.state_sk}"
  encryption_key = "\${secret.state_enc}"
}
cost { prices = policy/prices.dcf, approved = policy/approved.dcf, phase = small }
stacks {
  net { path = stacks/net/stack.dcf, mock_outputs { net_id = mock-net } }
  app { path = stacks/app/stack.dcf, state { key = "shared/app-custom.db", path = ".dam/app-custom.db" } }
  own { path = stacks/own/stack.dcf }
}
EOF
sed 's/, phase = small//' "$W2/project.dcf" >"$W2/nophase.dcf"
cat >"$W2/stacks/lib/types.dcf" <<'EOF'
tier {
  type = string
  validation { condition { regex = "[a-z]+" }, message = "must be lowercase letters" }
}
EOF
providers="providers = [ { kind = http, name = cloud, endpoint = \"http://127.0.0.1:$P_PROV\" } ]"
cat >"$W2/stacks/net/stack.dcf" <<EOF
name = shared-net
$providers
types { use ../lib/types.dcf }
inputs {
  size { type = vm_size, default = small }
  tier { type = tier, default = bronze, validation { condition { not { in = [gold] } }, message = "gold is not for the network" } }
}
resources {
  netvm { kind = cloud.vm, size = "\${input.size}", tier = "\${input.tier}" }
}
outputs { net_id = "\${ref.netvm.id}" }
EOF
cat >"$W2/stacks/app/stack.dcf" <<EOF
name = shared-app
$providers
inputs { size { type = vm_size, default = small, description = "the app VM's size" } }
resources {
  appvm { kind = cloud.vm, size = "\${input.size}", upstream = "\${stack.net.net_id}" }
}
EOF
cat >"$W2/stacks/own/stack.dcf" <<EOF
name = shared-own
state { path = ".dam/own-local.db" }
$providers
resources {
  ownvm { kind = cloud.vm, size = small }
}
EOF
cp "$W/policy/prices.dcf" "$W2/policy/prices.dcf"
cat >"$W2/policy/approved.dcf" <<'EOF'
// The top level is too low on purpose: the project picks a phase.
ceiling = 5.00
clouds { cloud = 5.00 }
phases {
  small { ceiling = 16.00, reason = "three small VMs", clouds { cloud = 15.00 } }
  big { ceiling = 60.00, clouds { cloud = 60.00 } }
}
EOF
cat >"$W2/policy/phases/big.dcf" <<'EOF'
ceiling = 60.00
clouds { cloud = 60.00 }
EOF
STATE_ENV=(DAM_SECRET_STATE_AK=AK-PROJ-TRUSTED DAM_SECRET_STATE_SK=sk-proj-s3cret DAM_SECRET_STATE_ENC=enc-proj-s3cret)
lab2() { (cd "$W2" && env "${STATE_ENV[@]}" "$DAM" "$@"); }
# From another directory, with the stack file's absolute path.
away() { (cd "$TMP" && env "${STATE_ENV[@]}" "$@"); }

# Named types: the project's, and the stack's shared file; validations add up.
expect_ok "valid: project 'shared' \(3 stack\(s\)" lab2 project validate
expect_fail "input 'size': must be small or large" lab2 project validate --var net:size=medium
expect_fail "input 'tier': must be lowercase letters" lab2 project validate --var tier=Bronze
expect_fail "input 'tier': gold is not for the network" lab2 project validate --var tier=gold
sed 's/type = vm_size, default = small, description/type = vm_sise, default = small, description/' "$W2/stacks/app/stack.dcf" >"$W2/stacks/app/typo.dcf"
sed 's#stacks/app/stack.dcf#stacks/app/typo.dcf#' "$W2/project.dcf" >"$W2/typo.dcf"
expect_fail "input 'size': unknown type 'vm_sise' \(built-in types: .*; named types: vm_size\)" lab2 validate stacks/app/typo.dcf --project typo.dcf
expect_fail "input 'size': unknown type 'vm_sise'" lab2 project validate --project typo.dcf
expect_fail "lists no stack at" lab2 validate stacks/net/stack.dcf --project "$W/project.dcf"

# Cost phases: cost.phase, --phase, a missing phase, the old separate file.
expect_ok "cost gate PASSED \(approved phase small\)" lab2 project cost
expect_fail "planned total 15.00 USD is above the ceiling 5.00" lab2 project cost --project nophase.dcf
expect_fail "above the approved total 15.00" lab2 project cost --var net:size=large
expect_ok "cost gate PASSED \(approved phase big\)" lab2 project cost --var net:size=large --phase big
expect_fail "has no phase 'huge' \(its phases: small, big\)" lab2 project cost --phase huge
expect_ok "^cost gate PASSED$" lab2 project cost --var net:size=large --approved policy/phases/big.dcf
expect_ok "cost gate PASSED \(approved phase small\)" lab2 cost stacks/own/stack.dcf --prices policy/prices.dcf --approved policy/approved.dcf --phase small
expect_fail "--phase NAME picks a phase of the --approved file" lab2 cost stacks/own/stack.dcf --prices policy/prices.dcf --ceiling 30 --phase small
expect_ok '"phase":"small"' lab2 project cost --json

# The shared state block: a key per stack, a per-stack override, the stack's own block.
expect_ok "==> app: applied" lab2 project apply
keys="$(curl -sS "$S3EP/_keys")"
for k in shared/net.db shared/app-custom.db; do
  grep -q "$k" <<<"$keys" || fail "no state object $k in S3: $keys"
done
if grep -q 'own' <<<"$keys"; then fail "the stack with its own state block wrote to S3: $keys"; fi
[[ -f "$W2/.dam/own-local.db" && -f "$W2/.dam/net.db" && -f "$W2/.dam/app-custom.db" ]] || { ls -la "$W2/.dam" >&2; fail "local state files"; }
expect_ok "==> net: no changes" lab2 project plan

# Alone, a stack finds its project and plans against the project's remote state.
lab2 project output --dcf >"$W2/refs.dcf" 2>/dev/null || fail "project output --dcf"
expect_ok "it uses the one of project 'shared' \(project.dcf, stack 'net'\): s3://st/shared/net.db" lab2 plan stacks/net/stack.dcf
expect_ok "0 create, 0 update, 0 drift, 0 destroy, 1 unchanged" lab2 plan stacks/net/stack.dcf
expect_ok "0 create, 0 update, 0 drift, 0 destroy, 1 unchanged" lab2 plan stacks/app/stack.dcf --vars-file refs.dcf
expect_ok "0 create, 0 update, 0 drift, 0 destroy, 1 unchanged" away "$DAM" plan "$W2/stacks/net/stack.dcf" --state "$W2/.dam/net.db" --backend-config bucket=st
expect_ok "s3://st/shared/elsewhere.db" away env DAM_STATE_S3_KEY=shared/elsewhere.db "$DAM" plan "$W2/stacks/net/stack.dcf" --state "$W2/.dam/elsewhere.db"
expect_ok "1 create" lab2 plan stacks/net/stack.dcf --backend-config key=shared/other.db --state .dam/other.db
expect_ok "lock test PASSED" lab2 state lock-test stacks/net/stack.dcf --backend-config bucket=st
expect_ok "lock test PASSED" lab2 project state lock-test
expect_ok "wrote [0-9]+ snapshot\(s\)" lab2 project state pull --redact --out snaps
expect_ok "==> app: no changes" lab2 project plan --state-dir snaps
expect_ok "0 create, 0 update, 0 drift, 0 destroy, 1 unchanged" lab2 plan stacks/net/stack.dcf --state-file snaps/net.snapshot.json
# A project file that does not parse stops a single-stack command: it may hold the state.
cp "$W2/project.dcf" "$W2/project.dcf.ok"
echo "stacks {" >>"$W2/project.dcf"
expect_fail "the project file above stack 'stacks/net/stack.dcf'" lab2 plan stacks/net/stack.dcf
mv "$W2/project.dcf.ok" "$W2/project.dcf"
expect_ok "==> net: destroyed" lab2 project destroy

echo "project smoke: all checks passed"
