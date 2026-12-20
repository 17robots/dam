#!/usr/bin/env bash
# dam-provider-tf (`kind = tf.<type>`) end to end, with real registry providers that need
# no account: hashicorp/random, null, tls, local and time, run by OpenTofu (or Terraform).
#
#   1. import: `dam import` adopts a tf.random_string by its tofu import id, and a plan
#      then has nothing to change;
#   2. create: lists, sets, maps (in `props { }`, since `triggers` is a dam key), a
#      nested block (`subject { }`), references between tf resources, a literal `$${`,
#      a path relative to the stack, for_each, and data sources (one of them
#      sensitive) all apply;
#   3. sensitive values (random_password.result, tls private keys, a sensitive data
#      source) are masked in outputs and plans and never in the plain state;
#   4. a second plan has no changes, also with the bridge's work directories gone (the
#      tofu state comes back from dam's state, as on another machine), and from another
#      working directory (a path relative to the stack reaches tofu as the same
#      absolute path, wherever dam runs);
#   5. an in-place update (time_rotating.rotation_days) plans as an update and keeps
#      the object; a change tofu can only make by replacing (random_pet.length, a
#      null_resource trigger, local_file.content) plans as a replacement, with
#      create_before_destroy too, and `--replace` forces one;
#   6. drift: a local_file removed outside dam is recreated;
#   7. provider configuration reaches the provider (a wrong argument is its error);
#   8. destroy removes every object and its work directory.
#
# Needs tofu or terraform (DAM_TF_BIN, else PATH), openssl, and the registry. Without
# tofu or terraform it skips, unless DAM_TF_REQUIRE=1 (CI), when it fails. Providers
# are cached in TF_PLUGIN_CACHE_DIR (default: under the suite's temporary directory).
#
# Usage: scripts/smoke_tf.sh [path/to/dam]
set -euo pipefail

TF="${DAM_TF_BIN:-}"
[[ -n "$TF" ]] || TF="$(command -v tofu || command -v terraform || true)"
if [[ -z "$TF" ]]; then
  if [[ "${DAM_TF_REQUIRE:-0}" == 1 ]]; then
    echo "FAIL: neither tofu nor terraform found (DAM_TF_REQUIRE=1)" >&2
    exit 1
  fi
  echo "skipped: neither tofu nor terraform found"
  exit 0
fi
. "$(dirname "$0")/lib/common.sh"
smoke_init tf "${1:-}"
command -v openssl >/dev/null 2>&1 || fail "openssl not found"
[[ -x "$BIN_DIR/dam-provider-tf" ]] || fail "no dam-provider-tf beside $DAM (run just build)"
export DAM_TF_BIN="$TF"
export TF_PLUGIN_CACHE_DIR="${TF_PLUGIN_CACHE_DIR:-$TMP/plugin-cache}"
mkdir -p "$TF_PLUGIN_CACHE_DIR"
export PATH="$BIN_DIR:$PATH"
W="$TMP/w"
mkdir -p "$W"
w() { (cd "$W" && "$DAM" "$@"); }
on_exit "[ -f '$W/infra.dcf' ] && (cd '$W' && '$DAM' destroy ./infra.dcf)"

