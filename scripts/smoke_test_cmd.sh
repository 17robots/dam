#!/usr/bin/env bash
# End-to-end checks for `dam test` (docs/testing.md), offline: every provider
# is mocked or local, and nothing listens on the endpoints the stacks name.
#
#   1. the example (examples/testing) passes, as text and as --json
#   2. failed assertions, a value unknown at plan, a missing output and an
#      unmatched expect_error each fail their run with a message, exit 1
#   3. a mocked provider and an overridden resource or data source are never
#      called; the same stack without the mock fails to reach its provider
#   4. the runs share one state; whatever they applied is destroyed at the
#      end, also after a failed run, and no temporary state is left behind
#   5. vars: a run's beat the file's, which beat --var
#   6. discovery: a directory's *.test.dcf and tests/*.test.dcf, --filter,
#      and a malformed test file is an error
#   7. an apply run that reaches a real provider is refused (naming the
#      providers and resources) unless --allow-real or `allow_real = true`
#   8. a real object (a local file) is deleted by its provider at cleanup, also
#      when a later run overrode its address, or an earlier run's mock made it
#   9. a failed cleanup keeps the state, lists the objects left and prints a
#      `dam destroy` command that finishes the job
#
# Usage: scripts/smoke_test_cmd.sh [path/to/dam]
set -euo pipefail

. "$(dirname "$0")/lib/common.sh"
smoke_init test-cmd "${1:-}"

# dam test keeps its throwaway state under TMPDIR: point it into TMP to see
# that nothing is left there.
STATE_TMP="$TMP/state-tmp"
mkdir -p "$STATE_TMP"
dt() { TMPDIR="$STATE_TMP" "$DAM" test "$@"; }

echo "== 1. the example passes"
expect_ok '5 passed, 0 failed' dt "$ROOT/examples/testing"
expect_ok '"ok":true,.*"passed":5,"failed":0' dt "$ROOT/examples/testing" --json
expect_ok 'PASS rejects_bad_env \(plan\)' dt "$ROOT/examples/testing/tests/web.test.dcf"
expect_ok 'PASS large_only_in_prod \(plan\)' dt "$ROOT/examples/testing/tests/web.test.dcf"

# A stack on an HTTP provider nothing answers (port 9), plus a local file.
W="$TMP/w"
mkdir -p "$W/tests" "$W/out"
cat >"$W/stack.dcf" <<EOF
name = cmd-test
providers = [ { kind = http, name = cloud, endpoint = "http://127.0.0.1:9" } ]
inputs {
  size { type = string, default = small }
  note { type = string, default = default }
}
data {
  image { kind = cloud.image, family = debian }
}
resources {
  net { kind = cloud.network, cidr = "10.1.0.0/16" }
  vm {
    kind = cloud.vm
    size = "\${input.size}"
    image = "\${data.image.id}"
    network = "\${ref.net.id}"
  }
  note { kind = local.file, path = "$W/out/note.txt", content = "\${input.note} on \${ref.vm.ip}" }
}
outputs {
  ip = "\${ref.vm.ip}"
  note = "\${ref.note.path}"
}
EOF

echo "== 2. failures are reported per run"
cat >"$W/tests/fail.test.dcf" <<'EOF'
stack = ../stack.dcf
allow_real = true
mock_providers { cloud { defaults { network { id = net-1 }, vm { ip = "10.1.0.5" } } } }
override_data { image { outputs { id = img-1 } } }
runs {
  too_early {
    command = plan
    assert = { value = "${output.ip}", condition { regex = ".*" } }
  }
  applied {
    assert = [
      { value = "${output.ip}", condition { cidr_within = ["10.9.0.0/16"] }, message = "the vm is in 10.9/16" },
      { value = "${output.missing}", condition { regex = ".*" } },
      { value = "${ref.vm.image}", condition { in = [img-1] } },
    ]
  }
  wrong_error {
    command = plan
    vars { size = huge }
    expect_error = "no such size"
  }
  no_error {
    command = plan
    expect_error = "anything"
  }
}
EOF
expect_rc 1 'FAIL too_early \(plan\)' dt "$W/tests/fail.test.dcf"
expect_rc 1 'output.ip\}: unknown until apply' dt "$W/tests/fail.test.dcf"
expect_rc 1 "the vm is in 10.9/16 \(got '10.1.0.5'\)" dt "$W/tests/fail.test.dcf"
expect_rc 1 "the stack has no output 'missing'" dt "$W/tests/fail.test.dcf"
expect_no 'img-1' dt "$W/tests/fail.test.dcf"
expect_rc 1 "expected an error matching 'anything', but the plan succeeded" dt "$W/tests/fail.test.dcf"
expect_rc 1 '0 passed, 4 failed' dt "$W/tests/fail.test.dcf"
expect_rc 1 '"name":"applied","command":"apply","ok":false' dt "$W/tests/fail.test.dcf" --json
[[ ! -e "$W/out/note.txt" ]] || fail "the failed file's local file was not destroyed"

