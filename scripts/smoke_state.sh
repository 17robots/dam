#!/usr/bin/env bash
# End-to-end checks of state: workspaces and the S3 backend (against tests/mock_s3.py),
# with the mock HTTP provider in tests/mock_provider.py:
#
#   1. workspaces: `dam workspace new|show|list`, and an S3 state key per workspace
#      (signed requests, the lock released, a fresh pull plans clean)
#   2. S3 remote state is pushed after a partly failed apply; a 5xx/403 state GET fails;
#      `dam state pull | push` (lineage, the lock, --force)
#   3. the S3 lock works for credentials without s3:ListBucket; `dam state lock-test`
#      passes on an endpoint that answers 412 and fails on one that ignores
#      If-None-Match, removing its temporary key either way
#   4. S3 backend: --backend-config and DAM_STATE_S3_* overrides, `${secret.*}`
#      credentials and encryption key, none of them written to state or plans;
#      `dam state lock-test` resolves the backend the same way
#
# Redacted snapshots (`state pull --redact`, `plan --state-file`) are in
# smoke_project.sh, section 6, beside the project's.
#
# Usage: scripts/smoke_state.sh [path/to/dam]   (needs python3 and curl)
set -euo pipefail
. "$(dirname "$0")/lib/common.sh"
smoke_init state "${1:-}"
start_mock P_PROV provider
start_mock P_S3 s3

PROVIDERS="providers = [
  { kind = http, name = cloud, endpoint = \"http://127.0.0.1:$P_PROV\" }
]"
# A stack with local state, for the commands that need an S3 one.
LOCAL="$TMP/local.dcf"
printf 'name = local-only\nresources {\n  f {\n    kind = local.file\n    path = "%s/local.txt"\n    content = x\n  }\n}\n' "$TMP" >"$LOCAL"