openssl genpkey -algorithm EC -pkeyopt ec_paramgen_curve:P-256 -out "$W/key.pem" 2>/dev/null
printf 'seed data\n' >"$W/seed.txt"
printf 'smoke-s3cret-data\n' >"$W/secret.txt"
cat >"$W/infra.dcf" <<'EOF'
name = tf-smoke
inputs {
  pet_len = 2
  note = hello
  rotation = 30
  rid_len = 4
}
resources {
  pet {
    kind = tf.random_pet
    provider_source = "hashicorp/random"
    provider_version = "~> 3.6"
    length = "${input.pet_len}"
  }
  pw {
    kind = tf.random_password
    provider_source = "hashicorp/random"
    length = 24
    special = false
  }
  imp {
    kind = tf.random_string
    provider_source = "hashicorp/random"
    length = 12
  }
  shuf {
    kind = tf.random_shuffle
    provider_source = "hashicorp/random"
    input = [a, b, c]
    result_count = 2
  }
  ids {
    kind = tf.random_id
    provider_source = "hashicorp/random"
    for_each = [x, y]
    byte_length = 4
  }
  rid {
    kind = tf.random_id
    provider_source = "hashicorp/random"
    byte_length = "${input.rid_len}"
    lifecycle { create_before_destroy = true }
  }
  trig {
    kind = tf.null_resource
    props {
      provider_source = "hashicorp/null"
      provider_version = "~> 3.2"
      triggers {
        pet = "${ref.pet.id}"
        note = "${input.note}"
      }
    }
  }
  key {
    kind = tf.tls_private_key
    provider_source = "hashicorp/tls"
    provider_version = "~> 4.0"
    algorithm = ECDSA
    ecdsa_curve = P256
  }
  cert {
    kind = tf.tls_self_signed_cert
    provider_source = "hashicorp/tls"
    private_key_pem = "${ref.key.private_key_pem}"
    validity_period_hours = 24
    allowed_uses = [key_encipherment, digital_signature, server_auth]
    dns_names = [example.test, www.example.test]
    subject {
      common_name = example.test
      organization = "dam smoke"
    }
  }
  file {
    kind = tf.local_file
    provider_source = "hashicorp/local"
    provider_version = "~> 2.5"
    filename = "./out.txt"
    content = "pet=${ref.pet.id} literal=$${HOME}\n"
  }
  rot {
    kind = tf.time_rotating
    provider_source = "hashicorp/time"
    rotation_days = "${input.rotation}"
  }
}
data {
  pub {
    kind = tf.tls_public_key
    provider_source = "hashicorp/tls"
    private_key_pem = "${file('key.pem')}"
  }
  seed {
    kind = tf.local_file
    provider_source = "hashicorp/local"
    filename = "./seed.txt"
  }
  sec {
    kind = tf.local_sensitive_file
    provider_source = "hashicorp/local"
    filename = "./secret.txt"
  }
}
outputs {
  pet = "${ref.pet.id}"
  pw = "${ref.pw.result}"
  imp = "${ref.imp.result}"
  shuffled = "${ref.shuf.result}"
  id_x = "${ref.ids[x].hex}"
  rid = "${ref.rid.hex}"
  rot_id = "${ref.rot.id}"
  cert_subject = "${ref.cert.subject}"
  cert_uses = "${ref.cert.allowed_uses}"
  pub = "${data.pub.public_key_openssh}"
  seed = "${data.seed.content}"
  sec = "${data.sec.content}"
}
EOF
# out NAME: the stack output NAME as `dam output` prints it.
out() { w output "$1" | sed -n "s/^$1 = //p"; }
# tfstate_attr TYPE ATTR: ATTR of the one object of TYPE in the bridge's work directories.
tfstate_attr() {
  python3 - "$W/.dam/tf" "$1" "$2" <<'PY'
import glob, json, sys
root, typ, attr = sys.argv[1:]
for f in glob.glob(f"{root}/{typ}-*/terraform.tfstate"):
    for r in json.load(open(f)).get("resources", []):
        if r["type"] == typ and r.get("mode") == "managed":
            print(r["instances"][0]["attributes"][attr])
PY
}
# objects: the bridge's work directories of objects (not data sources or the cache).
objects() { find "$W/.dam/tf" -mindepth 1 -maxdepth 1 -type d ! -name plugin-cache ! -name 'data-*' | sort; }

echo "==> 1. dam import adopts a tf.random_string by its import id"
expect_ok "imported 'imp' \(id=tf:random_string-" w import infra.dcf imp 'Abc-123-xyz!'
expect_ok '\+ pet: create' w plan infra.dcf
expect_no 'imp: (create|update|replace)' w plan infra.dcf

