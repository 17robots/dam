#!/usr/bin/env bash
# End-to-end checks of the engine (plan, apply, refresh, destroy) against the mock
# HTTP provider in tests/mock_provider.py; the core unit tests cover the rest:
#
#   1. a failed provider read fails plan/apply (non-zero exit); refresh sends real props;
#      a declared credential (GET /info) can rotate without a planned change
#   2. malformed /create replies are rejected, nothing is recorded
#   3. create_before_destroy --replace whose old delete fails keeps a "deposed" record,
#      which later applies retry
#   4. orphans are deleted dependents-first (recorded edges, not address order)
#   5. unknown --target / --replace addresses are errors
#   6. saved plans: count, a data source and depends_on applied from the plan; a stale
#      plan is refused; --vars-file inputs are recorded, sensitive inputs sealed, and a
#      plan whose actions changed is refused
#   7. a `moved` block renames a resource in state with nothing destroyed or created
#   8. `dam import --generate` and state never show sensitive props
#   9. stacks sharing a state file keep their own outputs and rollbacks;
#      --target on an orphan destroys it
#  10. an ephemeral output (a one-time token) fed into another resource's props stays
#      out of state and plan output, and an in-place update of its producer that
#      returns no ephemeral outputs keeps it
#  11. nested references (`${ref.conn[${each.key}].token}`) validate, graph and apply,
#      with for_each over a map from `locals`
#  12. an output naming a `when = false` resource is absent in apply, `dam output`
#      and `dam output --dcf`; a stack reading that file gets its input default
#  13. list/map inputs and `validation` blocks in validate, plan, apply and cost
#  14. input validation `distance { from, min, wrap = day }` between HH:MM times and
#      numbers, naming both inputs and the distance
#  15. `dam plan --refresh=false` reads no provider and its saved plan can't be applied
#  16. a data source with `when = false` is not read; an output naming it is absent and
#      a resource that is on and names it is an error
#  17. `${ref.X.attr ?? fallback}`: the fallback while X (or a data source) is switched
#      off, the reference (edge, known after apply, sensitive) while it is on; typos and
#      malformed chains are still errors
#  18. list-valued tokens: a prop that is one `${...}` token takes a list input, a list
#      fallback (`?? []`) or a conditional (`${input.on ? [input.role] : []}`) as a typed
#      list; the conditional draws only the taken branch's edges; typed provider props
#      (door.connector roles) are schema-checked once the token resolves
#  19. preconditions, postconditions and checks: a precondition fails plan, one that
#      waits on a new resource fails apply, a postcondition keeps the object in state,
#      an output precondition records no outputs, checks only warn (and in --json)
#
# Usage: scripts/smoke_engine.sh [path/to/dam]   (needs python3 and curl)
set -euo pipefail
. "$(dirname "$0")/lib/common.sh"
smoke_init engine "${1:-}"
start_mock P_PROV provider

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
"$DAM" apply --yes "$TMP/s1.dcf" --var tok=r34l-t0ken --state "$ST1" >/dev/null
ctl "$P_PROV" '{"fail_read": true}'
expect_fail 'provider read failed.*503' "$DAM" plan "$TMP/s1.dcf" --var tok=r34l-t0ken --state "$ST1"
expect_fail 'provider read failed.*503' "$DAM" apply --yes "$TMP/s1.dcf" --var tok=r34l-t0ken --state "$ST1"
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
"$DAM" apply --yes "$TMP/s1b.dcf" --var tok=r0tated-t0ken --state "$ST1" >/dev/null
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
  expect_fail 'malformed provider response' "$DAM" apply --yes "$TMP/s2.dcf" --state "$ST2"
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
"$DAM" apply --yes "$TMP/s3.dcf" --state "$ST3" >/dev/null
ctl "$P_PROV" '{"fail_delete": ["web"]}'
expect_fail "deleting the old one .* failed.*kept in state as 'web#deposed-" "$DAM" apply --yes "$TMP/s3.dcf" --replace web --state "$ST3"
expect_ok 'web#deposed-.*deposed' "$DAM" state list --state "$ST3"
expect_ok 'destroy deposed' "$DAM" plan "$TMP/s3.dcf" --state "$ST3"
expect_fail "destroy orphan 'web#deposed-" "$DAM" apply --yes "$TMP/s3.dcf" --state "$ST3"
ctl "$P_PROV" '{"fail_delete": []}'
expect_ok 'destroyed 1' "$DAM" apply --yes "$TMP/s3.dcf" --state "$ST3"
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
"$DAM" apply --yes "$TMP/s4.dcf" --state "$ST4" >/dev/null
# Address order would delete zz_net first, while aa_app still uses it.
expect_ok 'destroyed 2' "$DAM" apply --yes "$TMP/s4b.dcf" --state "$ST4"
curl -sS "http://127.0.0.1:$P_PROV/_log" >"$TMP/log4.json"
python3 - "$TMP/log4.json" <<'PY'
import json, sys
dels = [e["address"] for e in json.load(open(sys.argv[1])) if e["op"] == "delete" and e["address"] in ("aa_app", "zz_net")]
assert dels == ["aa_app", "zz_net"], dels
PY

