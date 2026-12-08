#!/usr/bin/env bash
# dam remote SSH/systemd smoke: deploys into a throwaway Fedora container that runs
# systemd and sshd (podman --systemd=always), so no real server is needed.
#
#   0. the dial/door/desk providers answer a remote delete with 400 for invalid props and
#      502 for an unreachable host, never "deleted";
#   1. dial.server as root: install from the GitHub release (checksum verified), systemd
#      unit, health from the host, idempotent plan, version pin -> drift -> downgrade, the
#      root token never in the unit or `systemctl show` (env and flag mode),
#      a stopped service -> drift -> restart, destroy removes the unit;
#   2. the same as a non-root `deploy` user with passwordless sudo, plus door.server and a
#      desk control plane with an agent that must register as a node;
#   3. ssh.* kinds as `deploy`: ssh.systemd_unit (sudo by default), ssh.file in the
#      user's home (no sudo, a bash-only reload_cmd in the login shell) and in /etc
#      (sudo = true);
#   4. a sudo that needs a password fails at once with a clear error, and `dam destroy`
#      fails (the service keeps running and stays in state) instead of reporting success.
#
# Needs podman (rootless is fine), ssh, ssh-keygen, curl and network access for the
# container image and the dial/door/desk releases. Uses ports 2222, 17600, 18300, 19300
# and 18951-18954.
#
# Usage: scripts/smoke_ssh.sh [path/to/dam]   (default: build/dam; providers beside it)
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
DAM_BIN="$(realpath "${1:-$ROOT/build/dam}")"
for c in podman ssh ssh-keygen curl; do
  command -v "$c" >/dev/null 2>&1 || { echo "skipped: $c not found"; exit 0; }
done

TMPD="$(mktemp -d "${TMPDIR:-/tmp}/dam-smoke-ssh.XXXXXX")"
CTR="dam-smoke-ssh-$$"
IMG="localhost/dam-smoke-ssh:latest"
PROV_PIDS=""
cleanup() {
  for p in $PROV_PIDS; do kill "$p" 2>/dev/null || true; done
  [ -f "$TMPD/stack/infra.dcf" ] && (cd "$TMPD/stack" && dam destroy ./infra.dcf >/dev/null 2>&1) || true
  podman rm -f "$CTR" >/dev/null 2>&1 || true
  [ "${KEEP:-0}" = 1 ] && echo "kept $TMPD" || rm -rf "$TMPD"
}
trap cleanup EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }

# A private known_hosts so the test never touches ~/.ssh/known_hosts: dam's providers
# find `ssh` on PATH, so a wrapper first on PATH adds the option to every connection.
mkdir -p "$TMPD/bin" "$TMPD/img" "$TMPD/stack"
cat > "$TMPD/bin/ssh" << EOF
#!/bin/sh
exec "$(command -v ssh)" -o UserKnownHostsFile="$TMPD/known_hosts" "\$@"
EOF
chmod +x "$TMPD/bin/ssh"
export PATH="$TMPD/bin:$(dirname "$DAM_BIN"):$PATH"
export DAM_TOOLS_DIR="$TMPD/tools"

echo "### 0. destroy of a remote service fails while the service may still run"
# Props that fail validation -> 400, an unreachable host -> 502; never {"exists":false}.
PDIR="$(dirname "$DAM_BIN")"
del_status() { # PORT BODY -> HTTP status of POST /delete
  curl -sS -o "$TMPD/del.json" -w '%{http_code}' -X POST -H 'Content-Type: application/json' --data "$2" "http://127.0.0.1:$1/delete"
}
pport=18951
for spec in "dial dial.server" "door door.server" "desk desk.control_plane" "desk desk.agent"; do
  set -- $spec
  "$PDIR/dam-provider-$1" --port "$pport" >/dev/null 2>&1 &
  PROV_PIDS="$PROV_PIDS $!"
  for _ in $(seq 1 50); do curl -fsS "http://127.0.0.1:$pport/health" >/dev/null 2>&1 && break; sleep 0.1; done
  bad='{"kind":"'"$2"'","props":{"host":"-oProxyCommand=touch /tmp/dam-pwned","name":"n","server":"http://127.0.0.1:1","token":"t"}}'
  code=$(del_status "$pport" "$bad")
  [ "$code" = 400 ] || fail "$2: delete with an invalid host returned $code, want 400: $(cat "$TMPD/del.json")"
  grep 'props.host' "$TMPD/del.json" >/dev/null || fail "$2: 400 does not name props.host: $(cat "$TMPD/del.json")"
  down='{"kind":"'"$2"'","props":{"host":"127.0.0.1","ssh_port":1,"name":"n","server":"http://127.0.0.1:1","token":"t"}}'
  code=$(del_status "$pport" "$down")
  [ "$code" = 502 ] || fail "$2: delete with an unreachable host returned $code, want 502: $(cat "$TMPD/del.json")"
  pport=$((pport + 1))
done
for p in $PROV_PIDS; do kill "$p" 2>/dev/null || true; done
PROV_PIDS=""
echo "delete errors OK"