echo "== 3. mocks and overrides never reach the provider"
cat >"$W/tests/mocked.test.dcf" <<'EOF'
stack = ../stack.dcf
allow_real = true
mock_providers { cloud { defaults { network { id = net-1 }, vm { ip = "10.1.0.5" } } } }
override_data { image { outputs { id = img-7 } } }
runs {
  plan_all {
    command = plan
    assert = [
      { value = "${plan.vm.action}", condition { in = [create] } },
      { value = "${plan.nothing.action}", condition { in = [none] } },
      { value = "${data.image.id}", condition { in = [img-7] } },
    ]
  }
  apply_all {
    assert = [
      { value = "${ref.net.id}", condition { in = [net-1] } },
      { value = "${ref.vm.network}", condition { in = [net-1] }, message = "props flow through the mock" },
      { value = "ip=${output.ip}", condition { regex = "ip=10[.]1[.]0[.]5" } },
      { value = "${output.note}", condition { regex = ".*/out/note.txt" } },
    ]
  }
  resize {
    command = plan
    vars { size = large }
    assert = [
      { value = "${plan.vm.action}", condition { in = [update] } },
      { value = "${plan.net.action}", condition { in = [none] } },
    ]
  }
  // A run-level override shows once the run creates or updates the object.
  override_one {
    vars { size = large }
    override_resource { vm { outputs { ip = "10.1.0.99" } } }
    assert = [
      { value = "${output.ip}", condition { in = ["10.1.0.99"] } },
      { value = "${plan.vm.action}", condition { in = [update] } },
    ]
  }
}
EOF
expect_ok '4 passed, 0 failed' dt "$W/tests/mocked.test.dcf"
[[ ! -e "$W/out/note.txt" ]] || fail "the local file the runs applied was not destroyed"

cat >"$W/tests/unmocked.test.dcf" <<'EOF'
stack = ../stack.dcf
override_data { image { outputs { id = img-7 } } }
runs {
  apply_all {}
}
EOF
expect_rc 1 "run 'apply_all' \\(apply\\) would reach real providers: cloud: cloud.network 'net', cloud: cloud.vm 'vm', local: local.file 'note'" dt "$W/tests/unmocked.test.dcf"
expect_rc 1 "create 'net': provider 'cloud': failed to connect" dt "$W/tests/unmocked.test.dcf" --allow-real

cat >"$W/tests/override.test.dcf" <<'EOF'
stack = ../stack.dcf
override_data { image { outputs { id = img-7 } } }
override_resource {
  net { outputs { id = net-9 } }
  vm { outputs { ip = "10.1.0.7" } }
}
runs {
  apply_all {
    assert = { value = "${ref.vm.network}", condition { in = [net-9] } }
  }
}
EOF
expect_ok '1 passed, 0 failed' dt "$W/tests/override.test.dcf" --allow-real

echo "== 4. cleanup after a failed run, and no state left behind"
cat >"$W/tests/cleanup.test.dcf" <<'EOF'
stack = ../stack.dcf
allow_real = true
mock_providers = [cloud]
override_data { image { outputs { id = img-7 } } }
override_resource { net { outputs { id = n } }, vm { outputs { ip = "10.1.0.8" } } }
runs {
  make { assert = { value = "${ref.note.path}", condition { regex = ".*note.txt" } } }
  break_it {
    vars { size = tiny }
    assert = { value = "${ref.vm.size}", condition { in = [large] }, message = "size is large" }
  }
}
EOF
expect_rc 1 'PASS make \(apply\)' dt "$W/tests/cleanup.test.dcf"
expect_rc 1 'size is large \(got .tiny.\)' dt "$W/tests/cleanup.test.dcf"
[[ ! -e "$W/out/note.txt" ]] || fail "a failed run's objects were not destroyed"
leftover="$(find "$STATE_TMP" -mindepth 1 -maxdepth 1 | head -1)"
[[ -z "$leftover" ]] || fail "dam test left temporary state behind: $leftover"

