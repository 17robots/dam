# Install script for `<tool> self-update`, embedded by self_update.dyn.
# Usage: sh -c "$script" self-update EXE BIN VERSION ASSET BASE_URL SHA256
# Downloads, verifies and swaps in a release. Stdout lists the files written.
# SHA256 is the archive's checksum from the release's SHA256SUMS.txt, which
# self_update.dyn has downloaded and checked against its signature
# (SHA256SUMS.txt.minisig) first; this script trusts only that value.
set -e
[ $# -eq 6 ] || { echo "usage: self-update EXE BIN VERSION ASSET BASE_URL SHA256" >&2; exit 2; }
P=$1; B=$2; V=$3; A=$4; BASE=$5; WANT=$6
case "$V" in
  *"
"*) echo "invalid version: $V" >&2; exit 2 ;;
esac
printf '%s\n' "$V" | grep -Eq '^[0-9]+\.[0-9]+\.[0-9]+$' || { echo "invalid version: $V" >&2; exit 2; }
case "$WANT" in
  *[!0-9a-f]*) echo "not a SHA-256: $WANT" >&2; exit 2 ;;
esac
[ ${#WANT} -eq 64 ] || { echo "not a SHA-256: $WANT" >&2; exit 2; }
D=$(dirname "$P")
for c in curl tar; do
  command -v "$c" >/dev/null 2>&1 || { echo "$c not found" >&2; exit 1; }
done
[ -w "$D" ] || { echo "no write permission for $D (re-run with sudo)" >&2; exit 1; }
T=$(mktemp -d)
STAGE_DIR=""
trap 'rm -rf "$T"; [ -n "$STAGE_DIR" ] && rm -rf "$STAGE_DIR"' EXIT
curl -fsSL --proto '=https' --tlsv1.2 --max-time 300 -o "$T/a.tgz" "$BASE/$A.tar.gz" ||
  { echo "download failed: $BASE/$A.tar.gz" >&2; exit 1; }
if command -v sha256sum >/dev/null 2>&1; then
  GOT=$(sha256sum "$T/a.tgz" | awk '{print $1}')
else
  GOT=$(shasum -a 256 "$T/a.tgz" | awk '{print $1}')
fi
[ "$GOT" = "$WANT" ] || { echo "checksum mismatch: got $GOT want $WANT" >&2; exit 1; }
tar -tzf "$T/a.tgz" > "$T/tar.list" || { echo "failed to inspect archive" >&2; exit 1; }
while IFS= read -r entry; do
  [ -n "$entry" ] || continue
  case "$entry" in
    /*|..|../*|*/..|*/../*)
      echo "refusing archive with unsafe path: $entry" >&2
      exit 1
      ;;
  esac
done < "$T/tar.list"
TAR_OPTS=""
if tar --help 2>&1 | grep -q -- '--no-same-owner'; then
  TAR_OPTS="--no-same-owner"
fi
# shellcheck disable=SC2086
tar $TAR_OPTS -xzf "$T/a.tgz" -C "$T"
[ -f "$T/$A/bin/$B" ] || { echo "archive has no bin/$B" >&2; exit 1; }
NEWV=$("$T/$A/bin/$B" version 2>/dev/null | awk '{print $2}')
NEWV=${NEWV#v}
[ "$NEWV" = "$V" ] || { echo "downloaded $B reports version '$NEWV', expected $V" >&2; exit 1; }
# The main binary replaces the running one (whatever it is named); companion
# files (e.g. dam's provider plugins) go beside it.
dst() { if [ "$1" = "$B" ]; then printf '%s' "$P"; else printf '%s/%s' "$D" "$1"; fi; }
STAGE_DIR=$(mktemp -d "$D/.self-update.XXXXXX")
mkdir -p "$STAGE_DIR/new" "$STAGE_DIR/bak"
# Stage everything first (with backups of existing files) so a failure leaves the current install untouched.
for f in "$T/$A"/bin/*; do
  [ -f "$f" ] || continue
  t=$(dst "$(basename "$f")")
  tbn=$(basename "$t")
  cp "$f" "$STAGE_DIR/new/$tbn"
  chmod 755 "$STAGE_DIR/new/$tbn"
  if [ -e "$t" ]; then
    cp -p "$t" "$STAGE_DIR/bak/$tbn"
  fi
done
: > "$T/swapped"
: > "$T/installed"
for f in "$T/$A"/bin/*; do
  [ -f "$f" ] || continue
  t=$(dst "$(basename "$f")")
  tbn=$(basename "$t")
  if ! mv -f "$STAGE_DIR/new/$tbn" "$t"; then
    while IFS= read -r st; do
      stbn=$(basename "$st")
      if [ -e "$STAGE_DIR/bak/$stbn" ]; then
        mv -f "$STAGE_DIR/bak/$stbn" "$st" 2>/dev/null || true
      else
        rm -f "$st" 2>/dev/null || true
      fi
    done < "$T/swapped"
    echo "failed to install $t (restored previous files)" >&2
    exit 1
  fi
  printf '%s\n' "$t" >> "$T/swapped"
  printf '%s\n' "$t" >> "$T/installed"
done
cat "$T/installed"