KEY="$TMPD/id_test"
ssh-keygen -q -t ed25519 -N '' -f "$KEY" -C dam-smoke-ssh
cp "$KEY.pub" "$TMPD/img/authorized_keys"
cat > "$TMPD/img/Containerfile" << 'EOF'
FROM registry.fedoraproject.org/fedora:41
RUN dnf -y install systemd openssh-server curl tar gzip coreutils sudo procps-ng && dnf clean all
RUN systemctl enable sshd && mkdir -p /root/.ssh && chmod 700 /root/.ssh \
 && useradd -m deploy && mkdir -p /home/deploy/.ssh && chmod 700 /home/deploy/.ssh \
 && echo 'deploy ALL=(ALL) NOPASSWD: ALL' > /etc/sudoers.d/deploy
COPY authorized_keys /root/.ssh/authorized_keys
COPY authorized_keys /home/deploy/.ssh/authorized_keys
RUN chmod 600 /root/.ssh/authorized_keys /home/deploy/.ssh/authorized_keys \
 && chown -R deploy:deploy /home/deploy/.ssh
STOPSIGNAL SIGRTMIN+3
CMD ["/sbin/init"]
EOF
echo "### building the systemd + sshd test host"
podman build -q -t "$IMG" "$TMPD/img" >/dev/null
podman run -d --name "$CTR" --systemd=always -p 2222:22 -p 18300:18300 -p 19300:19300 -p 17600:17600 "$IMG" >/dev/null
on_host() { ssh -o BatchMode=yes -o LogLevel=ERROR -o StrictHostKeyChecking=accept-new -p 2222 -i "$KEY" root@127.0.0.1 "$@"; }
for _ in $(seq 1 30); do on_host true 2>/dev/null && break; sleep 1; done
on_host '[ -d /run/systemd/system ]' || fail "systemd is not running in the test host"

cd "$TMPD/stack"
# stack USER EXTRA_DIAL_LINE [EXTRA_RESOURCES]
stack() {
  cat > infra.dcf << EOF
//@schema \$dam/stack
name = "ssh-smoke"
state = ".dam/state.db"
resources {
  vault {
    kind = "dial.server"
    host = "127.0.0.1"
    ssh_port = 2222
    user = "$1"
    key = "$KEY"
    port = 18300
    dev = true
    $2
  }
${3:-}
}
EOF
}
plan_tail() { dam plan ./infra.dcf 2>&1 | tail -1; }
idempotent() { plan_tail | grep "0 create, 0 update, 0 drift, 0 destroy" >/dev/null || fail "$1: re-plan not idempotent: $(plan_tail)"; }
healthy() { curl -fsS "http://127.0.0.1:$1$2" >/dev/null || fail "port $1 not healthy"; }

# The root token must never be in the world-readable unit or `systemctl show`, whether dial
# reads it from the environment (new releases) or gets --root-token ${DAM_SECRET_1} (older).
no_token_in_unit() {
  if on_host 'cat /etc/systemd/system/dial.service; systemctl show dial' | grep smoke-root-token >/dev/null; then
    fail "$1: root token in the unit or systemctl show"
  fi
  on_host 'stat -c %a /etc/dam/env/dial.env' | grep '^600$' >/dev/null || fail "$1: env file is not 0600"
}

echo "### 1. dial.server as root"
stack root 'root_token = "smoke-root-token"'
dam apply ./infra.dcf | tail -1
healthy 18300 /v1/sys/health
on_host 'systemctl is-active --quiet dial' || fail "dial unit not active"
no_token_in_unit "latest"
latest=$(on_host '/usr/local/bin/dial version' | awk '{print $2}')
idempotent "root"
older=$(curl -fsSL "https://api.github.com/repos/17robots/dial/releases?per_page=5" |
  python3 -c 'import json,sys; t=[r["tag_name"].lstrip("v") for r in json.load(sys.stdin)]; print(t[1])')
stack root "version = \"$older\"
    root_token = \"smoke-root-token\""
plan_tail | grep "1 drift" >/dev/null || fail "version pin did not show drift"
dam apply ./infra.dcf | tail -1
on_host '/usr/local/bin/dial version' | grep " $older" >/dev/null || fail "remote dial was not changed to $older"
no_token_in_unit "pinned $older"
on_host 'systemctl stop dial'
plan_tail | grep "1 drift" >/dev/null || fail "stopped service did not show drift"
dam apply ./infra.dcf | tail -1
on_host 'systemctl is-active --quiet dial' || fail "apply did not restart the stopped service"
dam destroy ./infra.dcf | tail -1
on_host '[ ! -f /etc/systemd/system/dial.service ]' || fail "destroy left the unit behind"
echo "root OK (dial $latest, pinned $older)"

