#!/usr/bin/env bash
# End-to-end checks for Policy-as-Code list rules, change rules and the cost gate,
# against the mock HTTP provider in tests/ (no cloud account needed):
#
#   1. each.<prop> forbid_any: a world-open inbound rule is denied; an `except`
#      entry for the stack + address (or the one item) lets it through
#   2. each.<prop> require/forbid: a non-tag inbound source is denied
#   3. each.<prop> allow_only: an outbound rule not in the list is denied,
#      matching rules pass in any order
#   4. changes { forbid = [destroy, replace] }: plan, apply and
#      `policy check --plan` deny a destroy or replace without an allowlist entry,
#      and allow it with one (address except, teardown_stacks)
#   5. `dam cost`: passes under the ceiling, fails over it, honours count and
#      --plan, reads an approved file, lists unpriced kinds
#   6. --json shapes of `dam policy check` and `dam cost`
#   7. existing flat rules still work (forbid_kinds, require_values)
#   8. `dam destroy --policy`: a denied destroy exits 3 and destroys nothing;
#      teardown_stacks lets it through
#
# Usage: scripts/smoke_policy.sh [path/to/dam]   (needs python3 and curl)
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
DAM_IN="${1:-$ROOT/build/dam}"
DAM="$(cd "$(dirname "$DAM_IN")" && pwd)/$(basename "$DAM_IN")"
TMP="$(mktemp -d /tmp/dam-policy-smoke.XXXXXX)"
PORT=19741
PID=""

cleanup() {
  if [[ -n "$PID" ]]; then
    kill "$PID" 2>/dev/null || true
    wait "$PID" 2>/dev/null || true
  fi
  rm -rf "$TMP"
}
trap cleanup EXIT

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

# expect_rc RC PATTERN CMD...: CMD must exit with RC and print PATTERN (ERE).
expect_rc() {
  local want="$1" pat="$2"
  shift 2
  local out rc=0
  out="$("$@" 2>&1)" || rc=$?
  [[ $rc -eq $want ]] || { echo "$out" >&2; fail "expected exit $want, got $rc from: $*"; }
  grep -E -- "$pat" >/dev/null <<<"$out" || { echo "$out" >&2; fail "output lacks /$pat/: $*"; }
}

# expect_no PATTERN CMD...: CMD's output must not contain PATTERN (exit code ignored).
expect_no() {
  local pat="$1"
  shift
  local out
  out="$("$@" 2>&1)" || true
  if grep -E -- "$pat" >/dev/null <<<"$out"; then
    echo "$out" >&2
    fail "output has /$pat/: $*"
  fi
}

python3 "$ROOT/tests/mock_provider.py" "$PORT" >"$TMP/provider.log" 2>&1 &
PID=$!
for _ in $(seq 1 100); do
  if curl -s -o /dev/null "http://127.0.0.1:$PORT/health"; then break; fi
  sleep 0.05
done
curl -s -o /dev/null "http://127.0.0.1:$PORT/health" || fail "mock provider did not start"

# write_stack FILE NAME DROPLETS INBOUND OUTBOUND
write_stack() {
  cat >"$1" <<EOF
name = $2
providers = [ { kind = http, name = mock, endpoint = "http://127.0.0.1:$PORT" } ]
resources {
  fw {
    kind = mock.firewall
    inbound_rules = [
      { protocol = tcp, port_range = "22", source_tags = [core] },
      $4
    ]
    outbound_rules = [
      $5
    ]
  }
  web {
    kind = mock.droplet
    count = $3
    size = s-1vcpu-1gb
  }
  ip {
    kind = mock.reserved_ip
  }
  bucket {
    kind = mock.spaces_bucket
  }
  notes {
    kind = mock.unpriced_thing
  }
}
EOF
}

WORLD='{ protocol = tcp, port_range = "443", source_addresses = ["0.0.0.0/0", "::/0"] },'
CIDR='{ protocol = tcp, port_range = "80", source_addresses = ["10.0.0.0/8"] },'
OUT_OK='{ protocol = udp, port_range = "53", destination_addresses = ["::/0", "0.0.0.0/0"] },
      { protocol = tcp, port_range = "443", destination_addresses = ["0.0.0.0/0", "::/0"] },'
OUT_BAD='{ protocol = tcp, port_range = "443", destination_addresses = ["0.0.0.0/0", "::/0"] },
      { protocol = tcp, port_range = "1-65535", destination_addresses = ["0.0.0.0/0"] },'