echo "== 5. vars precedence"
cat >"$W/tests/vars.test.dcf" <<'EOF'
stack = ../stack.dcf
mock_providers = [cloud]
override_data { image { outputs { id = img-7 } } }
override_resource { net { outputs { id = n } }, vm { outputs { ip = "10.1.0.8" } } }
vars { note = from-file }
runs {
  file_wins {
    command = plan
    assert = [
      { value = "${input.note}", condition { in = [from-file] } },
      { value = "${input.size}", condition { in = [from-cli] } },
    ]
  }
  run_wins {
    command = plan
    vars { note = from-run }
    assert = { value = "${input.note}", condition { in = [from-run] } }
  }
}
EOF
expect_ok '2 passed, 0 failed' dt "$W/tests/vars.test.dcf" --var note=from-cli --var size=from-cli

echo "== 6. discovery, --filter and malformed files"
expect_rc 1 'tests/vars.test.dcf' dt "$W"
expect_ok '2 passed, 0 failed \(1 file\)' dt "$W" --filter vars --var size=from-cli
cat >"$W/top.test.dcf" <<'EOF'
stack = stack.dcf
mock_providers = [cloud]
override_data { image { outputs { id = img-7 } } }
override_resource { net { outputs { id = n } }, vm { outputs { ip = "10.1.0.8" } } }
runs { top { command = plan } }
EOF
expect_ok 'PASS top \(plan\)' dt "$W" --filter top
cat >"$W/tests/bad.test.dcf" <<'EOF'
stack = ../stack.dcf
runs { one { comand = plan } }
EOF
expect_rc 1 "ERROR run 'one': unknown key 'comand'" dt "$W" --filter bad
cat >"$W/tests/badcond.test.dcf" <<'EOF'
stack = ../stack.dcf
runs { one { assert { value = "${output.ip}", condition { regx = "a" } } } }
EOF
expect_rc 1 "unknown predicate 'regx'" dt "$W" --filter badcond
expect_rc 1 'no \*.test.dcf files found' dt "$W" --filter nothing-matches
expect_rc 1 'no such file or directory' dt "$W/nope"
leftover="$(find "$STATE_TMP" -mindepth 1 -maxdepth 1 | head -1)"
[[ -z "$leftover" ]] || fail "dam test left temporary state behind: $leftover"

echo "== 7. apply runs on real providers need --allow-real or allow_real = true"
R="$TMP/r"
mkdir -p "$R/out"
cat >"$R/stack.dcf" <<EOF
name = real-objects
providers = [ { kind = http, name = cloud, endpoint = "http://127.0.0.1:9" } ]
resources {
  f { kind = local.file, path = "$R/out/f.txt", content = real }
  vm { kind = cloud.vm, size = small }
}
EOF
cat >"$R/guard.test.dcf" <<'EOF'
stack = stack.dcf
mock_providers = [cloud]
runs {
  look { command = plan }
  make {}
}
EOF
expect_rc 1 "run 'make' \\(apply\\) would reach real providers: local: local.file 'f'; .*--allow-real or .allow_real = true. .*\\(nothing was run\\)" dt "$R/guard.test.dcf"
[[ ! -e "$R/out/f.txt" ]] || fail "a refused file ran"
# Overriding f covers it; a plan run needs no opt-in.
cat >"$R/covered.test.dcf" <<'EOF'
stack = stack.dcf
mock_providers = [cloud]
override_resource { f { outputs { path = x } } }
runs {
  look { command = plan }
  make {}
}
EOF
expect_ok '2 passed, 0 failed' dt "$R/covered.test.dcf"
[[ ! -e "$R/out/f.txt" ]] || fail "an overridden file was made"
expect_ok '2 passed, 0 failed' dt "$R/guard.test.dcf" --allow-real
[[ ! -e "$R/out/f.txt" ]] || fail "the real file was not deleted at cleanup"