echo "==> 5. unknown --target / --replace addresses are errors"
expect_fail "unknown --target address 'vmm'" "$DAM" plan "$TMP/s1.dcf" --var tok=r34l-t0ken --target vmm --state "$ST1"
expect_fail "unknown --replace address 'vmm'" "$DAM" apply --yes "$TMP/s1.dcf" --var tok=r34l-t0ken --replace vmm --state "$ST1"

echo "==> 6. saved plans: applied as planned; stale or changed plans and inputs are refused"
ST6C="$TMP/s6count.db"
cat >"$TMP/s6count.dcf" <<EOF
name = fixes-saved
inputs {
  n = 2
}
data {
  tag {
    kind = local.exec
    cmd = "echo release-42"
  }
}
resources {
  dir {
    kind = local.dir
    path = "$TMP/s6count"
  }
  node {
    kind = local.file
    count = "\${input.n}"
    depends_on = dir
    path = "$TMP/s6count/node-\${each.index}.txt"
    content = "node=\${each.index};tag=\${data.tag.stdout}"
  }
}
EOF
"$DAM" plan "$TMP/s6count.dcf" --state "$ST6C" --out "$TMP/s6count.plan.json" >/dev/null
"$DAM" apply "$TMP/s6count.plan.json" --state "$ST6C" >/dev/null
grep -q "node=0;tag=release-42" "$TMP/s6count/node-0.txt" || fail "count/data: node-0"
grep -q "node=1;tag=release-42" "$TMP/s6count/node-1.txt" || fail "count/data: node-1"
# The same plan again, once the state has moved on, is refused.
expect_fail 'stale plan file' "$DAM" apply "$TMP/s6count.plan.json" --state "$ST6C"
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
expect_fail 'saved plan no longer matches' "$DAM" apply --yes "$TMP/plan2.json" --state "$ST6"

echo "==> 7. a moved block renames a resource in state (nothing destroyed or created)"
cat >"$TMP/s7moved.dcf" <<EOF
name = fixes-saved
inputs { n = 2 }
moved = [
  { from = "dir", to = "root_dir" }
]
data {
  tag {
    kind = local.exec
    cmd = "echo release-42"
  }
}
resources {
  root_dir {
    kind = local.dir
    path = "$TMP/s6count"
  }
  node {
    kind = local.file
    count = "\${input.n}"
    depends_on = root_dir
    path = "$TMP/s6count/node-\${each.index}.txt"
    content = "node=\${each.index};tag=\${data.tag.stdout}"
  }
}
EOF
expect_ok '1 move' "$DAM" plan "$TMP/s7moved.dcf" --state "$ST6C"
expect_ok 'created 0, updated 0, destroyed 0' "$DAM" apply --yes "$TMP/s7moved.dcf" --state "$ST6C"
expect_ok 'root_dir' "$DAM" state list --state "$ST6C"

echo "==> 8. import --generate and state stay redacted"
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

echo "==> 9. stacks sharing a state file: outputs, rollback, --target on an orphan"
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
"$DAM" apply --yes "$TMP/s14-app.dcf" --state "$ST14" >/dev/null
"$DAM" apply --yes "$TMP/s14-infra.dcf" --state "$ST14" >/dev/null
expect_ok "s14-app-dir" "$DAM" output where --stack app --state "$ST14"
expect_ok "s14-infra-dir" "$DAM" output where --stack infra --state "$ST14"
out="$("$DAM" output --state "$ST14")"
{ grep -F "# stack: app" >/dev/null <<<"$out" && grep -F "s14-infra-dir" >/dev/null <<<"$out"; } || fail "dam output must list both stacks: $out"
expect_fail "pick one with --stack" "$DAM" output --dcf --state "$ST14"
expect_ok 'destroyed 1' "$DAM" destroy --yes "$TMP/s14-app.dcf" --state "$ST14"
expect_ok "s14-infra-dir" "$DAM" output where --stack infra --state "$ST14"
expect_ok "infra_dir" "$DAM" state list --state "$ST14"
# Rolling app back (its pre-destroy snapshot) restores app only.
expect_ok "rolled back" "$DAM" rollback --latest --state "$ST14"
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
expect_ok 'destroyed 1' "$DAM" apply --yes "$TMP/s14-app2.dcf" --target app_dir --state "$ST14"
[[ ! -d "$TMP/s14-app-dir" ]] || fail "--target on an orphan left it in place"
[[ ! -d "$TMP/s14-keep" ]] || fail "--target created an untargeted resource"
expect_ok "infra_dir" "$DAM" state list --state "$ST14"

