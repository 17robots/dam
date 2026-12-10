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
#   6. redacted snapshots, of one stack (`state pull --redact`, `plan --state-file`)
#      and of the project (`project state pull --redact`, redacted vars,
#      `project plan --state-dir`): no secret in them; plans from them with no
#      credentials, S3, dial or provider access (no diff when unchanged, the right
#      diff for a change, upstream outputs through `output --state-file` and
#      `${stack.*}`); apply/push refuse them, and a snapshot is checked
#   7. `output --dcf` is a vars file for single-stack commands; the S3 lock test
#   8. destroy runs in reverse order, refuses to strand a dependent stack, and the
#      policy's change rules can deny it
#   9. a project's named input types (and a stack's `types { use ... }`), its
#      shared state block (a key per stack, a per-stack override, a stack's own
#      block winning; found by single-stack commands from the stack file, with
#      --backend-config, DAM_STATE_S3_*, snapshots and the lock test), and named
#      cost phases in one approved file (cost.phase, --phase; an --approved file of its
#      own is read at its top level)
#
# Usage: scripts/smoke_project.sh [path/to/dam]   (needs python3 and curl)
set -euo pipefail

. "$(dirname "$0")/lib/common.sh"
smoke_init project "${1:-}"
start_mock P_PROV provider
start_mock P_S3 s3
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
{ grep -E '^==> net: applied$' <<<"$out" >/dev/null && grep -E '^==> app: applied$' <<<"$out" >/dev/null; } || { echo "$out" >&2; fail "apply summary"; }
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

