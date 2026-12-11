# Install script for `<tool> self-update`, embedded by self_update.dyn.
# Usage: sh -c "$script" self-update EXE BIN VERSION ASSET BASE_URL SHA256
# Downloads, verifies and swaps in a release. Stdout lists the files written.
# SHA256 is the archive's checksum from the release's SHA256SUMS.txt, which
# self_update.dyn has downloaded and checked against its signature
# (SHA256SUMS.txt.minisig) first; this script trusts only that value.
set -e
[ $# -eq 6 ] || { echo "usage: self-update EXE BIN VERSION ASSET BASE_URL SHA256" >&2; exit 2; }
P=$1; B=$2; V=$3; A=$4; BASE=$5; WANT=$6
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
trap 'rm -rf "$T"; rm -f "$D"/.*.self-update.$$' EXIT
curl -fsSL --max-time 300 -o "$T/a.tgz" "$BASE/$A.tar.gz" ||
  { echo "download failed: $BASE/$A.tar.gz" >&2; exit 1; }
if command -v sha256sum >/dev/null 2>&1; then
  GOT=$(sha256sum "$T/a.tgz" | awk '{print $1}')
else
  GOT=$(shasum -a 256 "$T/a.tgz" | awk '{print $1}')
fi
[ "$GOT" = "$WANT" ] || { echo "checksum mismatch: got $GOT want $WANT" >&2; exit 1; }
tar -xzf "$T/a.tgz" -C "$T"
[ -f "$T/$A/bin/$B" ] || { echo "archive has no bin/$B" >&2; exit 1; }
NEWV=$("$T/$A/bin/$B" version 2>/dev/null | awk '{print $2}')
NEWV=${NEWV#v}
[ "$NEWV" = "$V" ] || { echo "downloaded $B reports version '$NEWV', expected $V" >&2; exit 1; }
# The main binary replaces the running one (whatever it is named); companion
# files (e.g. dam's provider plugins) go beside it.
dst() { if [ "$1" = "$B" ]; then printf '%s' "$P"; else printf '%s/%s' "$D" "$1"; fi; }
# Stage everything first so a failure leaves the current install untouched.
for f in "$T/$A"/bin/*; do
  t=$(dst "$(basename "$f")")
  install -m 755 "$f" "$D/.$(basename "$t").self-update.$$"
done
for f in "$T/$A"/bin/*; do
  t=$(dst "$(basename "$f")")
  mv -f "$D/.$(basename "$t").self-update.$$" "$t"
  echo "$t"
done