echo "==> 1. workspaces: local state per workspace, an S3 state key per workspace"
mkdir -p "$TMP/ws"
cd "$TMP/ws"
expect_ok "switched to workspace 'staging'" "$DAM" workspace new staging
expect_ok staging "$DAM" workspace show
expect_ok '\* staging' "$DAM" workspace list
cat >s3_stack.dcf <<EOF
name = s3-state-demo
state {
  driver = s3
  bucket = my-dam-state
  key = prod/state.db
  region = us-east-1
  endpoint = "http://127.0.0.1:$P_S3"
}
resources {
  f {
    kind = local.file
    path = "$TMP/ws/s3-file.txt"
    content = "s3-backed"
  }
}
EOF
AWS_ACCESS_KEY_ID=AKIATEST AWS_SECRET_ACCESS_KEY=SECRETTEST "$DAM" apply --yes s3_stack.dcf >/dev/null
curl -sS -f -o /dev/null "http://127.0.0.1:$P_S3/_has/my-dam-state/workspaces/staging/prod/state.db" || fail "the state was not pushed under the workspace's key"
[[ "$(curl -sS "http://127.0.0.1:$P_S3/_last_key")" == AKIATEST ]] || fail "S3 requests are not SigV4-signed with the AWS_* credentials"
if curl -sS -f -o /dev/null "http://127.0.0.1:$P_S3/_has/my-dam-state/workspaces/staging/prod/state.db.lock" 2>/dev/null; then fail "apply left the S3 lock behind"; fi
# Without the local copy, dam pulls the remote state: no changes.
rm -f .dam/workspaces/staging/state.db .dam/s3-cache.db
AWS_ACCESS_KEY_ID=AKIATEST AWS_SECRET_ACCESS_KEY=SECRETTEST "$DAM" plan s3_stack.dcf --detailed-exitcode >/dev/null || fail "a plan from the pulled S3 state is not clean"
cd "$TMP"

echo "==> 2. S3 remote state: pushed after a partial failure; GET errors are not 'no state'"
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
(cd "$TMP/s3work" && expect_fail "create 'second'" "$DAM" apply --yes stack.dcf)
curl -sS -f -o /dev/null "http://127.0.0.1:$P_S3/_has/st/fixes/state.db" || fail "partly failed apply did not push state to S3"
rm -rf "$TMP/s3work/.dam"
ctl "$P_PROV" '{"fail_create": []}'
(cd "$TMP/s3work" && expect_ok 'created 1, updated 0' "$DAM" apply --yes stack.dcf)
ctl "$P_S3" '{"fail_get": 500}'
(cd "$TMP/s3work" && expect_fail 'S3 remote state' "$DAM" plan stack.dcf)
ctl "$P_S3" '{"fail_get": 403}'
(cd "$TMP/s3work" && expect_fail 'S3 remote state' "$DAM" apply --yes stack.dcf)
ctl "$P_S3" '{"fail_get": 0}'
rm -rf "$TMP/s3work/.dam"
(cd "$TMP/s3work" && expect_ok '0 create, 0 update, 0 drift, 0 destroy, 2 unchanged' "$DAM" plan stack.dcf)
# dam state pull | push
(cd "$TMP/s3work" && expect_ok 'pulled s3://st/fixes/state.db to ' "$DAM" state pull stack.dcf --out "$TMP/pulled.db")
(cd "$TMP/s3work" && "$DAM" state pull stack.dcf --out -) >"$TMP/pulled-stdout.db"
# Before anything opens it (opening a state file switches it to WAL mode).
cmp -s "$TMP/pulled.db" "$TMP/pulled-stdout.db" || fail "state pull --out - differs from state pull --out FILE"
expect_ok 'second' "$DAM" state list --state "$TMP/pulled.db"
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
(cd "$TMP/s3work" && expect_ok 'created 1' "$DAM" apply --yes stack.dcf)
(cd "$TMP/s3work" && expect_fail 'is newer or from another history.*--force' "$DAM" state push stack.dcf "$TMP/stale.db")
(cd "$TMP/s3work" && expect_ok 'pushed ' "$DAM" state push stack.dcf "$TMP/stale.db" --force)
rm -rf "$TMP/s3work/.dam"
(cd "$TMP/s3work" && expect_ok '0 create, 0 update, 0 drift, 0 destroy, 2 unchanged' "$DAM" plan stack.dcf)
expect_fail 'no remote state backend' "$DAM" state pull "$LOCAL"
unset AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY

echo "==> 3. S3 lock: credentials without s3:ListBucket (403 for a missing lock) still lock"
mkdir -p "$TMP/s3deny"
sed 's#key = fixes/state.db#key = fixes/deny.db#' "$TMP/s3work/stack.dcf" >"$TMP/s3deny/stack.dcf"
export AWS_ACCESS_KEY_ID=AKIATEST AWS_SECRET_ACCESS_KEY=SECRETTEST
ctl "$P_S3" '{"deny_missing": true}'
# A key's first run cannot tell "no state yet" from "denied" without ListBucket.
(cd "$TMP/s3deny" && expect_fail 's3:ListBucket' "$DAM" plan stack.dcf)
ctl "$P_S3" '{"deny_missing": false}'
(cd "$TMP/s3deny" && expect_ok 'created 2' "$DAM" apply --yes stack.dcf)
ctl "$P_S3" '{"deny_missing": true}'
rm -rf "$TMP/s3deny/.dam"
(cd "$TMP/s3deny" && expect_ok '0 create, 0 update, 0 drift, 0 destroy, 2 unchanged' "$DAM" plan stack.dcf)
(cd "$TMP/s3deny" && expect_ok 'Apply complete|created 0' "$DAM" apply --yes stack.dcf)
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
expect_fail 'no S3 state backend' "$DAM" state lock-test "$LOCAL"
unset AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY

echo "==> 4. S3 backend settings from outside the stack; secret credentials"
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
(cd "$TMP/s20" && expect_ok 'created 1' env DAM_STATE_S3_ENDPOINT="$S3EP" DAM_STATE_S3_BUCKET=wrong-env-bucket AWS_ACCESS_KEY_ID=AK-AWS AWS_SECRET_ACCESS_KEY=x "$DAM" apply --yes stack.dcf --backend-config bucket=st)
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
expect_fail '--backend-config applies to the S3 state backend' "$DAM" state lock-test "$LOCAL" --backend-config bucket=st
(cd "$TMP/s20" && expect_fail "can't set access_key" "$DAM" plan stack.dcf --backend-config access_key=AKIA)
(cd "$TMP/s20" && expect_fail "unknown --backend-config key 'bukket'" "$DAM" plan stack.dcf --backend-config bukket=st)
expect_fail '--backend-config applies to the S3 state backend' "$DAM" plan "$LOCAL" --state "$TMP/local.db" --backend-config bucket=st
for f in "$TMP"/s20/.dam/* "$TMP/s20/plan.json"; do
  [[ -f "$f" ]] || continue
  if grep -a -E 'AK-FROM-STACK-SECRET|sk-from-stack-s3cret|enc-passphrase-s3cret|AK-DEDICATED' "$f" >/dev/null; then fail "a state credential was written to $f"; fi
done
curl -sS "$S3EP/st/cfg/state.db" | grep -a -E 'sk-from-stack-s3cret|enc-passphrase-s3cret' >/dev/null && fail "a state credential reached the remote state"
unset DAM_SECRET_STATE_AK DAM_SECRET_STATE_SK DAM_SECRET_STATE_ENC
printf 'name = lit\nstate {\n  driver = s3\n  bucket = b\n  access_key = AKIALITERAL\n  secret_key = x\n}\n' >"$TMP/s20/literal.dcf"
expect_fail 'state.access_key must be a \$\{secret.NAME\} reference' "$DAM" validate "$TMP/s20/literal.dcf"

echo "smoke_state: all checks passed"
