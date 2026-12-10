#!/usr/bin/env bash
# End-to-end checks for remote module sources (`dam modules get`, dam.lock), offline:
# the sources are local git repositories and an archive served by python3 -m http.server.
#
#   1. a stack with remote modules does not load before `dam modules get`, and says so
#   2. `dam modules get` fetches git sources at a tag, a commit, a branch and a subdir
#      module (string and table forms), an HTTP archive pinned by sha256, and a remote
#      module a fetched module uses; it writes dam.lock and keeps no .git in the cache
#   3. plan and apply go through the modules
#   4. every load checks the lock: a source not in it, a cached tree edited after the
#      fetch, a missing cache and an archive pinned to another sha256 are refused
#   5. a moved branch stays at its locked commit until `dam modules get --update`;
#      a re-run keeps what is fetched, and drops a module the stack no longer uses
#   6. once fetched, plan, apply and `dam modules get` need neither git nor the network
#   7. an archive with a link or a path out of the tree, and one whose bytes are not
#      the pinned ones, are refused
#   8. a git module is fetched as committed: the user's git configuration (a smudge
#      filter, as git-lfs installs, and autocrlf) and global attributes do not apply
#
# Usage: scripts/smoke_modules.sh [path/to/dam]   (needs git, python3 and curl)
set -euo pipefail

. "$(dirname "$0")/lib/common.sh"
smoke_init modules "${1:-}"
command -v git >/dev/null || skip "git not installed"

SRC="$TMP/src"
W="$TMP/proj"
OUT="$TMP/out"
WWW="$TMP/www"
mkdir -p "$SRC" "$W/.git" "$OUT" "$WWW"

# Git with an identity of its own and none of the user's configuration.
g() {
  GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 git -C "$1" \
    -c user.name=dam-smoke -c user.email=smoke@example.invalid \
    -c commit.gpgsign=false -c tag.gpgsign=false -c init.defaultBranch=main "${@:2}"
}
sha256() { python3 -I -c 'import hashlib,sys; print(hashlib.sha256(open(sys.argv[1],"rb").read()).hexdigest())' "$1"; }
dam() { (cd "$W" && "$DAM" "$@"); }

# tags.git: a module the net module uses from its own remote source.
mkdir -p "$SRC/tags"
g "$SRC/tags" init -q
cat >"$SRC/tags/tags.dcf" <<EOF
name = tags
inputs {
  tag { type = string }
}
resources {
  t {
    kind = local.file
    path = "$OUT/tags-\${input.tag}.txt"
    content = "tags v1 \${input.tag}"
  }
}
EOF
g "$SRC/tags" add -A
g "$SRC/tags" commit -qm tags
g "$SRC/tags" tag v1

# net.git: net/main.dcf (with a local part and the remote tags module), at v1, v2 and dev.
mkdir -p "$SRC/net/net"
g "$SRC/net" init -q
net_module() {
  cat >"$SRC/net/net/main.dcf" <<EOF
name = net
inputs {
  tag { type = string }
}
modules {
  part { source = "./part.dcf", tag = "\${input.tag}" }
  tags { source = "git::file://$SRC/tags//tags.dcf?ref=v1", tag = "\${input.tag}" }
}
resources {
  f {
    kind = local.file
    path = "$OUT/net-\${input.tag}.txt"
    content = "net $1 \${input.tag}"
  }
}
outputs {
  path = "\${ref.f.path}"
}
EOF
  cat >"$SRC/net/net/part.dcf" <<EOF
name = part
inputs {
  tag { type = string }
}
resources {
  p {
    kind = local.file
    path = "$OUT/part-\${input.tag}.txt"
    content = "part $1"
  }
}
EOF
}
net_module v1
echo "not a module" >"$SRC/net/README"
g "$SRC/net" add -A
g "$SRC/net" commit -qm v1
g "$SRC/net" tag v1
V1="$(g "$SRC/net" rev-parse HEAD)"
net_module v2
g "$SRC/net" commit -qam v2
g "$SRC/net" tag v2
g "$SRC/net" checkout -qb dev
net_module dev1
g "$SRC/net" commit -qam dev1
DEV1="$(g "$SRC/net" rev-parse HEAD)"
g "$SRC/net" checkout -q main

