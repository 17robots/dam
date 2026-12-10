#!/usr/bin/env bash
# Migrating from OpenTofu / Terraform: `dam convert` and `dam state import-tfstate`.
#
# Offline (always):
#   1. the round-trip fixture (core/testdata/convert/roundtrip: count, for_each, a local
#      module, data sources, a sensitive data source, nested blocks, a local_file that
#      becomes local.file) converts to its golden stacks, with notes on stderr, and
#      dam validate accepts the result; an existing file needs --force;
#   2. the unsupported fixture converts to its golden stack, reports every unsupported
#      construct with its file and line, and exits 1 (0 with --allow-partial);
#   3. a local module needs --out, a parse error names its file and line, and
#      import-tfstate refuses a state that is not version 4.
# With tofu (or terraform): the real round trip of that fixture:
#   4. tofu init and apply, then dam convert;
#   5. import-tfstate --dry-run maps every instance and writes nothing; the import adopts
#      all 12 managed objects (the 2 data sources are skipped), and a second import
#      adopts none;
#   6. dam plan --detailed-exitcode has nothing to change, also with the bridge's work
#      directories gone (the state of a trigger that a sensitive variable set is
#      adopted without tofu's sensitivity mark, which dam's props don't give), and
#      outputs match tofu's; sensitive attributes stay out of the plain state; the
#      converted pre/postconditions and check hold, and a precondition fails a plan;
#   7. a state whose providers are registry.terraform.io (as Terraform writes it) is
#      adopted the same way;
#   8. dam destroy removes every object (tofu then plans to create them again).
#
# Set DAM_CONVERT_OFFLINE=1 to run only 1-3 (just smoke does). Without tofu or terraform
# the round trip skips, unless DAM_TF_REQUIRE=1 (CI), when it fails. Providers are
# cached in TF_PLUGIN_CACHE_DIR (default: under the suite's temporary directory).
#
# Usage: scripts/smoke_convert.sh [path/to/dam]
set -euo pipefail

. "$(dirname "$0")/lib/common.sh"
smoke_init convert "${1:-}"
FIX="$ROOT/core/testdata/convert"
cd "$TMP"

# --- 1. the round-trip fixture converts to its golden stacks -------------------------
mkdir -p "$TMP/conv"
cp -R "$FIX/roundtrip" "$TMP/conv/roundtrip"
RT="$TMP/conv/roundtrip"
(cd "$RT" && "$DAM" convert . --out ./infra.dcf) >"$TMP/rt.out" 2>"$TMP/rt.err" || { cat "$TMP/rt.err" >&2; fail "dam convert of the round-trip fixture"; }
diff -u "$FIX/roundtrip/expected.dcf" "$RT/infra.dcf" || fail "infra.dcf differs from roundtrip/expected.dcf"
diff -u "$FIX/roundtrip/modules/pet/expected.dcf" "$RT/pet.dcf" || fail "pet.dcf differs from roundtrip/modules/pet/expected.dcf"
grep -F 'main.tf:2: note: terraform.required_version' "$TMP/rt.err" >/dev/null || fail "no note for required_version: $(cat "$TMP/rt.err")"
grep -E '^wrote (\./)?pet\.dcf$' "$TMP/rt.err" >/dev/null || fail "the module's stack is not reported: $(cat "$TMP/rt.err")"
expect_ok "valid: stack 'roundtrip' \(3 input\(s\), 10 resource\(s\)" sh -c "cd '$RT' && '$DAM' validate ./infra.dcf"
expect_fail "infra.dcf' exists; pass --force" sh -c "cd '$RT' && '$DAM' convert . --out ./infra.dcf"
expect_ok "wrote" sh -c "cd '$RT' && '$DAM' convert . --out ./infra.dcf --force"
echo "ok  convert: the round-trip fixture matches its golden stacks and validates"