echo "==> 1. world-open inbound denied, allowlisted one passes"
write_stack "$TMP/world.dcf" smoke-world 2 "$WORLD" "$OUT_OK"
cat >"$TMP/world.policy.dcf" <<'EOF'
rules {
  "no-world-inbound" {
    kinds = ["mock.firewall"]
    each.inbound_rules {
      forbid_any { source_addresses = ["0.0.0.0/0", "::/0"] }
    }
    except = [ { stack = "smoke-allowed", address = "fw" } ]
    message = "inbound rule open to the whole internet"
  }
}
EOF
expect_rc 3 'DENY\] no-world-inbound \(mock.firewall @ fw inbound_rules\[1\]\).*0\.0\.0\.0/0, ::/0' \
  "$DAM" policy check "$TMP/world.dcf" --policy "$TMP/world.policy.dcf"
sed 's/^name = smoke-world/name = smoke-allowed/' "$TMP/world.dcf" >"$TMP/allowed.dcf"
expect_rc 0 'policy check PASSED' "$DAM" policy check "$TMP/allowed.dcf" --policy "$TMP/world.policy.dcf"
# An item-scoped exception covers only the item it names.
cat >"$TMP/item.policy.dcf" <<'EOF'
rules {
  "no-world-inbound" {
    kinds = ["mock.firewall"]
    each.inbound_rules {
      forbid_any { source_addresses = ["0.0.0.0/0", "::/0"] }
    }
    except = [ { stack = "smoke-*", address = "fw", item { protocol = tcp, port_range = "443" } } ]
  }
}
EOF
expect_rc 0 'policy check PASSED' "$DAM" policy check "$TMP/world.dcf" --policy "$TMP/item.policy.dcf"
sed 's/port_range = "443" } } ]/port_range = "8443" } } ]/' "$TMP/item.policy.dcf" >"$TMP/item2.policy.dcf"
expect_rc 3 'inbound_rules\[1\]' "$DAM" policy check "$TMP/world.dcf" --policy "$TMP/item2.policy.dcf"

echo "==> 2. non-tag inbound source denied"
write_stack "$TMP/cidr.dcf" smoke-cidr 2 "$CIDR" "$OUT_OK"
cat >"$TMP/tags.policy.dcf" <<'EOF'
rules {
  "inbound-tags-only" {
    kinds = ["mock.firewall"]
    each.inbound_rules {
      require { source_tags = nonempty }
      forbid_props = ["source_addresses", "source_droplet_ids", "source_load_balancer_uids"]
    }
  }
}
EOF
expect_rc 3 'inbound-tags-only \(mock.firewall @ fw inbound_rules\[1\]\): property .source_tags. must be set' \
  "$DAM" policy check "$TMP/cidr.dcf" --policy "$TMP/tags.policy.dcf"
expect_rc 3 "forbidden property 'source_addresses' is set" \
  "$DAM" policy check "$TMP/cidr.dcf" --policy "$TMP/tags.policy.dcf"
write_stack "$TMP/tagged.dcf" smoke-tagged 2 '{ protocol = tcp, port_range = "80", source_tags = [web] },' "$OUT_OK"
expect_rc 0 'policy check PASSED' "$DAM" policy check "$TMP/tagged.dcf" --policy "$TMP/tags.policy.dcf"

echo "==> 3. outbound allow_only"
cat >"$TMP/out.policy.dcf" <<'EOF'
rules {
  "outbound-allowlist" {
    kinds = ["mock.firewall"]
    stacks = ["smoke-*"]
    each.outbound_rules {
      allow_only = [
        { protocol = tcp, port_range = "443", destination_addresses = ["0.0.0.0/0", "::/0"] },
        { protocol = udp, port_range = "53", destination_addresses = ["0.0.0.0/0", "::/0"] },
      ]
    }
  }
}
EOF
expect_rc 0 'policy check PASSED' "$DAM" policy check "$TMP/tagged.dcf" --policy "$TMP/out.policy.dcf"
write_stack "$TMP/outbad.dcf" smoke-outbad 2 '' "$OUT_BAD"
expect_rc 3 'outbound-allowlist \(mock.firewall @ fw outbound_rules\[1\]\): item \{protocol = tcp, port_range = 1-65535' \
  "$DAM" policy check "$TMP/outbad.dcf" --policy "$TMP/out.policy.dcf"
expect_no 'outbound_rules\[0\]' "$DAM" policy check "$TMP/outbad.dcf" --policy "$TMP/out.policy.dcf"

