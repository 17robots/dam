#!/usr/bin/env bash
# Tests for release_sign.sh with throwaway keys: a signature verifies, and a tampered
# file, an edited trusted comment or the wrong key is refused. Needs openssl 3.
# Usage: bash dyn/kit/scripts/release_sign_test.sh
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
sign="$here/release_sign.sh"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
cd "$tmp"

fails=0
pass() { echo "PASS $1"; }
fail() { echo "FAIL $1" >&2; fails=$((fails + 1)); }
expect_ok() { if "${@:2}" >/dev/null 2>&1; then pass "$1"; else fail "$1"; fi; }
expect_fail() { if "${@:2}" >/dev/null 2>&1; then fail "$1"; else pass "$1"; fi; }

openssl genpkey -algorithm ed25519 -out a.pem 2>/dev/null
openssl genpkey -algorithm ed25519 -out b.pem 2>/dev/null
pub_a="$(bash "$sign" public-key a.pem)"
pub_b="$(bash "$sign" public-key b.pem)"
printf '%s  tool-1.0.0-linux-x86_64.tar.gz\n' "$(printf x | openssl dgst -sha256 -r | cut -c1-64)" > SHA256SUMS.txt
comment="$(printf 'timestamp:1\tfile:SHA256SUMS.txt\tprehashed\trelease:17robots/tool@v1.0.0')"
bash "$sign" sign a.pem SHA256SUMS.txt "$comment"

expect_ok "public key is a 56-character minisign key" test "${#pub_a}" -eq 56
if [[ "$(bash "$sign" key-id "$pub_a")" =~ ^[0-9A-F]{16}$ ]]; then pass "key id is 16 hex digits"; else fail "key id is 16 hex digits"; fi
expect_ok "signature has four lines" test "$(wc -l < SHA256SUMS.txt.minisig | tr -d ' ')" -eq 4
expect_ok "good signature verifies" bash "$sign" verify "$pub_a" SHA256SUMS.txt SHA256SUMS.txt.minisig
if [ "$(bash "$sign" verify "$pub_a" SHA256SUMS.txt SHA256SUMS.txt.minisig)" = "$comment" ]; then
  pass "verify prints the trusted comment"
else
  fail "verify prints the trusted comment"
fi
expect_fail "wrong key is refused" bash "$sign" verify "$pub_b" SHA256SUMS.txt SHA256SUMS.txt.minisig

cp SHA256SUMS.txt good.txt
echo extra >> SHA256SUMS.txt
expect_fail "tampered file is refused" bash "$sign" verify "$pub_a" SHA256SUMS.txt SHA256SUMS.txt.minisig
cp good.txt SHA256SUMS.txt

sed 's/release:17robots\/tool@v1.0.0/release:17robots\/tool@v9.0.0/' SHA256SUMS.txt.minisig > edited.minisig
expect_fail "edited trusted comment is refused" bash "$sign" verify "$pub_a" SHA256SUMS.txt edited.minisig
head -n 2 SHA256SUMS.txt.minisig > truncated.minisig
expect_fail "truncated signature is refused" bash "$sign" verify "$pub_a" SHA256SUMS.txt truncated.minisig
expect_fail "multi-line trusted comment is refused" bash "$sign" sign a.pem SHA256SUMS.txt "$(printf 'a\nb')"
expect_fail "a missing key file is refused" bash "$sign" sign missing.pem SHA256SUMS.txt "$comment"
openssl genpkey -algorithm EC -pkeyopt ec_paramgen_curve:P-256 -out p256.pem 2>/dev/null
expect_fail "a non-Ed25519 key is refused" bash "$sign" public-key p256.pem

if minisign -v >/dev/null 2>&1; then
  expect_ok "minisign verifies it" minisign -Vm SHA256SUMS.txt -P "$pub_a"
fi

[ "$fails" -eq 0 ] || { echo "$fails release_sign.sh test(s) failed" >&2; exit 1; }
echo "release_sign.sh: all tests passed"
