# shellcheck shell=bash
# Shared setup for the scripts/smoke*.sh suites. Sourced, never run:
#
#   . "$(dirname "$0")/lib/common.sh"
#   smoke_init NAME "${1:-}"
#
# smoke_init NAME [DAM]  sets ROOT (the repository), DAM (the dam binary as an absolute
#                        path; default build/dam), BIN_DIR (its directory, where the
#                        provider plugins are looked up) and TMP (a fresh directory), and
#                        installs an EXIT trap that runs the on_exit hooks (last first),
#                        stops everything `start` started and removes TMP (KEEP=1 keeps it).
# on_exit CMD...         run CMD (one string, eval'ed) when the script exits
# fail MSG               print FAIL: MSG and exit 1
# skip MSG               print SKIP: MSG and exit 0
# expect_ok PAT CMD...   CMD must exit 0 and print something matching PAT (ERE)
# expect_fail PAT CMD... CMD must exit non-zero and print PAT
# expect_rc RC PAT CMD.. CMD must exit RC and print PAT
# expect_no PAT CMD...   CMD's output must not match PAT (its exit status is ignored)
# free_port              print an unused loopback TCP port
# start CMD...           run CMD in the background (output under $TMP/logs), stopped on exit
# wait_port PORT [PATH]  wait until http://127.0.0.1:PORT/PATH answers
# wait_tcp PORT          wait until 127.0.0.1:PORT accepts a TCP connection
# start_mock VAR NAME [ARG...]  start tests/mock_NAME.py on a free port, store the
#                        port in VAR and wait for it
# ctl PORT JSON          POST JSON to a mock's /_ctl
# fake_curl              write a curl wrapper to $TMP/fakecurl (put it first on PATH
#                        for the commands to watch); it logs every argv to
#                        $TMP/curl-argv.log and every stdin to $TMP/curl-stdin.log.
#                        REAL_CURL is the real one, which ctl and wait_port use
# destroy_stacks DIR...  on exit: `dam destroy ./infra.dcf` in each DIR that has one, and
#                        stop the services dam started there (.dam/services/*.pid)

SMOKE_PIDS=()
SMOKE_HOOKS=()

smoke_init() {
  local name="$1" dam="${2:-}"
  exec </dev/null
  ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
  [[ -n "$dam" ]] || dam="$ROOT/build/dam"
  [[ -e "$dam" ]] || fail "no dam binary at $dam (run just build, or pass its path)"
  DAM="$(cd "$(dirname "$dam")" && pwd)/$(basename "$dam")"
  # shellcheck disable=SC2034  # for the suites that source this file
  BIN_DIR="$(dirname "$DAM")"
  TMP="$(mktemp -d "${TMPDIR:-/tmp}/dam-$name.XXXXXX")"
  mkdir -p "$TMP/logs"
  trap smoke_cleanup EXIT
}

on_exit() { SMOKE_HOOKS+=("$1"); }

smoke_cleanup() {
  local i p
  for ((i = ${#SMOKE_HOOKS[@]} - 1; i >= 0; i--)); do eval "${SMOKE_HOOKS[$i]}" >/dev/null 2>&1 || true; done
  for p in ${SMOKE_PIDS[@]+"${SMOKE_PIDS[@]}"}; do kill "$p" 2>/dev/null || true; done
  for p in ${SMOKE_PIDS[@]+"${SMOKE_PIDS[@]}"}; do wait "$p" 2>/dev/null || true; done
  if [[ "${KEEP:-0}" == 1 ]]; then echo "kept $TMP"; else rm -rf "$TMP"; fi
}

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

skip() {
  echo "SKIP: $*"
  exit 0
}

# smoke_run RC_VAR OUT_VAR CMD...: runs CMD, keeping its exit status and output.
smoke_run() {
  local __rc=0 __out
  __out="$("${@:3}" 2>&1)" || __rc=$?
  printf -v "$1" '%s' "$__rc"
  printf -v "$2" '%s' "$__out"
}

expect_ok() {
  local pat="$1" rc out
  shift
  smoke_run rc out "$@"
  [[ $rc -eq 0 ]] || { echo "$out" >&2; fail "exit $rc from: $*"; }
  grep -E -- "$pat" >/dev/null <<<"$out" || { echo "$out" >&2; fail "output lacks /$pat/: $*"; }
}

expect_fail() {
  local pat="$1" rc out
  shift
  smoke_run rc out "$@"
  [[ $rc -ne 0 ]] || { echo "$out" >&2; fail "expected a non-zero exit from: $*"; }
  grep -E -- "$pat" >/dev/null <<<"$out" || { echo "$out" >&2; fail "output lacks /$pat/: $*"; }
}

expect_rc() {
  local want="$1" pat="$2" rc out
  shift 2
  smoke_run rc out "$@"
  [[ $rc -eq $want ]] || { echo "$out" >&2; fail "exit $rc (want $want) from: $*"; }
  grep -E -- "$pat" >/dev/null <<<"$out" || { echo "$out" >&2; fail "output lacks /$pat/: $*"; }
}

expect_no() {
  local pat="$1" rc out
  shift
  smoke_run rc out "$@"
  if grep -E -- "$pat" >/dev/null <<<"$out"; then
    echo "$out" >&2
    fail "output has /$pat/: $*"
  fi
}

free_port() {
  python3 -c 'import socket; s = socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1])'
}

start() {
  "$@" >"$TMP/logs/$(basename "$1")-$RANDOM.log" 2>&1 &
  SMOKE_PIDS+=("$!")
}

wait_port() {
  local i
  for i in $(seq 1 200); do
    if "${REAL_CURL:-curl}" -s -o /dev/null "http://127.0.0.1:$1/${2:-}"; then return 0; fi
    sleep 0.05
  done
  fail "nothing answers on port $1"
}

wait_tcp() {
  local i
  for i in $(seq 1 100); do
    if python3 -c "import socket,sys; socket.create_connection(('127.0.0.1', int(sys.argv[1])), 0.2)" "$1" 2>/dev/null; then return 0; fi
    sleep 0.1
  done
  fail "nothing listening on port $1"
}

start_mock() {
  local var="$1" name="$2" port
  shift 2
  port="$(free_port)"
  start python3 "$ROOT/tests/mock_$name.py" "$port" "$@"
  printf -v "$var" '%s' "$port"
  wait_port "$port" _log
}

ctl() { "${REAL_CURL:-curl}" -sS -X POST -d "$2" "http://127.0.0.1:$1/_ctl" >/dev/null; }

fake_curl() {
  REAL_CURL="$(command -v curl)"
  mkdir -p "$TMP/fakecurl"
  cat >"$TMP/fakecurl/curl" <<EOF
#!/bin/sh
printf '%s\n' "\$*" >>"$TMP/curl-argv.log"
tee -a "$TMP/curl-stdin.log" | "$REAL_CURL" "\$@"
EOF
  chmod +x "$TMP/fakecurl/curl"
}

destroy_stacks() {
  local d
  # Hooks run last first: the destroy, then the leftover services.
  for d in "$@"; do
    on_exit "for f in '$d'/.dam/services/*.pid; do [ -f \"\$f\" ] && kill \"\$(cut -d'|' -f1 \"\$f\")\"; done"
    on_exit "[ -f '$d/infra.dcf' ] && (cd '$d' && '$DAM' destroy ./infra.dcf --yes)"
  done
}
