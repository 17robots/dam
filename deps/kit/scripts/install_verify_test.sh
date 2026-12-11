#!/usr/bin/env bash
# Tests for install_verify.sh (the release check the tools' install.sh scripts carry),
# with throwaway keys and file:// downloads. Needs openssl 3 and curl; the minisign path
# is tested too when minisign is installed.
# Usage: bash dyn/kit/scripts/install_verify_test.sh
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
sign="$here/release_sign.sh"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

fails=0
pass() { echo "PASS $1"; }
fail() { echo "FAIL $1" >&2; fails=$((fails + 1)); }

# The snippet's keys must be kit's release_keys.txt.
snippet_keys="$(sed -n '/^KIT_RELEASE_KEYS=(/,/^)/p' "$here/install_verify.sh" | grep -o '"[^"]*"' | tr -d '"' | sort)"
listed_keys="$(grep -v '^#' "$here/../release_keys.txt" | awk 'NF { print $1 }' | sort)"
if [ -n "$listed_keys" ] && [ "$snippet_keys" = "$listed_keys" ]; then
  pass "KIT_RELEASE_KEYS matches release_keys.txt"
else
  fail "KIT_RELEASE_KEYS matches release_keys.txt"
fi

# A fake release: rel/ holds the archive, SHA256SUMS.txt and its signature.
openssl genpkey -algorithm ed25519 -out "$tmp/a.pem" 2>/dev/null
openssl genpkey -algorithm ed25519 -out "$tmp/b.pem" 2>/dev/null
pub_a="$(bash "$sign" public-key "$tmp/a.pem")"
asset="tool-1.2.3-linux-x86_64.tar.gz"
mkdir -p "$tmp/rel"
printf 'archive bytes' > "$tmp/rel/$asset"
(cd "$tmp/rel" && openssl dgst -sha256 -r "$asset" | awk '{ print $1 "  " substr($2, 2) }' > SHA256SUMS.txt)
comment() { printf 'timestamp:1\tfile:SHA256SUMS.txt\tprehashed\trelease:17robots/tool@%s' "$1"; }
bash "$sign" sign "$tmp/a.pem" "$tmp/rel/SHA256SUMS.txt" "$(comment v1.2.3)"
cp "$tmp/rel/SHA256SUMS.txt.minisig" "$tmp/good.minisig"

# run NAME EXPECT(0|1) [setup...]: installs v1.2.3 (min_signed 1.0.0 unless MIN is set)
# in a subshell with the snippet sourced and KIT_RELEASE_KEYS=(pub_a).
run() {
  local name="$1" expect="$2" rc=0 out="$tmp/out"
  shift 2
  rm -rf "$tmp/dl"
  mkdir -p "$tmp/dl"
  cp "$tmp/rel/$asset" "$tmp/dl/$asset"
  (
    # shellcheck source=/dev/null
    . "$here/install_verify.sh"
    # shellcheck disable=SC2034 # read by the sourced kit_verify_release
    KIT_RELEASE_KEYS=("$pub_a")
    for step in "$@"; do eval "$step"; done
    kit_verify_release "$tmp/dl" "file://$tmp/rel" 17robots/tool "${TAG:-v1.2.3}" "${MIN:-1.0.0}" "$asset"
  ) > "$out" 2>&1 || rc=$?
  if { [ "$expect" = 0 ] && [ "$rc" = 0 ]; } || { [ "$expect" = 1 ] && [ "$rc" != 0 ]; }; then
    pass "$name"
  else
    fail "$name (rc=$rc)"
    sed 's/^/    /' "$out" >&2
  fi
  cp "$out" "$tmp/last"
}
expect_output() { if grep -qF "$2" "$tmp/last"; then pass "$1"; else fail "$1"; sed 's/^/    /' "$tmp/last" >&2; fi; }
reset() { cp "$tmp/good.minisig" "$tmp/rel/SHA256SUMS.txt.minisig"; }
no_minisign='minisign() { return 127; }'
no_openssl='openssl() { return 127; }'

run "good signature (OpenSSL)" 0 "$no_minisign"
expect_output "names the key" "good signature by release key $(bash "$sign" key-id "$pub_a") (OpenSSL)"

if minisign -v >/dev/null 2>&1; then
  run "good signature (minisign)" 0
  expect_output "minisign path used" "(minisign)"
fi

cp "$tmp/rel/SHA256SUMS.txt" "$tmp/sums.orig"
echo "0000000000000000000000000000000000000000000000000000000000000000  other.tar.gz" >> "$tmp/rel/SHA256SUMS.txt"
run "tampered SHA256SUMS.txt is refused (OpenSSL)" 1 "$no_minisign"
expect_output "says it does not match" "does not match SHA256SUMS.txt"
if minisign -v >/dev/null 2>&1; then run "tampered SHA256SUMS.txt is refused (minisign)" 1; fi
cp "$tmp/sums.orig" "$tmp/rel/SHA256SUMS.txt"

bash "$sign" sign "$tmp/b.pem" "$tmp/rel/SHA256SUMS.txt" "$(comment v1.2.3)"
run "signature by an untrusted key is refused (OpenSSL)" 1 "$no_minisign"
expect_output "names the unknown key" "which this script does not trust"
if minisign -v >/dev/null 2>&1; then run "signature by an untrusted key is refused (minisign)" 1; fi
reset

run "rotation: a second trusted key verifies" 0 "$no_minisign" \
  "KIT_RELEASE_KEYS=(\"$(bash "$sign" public-key "$tmp/b.pem")\" \"$pub_a\")"

bash "$sign" sign "$tmp/a.pem" "$tmp/rel/SHA256SUMS.txt" "$(comment v1.2.4)"
run "a signature for another release is refused (OpenSSL)" 1 "$no_minisign"
expect_output "names the release" "is not for 17robots/tool@v1.2.3"
if minisign -v >/dev/null 2>&1; then run "a signature for another release is refused (minisign)" 1; fi
reset

# A legacy (Ed) signature by the trusted key, made over the file itself: refused.
legacy() {
  local raw="$tmp/legacy" c
  c="$(comment v1.2.3)"
  sed -n 2p "$tmp/good.minisig" | openssl base64 -d -A | head -c 10 | tail -c 8 > "$raw.id"
  openssl pkeyutl -sign -inkey "$tmp/a.pem" -rawin -in "$tmp/rel/SHA256SUMS.txt" -out "$raw.sig"
  { cat "$raw.sig"; printf '%s' "$c"; } > "$raw.g"
  openssl pkeyutl -sign -inkey "$tmp/a.pem" -rawin -in "$raw.g" -out "$raw.gsig"
  {
    echo "untrusted comment: legacy"
    { printf 'Ed'; cat "$raw.id" "$raw.sig"; } | openssl base64 -A; echo
    echo "trusted comment: $c"
    openssl base64 -A < "$raw.gsig"; echo
  } > "$tmp/rel/SHA256SUMS.txt.minisig"
}
legacy
run "a legacy (Ed) signature is refused (OpenSSL)" 1 "$no_minisign"
expect_output "says legacy" "legacy"
if minisign -v >/dev/null 2>&1; then run "a legacy (Ed) signature is refused (minisign)" 1; fi
if bash "$sign" verify "$pub_a" "$tmp/rel/SHA256SUMS.txt" "$tmp/rel/SHA256SUMS.txt.minisig" >/dev/null 2>&1; then
  fail "release_sign.sh verify refuses a legacy signature"
else
  pass "release_sign.sh verify refuses a legacy signature"
fi
reset

sed 's/release:17robots\/tool@v1.2.3/release:17robots\/tool@v1.2.4/' "$tmp/good.minisig" > "$tmp/rel/SHA256SUMS.txt.minisig"
run "an edited trusted comment is refused" 1 "$no_minisign"
reset

rm "$tmp/rel/SHA256SUMS.txt.minisig"
run "missing signature at min_signed is refused" 1 "MIN=1.2.3"
expect_output "says it is unsigned" "has no SHA256SUMS.txt.minisig"
run "missing signature after min_signed is refused" 1 "MIN=1.2.0"
run "missing signature before min_signed is accepted" 0 "MIN=1.10.0"
expect_output "notes the older release" "predates signed releases"
run "the override accepts a missing signature" 0 "MIN=1.0.0" "export ROBOTS17_INSECURE_SKIP_SIGNATURE=1"
expect_output "warns loudly" "WARNING: ROBOTS17_INSECURE_SKIP_SIGNATURE=1"
reset

run "no minisign and no OpenSSL 3, from min_signed on: refused" 1 "$no_minisign" "$no_openssl" "MIN=1.2.3"
expect_output "says to install minisign" "brew install minisign"
run "no minisign and no OpenSSL 3, before min_signed: SHA-256 only, with a warning" 0 "$no_minisign" "$no_openssl" "MIN=1.10.0"
expect_output "warns" "neither minisign nor OpenSSL 3"
run "no minisign and no OpenSSL 3: the override installs it" 0 "$no_minisign" "$no_openssl" "export ROBOTS17_INSECURE_SKIP_SIGNATURE=1"
# shellcheck disable=SC2016 # evaluated in the subshell
run "LibreSSL counts as no OpenSSL 3 (refused from min_signed on)" 1 "$no_minisign" 'openssl() { if [ "$1" = version ]; then echo "LibreSSL 3.3.6"; else command openssl "$@"; fi; }'
expect_output "names LibreSSL" "LibreSSL"

printf 'other bytes' > "$tmp/rel/$asset"
run "an archive that does not match SHA256SUMS.txt is refused" 1 "$no_minisign"
expect_output "says checksum mismatch" "checksum mismatch"
run "even with the override" 1 "export ROBOTS17_INSECURE_SKIP_SIGNATURE=1"

# shellcheck source=/dev/null
if kit_version_ge_test="$(. "$here/install_verify.sh"; kit_version_ge 0.10.0 0.9.9 && ! kit_version_ge 0.9.9 0.10.0 && kit_version_ge 1.0 1.0.0 && echo ok)" && [ "$kit_version_ge_test" = ok ]; then
  pass "kit_version_ge compares numerically"
else
  fail "kit_version_ge compares numerically"
fi

[ "$fails" -eq 0 ] || { echo "$fails install_verify.sh test(s) failed" >&2; exit 1; }
echo "install_verify.sh: all tests passed"