echo "==> 4. change rules: destroy and replace"
ST="$TMP/state.db"
write_stack "$TMP/v1.dcf" smoke-changes 2 '' "$OUT_OK"
write_stack "$TMP/v2.dcf" smoke-changes 1 '' "$OUT_OK"
cat >"$TMP/changes.policy.dcf" <<'EOF'
changes {
  forbid = ["destroy", "replace"]
  message = "destroys need an allowlist entry"
}
EOF
cat >"$TMP/changes-allow.policy.dcf" <<'EOF'
changes {
  forbid = ["destroy", "replace"]
  except = [ { stack = "smoke-changes", address = "web" } ]
}
EOF
cat >"$TMP/teardown.policy.dcf" <<'EOF'
changes { forbid = ["destroy", "replace"] }
teardown_stacks = ["smoke-chan*"]
EOF
"$DAM" apply "$TMP/v1.dcf" --state "$ST" --policy "$TMP/changes.policy.dcf" >/dev/null
expect_rc 0 'note: 1 change rule\(s\) skipped' "$DAM" policy check "$TMP/v2.dcf" --policy "$TMP/changes.policy.dcf"
expect_rc 3 'DENY\] changes \(mock.droplet @ web\[1\] \[destroy\]\): destroys need an allowlist entry' \
  "$DAM" plan "$TMP/v2.dcf" --state "$ST" --policy "$TMP/changes.policy.dcf" --out "$TMP/denied.json"
[[ ! -e "$TMP/denied.json" ]] || fail "a plan denied by policy must not be saved"
expect_rc 3 'DENY\] changes \(mock.droplet @ web\[1\] \[destroy\]\)' \
  "$DAM" apply "$TMP/v2.dcf" --state "$ST" --policy "$TMP/changes.policy.dcf"
expect_rc 0 'web\[1\]' "$DAM" state list --state "$ST"
expect_rc 3 'DENY\] changes \(mock.droplet @ web\[0\] \[replace\]\)' \
  "$DAM" plan "$TMP/v1.dcf" --state "$ST" --policy "$TMP/changes.policy.dcf" --replace 'web[0]'
# A saved plan (made without --policy) is judged by `policy check --plan`.
"$DAM" plan "$TMP/v2.dcf" --state "$ST" --out "$TMP/v2.plan.json" >/dev/null
expect_rc 3 'FAILED: 5 resource\(s\), 1 rule\(s\), 1 deny, 0 warn, 1 planned change' \
  "$DAM" policy check "$TMP/v2.dcf" --policy "$TMP/changes.policy.dcf" --plan "$TMP/v2.plan.json"
expect_rc 3 'DENY\] changes \(mock.droplet @ web\[1\] \[destroy\]\)' \
  "$DAM" policy check "$TMP/v2.dcf" --policy "$TMP/changes.policy.dcf" --plan "$TMP/v2.plan.json"
expect_rc 1 'different version of stack' \
  "$DAM" policy check "$TMP/v1.dcf" --policy "$TMP/changes.policy.dcf" --plan "$TMP/v2.plan.json"
expect_rc 0 'policy check PASSED.*1 planned change' \
  "$DAM" policy check "$TMP/v2.dcf" --policy "$TMP/changes-allow.policy.dcf" --plan "$TMP/v2.plan.json"
expect_rc 0 'policy check PASSED' \
  "$DAM" policy check "$TMP/v2.dcf" --policy "$TMP/teardown.policy.dcf" --plan "$TMP/v2.plan.json"
expect_rc 3 'changes \(mock.droplet @ web\[1\] \[destroy\]\)' \
  "$DAM" apply "$TMP/v2.plan.json" --state "$ST" --policy "$TMP/changes.policy.dcf"
expect_rc 0 'destroyed 1' "$DAM" apply "$TMP/v2.dcf" --state "$ST" --policy "$TMP/changes-allow.policy.dcf"

echo "==> 5. cost gate"
cat >"$TMP/prices.dcf" <<'EOF'
prices {
  "mock.droplet" { by = size, table { "s-1vcpu-1gb" = 6.00, "s-1vcpu-2gb" = 12.00 } }
  "mock.reserved_ip" { by = droplet_id, assigned = 0, unassigned = 5.00 }
  "mock.spaces_bucket" { flat = 5.00 }
  "mock.firewall" { flat = 0 }
}
EOF
# Current state: v2 applied (1 droplet); the v1 stack plans 2 droplets.
expect_rc 0 'cloud mock: current 16.00, planned 22.00 \(\+6.00\), ceiling 30.00 OK' \
  "$DAM" cost "$TMP/v1.dcf" --prices "$TMP/prices.dcf" --state "$ST" --ceiling mock=30
