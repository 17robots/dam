#!/usr/bin/env bash
# Installs a dam release into DAM_INSTALL_DIR (default ~/.local/bin): the latest, or
# DAM_VERSION. The archive is checked against the release's SHA256SUMS.txt, and that
# file against its Ed25519 signature (SHA256SUMS.txt.minisig) with minisign or OpenSSL 3
# when either is installed; see README.md, "Verifying a release".
set -euo pipefail

REPO="17robots/dam"
BIN_DIR="${DAM_INSTALL_DIR:-$HOME/.local/bin}"
VERSION="${DAM_VERSION:-latest}"
# The first release with a signed SHA256SUMS.txt: it and later ones must verify.
MIN_SIGNED="0.32.2"

# >>> kit install_verify.sh
# Release check for the tools' install.sh scripts, which carry a verbatim copy of this
# block (everything between the >>> and <<< lines). Edit it in kit
# (dyn/kit/scripts/install_verify.sh) and copy it out again; keep KIT_RELEASE_KEYS equal to
# kit's release_keys.txt (kit's tests check both).
#
# kit_verify_release DIR BASE_URL REPO TAG MIN_SIGNED ASSET
#   With DIR/ASSET downloaded from BASE_URL: downloads SHA256SUMS.txt and
#   SHA256SUMS.txt.minisig into DIR, checks the signature with minisign or OpenSSL 3
#   (whichever is installed), then checks DIR/ASSET against SHA256SUMS.txt.
#   - A signature that is there must verify against KIT_RELEASE_KEYS and name REPO@TAG.
#   - A release at or after MIN_SIGNED without a signature is refused; an older one is
#     checked against SHA256SUMS.txt only.
#   - With neither minisign nor OpenSSL 3 (a stock Mac has only LibreSSL, which cannot
#     check these signatures), a release at or after MIN_SIGNED is refused with a hint to
#     install minisign; an older one is checked against SHA256SUMS.txt only, with a warning.
#   - Only prehashed (ED) signatures are accepted; legacy (Ed) ones are refused.
#   - ROBOTS17_INSECURE_SKIP_SIGNATURE=1 skips the signature check (emergencies only).
#   Returns non-zero, with a message on stderr, when the release must not be installed.

# Ed25519 keys trusted to sign releases (minisign public keys; kit's release_keys.txt).
KIT_RELEASE_KEYS=(
  "RWRKdZ5kBBYIE4uzvPmLWJJbB97SPP7NxGiTYpUy3BJaouSl7H5vx/ix" # key 13081604649E754A
)

# kit_version_ge A B: whether dotted numeric version A >= B (strips leading v/V).
kit_version_ge() {
  local a="${1#[vV]}" b="${2#[vV]}"
  printf '%s\n' "$a" | grep -Eq '^[0-9]+(\.[0-9]+)*$' || return 1
  printf '%s\n' "$b" | grep -Eq '^[0-9]+(\.[0-9]+)*$' || return 1
  awk -v a="$a" -v b="$b" 'BEGIN {
    n = split(a, x, "."); m = split(b, y, "."); k = (n > m) ? n : m
    for (i = 1; i <= k; i++) { p = x[i] + 0; q = y[i] + 0; if (p > q) exit 0; if (p < q) exit 1 }
    exit 0 }'
}

kit_hex() { od -An -tx1 -v | tr -d ' \n'; }

# A key id as minisign shows it: the 8 bytes little-endian, upper-case hex.
kit_display_id() { awk '{ s = ""; for (i = length($0) - 1; i >= 1; i -= 2) s = s substr($0, i, 2); print toupper(s) }'; }

kit_names_release() {
  case "$(printf '\t%s\t' "$1")" in
    *$'\t'"release:$2"$'\t'*) return 0 ;;
    *) return 1 ;;
  esac
}

kit_openssl3() {
  case "$(openssl version 2>/dev/null)" in
    "OpenSSL "[3-9].* | "OpenSSL "[1-9][0-9].*) printf '' | openssl dgst -blake2b512 >/dev/null 2>&1 ;;
    *) return 1 ;;
  esac
}