# --- 2. unsupported constructs are reported, never dropped ----------------------------
mkdir -p "$TMP/conv/unsupported"
cp "$FIX/unsupported/main.tf" "$TMP/conv/unsupported/main.tf"
rc=0
(cd "$TMP/conv/unsupported" && "$DAM" convert main.tf) >"$TMP/un.out" 2>"$TMP/un.err" || rc=$?
[[ $rc -eq 1 ]] || { cat "$TMP/un.err" >&2; fail "unsupported constructs exit $rc, want 1"; }
diff -u "$FIX/unsupported/expected.dcf" "$TMP/un.out" || fail "the unsupported stack differs from unsupported/expected.dcf"
grep -v '^dam convert: ' "$TMP/un.err" >"$TMP/un.notes"
diff -u "$FIX/unsupported/expected.notes" "$TMP/un.notes" || fail "the notes differ from unsupported/expected.notes"
grep -F "main.tf:51: unsupported: local 'joined': the function join()" "$TMP/un.err" >/dev/null || fail "join() is not reported"
grep -E '^dam convert: [0-9]+ unsupported item\(s\) left as' "$TMP/un.err" >/dev/null || fail "no summary: $(tail -1 "$TMP/un.err")"
expect_ok "unsupported item\(s\) left as comments \(--allow-partial\)" sh -c "cd '$TMP/conv/unsupported' && '$DAM' convert main.tf --allow-partial >/dev/null"
echo "ok  convert: unsupported constructs are notes and comments, exit 1 unless --allow-partial"

# --- 3. errors -------------------------------------------------------------------------
expect_rc 2 "module 'pet' is local \(\./modules/pet\); give --out" sh -c "cd '$RT' && '$DAM' convert ."
mkdir -p "$TMP/conv/bad"
printf 'resource "a" "b" {\n  x = \n}\n' >"$TMP/conv/bad/bad.tf"
expect_rc 1 "bad.tf:2: expected an expression" "$DAM" convert "$TMP/conv/bad/bad.tf"
expect_rc 2 "usage: dam convert" "$DAM" convert
printf '{"version": 3}\n' >"$TMP/conv/v3.tfstate"
expect_fail "format version is 3; dam reads version 4" sh -c "cd '$RT' && '$DAM' state import-tfstate ./infra.dcf '$TMP/conv/v3.tfstate' --dry-run"
echo "ok  convert: local modules need --out; parse errors and old states are refused"

if [[ "${DAM_CONVERT_OFFLINE:-0}" == 1 ]]; then
  echo "skipped: the tofu round trip (DAM_CONVERT_OFFLINE=1)"
  exit 0
fi
TF="${DAM_TF_BIN:-}"
[[ -n "$TF" ]] || TF="$(command -v tofu || command -v terraform || true)"
if [[ -z "$TF" ]]; then
  [[ "${DAM_TF_REQUIRE:-0}" == 1 ]] && fail "neither tofu nor terraform found (DAM_TF_REQUIRE=1)"
  echo "skipped: the tofu round trip (neither tofu nor terraform found)"
  exit 0
fi
[[ -x "$BIN_DIR/dam-provider-tf" ]] || fail "no dam-provider-tf beside $DAM (run just build)"
export DAM_TF_BIN="$TF"
export TF_PLUGIN_CACHE_DIR="${TF_PLUGIN_CACHE_DIR:-$TMP/plugin-cache}"
mkdir -p "$TF_PLUGIN_CACHE_DIR"
export PATH="$BIN_DIR:$PATH"

# --- 4. tofu applies the configuration; dam converts it --------------------------------
W="$TMP/roundtrip"
cp -R "$FIX/roundtrip" "$W"
rm -f "$W/expected.dcf" "$W/expected.notes" "$W/modules/pet/expected.dcf"
tf() { (cd "$W" && "$TF" "$@" -input=false -no-color); }
w() { (cd "$W" && "$DAM" "$@"); }
on_exit "cd '$W' && '$TF' destroy -auto-approve -input=false -no-color"
on_exit "[ -f '$W/infra.dcf' ] && (cd '$W' && '$DAM' destroy ./infra.dcf)"
tf init >"$TMP/logs/tofu-init.log" 2>&1 || { cat "$TMP/logs/tofu-init.log" >&2; fail "tofu init"; }
tf apply -auto-approve >"$TMP/logs/tofu-apply.log" 2>&1 || { cat "$TMP/logs/tofu-apply.log" >&2; fail "tofu apply"; }
TF_PETS="$(cd "$W" && "$TF" output -raw pets)"
TF_MOD="$(cd "$W" && "$TF" output -raw module_pet)"
[[ -n "$TF_PETS" && -n "$TF_MOD" ]] || fail "tofu has no outputs"
expect_ok "wrote \./infra\.dcf" w convert . --out ./infra.dcf
echo "ok  round trip: tofu applied the configuration and dam converted it"