expect_rc 0 'unpriced \(counted as 0\): notes \(mock.unpriced_thing\)' \
  "$DAM" cost "$TMP/v1.dcf" --prices "$TMP/prices.dcf" --state "$ST" --ceiling 22
expect_rc 1 'cost gate FAILED' "$DAM" cost "$TMP/v1.dcf" --prices "$TMP/prices.dcf" --state "$ST" --ceiling mock=20
expect_rc 1 'planned total 22.00 USD is above the ceiling 21.99' \
  "$DAM" cost "$TMP/v1.dcf" --prices "$TMP/prices.dcf" --state "$ST" --ceiling 21.99
write_stack "$TMP/big.dcf" smoke-changes 4 '' "$OUT_OK"
sed -i.bak 's/size = s-1vcpu-1gb/size = s-1vcpu-2gb/' "$TMP/big.dcf"
expect_rc 1 'cloud mock: planned 58.00 USD is above the ceiling 30.00' \
  "$DAM" cost "$TMP/big.dcf" --prices "$TMP/prices.dcf" --state "$ST" --ceiling mock=30
sed 's/size = s-1vcpu-2gb/size = s-8vcpu-16gb/' "$TMP/big.dcf" >"$TMP/unknown-size.dcf"
expect_rc 1 "size 's-8vcpu-16gb' has no price" \
  "$DAM" cost "$TMP/unknown-size.dcf" --prices "$TMP/prices.dcf" --state "$ST"
cat >"$TMP/approved.dcf" <<'EOF'
ceiling = 30.00
clouds {
  mock { approved = 22.00 }
  aws { approved = 8.00, active = false }
}
EOF
expect_rc 0 'cost gate PASSED' "$DAM" cost "$TMP/v1.dcf" --prices "$TMP/prices.dcf" --state "$ST" --approved "$TMP/approved.dcf"
expect_rc 1 'approved total 22.00' "$DAM" cost "$TMP/big.dcf" --prices "$TMP/prices.dcf" --state "$ST" --approved "$TMP/approved.dcf"
# --plan: a saved plan that destroys a droplet lowers the planned total.
"$DAM" apply "$TMP/v1.dcf" --state "$ST" >/dev/null
"$DAM" plan "$TMP/v2.dcf" --state "$ST" --out "$TMP/down.plan.json" >/dev/null
expect_rc 0 'cloud mock: current 22.00, planned 16.00 \(-6.00\), ceiling 16.00 OK' \
  "$DAM" cost "$TMP/v2.dcf" --prices "$TMP/prices.dcf" --state "$ST" --plan "$TMP/down.plan.json" --ceiling mock=16
expect_rc 2 'not both' "$DAM" cost "$TMP/v1.dcf" --prices "$TMP/prices.dcf" --ceiling 1 --approved "$TMP/approved.dcf"
# Several stacks: an unscoped --var reaches each stack declaring it, a
# STACK:key one only that stack; several --vars-file merge, the last winning.
write_sized() { # write_sized NAME EXTRA_INPUT_LINE
  cat >"$TMP/$1.dcf" <<EOF
name = $1
providers = [ { kind = http, name = mock, endpoint = "http://127.0.0.1:$PORT" } ]
inputs {
  n = 1
  size = s-1vcpu-1gb
  $2
}
resources {
  web {
    kind = mock.droplet
    count = "\${input.n}"
    size = "\${input.size}"
  }
}
EOF
}
write_sized sized-a 'only_a = x'
write_sized sized-b ''
printf 'n = 1\nsize = s-1vcpu-1gb\n' >"$TMP/base.vars.dcf"
printf 'size = s-1vcpu-2gb\n' >"$TMP/big.vars.dcf"
COST2=("$DAM" cost "$TMP/sized-a.dcf" "$TMP/sized-b.dcf" --prices "$TMP/prices.dcf" --state "$TMP/none.db")
expect_rc 0 'planned 12.00' "${COST2[@]}"
expect_rc 0 'planned 36.00' "${COST2[@]}" --var n=2 --var sized-b:size=s-1vcpu-2gb
expect_rc 0 'planned 48.00' "${COST2[@]}" --vars-file "$TMP/base.vars.dcf" --vars-file "$TMP/big.vars.dcf" --var n=2
expect_rc 0 'planned 12.00' "${COST2[@]}" --vars-file "$TMP/big.vars.dcf" --vars-file "$TMP/base.vars.dcf" --var only_a=y
expect_rc 1 "unknown input variable 'nope' passed via --var \(no stack declares it\)" "${COST2[@]}" --var nope=1
expect_rc 1 "no stack named 'sized-c'" "${COST2[@]}" --var sized-c:n=1