echo "==> 10. ephemeral outputs flowing into props stay out of state; updates keep them"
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
"$DAM" apply --yes "$TMP/s15.dcf" --state "$ST15" >"$TMP/s15-apply.log" 2>&1 || { cat "$TMP/s15-apply.log" >&2; fail "s15 apply"; }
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
expect_ok 'updated 1' "$DAM" apply --yes "$TMP/s15.dcf" --state "$ST15"
expect_ok '0 create, 0 update, 0 drift, 0 destroy, 2 unchanged' "$DAM" plan "$TMP/s15.dcf" --state "$ST15"
"$DAM" apply --yes "$TMP/s15.dcf" --state "$ST15" --replace vm >"$TMP/s15-replace.log" 2>&1 || { cat "$TMP/s15-replace.log" >&2; fail "s15 replace after the producer's update"; }
curl -sS "http://127.0.0.1:$P_PROV/_log" >"$TMP/log15b.json"
python3 - "$TMP/log15b.json" "$TOK15" <<'PY'
import json, sys
creates = [e for e in json.load(open(sys.argv[1])) if e["op"] == "create" and e["address"] == "vm"]
assert len(creates) >= 2 and creates[-1]["props"]["note"] == sys.argv[2], creates[-1]
PY
s15_no_token "after the producer's update"