# kit_verify_signature WORK SUMS SIG RELEASE: 0 verified (sets KIT_SIGNED_BY), 1 refused,
# 2 no tool to check it with.
KIT_SIGNED_BY=""
kit_verify_signature() {
  local work="$1" sums="$2" sig="$3" release="$4" key comment line id found=""
  if minisign -v >/dev/null 2>&1; then
    for key in "${KIT_RELEASE_KEYS[@]}"; do
      # -H: only prehashed signatures.
      if comment="$(minisign -H -Q -Vm "$sums" -x "$sig" -P "$key" 2>/dev/null)"; then
        if ! kit_names_release "$comment" "$release"; then
          echo "SHA256SUMS.txt.minisig is not for $release (trusted comment: $comment)" >&2
          return 1
        fi
        if printf '%s' "$key" | openssl base64 -d -A > "$work/key.raw" 2>/dev/null; then
          KIT_SIGNED_BY="$(head -c 10 "$work/key.raw" | tail -c 8 | kit_hex | kit_display_id)"
        else
          KIT_SIGNED_BY=""
        fi
        KIT_SIGNED_BY="${KIT_SIGNED_BY:-$key} (minisign)"
        return 0
      fi
    done
    echo "SHA256SUMS.txt.minisig does not verify against any trusted release key" >&2
    return 1
  fi
  kit_openssl3 || return 2
  sed -n 2p "$sig" | tr -d '\r\n' | openssl base64 -d -A > "$work/sig.raw" 2>/dev/null
  if [ "$(wc -c < "$work/sig.raw" | tr -d ' ')" != 74 ]; then
    echo "SHA256SUMS.txt.minisig is malformed" >&2
    return 1
  fi
  id="$(head -c 10 "$work/sig.raw" | tail -c 8 | kit_hex)"
  tail -c 64 "$work/sig.raw" > "$work/sig.bin"
  for key in "${KIT_RELEASE_KEYS[@]}"; do
    printf '%s' "$key" | openssl base64 -d -A > "$work/key.raw" 2>/dev/null || continue
    [ "$(wc -c < "$work/key.raw" | tr -d ' ')" = 42 ] || continue
    [ "$(head -c 10 "$work/key.raw" | tail -c 8 | kit_hex)" = "$id" ] || continue
    # An Ed25519 SubjectPublicKeyInfo: a fixed 12-byte prefix and the 32-byte key.
    { printf '\060\052\060\005\006\003\053\145\160\003\041\000'; tail -c 32 "$work/key.raw"; } > "$work/key.der"
    found=1
    break
  done
  if [ -z "$found" ]; then
    echo "SHA256SUMS.txt.minisig is signed by key $(printf '%s' "$id" | kit_display_id), which this script does not trust" >&2
    return 1
  fi
  case "$(head -c 2 "$work/sig.raw")" in
    ED) openssl dgst -blake2b512 -binary "$sums" > "$work/msg" ;;
    Ed) echo "SHA256SUMS.txt.minisig is a legacy (not prehashed) signature; refusing it" >&2; return 1 ;;
    *) echo "SHA256SUMS.txt.minisig: unsupported algorithm" >&2; return 1 ;;
  esac
  if ! openssl pkeyutl -verify -pubin -keyform DER -inkey "$work/key.der" -rawin \
    -in "$work/msg" -sigfile "$work/sig.bin" >/dev/null 2>&1; then
    echo "SHA256SUMS.txt.minisig does not match SHA256SUMS.txt" >&2
    return 1
  fi
  line="$(sed -n 3p "$sig" | tr -d '\r')"
  comment="${line#trusted comment: }"
  sed -n 4p "$sig" | tr -d '\r\n' | openssl base64 -d -A > "$work/global.bin" 2>/dev/null
  { cat "$work/sig.bin"; printf '%s' "$comment"; } > "$work/global.msg"
  if [ "$comment" = "$line" ] || ! openssl pkeyutl -verify -pubin -keyform DER -inkey "$work/key.der" \
    -rawin -in "$work/global.msg" -sigfile "$work/global.bin" >/dev/null 2>&1; then
    echo "SHA256SUMS.txt.minisig: the trusted comment signature does not match" >&2
    return 1
  fi
  if ! kit_names_release "$comment" "$release"; then
    echo "SHA256SUMS.txt.minisig is not for $release (trusted comment: $comment)" >&2
    return 1
  fi
  KIT_SIGNED_BY="$(printf '%s' "$id" | kit_display_id) (OpenSSL)"
  return 0
}