echo "==> 6. --json shapes"
"$DAM" policy check "$TMP/world.dcf" --policy "$TMP/world.policy.dcf" --json >"$TMP/pol.json" || true
"$DAM" policy check "$TMP/v2.dcf" --policy "$TMP/changes.policy.dcf" --plan "$TMP/down.plan.json" --json >"$TMP/chg.json" || true
"$DAM" cost "$TMP/v1.dcf" --prices "$TMP/prices.dcf" --state "$ST" --ceiling mock=20 --json >"$TMP/cost.json" || true
python3 - "$TMP/pol.json" "$TMP/chg.json" "$TMP/cost.json" <<'PY'
import json, sys
pol = json.load(open(sys.argv[1]))
assert pol["ok"] is False and pol["stack"] == "smoke-world" and pol["denies"] == 1, pol
v = pol["violations"][0]
assert v["rule"] == "no-world-inbound" and v["address"] == "fw" and v["item"] == 1, v
assert v["item_path"] == "inbound_rules[1]" and v["stack"] == "smoke-world" and v["action"] == "", v
chg = json.load(open(sys.argv[2]))
assert chg["plan_checked"] is True and chg["change_rules_skipped"] == 0 and chg["checked_changes"] >= 1, chg
d = chg["violations"][0]
assert d["action"] == "destroy" and d["address"] == "web[1]" and d["item"] is None, d
cost = json.load(open(sys.argv[3]))
assert cost["ok"] is False and cost["limit_source"] == "ceiling", cost
mock = [c for c in cost["clouds"] if c["cloud"] == "mock"][0]
assert mock["planned"] == 22.0 and mock["limit"] == 20.0 and mock["ok"] is False, mock
assert cost["total"]["planned"] == 22.0 and cost["total"]["limit"] is None, cost["total"]
by = {r["address"]: r for r in cost["resources"]}
assert by["web[0]"]["planned"] == 6.0 and by["web[0]"]["basis"] == "size=s-1vcpu-1gb", by["web[0]"]
assert by["ip"]["planned"] == 5.0 and by["notes"]["status"] == "unpriced" and by["notes"]["planned"] is None, by
assert cost["problems"], cost
PY

echo "==> 7. flat rules unchanged"
cat >"$TMP/flat.policy.dcf" <<'EOF'
forbid_kinds = ["mock.spaces_bucket"]
rules {
  sized {
    kind = "mock.droplet"
    require_values { size = "prefix:s-" }
    forbid_values { size = "s-1vcpu-1gb" }
    severity = warn
  }
}
EOF
expect_rc 3 'DENY\] forbid_kind:mock.spaces_bucket \(mock.spaces_bucket @ bucket\)' \
  "$DAM" policy check "$TMP/v1.dcf" --policy "$TMP/flat.policy.dcf"
expect_rc 3 "WARN\] sized \(mock.droplet @ web\[0\]\): property 'size' has forbidden value 's-1vcpu-1gb'" \
  "$DAM" policy check "$TMP/v1.dcf" --policy "$TMP/flat.policy.dcf"
cat >"$TMP/typo.policy.dcf" <<'EOF'
rules {
  r {
    kind = "mock.droplet"
    forbid_vaules { size = x }
  }
}
EOF
expect_rc 1 "unknown field 'forbid_vaules'" "$DAM" policy check "$TMP/v1.dcf" --policy "$TMP/typo.policy.dcf"

echo "==> 8. dam destroy --policy"
expect_rc 3 'DENY\] changes \(mock.droplet @ web\[0\] \[destroy\]\)' \
  "$DAM" destroy "$TMP/v2.dcf" --state "$ST" --policy "$TMP/changes.policy.dcf"
expect_rc 3 'destroy rejected by policy change rules \(nothing destroyed\)' \
  "$DAM" destroy "$TMP/v2.dcf" --state "$ST" --policy "$TMP/changes.policy.dcf"
expect_rc 0 'web\[0\]' "$DAM" state list --state "$ST"
expect_rc 0 'destroyed [1-9]' "$DAM" destroy "$TMP/v2.dcf" --state "$ST" --policy "$TMP/teardown.policy.dcf"

echo "smoke_policy: all checks passed"
