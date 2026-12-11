#!/usr/bin/env bash
# Offline end-to-end test of `self-update` with release signatures: builds a fake tool
# against a copy of this kit package that trusts a throwaway key, serves its "releases"
# through a fake curl on PATH, and checks what self-update installs or refuses.
# Linux x86_64; needs dyn (or DYN="mise exec -- dyn"), openssl 3, tar and sha256sum.
# Usage: bash dyn/kit/scripts/self_update_signed_e2e.sh
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
kitsrc="$(cd "$here/.." && pwd)"
sign="$here/release_sign.sh"
read -r -a dyn <<< "${DYN:-dyn}"
if [ "$(uname -s)-$(uname -m)" != Linux-x86_64 ]; then
  echo "self_update_signed_e2e.sh: Linux x86_64 only; skipped"
  exit 0
fi
w="$(mktemp -d)"
trap 'rm -rf "$w"' EXIT
mkdir -p "$w/bin" "$w/rel" "$w/inst" "$w/keys" "$w/fake"

openssl genpkey -algorithm ed25519 -out "$w/keys/a.pem" 2>/dev/null
openssl genpkey -algorithm ed25519 -out "$w/keys/b.pem" 2>/dev/null
cp -r "$kitsrc" "$w/fake/kit"
echo "$(bash "$sign" public-key "$w/keys/a.pem") throwaway e2e key" > "$w/fake/kit/release_keys.txt"

# curl that serves https://github.com/17robots/fake/releases/download/vX/NAME from rel/vX/NAME
# (self-update passes only an allowlisted environment, so the path is baked in).
cat > "$w/bin/curl" <<EOF
#!/bin/sh
out=""; url=""
while [ \$# -gt 0 ]; do
  case "\$1" in
    -o) out="\$2"; shift 2 ;;
    --max-time) shift 2 ;;
    -*) shift ;;
    *) url="\$1"; shift ;;
  esac
done
path="\${url#https://github.com/17robots/fake/releases/download/}"
[ "\$path" != "\$url" ] || { echo "fake curl: unexpected url \$url" >&2; exit 6; }
f="$w/rel/\$path"
[ -f "\$f" ] || { echo "curl: (22) The requested URL returned error: 404" >&2; exit 22; }
if [ -n "\$out" ]; then cp "\$f" "\$out"; else cat "\$f"; fi
EOF
chmod +x "$w/bin/curl"

# The running binary: fake 1.0.0, whose first signed release is 1.0.1.
cat > "$w/fake/main.dyn" <<'EOF'
use "core/bytes"
use "heap/mem"
use "std/console"
use "std/process"
use kit "./kit"

fn main() i32 {
  program := process.start()
  arena := mem.arena_alloc(0)
  defer mem.arena_release(arena)
  args := program.args
  if args.len >= 2 && bytes.equal(args[1], "version") {
    console.println("fake 1.0.0")
    return 0
  }
  if args.len >= 2 && bytes.equal(args[1], "self-update") {
    return kit.run_self_update(arena, "17robots/fake", "fake", "1.0.0", "1.0.1", args[2..], "")
  }
  return 2
}
EOF
"${dyn[@]}" build "$w/fake" --release --output "$w/fake-1.0.0" >/dev/null

# release VERSION [unsigned|other-key|tamper-sums|tamper-archive]: a release whose binary
# is a script reporting VERSION.
release() {
  local v="$1" mode="${2:-}" d="$w/rel/v$1" name="fake-$1-linux-x86_64" comment
  mkdir -p "$d/$name/bin"
  printf '#!/bin/sh\necho "fake %s"\n' "$v" > "$d/$name/bin/fake"
  chmod +x "$d/$name/bin/fake"
  tar -C "$d" -czf "$d/$name.tar.gz" "$name"
  rm -rf "${d:?}/$name"
  (cd "$d" && sha256sum "$name.tar.gz" > SHA256SUMS.txt)
  comment="$(printf 'timestamp:1\tfile:SHA256SUMS.txt\tprehashed\trelease:17robots/fake@v%s' "$v")"
  case "$mode" in
    unsigned) ;;
    other-key) bash "$sign" sign "$w/keys/b.pem" "$d/SHA256SUMS.txt" "$comment" ;;
    *) bash "$sign" sign "$w/keys/a.pem" "$d/SHA256SUMS.txt" "$comment" ;;
  esac
  case "$mode" in
    tamper-sums) sed -i 's/^./0/' "$d/SHA256SUMS.txt" ;;
    tamper-archive) echo junk >> "$d/$name.tar.gz" ;;
  esac
}

fails=0
# scenario NAME installs|refuses VERSION [VAR=value...]
scenario() {
  local name="$1" expect="$2" v="$3" out rc=0 now
  shift 3
  cp "$w/fake-1.0.0" "$w/inst/fake"
  out="$(env PATH="$w/bin:$PATH" "$@" "$w/inst/fake" self-update "$v" 2>&1)" || rc=$?
  now="$("$w/inst/fake" version)"
  if { [ "$expect" = installs ] && [ "$rc" = 0 ] && [ "$now" = "fake $v" ]; } ||
    { [ "$expect" = refuses ] && [ "$rc" != 0 ] && [ "$now" = "fake 1.0.0" ]; }; then
    echo "PASS $name"
  else
    echo "FAIL $name (exit $rc, now '$now')" >&2
    fails=$((fails + 1))
  fi
  printf '%s\n' "$out" | sed 's/^/    /'
}

release 1.1.0
release 1.2.0 tamper-sums
release 1.3.0 unsigned
release 1.4.0 other-key
release 1.5.0 tamper-archive
release 0.9.0 unsigned

scenario "a signed release installs" installs 1.1.0
scenario "tampered SHA256SUMS.txt is refused" refuses 1.2.0
scenario "an unsigned release from min_signed on is refused" refuses 1.3.0
scenario "ROBOTS17_INSECURE_SKIP_SIGNATURE=1 installs it" installs 1.3.0 ROBOTS17_INSECURE_SKIP_SIGNATURE=1
scenario "a release signed by an unknown key is refused" refuses 1.4.0
scenario "an archive not matching the signed sums is refused" refuses 1.5.0
scenario "a downgrade to an unsigned release before min_signed installs" installs 0.9.0
scenario "a missing release is refused" refuses 2.0.0

[ "$fails" -eq 0 ] || { echo "$fails self-update e2e scenario(s) failed" >&2; exit 1; }
echo "self_update_signed_e2e.sh: all scenarios passed"