# The archive: the v2 tree, served over HTTP.
(cd "$SRC/net" && g "$SRC/net" archive --format=tar.gz -o "$WWW/net-2.tar.gz" v2)
SUM="$(sha256 "$WWW/net-2.tar.gz")"
PORT="$(free_port)"
start python3 -I -m http.server "$PORT" --bind 127.0.0.1 --directory "$WWW"
wait_port "$PORT" net-2.tar.gz
URL="http://127.0.0.1:$PORT"

stack() {
  cat >"$W/infra.dcf" <<EOF
name = mods
modules {
  a { source = "git::file://$SRC/net//net?ref=v1", tag = a }
  b {
    source { git = "$SRC/net", ref = "$V1", path = "net/main.dcf" }
    tag = b
  }
  c { source = "git::$SRC/net//net/?ref=dev", tag = c }
  $1
}
outputs {
  a_path = "\${module.a.path}"
}
EOF
}
D_MOD="d { source = \"$URL/net-2.tar.gz//net?checksum=sha256:$SUM\", tag = d }"
stack "$D_MOD"

echo "== 1. no dam.lock yet"
expect_fail 'dam modules get' dam validate infra.dcf
expect_fail 'not found|usage' dam modules get missing.dcf
expect_fail 'usage: dam modules get' dam modules