echo "==> 6. redacted snapshots of a stack and of the project; plans with no credentials"
# One stack (up) and one that reads its outputs (down), outside the project. Their
# state keys are proj/up.db and proj/dn.db: section 9 checks that no key holds "own".
O="$TMP/one"
mkdir -p "$O"
cat >"$O/up.dcf" <<EOF
name = fixes-snap
$(state up)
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
cat >"$O/down.dcf" <<EOF
name = fixes-snap-down
$(state dn)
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
SNAP_SECRETS="$SECRETS|vm-tok3n-s3cret|literal-adm1n-s3cret|svc-tok3n-literal1|pw-s3cret-input|eph-s3cret-"
state_env() { env DAM_SECRET_STATE_AK=AK-PROJ-TRUSTED DAM_SECRET_STATE_SK=sk-proj-s3cret DAM_SECRET_STATE_ENC=enc-proj-s3cret "$@"; }
# The trusted job: state credentials, the state key and the stacks' secrets.
one() { (cd "$O" && state_env DAM_SECRET_VM_TOKEN=vm-tok3n-s3cret "$DAM" "$@"); }
one apply up.dcf >/dev/null || fail "trusted apply of up.dcf failed"
one output --dcf --stack fixes-snap --state .dam/up.db >"$O/up-real.dcf"
one apply down.dcf --vars-file up-real.dcf >/dev/null || fail "trusted apply of down.dcf failed"
(cd "$O" && expect_ok 'wrote redacted snapshot of s3://st/proj/up.db .*serial 1.* -> up.snap.json' state_env "$DAM" state pull up.dcf --redact --out up.snap.json)
one state pull down.dcf --redact --out - >"$O/down.snap.json" 2>/dev/null || fail "pull --redact --out - failed"
if curl -s -f -o /dev/null "$S3EP/_has/st/proj/up.db.lock"; then fail "state pull --redact left the lock behind"; fi
grep -q '"credential":true' "$O/up.snap.json" || fail "the snapshot did not record the provider's credential props"
expect_fail 'redacted state snapshot.*can.t be pushed' one state push up.dcf up.snap.json
expect_fail '--redact needs --out' one state pull up.dcf --redact
expect_ok "wrote 2 snapshot\(s\) and the redacted vars" lab project state pull --redact --out snaps
expect_ok "==> extra: skipped" lab project state pull --redact --out snaps
for f in "$O/up.snap.json" "$O/down.snap.json" "$W"/snaps/*; do
  if grep -a -E "$SNAP_SECRETS" "$f"; then fail "a secret value is in $f"; fi
done
for f in "$O/up.snap.json" "$O/down.snap.json"; do
  grep -q '<redacted>' "$f" || fail "$f redacts nothing"
done
grep -q '^db_password = "<redacted>"' "$W/snaps/vars.dcf" || { cat "$W/snaps/vars.dcf" >&2; fail "db_password is not redacted in vars.dcf"; }
grep -q '^tier = silver' "$W/snaps/vars.dcf" || fail "vars.dcf lacks tier"
[[ -f "$W/snaps/net.snapshot.json" && -f "$W/snaps/app.snapshot.json" && ! -e "$W/snaps/extra.snapshot.json" ]] || fail "snapshot files"

# The pull request job: a fresh checkout and the snapshots; no credentials, state or secrets.
# DIAL_ADDR points at the mock S3, so a dial lookup would show in its count.
# The stacks outside the project get a checkout of their own (no project.dcf above them).
PR="$TMP/pr"
PR1="$TMP/pr-one"
mkdir -p "$PR/home" "$PR1"
cp -r "$W/stacks" "$W/policy" "$W/project.dcf" "$W/snaps" "$PR/"
cp "$O/up.dcf" "$O/down.dcf" "$O/up.snap.json" "$O/down.snap.json" "$PR1/"
untrusted() { (cd "$1" && env -i PATH="$PATH" HOME="$PR/home" DIAL_ADDR="$S3EP" DIAL_TOKEN=pr-token "$DAM" "${@:2}"); }
pr() { untrusted "$PR" "$@"; }
pr1() { untrusted "$PR1" "$@"; }
prov_ops() { prov_log | python3 -c 'import json,sys; print(len(json.load(sys.stdin)))'; }
s3_before="$(curl -sS "$S3EP/_count")"
gets_before="$(curl -sS "http://127.0.0.1:$P_PROV/_gets")"
ops_before="$(prov_ops)"

# One stack: plan --state-file.
out="$(pr1 plan up.dcf --state-file up.snap.json --refresh=false 2>&1)" || { echo "$out" >&2; fail "snapshot plan failed"; }
grep -E "Snapshot plan: against a redacted state snapshot \(stack 'fixes-snap', workspace 'default', serial 1, taken " <<<"$out" >/dev/null || { echo "$out" >&2; fail "the plan does not say it is a snapshot plan from serial 1"; }
grep -E 'Plan: 0 create, 0 update, 0 drift, 0 destroy, 5 unchanged' <<<"$out" >/dev/null || { echo "$out" >&2; fail "an unchanged stack shows a diff against its snapshot"; }
grep -E 'snapshot plan from serial 1 .*Plan in a trusted job before applying' <<<"$out" >/dev/null || fail "the snapshot note is missing"
rc=0
pr1 plan up.dcf --state-file up.snap.json --detailed-exitcode >/dev/null 2>&1 || rc=$?
[[ $rc -eq 0 ]] || fail "--detailed-exitcode on an unchanged snapshot plan: exit $rc, want 0"
# A config change shows as its diff; a changed literal the snapshot redacted shows through the props hash.
sed '0,/^    size = small$/s//    size = large/' "$PR1/up.dcf" >"$PR1/up-big.dcf"
out="$(pr1 plan up-big.dcf --state-file up.snap.json 2>&1)" || { echo "$out" >&2; fail "snapshot plan of a changed stack failed"; }
{ grep -E '~ vm: update cloud.vm' <<<"$out" >/dev/null && grep -E '~ size: small -> large' <<<"$out" >/dev/null; } || { echo "$out" >&2; fail "the size change is not shown"; }
grep -E 'Plan: 0 create, 1 update, 0 drift, 0 destroy, 4 unchanged' <<<"$out" >/dev/null || { echo "$out" >&2; fail "snapshot plan of one change"; }
if grep -a -E "$SNAP_SECRETS" <<<"$out"; then fail "a secret value is in the snapshot plan output"; fi
sed 's/svc-tok3n-literal1/svc-tok3n-rotated2/' "$PR1/up.dcf" >"$PR1/up-rot.dcf"
expect_ok '~ api_token: <redacted> -> \(changed; the snapshot redacts the old value\)' pr1 plan up-rot.dcf --state-file up.snap.json
# A saved snapshot plan is for review only.
expect_ok 'saved snapshot plan -> plan.json' pr1 plan up-big.dcf --state-file up.snap.json --out plan.json
grep -q '"format":"dam-plan/v2+snapshot"' "$PR1/plan.json" || fail "the saved plan is not marked as a snapshot plan"
expect_ok '"update":1,.*"refreshed":false,"snapshot":true,"snapshot_serial":1' pr1 plan up-big.dcf --state-file up.snap.json --json
# Cross-stack: the upstream snapshot's outputs feed the downstream plan.
pr1 output --dcf --stack fixes-snap --state-file up.snap.json >"$PR1/up-out.dcf" 2>/dev/null || fail "dam output --state-file failed"
grep -q '^api_token = "<redacted>"' "$PR1/up-out.dcf" || { cat "$PR1/up-out.dcf" >&2; fail "the snapshot's api_token output is not redacted"; }
grep -q '^vm_id = ' "$PR1/up-out.dcf" || fail "the snapshot's vm_id output is missing"
expect_ok 'Plan: 0 create, 0 update, 0 drift, 0 destroy, 1 unchanged' pr1 plan down.dcf --state-file down.snap.json --vars-file up-out.dcf
# Apply refuses a snapshot plan, a snapshot, and --state-file.
expect_fail 'made with --state-file, against a redacted state snapshot \(serial 1\), and can.t be applied' pr1 apply plan.json
expect_fail 'is a redacted state snapshot .* can.t be applied' pr1 apply up.snap.json
expect_fail '--state-file .* is only for `dam plan` and `dam output`' pr1 apply up.dcf --state-file up.snap.json
expect_fail '--state-file .* is only for' pr1 destroy up.dcf --state-file up.snap.json
# A snapshot is checked: the right stack, an intact digest, no live refresh, no backend.
expect_fail "was pulled for stack 'fixes-snap', not 'fixes-snap-down'" pr1 plan down.dcf --state-file up.snap.json --vars-file up-out.dcf
sed 's/"serial":1/"serial":2/' "$PR1/up.snap.json" >"$PR1/tampered.json"
expect_fail 'digest mismatch' pr1 plan up.dcf --state-file tampered.json
expect_fail 'can.t be combined with --refresh=true' pr1 plan up.dcf --state-file up.snap.json --refresh=true
expect_fail '--state-file plans without the state backend; --backend-config does not apply' pr1 plan up.dcf --state-file up.snap.json --backend-config bucket=st

# The project: project plan --state-dir, upstream outputs through ${stack.*}.
out="$(pr project plan --state-dir snaps 2>&1)" || { echo "$out" >&2; fail "project snapshot plan failed"; }
for want in '^==> net: no changes$' '^==> app: no changes$' '^==> extra: skipped \(disabled: extra_on is false\)$' "Snapshot plan: against a redacted state snapshot \(stack 'proj-app'"; do
  grep -E "$want" <<<"$out" >/dev/null || { echo "$out" >&2; fail "project snapshot plan lacks /$want/"; }
done
if grep -a -E "$SNAP_SECRETS" <<<"$out"; then fail "a secret value is in the project snapshot plan output"; fi
sed -i 's/^    tier = "\${stack.net.tier}"$/    tier = "\${stack.net.tier}-2"/' "$PR/stacks/app.dcf"
expect_rc 2 "==> app: changes" pr project plan --state-dir snaps --detailed-exitcode
expect_ok "~ tier: silver -> silver-2" pr project plan --state-dir snaps
expect_rc 3 "==> app: DENIED by policy" pr project plan --state-dir snaps --var app:size=huge --approved policy/big.dcf
expect_fail "--state-dir plans from redacted snapshots without the state backend or providers; --backend-config" pr project plan --state-dir snaps --backend-config bucket=x
mkdir -p "$PR/half" && cp "$PR/snaps/app.snapshot.json" "$PR/snaps/vars.dcf" "$PR/half/"
expect_ok "==> app: skipped \(no snapshot of net, whose outputs it reads\)" pr project plan --state-dir half
expect_fail "--state-dir is for dam project plan" pr project apply --state-dir snaps

# Nothing outside the process was contacted: no S3 (state or dial), no provider, no local state.
[[ "$(curl -sS "$S3EP/_count")" == "$s3_before" ]] || fail "a snapshot plan reached S3 or dial ($s3_before -> $(curl -sS "$S3EP/_count") requests)"
[[ "$(curl -sS "http://127.0.0.1:$P_PROV/_gets")" == "$gets_before" ]] || fail "a snapshot plan contacted the provider (/info or /health)"
[[ "$(prov_ops)" == "$ops_before" ]] || fail "a snapshot plan called the provider"
[[ ! -e "$PR/.dam" && ! -e "$PR1/.dam" ]] || fail "a snapshot plan created local state"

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
{ grep -E '^==> app: destroyed$' <<<"$out" >/dev/null && grep -E "^==> net: DENIED by policy \(exit 3\), nothing destroyed$" <<<"$out" >/dev/null; } || { echo "$out" >&2; fail "destroy summary"; }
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

# Cost phases: cost.phase, --phase, a missing phase; another --approved file is read at its top level.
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