echo "== 8. real objects get a real delete, whatever the runs overrode"
cat >"$R/later.test.dcf" <<'EOF'
stack = stack.dcf
allow_real = true
mock_providers = [cloud]
runs {
  real { assert { value = "${ref.f.path}", condition { regex = ".*/f.txt" } } }
  overridden { override_resource { f { outputs { path = mocked } } } }
}
EOF
expect_ok '2 passed, 0 failed' dt "$R/later.test.dcf"
[[ ! -e "$R/out/f.txt" ]] || fail "a real file a later run overrode was left behind"
cat >"$R/earlier.test.dcf" <<'EOF'
stack = stack.dcf
allow_real = true
mock_providers = [cloud]
runs {
  mocked {
    override_resource { f { outputs { path = mocked } } }
    assert { value = "${ref.f.path}", condition { in = [mocked] } }
  }
  real { assert { value = "${ref.f.path}", condition { regex = ".*/f.txt" }, message = "the real provider made f" } }
}
EOF
expect_ok '2 passed, 0 failed' dt "$R/earlier.test.dcf"
[[ ! -e "$R/out/f.txt" ]] || fail "a real file made after a mock was left behind"

echo "== 9. a failed cleanup keeps the state and says how to finish"
cat >"$R/keep.dcf" <<EOF
name = keep
inputs { msg = hi }
resources {
  f {
    kind = local.file
    path = "$R/out/keep.txt"
    content = "\${input.msg}"
    lifecycle { prevent_destroy = true }
  }
}
EOF
cat >"$R/keep.test.dcf" <<'EOF'
stack = keep.dcf
allow_real = true
runs { make { vars { msg = kept } } }
EOF
out="$(dt "$R/keep.test.dcf" 2>&1)" && { echo "$out" >&2; fail "a failed cleanup exits 0"; }
kept="$(find "$STATE_TMP" -mindepth 1 -maxdepth 1 -name 'dam-test-*')"
[[ -n "$kept" && -f "$kept/state.db" ]] || { echo "$out" >&2; fail "the test state was not kept"; }
grep -F "cleanup: destroy failed: refusing to destroy 'f': lifecycle.prevent_destroy is true; the test state is kept in $kept" >/dev/null <<<"$out" ||
  { echo "$out" >&2; fail "the kept state is not named"; }
grep -E "^ +f \(local.file\) id=" >/dev/null <<<"$out" || { echo "$out" >&2; fail "the object left is not listed"; }
retry="$(grep -A1 'retry the destroy with:' <<<"$out" | tail -1 | sed 's/^ *//')"
[[ "$retry" == "dam destroy "*" --state "*" --vars-file "* ]] || { echo "$out" >&2; fail "no retry command: $retry"; }
[[ -e "$R/out/keep.txt" ]] || fail "the object the destroy refused is gone"
# The retry finishes the job once the stack allows the destroy.
sed 's/prevent_destroy = true/prevent_destroy = false/' "$R/keep.dcf" >"$R/keep.dcf.new"
mv "$R/keep.dcf.new" "$R/keep.dcf"
eval "\"\$DAM\" ${retry#dam }" >/dev/null || fail "the retry command failed: $retry"
[[ ! -e "$R/out/keep.txt" ]] || fail "the retry left the object"
rm -rf "$kept"
# --json carries the same.
sed 's/prevent_destroy = false/prevent_destroy = true/' "$R/keep.dcf" >"$R/keep.dcf.new"
mv "$R/keep.dcf.new" "$R/keep.dcf"
expect_rc 1 '"kept_dir":".*","retry":"dam destroy .*","leaked":\["f \(local.file\) id=' dt "$R/keep.test.dcf" --json
rm -rf "$STATE_TMP"/dam-test-* "$R/out/keep.txt"
leftover="$(find "$STATE_TMP" -mindepth 1 -maxdepth 1 | head -1)"
[[ -z "$leftover" ]] || fail "dam test left temporary state behind: $leftover"

echo "PASS: dam test"