kit_verify_release() {
  local dir="$1" base="$2" repo="$3" tag="$4" min="$5" asset="$6"
  local release="$repo@$tag" rc=0 want got
  if ! curl -fsSL --proto '=https' --tlsv1.2 "$base/SHA256SUMS.txt" -o "$dir/SHA256SUMS.txt"; then
    echo "download failed: $base/SHA256SUMS.txt" >&2
    return 1
  fi
  if [ "${ROBOTS17_INSECURE_SKIP_SIGNATURE:-}" = 1 ]; then
    echo "WARNING: ROBOTS17_INSECURE_SKIP_SIGNATURE=1 is set: NOT checking the signature of $release" >&2
  elif curl -fsSL --proto '=https' --tlsv1.2 "$base/SHA256SUMS.txt.minisig" -o "$dir/SHA256SUMS.txt.minisig" 2>/dev/null; then
    kit_verify_signature "$dir" "$dir/SHA256SUMS.txt" "$dir/SHA256SUMS.txt.minisig" "$release" || rc=$?
    case "$rc" in
      0) echo "SHA256SUMS.txt: good signature by release key $KIT_SIGNED_BY" ;;
      2)
        if kit_version_ge "${tag#[vV]}" "$min"; then
          echo "refusing $release: its SHA256SUMS.txt is signed, but neither minisign nor OpenSSL 3 is" >&2
          echo "installed to check the signature (LibreSSL, as macOS ships, cannot). Install minisign" >&2
          echo "(brew install minisign, apt install minisign) and run this again, or set" >&2
          echo "ROBOTS17_INSECURE_SKIP_SIGNATURE=1 to install without checking it, at your own risk." >&2
          return 1
        fi
        echo "WARNING: neither minisign nor OpenSSL 3 is installed, so the signature of SHA256SUMS.txt" >&2
        echo "WARNING: cannot be checked; checking the archive's SHA-256 only." >&2
        ;;
      *)
        echo "refusing $release (ROBOTS17_INSECURE_SKIP_SIGNATURE=1 overrides this, at your own risk)" >&2
        return 1
        ;;
    esac
  elif kit_version_ge "${tag#[vV]}" "$min"; then
    echo "refusing $release: it has no SHA256SUMS.txt.minisig, and releases from $min on are signed" >&2
    echo "(ROBOTS17_INSECURE_SKIP_SIGNATURE=1 overrides this, at your own risk)" >&2
    return 1
  else
    echo "note: $release predates signed releases ($min); checking SHA-256 only" >&2
  fi
  want="$(awk -v f="$asset" '$2 == f || $2 == "*" f { print $1; exit }' "$dir/SHA256SUMS.txt")"
  if [ -z "$want" ]; then
    echo "$asset is missing from SHA256SUMS.txt" >&2
    return 1
  fi
  if command -v sha256sum >/dev/null 2>&1; then
    got="$(sha256sum "$dir/$asset" | awk '{ print $1 }')"
  elif command -v shasum >/dev/null 2>&1; then
    got="$(shasum -a 256 "$dir/$asset" | awk '{ print $1 }')"
  else
    got="$(openssl dgst -sha256 -r "$dir/$asset" | awk '{ print $1 }')"
  fi
  if [ "$got" != "$want" ]; then
    echo "checksum mismatch for $asset: got $got, want $want" >&2
    return 1
  fi
}
# <<< kit install_verify.sh

# Everything runs from main, called on the last line, so a truncated download runs nothing.
main() {
  OS="$(uname -s)"
  ARCH="$(uname -m)"
  case "$OS-$ARCH" in
    Linux-x86_64)                LABEL="linux-x86_64" ;;
    Linux-aarch64 | Linux-arm64) LABEL="linux-aarch64" ;;
    Darwin-arm64)                LABEL="macos-aarch64" ;;
    *) echo "Unsupported platform: $OS-$ARCH" >&2; exit 1 ;;
  esac

  EFFECTIVE_MIN_SIGNED="$MIN_SIGNED"
  if [ "$VERSION" = "latest" ]; then
    LATEST_JSON="$(curl -fsSL --proto '=https' --tlsv1.2 "https://api.github.com/repos/$REPO/releases/latest")"
    RAW_TAG="$(printf '%s\n' "$LATEST_JSON" | awk 'match($0, /"tag_name"[[:space:]]*:[[:space:]]*"[^"]*"/) { s = substr($0, RSTART, RLENGTH); sub(/^.*"tag_name"[[:space:]]*:[[:space:]]*"/, "", s); sub(/"$/, "", s); print s; exit }')"
    VER="${RAW_TAG#[vV]}"
    # Never allow a spoofed/downgraded "latest" response to bypass Ed25519 signature verification.
    EFFECTIVE_MIN_SIGNED="0.0.0"
  else
    VER="${VERSION#[vV]}"
  fi
  [ -n "$VER" ] || { echo "could not find the latest dam release" >&2; exit 1; }
  if ! printf '%s\n' "$VER" | grep -Eq '^[0-9]+\.[0-9]+\.[0-9]+$'; then
    echo "invalid release version: '$VER' (expected X.Y.Z)" >&2
    exit 1
  fi
  TAG="v$VER"
  BASE="https://github.com/$REPO/releases/download/$TAG"
  ASSET="dam-$VER-$LABEL.tar.gz"

  TMP="$(mktemp -d)"
  trap 'rm -rf "$TMP"' EXIT
  echo "Downloading dam $TAG ($LABEL)..."
  curl -fsSL --proto '=https' --tlsv1.2 "$BASE/$ASSET" -o "$TMP/$ASSET"
  kit_verify_release "$TMP" "$BASE" "$REPO" "$TAG" "$EFFECTIVE_MIN_SIGNED" "$ASSET"
  tar -xzf "$TMP/$ASSET" -C "$TMP"
  mkdir -p "$BIN_DIR"
  for bin in "$TMP/dam-$VER-$LABEL/bin/"*; do
    install -m 755 "$bin" "$BIN_DIR/$(basename "$bin")"
  done
  echo "Installed dam $TAG (+ providers) -> $BIN_DIR"
  "$BIN_DIR/dam" version
}

main "$@"