echo "### 2. non-root deploy user with sudo: dial, door, desk control plane + agent"
on_host 'rm -rf /var/lib/dial'
stack deploy '' "  gate {
    kind = \"door.server\"
    host = \"127.0.0.1\"
    ssh_port = 2222
    user = \"deploy\"
    key = \"$KEY\"
    port = 19300
    dev = true
  }
  cp {
    kind = \"desk.control_plane\"
    host = \"127.0.0.1\"
    ssh_port = 2222
    user = \"deploy\"
    key = \"$KEY\"
    port = 17600
    token = \"smoke-desk-token\"
  }
  worker {
    kind = \"desk.agent\"
    depends_on = [\"cp\"]
    host = \"127.0.0.1\"
    ssh_port = 2222
    user = \"deploy\"
    key = \"$KEY\"
    name = \"edge-1\"
    server = \"\${ref.cp.addr}\"
    token = \"smoke-desk-token\"
  }"
dam apply ./infra.dcf | tail -1
healthy 18300 /v1/sys/health
healthy 19300 /v1/health
healthy 17600 /api/v1/health
on_host 'systemctl is-active --quiet dial && systemctl is-active --quiet door' || fail "units not active"
on_host 'systemctl is-active --quiet desk-server && systemctl is-active --quiet desk-agent-edge-1' || fail "desk units not active"
nodes=""
for _ in $(seq 1 20); do
  nodes=$(curl -fsS -H "Authorization: Bearer smoke-desk-token" http://127.0.0.1:17600/api/v1/nodes 2>/dev/null || true)
  echo "$nodes" | grep edge-1 >/dev/null && break
  sleep 1
done
echo "$nodes" | grep edge-1 >/dev/null || fail "remote desk agent did not register: $nodes"
idempotent "deploy"
on_host 'systemctl restart dial'
sleep 2
curl -fsS http://127.0.0.1:18300/v1/sys/health | grep "\"sealed\":false" >/dev/null || fail "dial dev server came back sealed after a systemd restart"
dam destroy ./infra.dcf | tail -1
on_host 'ls /etc/systemd/system/ | grep -E "^(dial|door|desk)" ' && fail "units left behind" || true
echo "deploy OK"

echo "### 3. ssh.* kinds as deploy"
cat > infra.dcf << EOF
//@schema \$dam/stack
name = "ssh-kinds"
state = ".dam/state.db"
resources {
  motd {
    kind = "ssh.file"
    host = "127.0.0.1"
    port = 2222
    user = "deploy"
    key = "$KEY"
    path = "/home/deploy/notes.txt"
    content = "hello from dam\n"
    reload_cmd = "[[ 1 == 1 ]] && echo \"\$0\" > /home/deploy/reload-shell"
  }
  banner {
    kind = "ssh.file"
    host = "127.0.0.1"
    port = 2222
    user = "deploy"
    key = "$KEY"
    sudo = true
    path = "/etc/dam-banner"
    content = "managed by dam\n"
  }
  ticker {
    kind = "ssh.systemd_unit"
    host = "127.0.0.1"
    port = 2222
    user = "deploy"
    key = "$KEY"
    name = "dam-ticker"
    exec_start = "/bin/sh -c 'while true; do date > /tmp/dam-ticker; sleep 5; done'"
  }
}
EOF
dam apply ./infra.dcf | tail -1
on_host 'stat -c %U /home/deploy/notes.txt' | grep '^deploy$' >/dev/null || fail "ssh.file without sudo should be owned by the login user"
on_host 'cat /etc/dam-banner' | grep 'managed by dam' >/dev/null || fail "ssh.file with sudo = true did not write /etc"
on_host 'cat /home/deploy/reload-shell' | grep 'bash$' >/dev/null || fail "reload_cmd did not run in the login shell: $(on_host 'cat /home/deploy/reload-shell' 2>&1)"
on_host 'systemctl is-active --quiet dam-ticker' || fail "ssh.systemd_unit not active"
idempotent "ssh kinds"
dam destroy ./infra.dcf | tail -1
on_host '[ ! -f /etc/systemd/system/dam-ticker.service ]' || fail "ssh.systemd_unit left behind"
echo "ssh kinds OK"

echo "### 4. sudo that needs a password"
stack deploy ''
dam apply ./infra.dcf | tail -1
on_host 'rm /etc/sudoers.d/deploy'
if out=$(dam destroy ./infra.dcf 2>&1); then fail "destroy reported success although sudo fails: $(echo "$out" | tail -1)"; fi
echo "$out" | grep "a password is required" >/dev/null || fail "destroy error is not the sudo error: $(echo "$out" | tail -1)"
on_host 'systemctl is-active --quiet dial' || fail "dial should still run after the failed destroy"
on_host "echo 'deploy ALL=(ALL) NOPASSWD: ALL' > /etc/sudoers.d/deploy"
dam destroy ./infra.dcf | tail -1
on_host 'systemctl is-active --quiet dial' && fail "destroy after fixing sudo left dial running"
on_host 'rm /etc/sudoers.d/deploy'
out=$(dam apply ./infra.dcf 2>&1 || true)
echo "$out" | grep "a password is required" >/dev/null || fail "expected a clear sudo error, got: $(echo "$out" | tail -1)"
echo "$out" | grep "post-quantum" >/dev/null && fail "ssh notices leaked into the error"
rm -f infra.dcf
echo "sudo error OK"

echo "DAM SSH SMOKE PASSED"