echo "== 2. dam modules get"
expect_ok "fetched git::file://$SRC/net\\?ref=v1 \\(commit $V1\\)" dam modules get infra.dcf
[[ -f "$W/dam.lock" ]] || fail "no dam.lock"
grep -q "commit = \"$DEV1\"" "$W/dam.lock" || fail "dam.lock lacks the dev commit"
grep -q "sha256 = \"$SUM\"" "$W/dam.lock" || fail "dam.lock lacks the archive's sha256"
grep -q "git::file://$SRC/tags?ref=v1" "$W/dam.lock" || fail "dam.lock lacks the nested remote module"
[[ "$(grep -c 'hash = "sha256:' "$W/dam.lock")" -eq 5 ]] || fail "dam.lock: want 5 entries"
[[ -z "$(find "$W/.dam/modules" -name .git)" ]] || fail ".git in the module cache"
[[ -z "$(find "$W/.dam/modules" -name '.tmp-*')" ]] || fail "a fetch left its temporary directory"
cp "$W/dam.lock" "$TMP/lock.1"

echo "== 3. plan and apply through the modules"
expect_ok 'a/f' dam plan infra.dcf
expect_ok 'c/tags/t' dam plan infra.dcf
expect_ok '' dam apply infra.dcf
grep -qx 'net v1 a' "$OUT/net-a.txt" || fail "module a is not at v1"
grep -qx 'net v1 b' "$OUT/net-b.txt" || fail "module b is not at the v1 commit"
grep -qx 'net dev1 c' "$OUT/net-c.txt" || fail "module c is not at dev"
grep -qx 'net v2 d' "$OUT/net-d.txt" || fail "module d is not the archive"
grep -qx 'part dev1' "$OUT/part-c.txt" || fail "the local part of module c"
grep -qx 'tags v1 d' "$OUT/tags-d.txt" || fail "the nested remote module of d"
expect_ok "net-a.txt" dam output a_path

echo "== 4. every load checks the lock"
A_DIR="$(dirname "$(grep -rl 'net v1 \${input.tag}' "$W/.dam/modules" | head -n 1)")"
echo "# edited" >>"$A_DIR/main.dcf"
expect_fail 'no longer matches' dam plan infra.dcf
expect_ok 'fetched' dam modules get infra.dcf
cmp -s "$W/dam.lock" "$TMP/lock.1" || fail "a re-fetch at the locked commits changed dam.lock"
expect_ok '' dam validate infra.dcf
rm -rf "$(dirname "$A_DIR")"
expect_fail 'has not been fetched' dam validate infra.dcf
expect_ok 'fetched' dam modules get infra.dcf
stack "$D_MOD
  e { source = \"git::file://$SRC/net//net?ref=v2\", tag = e }"
expect_fail 'is not in .*dam.lock.*dam modules get' dam validate infra.dcf
OTHER="0000000000000000000000000000000000000000000000000000000000000000"
stack "d { source = \"$URL/net-2.tar.gz//net?checksum=sha256:$OTHER\", tag = d }"
expect_fail 'pinned to sha256' dam validate infra.dcf
expect_fail "not the pinned $OTHER; refusing it" dam modules get infra.dcf
cmp -s "$W/dam.lock" "$TMP/lock.1" || fail "a refused fetch changed dam.lock"
stack "$D_MOD"
expect_ok '' dam validate infra.dcf

echo "== 5. moved refs wait for --update"
g "$SRC/net" checkout -q dev
net_module dev2
g "$SRC/net" commit -qam dev2
DEV2="$(g "$SRC/net" rev-parse HEAD)"
g "$SRC/net" checkout -q main
expect_ok "kept    git::$SRC/net\\?ref=dev \\(commit $DEV1\\)" dam modules get infra.dcf
cmp -s "$W/dam.lock" "$TMP/lock.1" || fail "dam modules get moved a ref without --update"
expect_ok "updated git::$SRC/net\\?ref=dev \\($DEV1 -> $DEV2\\)" dam modules get infra.dcf --update
grep -q "commit = \"$DEV2\"" "$W/dam.lock" || fail "--update did not move dev"
grep -q "commit = \"$V1\"" "$W/dam.lock" || fail "--update moved a tag"
expect_ok '~ c/f' dam plan infra.dcf
expect_ok '' dam apply infra.dcf
grep -qx 'net dev2 c' "$OUT/net-c.txt" || fail "module c is not at dev2"
# A module the stack no longer uses leaves the lock and the cache.
before="$(find "$W/.dam/modules" -mindepth 1 -maxdepth 1 | wc -l | tr -d ' ')"
stack ""
expect_ok '' dam modules get infra.dcf
grep -q "net-2.tar.gz" "$W/dam.lock" && fail "the dropped archive is still in dam.lock"
after="$(find "$W/.dam/modules" -mindepth 1 -maxdepth 1 | wc -l | tr -d ' ')"
[[ "$after" -eq $((before - 1)) ]] || fail "the dropped archive's tree is still cached ($before -> $after)"
stack "$D_MOD"
expect_ok "fetched $URL/net-2.tar.gz" dam modules get infra.dcf

echo "== 6. offline once fetched"
mv "$SRC" "$TMP/src.gone"
kill "${SMOKE_PIDS[0]}" 2>/dev/null || true
wait "${SMOKE_PIDS[0]}" 2>/dev/null || true
expect_ok 'kept .*net-2.tar.gz' env PATH=/nonexistent "$DAM" modules get "$W/infra.dcf"
expect_ok '0 create, 0 update, 0 drift, 0 destroy, 12 unchanged' dam plan infra.dcf
expect_ok '' dam apply infra.dcf
expect_fail 'cannot|failed|not found' dam modules get infra.dcf --update
mv "$TMP/src.gone" "$SRC"

echo "== 7. unsafe or tampered archives"
PORT2="$(free_port)"
start python3 -I -m http.server "$PORT2" --bind 127.0.0.1 --directory "$WWW"
URL2="http://127.0.0.1:$PORT2"
python3 -I - "$WWW" <<'EOF'
import io, sys, tarfile
www = sys.argv[1]
def make(name, entries):
    with tarfile.open(f"{www}/{name}", "w:gz") as t:
        for (n, kind, body) in entries:
            i = tarfile.TarInfo(n)
            if kind == "file":
                i.size = len(body)
                t.addfile(i, io.BytesIO(body))
            elif kind == "sym":
                i.type = tarfile.SYMTYPE
                i.linkname = body
                t.addfile(i)
            elif kind == "hard":
                i.type = tarfile.LNKTYPE
                i.linkname = body
                t.addfile(i)
main = (b"name = m\n")
make("sym.tar.gz", [("main.dcf", "file", main), ("evil.dcf", "sym", "/etc/passwd")])
make("hard.tar.gz", [("main.dcf", "file", main), ("evil.dcf", "hard", "main.dcf")])
make("dotdot.tar.gz", [("main.dcf", "file", main), ("../escape.dcf", "file", main)])
make("abs.tar.gz", [("main.dcf", "file", main), ("/tmp/escape.dcf", "file", main)])
EOF
wait_port "$PORT2" sym.tar.gz
for bad in sym hard dotdot abs; do
  s="$(sha256 "$WWW/$bad.tar.gz")"
  stack "x { source = \"$URL2/$bad.tar.gz?checksum=sha256:$s\" }"
  expect_fail 'refusing archive entry' dam modules get infra.dcf
done
[[ -z "$(find "$TMP" -name escape.dcf)" ]] || fail "an archive entry escaped its tree"
# The bytes changed under the same URL.
cp "$WWW/net-2.tar.gz" "$WWW/swap.tar.gz"
s="$(sha256 "$WWW/swap.tar.gz")"
cp "$WWW/sym.tar.gz" "$WWW/swap.tar.gz"
stack "x { source = \"$URL2/swap.tar.gz//net?checksum=sha256:$s\", tag = x }"
expect_fail "not the pinned $s; refusing it" dam modules get infra.dcf
[[ -z "$(find "$W/.dam/modules" -name '.tmp-*')" ]] || fail "a refused fetch left its temporary directory"

echo "== 8. the user's git filters, eol settings and attributes do not apply"
mkdir -p "$SRC/filt"
g "$SRC/filt" init -q
printf 'name = filt\n// clean text\n' >"$SRC/filt/main.dcf"
printf '*.dcf filter=fake\n' >"$SRC/filt/.gitattributes"
g "$SRC/filt" add -A
g "$SRC/filt" commit -qm filt
g "$SRC/filt" tag v1
# A global configuration with a required smudge filter (as `git lfs install` writes)
# and autocrlf, and global attributes asking for CRLF.
mkdir -p "$TMP/xdg/git"
cat >"$TMP/fake-gitconfig" <<'EOF'
[filter "fake"]
	smudge = sed s/clean/SMUDGED/
	clean = cat
	required = true
[core]
	autocrlf = true
EOF
printf '* text eol=crlf\n' >"$TMP/xdg/git/attributes"
userenv() { env GIT_CONFIG_GLOBAL="$TMP/fake-gitconfig" XDG_CONFIG_HOME="$TMP/xdg" "$@"; }
# The setup bites: git archive with that configuration changes the file.
userenv git -C "$SRC/filt" archive --format=tar v1 main.dcf | tar -xOf - main.dcf | grep -q SMUDGED ||
  fail "the fake filter does not apply to a plain git archive"
F="$TMP/filtproj"
mkdir -p "$F"
cat >"$F/infra.dcf" <<EOF
name = filt-top
modules {
  m { source = "git::file://$SRC/filt//main.dcf?ref=v1" }
}
EOF
expect_ok "fetched git::file://$SRC/filt\\?ref=v1" userenv sh -c 'cd "$1" && "$2" modules get infra.dcf' _ "$F" "$DAM"
got="$(find "$F/.dam/modules" -name main.dcf -exec cat {} \;)"
[[ "$got" == "$(printf 'name = filt\n// clean text')" ]] || fail "the cached module is not the committed file: $(printf '%q' "$got")"
# The same tree hash as a fetch without that configuration.
h1="$(grep -A3 "filt?ref=v1" "$F/dam.lock" | grep hash)"
rm -rf "$F/.dam" "$F/dam.lock"
expect_ok "fetched git::file://$SRC/filt\\?ref=v1" sh -c 'cd "$1" && GIT_CONFIG_GLOBAL=/dev/null "$2" modules get infra.dcf' _ "$F" "$DAM"
h2="$(grep -A3 "filt?ref=v1" "$F/dam.lock" | grep hash)"
[[ -n "$h1" && "$h1" == "$h2" ]] || fail "the tree hash depends on the user's git configuration: $h1 / $h2"

echo "PASS: smoke_modules"