echo "==> 2. create: lists, sets, maps, a nested block, references, data sources"
expect_ok 'applied run [0-9]+ \(created 11,' w apply infra.dcf
[[ "$(out imp)" == '"Abc-123-xyz!"' ]] || fail "imported result: $(out imp)"
[[ "$(out pet)" =~ ^[a-z]+-[a-z]+$ ]] || fail "random_pet id: $(out pet)"
w output shuffled | grep -Eq '^shuffled = \[[abc], [abc]\]$' || fail "random_shuffle result: $(w output shuffled)"
[[ "$(out id_x)" =~ ^\"?[0-9a-f]{8}\"?$ ]] || fail "for_each random_id: $(out id_x)"
w output cert_subject | grep -q 'common_name = example.test' || fail "nested block: $(w output cert_subject)"
w output cert_subject | grep -q 'organization = "dam smoke"' || fail "nested block: $(w output cert_subject)"
w output cert_uses | grep -q 'server_auth' || fail "set: $(w output cert_uses)"
grep -qx "pet=$(out pet) literal=\${HOME}" "$W/out.txt" || fail "local_file content: $(cat "$W/out.txt")"
[[ "$(out pub)" == '"ecdsa-sha2-nistp256 '* ]] || fail "data tls_public_key: $(out pub)"
[[ "$(out seed)" == '"seed data\n"' ]] || fail "data local_file: $(out seed)"

echo "==> 3. sensitive values: masked in outputs and plans, never in plain state or left in .dam/tf"
# dam-provider-tf scrubs terraform.tfstate and main.tf.json after each request so plaintext secrets never linger on disk.
if find "$W/.dam/tf" -maxdepth 2 \( -name 'terraform.tfstate' -o -name 'main.tf.json' \) | grep -q .; then
  fail "plaintext terraform.tfstate or main.tf.json left on disk in $W/.dam/tf"
fi
[[ "$(out pw)" == '"<sensitive>"' ]] || fail "pw output: $(out pw)"
[[ "$(out sec)" == '"<sensitive>"' ]] || fail "sensitive data source output: $(out sec)"
expect_no "smoke-s3cret-data|BEGIN (EC )?PRIVATE KEY" w state list
for a in pw key cert; do expect_no "smoke-s3cret-data|BEGIN (EC )?PRIVATE KEY" w state show "$a"; done
expect_no "smoke-s3cret-data|BEGIN (EC )?PRIVATE KEY" w plan infra.dcf --json
expect_no "smoke-s3cret-data|BEGIN (EC )?PRIVATE KEY" w output --dcf
w state pull infra.dcf --redact --out "$TMP/snap.json" --no-provider-info >/dev/null 2>&1 || fail "state pull --redact"
grep -Eq "smoke-s3cret-data|BEGIN (EC )?PRIVATE KEY" "$TMP/snap.json" && fail "a secret in the redacted snapshot"

echo "==> 4. no changes, also without the bridge's work directories"
expect_rc 0 '0 create, 0 update, 0 drift, 0 destroy, 12 unchanged' w plan infra.dcf --detailed-exitcode
find "$W/.dam/tf" -mindepth 1 -maxdepth 1 ! -name plugin-cache -exec rm -rf {} +
expect_rc 0 '0 create, 0 update, 0 drift, 0 destroy, 12 unchanged' w plan infra.dcf --detailed-exitcode
mkdir -p "$TMP/elsewhere/sub"
elsewhere() { (cd "$TMP/elsewhere/sub" && "$DAM" "$@"); }
expect_rc 0 '0 create, 0 update, 0 drift, 0 destroy, 12 unchanged' elsewhere plan "$W/infra.dcf" --state "$W/.dam/state.db" --detailed-exitcode

echo "==> 5. in place, replacements, create_before_destroy, --replace"
ROT="$(out rot_id)"
expect_ok '~ rot: update tf.time_rotating' w plan infra.dcf --var rotation=60
expect_no 'replace' w plan infra.dcf --var rotation=60
expect_ok 'updated 1,' w apply infra.dcf --var rotation=60
[[ "$(out rot_id)" == "$ROT" ]] || fail "time_rotating was replaced: $ROT -> $(out rot_id)"
OLD_PET="$(out pet)"
expect_ok '-/\+ pet: replace tf.random_pet \(length forces replacement\)' w plan infra.dcf --var rotation=60 --var pet_len=3
expect_ok '-/\+ trig: replace tf.null_resource \(triggers forces replacement\)' w plan infra.dcf --var rotation=60 --var note=bye
expect_ok 'applied run' w apply infra.dcf --var rotation=60 --var pet_len=3 --var note=bye
[[ "$(out pet)" =~ ^[a-z]+-[a-z]+-[a-z]+$ && "$(out pet)" != "$OLD_PET" ]] || fail "random_pet not replaced: $OLD_PET -> $(out pet)"
grep -qx "pet=$(out pet) literal=\${HOME}" "$W/out.txt" || fail "local_file not replaced: $(cat "$W/out.txt")"
OLD_RID="$(out rid)"
n_before="$(objects | wc -l)"
expect_ok '-/\+ rid: replace tf.random_id \(byte_length forces replacement; create_before_destroy\)' w plan infra.dcf --var rotation=60 --var pet_len=3 --var note=bye --var rid_len=6
expect_ok 'applied run' w apply infra.dcf --var rotation=60 --var pet_len=3 --var note=bye --var rid_len=6
[[ "$(out rid)" =~ ^\"?[0-9a-f]{12}\"?$ ]] || fail "create_before_destroy random_id: $OLD_RID -> $(out rid)"
[[ "$(objects | wc -l)" -eq "$n_before" ]] || fail "the replaced object's work directory is left: $(objects)"
OLD_PW_ID="$(w state show pw | sed -n 's/^provider_id = //p')"
expect_ok 'applied run' w apply infra.dcf --var rotation=60 --var pet_len=3 --var note=bye --var rid_len=6 --replace pw
NEW_PW_ID="$(w state show pw | sed -n 's/^provider_id = //p')"
[[ -n "$NEW_PW_ID" && "$NEW_PW_ID" != "$OLD_PW_ID" ]] || fail "--replace pw kept the same provider_id ($OLD_PW_ID -> $NEW_PW_ID)"
expect_rc 0 ', 0 update, 0 drift, 0 destroy, 12 unchanged' w plan infra.dcf --var rotation=60 --var pet_len=3 --var note=bye --var rid_len=6 --detailed-exitcode

echo "==> 6. drift: a file removed outside dam is recreated"
rm "$W/out.txt"
expect_ok '! file: recreate tf.local_file \(missing externally\)' w plan infra.dcf --var rotation=60 --var pet_len=3 --var note=bye --var rid_len=6
expect_ok 'created 1,' w apply infra.dcf --var rotation=60 --var pet_len=3 --var note=bye --var rid_len=6
[[ -f "$W/out.txt" ]] || fail "out.txt was not recreated"

echo "==> 7. provider configuration reaches the provider"
P="$TMP/pc"
mkdir -p "$P"
cat >"$P/infra.dcf" <<'EOF'
name = tf-provider-config
resources {
  key {
    kind = tf.tls_private_key
    provider_source = "hashicorp/tls"
    provider_config {
      proxy { from_env = false }
    }
    algorithm = ED25519
  }
}
EOF
on_exit "(cd '$P' && '$DAM' destroy ./infra.dcf)"
pc() { (cd "$P" && "$DAM" "$@"); }
expect_ok 'created 1,' pc apply infra.dcf
sed -i.bak 's/from_env = false/from_env = false, bogus = 1/' "$P/infra.dcf"
expect_fail 'No argument or block type is named "bogus"' pc plan infra.dcf
mv "$P/infra.dcf.bak" "$P/infra.dcf"
expect_ok 'destroyed 1 resource' pc destroy infra.dcf

echo "==> 8. destroy removes every object and its work directory"
expect_ok 'destroyed 12 resource' w destroy infra.dcf --var rotation=60 --var pet_len=3 --var note=bye --var rid_len=6
[[ ! -e "$W/out.txt" ]] || fail "out.txt is left"
[[ -z "$(objects)" ]] || fail "work directories left: $(objects)"
expect_ok '12 create' w plan infra.dcf

echo "smoke_tf: all checks passed"