# --- 5. adopt the tfstate ----------------------------------------------------------------
expect_ok "would adopt module\.pet\.random_pet\.this -> pet/this: tf\.random_pet" w state import-tfstate ./infra.dcf terraform.tfstate --dry-run
expect_ok "State is empty" w state list
smoke_run rc out w state import-tfstate ./infra.dcf terraform.tfstate
[[ $rc -eq 0 ]] || { echo "$out" >&2; fail "import-tfstate exit $rc"; }
for want in 'adopted random_pet\.pet\[0\] -> pet\[0\]: tf:random_pet-' 'adopted random_string\.suffix\["a"\] -> suffix\[a\]: tf:' \
  'adopted local_file\.note -> note: \./note\.txt' 'adopted module\.pet\.random_pet\.this -> pet/this: tf:' \
  'skipped data\.local_file\.seed: a data source' 'adopted 12 object\(s\); 2 skipped, 0 failed'; do
  grep -E -- "$want" >/dev/null <<<"$out" || { echo "$out" >&2; fail "import-tfstate output lacks /$want/"; }
done
if grep -E 'differs from the stack|replaces it' >/dev/null <<<"$out"; then
  echo "$out" >&2
  fail "an adopted object differs from the converted stack"
fi
expect_ok "adopted 0 object\(s\); 14 skipped, 0 failed" w state import-tfstate ./infra.dcf terraform.tfstate
echo "ok  round trip: import-tfstate adopted all 12 managed objects (dry run first, then idempotent)"

# --- 6. nothing to change ------------------------------------------------------------------
expect_rc 0 "Plan: 0 create, 0 update, 0 drift, 0 destroy, 12 unchanged" w plan ./infra.dcf --detailed-exitcode
rm -rf "$W/.dam/tf"
expect_rc 0 "Plan: 0 create, 0 update, 0 drift, 0 destroy, 12 unchanged" w plan ./infra.dcf --detailed-exitcode
expect_ok "created 0, updated 0, destroyed 0" w apply ./infra.dcf
expect_ok "$TF_PETS" w output pets
expect_ok "$TF_MOD" w output module_pet
expect_ok "<sensitive>" w output password
# The converted precondition, postcondition and check hold; a precondition fails the plan.
out="$(w plan ./infra.dcf 2>&1)" || { echo "$out" >&2; fail "plan of the adopted stack"; }
grep -F 'Warning:' >/dev/null <<<"$out" && { echo "$out" >&2; fail "a converted check warns"; }
expect_fail "resource 'pet\[0\]': precondition failed: env must be dev or prod \(got 'staging'\)" w plan ./infra.dcf --var env=staging
TF_PW="$(cd "$W" && "$TF" output -raw password)"
[[ ${#TF_PW} -eq 20 ]] || fail "tofu's password output is not 20 characters"
if grep -a -F -e "$TF_PW" -e 'top-secret' "$W/.dam/state.db" >/dev/null; then fail "a sensitive value (random_password.result, a sensitive data source) is in the plain state"; fi
echo "ok  round trip: dam plan has nothing to change (also without the work directories); outputs match tofu's"

# --- 7. a state whose providers are registry.terraform.io --------------------------------
sed 's#registry\.opentofu\.org#registry.terraform.io#g' "$W/terraform.tfstate" >"$W/terraform-io.tfstate"
grep -F 'registry.terraform.io/hashicorp/random' "$W/terraform-io.tfstate" >/dev/null || fail "no registry.terraform.io provider in the rewritten state"
expect_ok "adopted 12 object\(s\); 2 skipped, 0 failed" w state import-tfstate ./infra.dcf terraform-io.tfstate --state .dam/io.db
expect_rc 0 "12 unchanged" w plan ./infra.dcf --detailed-exitcode --state .dam/io.db
echo "ok  round trip: a state with registry.terraform.io providers is adopted too"

# --- 8. destroy -----------------------------------------------------------------------------
expect_ok "destroyed 12 resource\(s\)" w destroy ./infra.dcf
[[ ! -e "$W/note.txt" ]] || fail "note.txt survived dam destroy"
expect_ok "State is empty" w state list
rc=0
tf plan -detailed-exitcode >"$TMP/logs/tofu-plan.log" 2>&1 || rc=$?
[[ $rc -eq 2 ]] || { cat "$TMP/logs/tofu-plan.log" >&2; fail "tofu plan after dam destroy exit $rc, want 2 (everything to create again)"; }
echo "ok  round trip: dam destroy removed every object"
echo "PASS: smoke_convert"