echo "==> 11. nested references validate, graph and apply; for_each over a locals map"
mkdir -p "$TMP/s16"
cat >"$TMP/s16/stack.dcf" <<'EOF'
name = fixes-nested
inputs {
  which = b
}
locals {
  servers {
    web {
      size = "t3.small"
      port = 8080
    }
    api {
      size = "t3.medium"
      port = 9090
    }
  }
}
resources {
  server {
    kind = local.template_dcf
    for_each = $locals.servers
    path = "out/srv-${each.key}.dcf"
    data {
      name = "${each.key}"
      size = "${each.size}"
      port = "${each.port}"
    }
  }
  dns {
    kind = local.file
    for_each = $locals.servers
    path = "out/dns-${each.key}.txt"
    content = "${each.key}->${ref.server[${each.key}].path}"
  }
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
(cd "$TMP/s16" && expect_ok 'created 9' "$DAM" apply --yes stack.dcf --state s16.db)
[[ "$(cat "$TMP/s16/out/one.txt")" == "out/conn-b.txt" ]] || fail "nested input reference picked the wrong instance"
grep -E '^[0-9a-f]{64}$' "$TMP/s16/out/user-a.txt" >/dev/null || fail "nested each reference did not resolve"
grep -q "port = 8080" "$TMP/s16/out/srv-web.dcf" || fail "for_each over a locals map: each.<field>"
[[ "$(cat "$TMP/s16/out/dns-web.txt")" == "web->out/srv-web.dcf" && "$(cat "$TMP/s16/out/dns-api.txt")" == "api->out/srv-api.dcf" ]] || fail "nested reference into a map for_each"
(cd "$TMP/s16" && expect_ok 'picked = out/conn-b.txt' "$DAM" output --state s16.db)
sed 's/conn\[\${each.key}\]/conn[c]/' "$TMP/s16/stack.dcf" >"$TMP/s16/bad.dcf"
(cd "$TMP/s16" && expect_fail "references unknown resource 'conn\[c\]'" "$DAM" validate bad.dcf)
(cd "$TMP/s16" && expect_ok 'destroyed 9' "$DAM" destroy --yes stack.dcf --state s16.db)

echo "==> 12. outputs of switched-off resources are absent"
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
(cd "$TMP/s17" && expect_ok 'created 1' "$DAM" apply --yes up.dcf --state up.db)
(cd "$TMP/s17" && expect_ok '# opt_path: absent' "$DAM" output --state up.db)
(cd "$TMP/s17" && expect_ok '# opt_path: absent' "$DAM" output opt_path --state up.db)
(cd "$TMP/s17" && "$DAM" output --dcf --state up.db) >"$TMP/s17/up.outputs.dcf"
grep '^opt_path' "$TMP/s17/up.outputs.dcf" >/dev/null && fail "dam output --dcf wrote the absent output"
grep '^// opt_path: absent' "$TMP/s17/up.outputs.dcf" >/dev/null || fail "dam output --dcf does not say opt_path is absent"
grep '^a_path = out/a.txt' "$TMP/s17/up.outputs.dcf" >/dev/null || fail "dam output --dcf lost a_path"
(cd "$TMP/s17" && expect_ok 'created 1' "$DAM" apply --yes down.dcf --state down.db --vars-file up.outputs.dcf)
[[ "$(cat "$TMP/s17/out/down.txt")" == "out/a.txt none" ]] || fail "downstream did not get its default for the absent output: $(cat "$TMP/s17/out/down.txt")"
(cd "$TMP/s17" && expect_ok 'created 1' "$DAM" apply --yes up.dcf --state up.db --var on=true)
(cd "$TMP/s17" && expect_ok 'opt_path = out/opt.txt' "$DAM" output --dcf --state up.db)

echo "==> 13. list/map inputs and validation blocks"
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
(cd "$TMP/s18" && expect_fail "input 'vpc': vpc must be a private" "$DAM" apply --yes stack.dcf --state s18.db --var vpc=10.20.0.1/16)
(cd "$TMP/s18" && expect_fail "input 'zones': zones must list one or two zones" "$DAM" cost stack.dcf --prices "$ROOT/core/testdata/policy/prices.dcf" --var 'zones=[a, b, c]')
(cd "$TMP/s18" && expect_fail "input 'zones' expects type 'list'" "$DAM" validate stack.dcf --var zones=a)
(cd "$TMP/s18" && expect_ok 'created 2' "$DAM" apply --yes stack.dcf --state s18.db --var 'zones=[x, y]' --var 'tags={ team = web }')
[[ "$(cat "$TMP/s18/out/y.txt")" == "tor1 10.20.0.0/16 web" ]] || fail "list/map inputs: $(cat "$TMP/s18/out/y.txt")"
[[ ! -e "$TMP/s18/out/a.txt" ]] || fail "a failed validation still applied"

echo "==> 14. input validation: distance between HH:MM times and numbers"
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

echo "==> 15. plan --refresh=false reads no provider; its plan can't be applied"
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
"$DAM" apply --yes "$TMP/s19.dcf" --state "$ST19" >/dev/null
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

echo "==> 16. a data source whose when is false is not read; references to it act like those to a switched-off resource"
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
expect_ok 'created 1' "$DAM" apply --yes "$TMP/s21.dcf" --state "$ST21"
[[ "$(data_reads)" == "$reads21" ]] || fail "a data source with when = false was read"
expect_ok '# ami: absent \(it names a resource or data source switched off' "$DAM" output ami --state "$ST21"
# With the twin on it is read (the mock answers "not found", so the plan itself may fail).
"$DAM" plan "$TMP/s21.dcf" --state "$ST21" --var twin=true >/dev/null 2>&1 || true
[[ "$(data_reads)" != "$reads21" ]] || fail "a data source with when = true was not read"
# A resource that is on may not read it while it is off.
expect_fail "resource 'twin_vm' references 'data.ami', which is switched off" "$DAM" validate "$TMP/s21-bad.dcf"
expect_fail "resource 'twin_vm' references 'data.ami', which is switched off" "$DAM" plan "$TMP/s21-bad.dcf" --state "$ST21"

echo "==> 17. reference fallbacks (??) for switched-off resources and data sources"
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
expect_ok 'created 2' "$DAM" apply --yes "$TMP/s23.dcf" --state "$ST23"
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
expect_ok 'created 1, updated 2' "$DAM" apply --yes "$TMP/s23-res.dcf" --state "$ST23" --var log_shipping=true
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
expect_ok 'updated 2, destroyed 1' "$DAM" apply --yes "$TMP/s23-res.dcf" --state "$ST23"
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

echo "==> 18. list-valued tokens and conditionals"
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
expect_ok 'created 2' "$DAM" apply --yes "$TMP/s25.dcf" --state "$ST25"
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
expect_ok 'created 1, updated 2' "$DAM" apply --yes "$TMP/s25.dcf" --state "$ST25" --var log_shipping=true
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

echo "==> 19. preconditions, postconditions and checks"
mkdir -p "$TMP/c19"
cat >"$TMP/c19.dcf" <<EOF
name = conds
inputs {
  size = small
  want = "$TMP/c19/a"
}
resources {
  a {
    kind = local.dir
    path = "$TMP/c19/a"
    lifecycle {
      precondition { value = "\${input.size}", condition { in = [small, medium] }, message = "size must be small or medium" }
      postcondition { value = "\${self.path}", condition { in = ["\${input.want}"] }, message = "a has the wanted path" }
    }
  }
  b {
    kind = local.dir
    path = "\${ref.a.path}/b"
    lifecycle {
      precondition { value = "\${ref.a.path}", condition { regex = ".*/a" }, message = "b sits under a" }
    }
  }
}
outputs {
  dir {
    value = "\${ref.b.path}"
    precondition { value = "\${ref.b.path}", condition { regex = ".*/a/b" }, message = "dir names b" }
  }
}
checks {
  prod { assert { value = "\${input.size}", condition { in = [large] }, message = "not a production size" } }
  later { assert { value = "\${ref.b.path}", condition { min_length = 1 }, message = "b has a path" } }
}
EOF
ST19="$TMP/c19.db"
expect_fail "resource 'a': precondition failed: size must be small or medium \(got 'huge'\)" "$DAM" plan "$TMP/c19.dcf" --state "$ST19" --var size=huge
expect_ok "Warning: check 'prod': not a production size \(got 'small'\)" "$DAM" plan "$TMP/c19.dcf" --state "$ST19"
expect_ok "Warning: check 'later': known after apply" "$DAM" plan "$TMP/c19.dcf" --state "$ST19"
expect_ok '"warnings":\["check .prod.: not a production size' "$DAM" plan "$TMP/c19.dcf" --state "$ST19" --json
# The postcondition fails once a exists: a stays in state, b is never made.
expect_fail "resource 'a': postcondition failed: a has the wanted path .*; the object was created and is kept in state" "$DAM" apply --yes "$TMP/c19.dcf" --state "$ST19" --var want=/elsewhere
expect_ok '^a ' "$DAM" state list "$TMP/c19.dcf" --state "$ST19"
[ -d "$TMP/c19/a/b" ] && fail "b was created after a's postcondition failed"
# b's precondition waits on a; with a not yet made, the plan leaves it to apply.
# Once a exists, plan checks it.
sed 's|regex = ".\*/a" }|regex = ".*/zzz" }|' "$TMP/c19.dcf" >"$TMP/c19-pre.dcf"
expect_ok '2 create' "$DAM" plan "$TMP/c19-pre.dcf" --state "$TMP/c19-pre.db"
expect_fail "resource 'b': precondition failed: b sits under a" "$DAM" apply --yes "$TMP/c19-pre.dcf" --state "$TMP/c19-pre.db"
expect_fail "resource 'b': precondition failed: b sits under a" "$DAM" plan "$TMP/c19-pre.dcf" --state "$ST19"
# An output precondition: nothing is recorded.
sed 's|regex = ".\*/a/b" }|regex = ".*/zzz" }|' "$TMP/c19.dcf" >"$TMP/c19-out.dcf"
expect_fail "output 'dir': precondition failed: dir names b" "$DAM" apply --yes "$TMP/c19-out.dcf" --state "$ST19"
expect_ok 'No outputs recorded' "$DAM" output --state "$ST19"
# Checks only warn: the apply succeeds and reports what it found.
out="$("$DAM" apply --yes "$TMP/c19.dcf" --state "$ST19" 2>&1)" || { echo "$out" >&2; fail "apply with a failing check"; }
grep -F "Warning: check 'prod'" >/dev/null <<<"$out" || { echo "$out" >&2; fail "the apply reports the failing check"; }
grep -F "check 'later'" >/dev/null <<<"$out" && { echo "$out" >&2; fail "a check that holds after apply still warns"; }
expect_ok "dir = $TMP/c19/a/b" "$DAM" output --state "$ST19"
# Unchanged: plan checks the postcondition against state.
expect_fail "resource 'a': postcondition failed" "$DAM" plan "$TMP/c19.dcf" --state "$ST19" --var want=/elsewhere

echo "smoke_engine: all checks passed"
