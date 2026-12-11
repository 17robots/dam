#!/usr/bin/env bash
# Release signatures for the 17robots tools: minisign-compatible, prehashed Ed25519
# ("ED": the signature covers the BLAKE2b-512 hash of the file), made and checked with
# OpenSSL 3, so CI needs no extra tools. kit's self-update (self_update.dyn) checks the
# same format natively; `minisign -Vm FILE -P KEY` checks it too.
#
# Usage:
#   release_sign.sh public-key KEY.pem
#       Print the minisign public key (base64) for the Ed25519 private key KEY.pem.
#       Its key id is the first 8 bytes of SHA-256 over the raw 32-byte public key.
#   release_sign.sh key-id PUBLIC_KEY
#       Print a public key's id as minisign shows it (16 upper-case hex digits).
#   release_sign.sh sign KEY.pem FILE TRUSTED_COMMENT
#       Write FILE.minisig. TRUSTED_COMMENT is signed too (the global signature).
#   release_sign.sh verify PUBLIC_KEY FILE SIG
#       Check SIG (a .minisig) over FILE against PUBLIC_KEY; print the trusted comment.
#
# The private key is read from a file and never printed. Needs openssl (3.0 or newer),
# od, head, tail and awk.
set -euo pipefail

die() { echo "release_sign.sh: $*" >&2; exit 1; }

command -v openssl >/dev/null 2>&1 || die "openssl not found"

# The DER prefix of an Ed25519 SubjectPublicKeyInfo; the 32-byte key follows it.
spki_prefix() { printf '\060\052\060\005\006\003\053\145\160\003\041\000'; }

hex() { od -An -tx1 -v | tr -d ' \n'; }

# minisign shows a key id as the little-endian u64 of its 8 bytes, in upper-case hex.
display_id() { awk '{ s = ""; for (i = length($0) - 1; i >= 1; i -= 2) s = s substr($0, i, 2); print toupper(s) }'; }

b64() { openssl base64 -A; }
unb64() { openssl base64 -d -A; }

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

# The minisign public key of a private key file.
public_key() {
  local key="$1"
  [ -r "$key" ] || die "cannot read $key"
  openssl pkey -in "$key" -noout 2>/dev/null || die "$key is not a private key OpenSSL can read"
  # An Ed25519 SubjectPublicKeyInfo is the 12-byte prefix and the 32-byte key.
  openssl pkey -in "$key" -pubout -outform DER > "$tmp/spki"
  if [ "$(head -c 12 "$tmp/spki" | hex)" != "$(spki_prefix | hex)" ] ||
    [ "$(wc -c < "$tmp/spki" | tr -d ' ')" != 44 ]; then
    die "$key is not an Ed25519 key"
  fi
  tail -c 32 "$tmp/spki" > "$tmp/pk"
  openssl dgst -sha256 -binary "$tmp/pk" | head -c 8 > "$tmp/id"
  { printf 'Ed'; cat "$tmp/id" "$tmp/pk"; } | b64
  echo
}

# Splits a minisign public key into $tmp/pub.id (8 bytes) and $tmp/pub.der (SPKI).
load_public() {
  printf '%s' "$1" | unb64 > "$tmp/pub" 2>/dev/null || die "public key is not base64"
  [ "$(wc -c < "$tmp/pub" | tr -d ' ')" = 42 ] || die "public key is not 42 bytes"
  [ "$(head -c 2 "$tmp/pub")" = Ed ] || die "public key is not an Ed25519 minisign key"
  head -c 10 "$tmp/pub" | tail -c 8 > "$tmp/pub.id"
  { spki_prefix; tail -c 32 "$tmp/pub"; } > "$tmp/pub.der"
}

key_id() {
  load_public "$1"
  hex < "$tmp/pub.id" | display_id
}

sign() {
  local key="$1" file="$2" comment="$3"
  [ -r "$file" ] || die "cannot read $file"
  case "$comment" in *$'\n'* | *$'\r'*) die "the trusted comment must be one line" ;; esac
  pub="$(public_key "$key")"
  load_public "$pub"
  openssl dgst -blake2b512 -binary "$file" > "$tmp/hash"
  openssl pkeyutl -sign -inkey "$key" -rawin -in "$tmp/hash" -out "$tmp/sig"
  [ "$(wc -c < "$tmp/sig" | tr -d ' ')" = 64 ] || die "OpenSSL made no Ed25519 signature"
  { cat "$tmp/sig"; printf '%s' "$comment"; } > "$tmp/global.in"
  openssl pkeyutl -sign -inkey "$key" -rawin -in "$tmp/global.in" -out "$tmp/global"
  {
    printf 'untrusted comment: signature from 17robots release key %s\n' "$(hex < "$tmp/pub.id" | display_id)"
    { printf 'ED'; cat "$tmp/pub.id" "$tmp/sig"; } | b64
    echo
    printf 'trusted comment: %s\n' "$comment"
    b64 < "$tmp/global"
    echo
  } > "$file.minisig.tmp"
  mv "$file.minisig.tmp" "$file.minisig"
}

verify() {
  local pub="$1" file="$2" sigfile="$3"
  [ -r "$file" ] || die "cannot read $file"
  [ -r "$sigfile" ] || die "cannot read $sigfile"
  load_public "$pub"
  sed -n 2p "$sigfile" | tr -d '\r\n' | unb64 > "$tmp/sigline" 2>/dev/null || die "malformed signature"
  [ "$(wc -c < "$tmp/sigline" | tr -d ' ')" = 74 ] || die "malformed signature"
  alg="$(head -c 2 "$tmp/sigline")"
  head -c 10 "$tmp/sigline" | tail -c 8 > "$tmp/sig.id"
  tail -c 64 "$tmp/sigline" > "$tmp/sig"
  [ "$(hex < "$tmp/sig.id")" = "$(hex < "$tmp/pub.id")" ] ||
    die "signed by key $(hex < "$tmp/sig.id" | display_id), not $(hex < "$tmp/pub.id" | display_id)"
  case "$alg" in
    ED) openssl dgst -blake2b512 -binary "$file" > "$tmp/msg" ;;
    Ed) die "legacy (not prehashed) signature; only prehashed (ED) signatures are accepted" ;;
    *) die "unknown signature algorithm" ;;
  esac
  openssl pkeyutl -verify -pubin -keyform DER -inkey "$tmp/pub.der" -rawin \
    -in "$tmp/msg" -sigfile "$tmp/sig" >/dev/null 2>&1 || die "signature does not match $file"
  comment_line="$(sed -n 3p "$sigfile" | tr -d '\r')"
  comment="${comment_line#trusted comment: }"
  [ "$comment" != "$comment_line" ] || die "malformed signature: no trusted comment"
  sed -n 4p "$sigfile" | tr -d '\r\n' | unb64 > "$tmp/global" 2>/dev/null || die "malformed global signature"
  { cat "$tmp/sig"; printf '%s' "$comment"; } > "$tmp/global.in"
  openssl pkeyutl -verify -pubin -keyform DER -inkey "$tmp/pub.der" -rawin \
    -in "$tmp/global.in" -sigfile "$tmp/global" >/dev/null 2>&1 || die "trusted comment signature does not match"
  printf '%s\n' "$comment"
}

cmd="${1:-}"
[ $# -gt 0 ] && shift
case "$cmd" in
  public-key) [ $# -eq 1 ] || die "usage: public-key KEY.pem"; public_key "$1" ;;
  key-id) [ $# -eq 1 ] || die "usage: key-id PUBLIC_KEY"; key_id "$1" ;;
  sign) [ $# -eq 3 ] || die "usage: sign KEY.pem FILE TRUSTED_COMMENT"; sign "$@" ;;
  verify) [ $# -eq 3 ] || die "usage: verify PUBLIC_KEY FILE SIG"; verify "$@" ;;
  *) die "usage: release_sign.sh public-key|key-id|sign|verify ..." ;;
esac
