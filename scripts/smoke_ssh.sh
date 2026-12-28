#!/usr/bin/env bash
# dam remote SSH/systemd smoke: deploys into a throwaway Fedora container that runs
# systemd and sshd (podman --systemd=always), so no real server is needed.
#
#   0. the dial/door/desk providers answer a remote delete with 400 for invalid props and
#      502 for an unreachable host, never "deleted";
#   1. dial.server as root: install from the GitHub release (checksum verified), systemd
#      unit, health from the host, idempotent plan, version pin -> update -> downgrade, the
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
# container image and the dial/door/desk releases. Picks free host ports for sshd and the
# three services.
#
# Usage: scripts/smoke_ssh.sh [path/to/dam]   (default: build/dam; providers beside it)
set -euo pipefail

for c in podman ssh ssh-keygen curl; do
  command -v "$c" >/dev/null 2>&1 || { echo "skipped: $c not found"; exit 0; }
done
. "$(dirname "$0")/lib/common.sh"
smoke_init ssh "${1:-}"
CTR="dam-smoke-ssh-$$"
IMG="localhost/dam-smoke-ssh:latest"
PROV_PIDS=""
on_exit 'podman rm -f "$CTR"'
destroy_stacks "$TMP/stack"
on_exit 'for p in $PROV_PIDS; do kill "$p"; done'

# A private known_hosts so the test never touches ~/.ssh/known_hosts: dam's providers
# find `ssh` on PATH, so a wrapper first on PATH adds the option to every connection.
mkdir -p "$TMP/bin" "$TMP/img" "$TMP/stack"
cat > "$TMP/bin/ssh" << EOF
#!/bin/sh
exec "$(command -v ssh)" -o UserKnownHostsFile="$TMP/known_hosts" "\$@"
EOF
chmod +x "$TMP/bin/ssh"
export PATH="$TMP/bin:$BIN_DIR:$PATH"
export DAM_TOOLS_DIR="$TMP/tools"

echo "### 0. destroy of a remote service fails while the service may still run"
# Props that fail validation -> 400, an unreachable host -> 502; never {"exists":false}.
del_status() { # PORT BODY -> HTTP status of POST /delete
  curl -sS -o "$TMP/del.json" -w '%{http_code}' -X POST -H 'Content-Type: application/json' --data "$2" "http://127.0.0.1:$1/delete"
}
for spec in "dial dial.server" "door door.server" "desk desk.control_plane" "desk desk.agent"; do
  read -r prov kind <<<"$spec"
  pport="$(free_port)"
  "$BIN_DIR/dam-provider-$prov" --port "$pport" >/dev/null 2>&1 &
  PROV_PIDS="$PROV_PIDS $!"
  for _ in $(seq 1 50); do curl -fsS "http://127.0.0.1:$pport/health" >/dev/null 2>&1 && break; sleep 0.1; done
  bad='{"kind":"'"$kind"'","props":{"host":"-oProxyCommand=touch /tmp/dam-pwned","name":"n","server":"http://127.0.0.1:1","token":"t"}}'
  code=$(del_status "$pport" "$bad")
  [ "$code" = 400 ] || fail "$kind: delete with an invalid host returned $code, want 400: $(cat "$TMP/del.json")"
  grep 'props.host' "$TMP/del.json" >/dev/null || fail "$kind: 400 does not name props.host: $(cat "$TMP/del.json")"
  down='{"kind":"'"$kind"'","props":{"host":"127.0.0.1","ssh_port":1,"name":"n","server":"http://127.0.0.1:1","token":"t"}}'
  code=$(del_status "$pport" "$down")
  [ "$code" = 502 ] || fail "$kind: delete with an unreachable host returned $code, want 502: $(cat "$TMP/del.json")"
done
for p in $PROV_PIDS; do kill "$p" 2>/dev/null || true; done
PROV_PIDS=""
echo "delete errors OK"

KEY="$TMP/id_test"
ssh-keygen -q -t ed25519 -N '' -f "$KEY" -C dam-smoke-ssh
cp "$KEY.pub" "$TMP/img/authorized_keys"
cat > "$TMP/img/Containerfile" << 'EOF'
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
podman build -q -t "$IMG" "$TMP/img" >/dev/null
# Each service listens on the same port inside the container as on the host, so the
# addresses dam computes (desk.agent's server) work on both sides.
P_SSH="$(free_port)" P_DIAL="$(free_port)" P_DOOR="$(free_port)" P_DESK="$(free_port)"
podman run -d --name "$CTR" --systemd=always -p "$P_SSH:22" -p "$P_DIAL:$P_DIAL" -p "$P_DOOR:$P_DOOR" -p "$P_DESK:$P_DESK" "$IMG" >/dev/null
on_host() { ssh -o BatchMode=yes -o LogLevel=ERROR -o StrictHostKeyChecking=accept-new -p "$P_SSH" -i "$KEY" root@127.0.0.1 "$@"; }
for _ in $(seq 1 30); do on_host true 2>/dev/null && break; sleep 1; done
on_host '[ -d /run/systemd/system ]' || fail "systemd is not running in the test host"

cd "$TMP/stack"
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
    ssh_port = $P_SSH
    user = "$1"
    key = "$KEY"
    port = $P_DIAL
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
dam apply --yes ./infra.dcf | tail -1
healthy "$P_DIAL" /v1/sys/health
on_host 'systemctl is-active --quiet dial' || fail "dial unit not active"
no_token_in_unit "latest"
latest=$(on_host '/usr/local/bin/dial version' | awk '{print $2}')
idempotent "root"
older=$(curl -fsSL "https://api.github.com/repos/17robots/dial/releases?per_page=5" |
  python3 -c 'import json,sys; t=[r["tag_name"].lstrip("v") for r in json.load(sys.stdin)]; print(t[1])')
stack root "version = \"$older\"
    root_token = \"smoke-root-token\""
# A new pin changes the stack's props, so it plans as an update (drift is judged
# against the props last applied).
plan_tail | grep "1 update" >/dev/null || fail "version pin did not plan an update: $(plan_tail)"
dam apply --yes ./infra.dcf | tail -1
on_host '/usr/local/bin/dial version' | grep " $older" >/dev/null || fail "remote dial was not changed to $older"
no_token_in_unit "pinned $older"
on_host 'systemctl stop dial'
plan_tail | grep "1 drift" >/dev/null || fail "stopped service did not show drift"
dam apply --yes ./infra.dcf | tail -1
on_host 'systemctl is-active --quiet dial' || fail "apply did not restart the stopped service"
dam destroy --yes ./infra.dcf | tail -1
on_host '[ ! -f /etc/systemd/system/dial.service ]' || fail "destroy left the unit behind"
echo "root OK (dial $latest, pinned $older)"

echo "### 2. non-root deploy user with sudo: dial, door, desk control plane + agent"
on_host 'rm -rf /var/lib/dial'
stack deploy '' "  gate {
    kind = \"door.server\"
    host = \"127.0.0.1\"
    ssh_port = $P_SSH
    user = \"deploy\"
    key = \"$KEY\"
    port = $P_DOOR
    dev = true
  }
  cp {
    kind = \"desk.control_plane\"
    host = \"127.0.0.1\"
    ssh_port = $P_SSH
    user = \"deploy\"
    key = \"$KEY\"
    port = $P_DESK
    token = \"smoke-desk-token\"
  }
  worker {
    kind = \"desk.agent\"
    depends_on = [\"cp\"]
    host = \"127.0.0.1\"
    ssh_port = $P_SSH
    user = \"deploy\"
    key = \"$KEY\"
    name = \"edge-1\"
    server = \"\${ref.cp.addr}\"
    token = \"smoke-desk-token\"
  }"
dam apply --yes ./infra.dcf | tail -1
healthy "$P_DIAL" /v1/sys/health
healthy "$P_DOOR" /v1/health
healthy "$P_DESK" /api/v1/health
on_host 'systemctl is-active --quiet dial && systemctl is-active --quiet door' || fail "units not active"
on_host 'systemctl is-active --quiet desk-server && systemctl is-active --quiet desk-agent-edge-1' || fail "desk units not active"
nodes=""
for _ in $(seq 1 20); do
  nodes=$(curl -fsS -H "Authorization: Bearer smoke-desk-token" "http://127.0.0.1:$P_DESK/api/v1/nodes" 2>/dev/null || true)
  echo "$nodes" | grep edge-1 >/dev/null && break
  sleep 1
done
echo "$nodes" | grep edge-1 >/dev/null || fail "remote desk agent did not register: $nodes"
idempotent "deploy"
on_host 'systemctl restart dial'
sleep 2
curl -fsS "http://127.0.0.1:$P_DIAL/v1/sys/health" | grep "\"sealed\":false" >/dev/null || fail "dial dev server came back sealed after a systemd restart"
dam destroy --yes ./infra.dcf | tail -1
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
    port = $P_SSH
    user = "deploy"
    key = "$KEY"
    path = "/home/deploy/notes.txt"
    content = "hello from dam\n"
    reload_cmd = "[[ 1 == 1 ]] && echo \"\$0\" > /home/deploy/reload-shell"
  }
  banner {
    kind = "ssh.file"
    host = "127.0.0.1"
    port = $P_SSH
    user = "deploy"
    key = "$KEY"
    sudo = true
    path = "/etc/dam-banner"
    content = "managed by dam\n"
  }
  ticker {
    kind = "ssh.systemd_unit"
    host = "127.0.0.1"
    port = $P_SSH
    user = "deploy"
    key = "$KEY"
    name = "dam-ticker"
    exec_start = "/bin/sh -c 'while true; do date > /tmp/dam-ticker; sleep 5; done'"
  }
}
EOF
dam apply --yes ./infra.dcf | tail -1
on_host 'stat -c %U /home/deploy/notes.txt' | grep '^deploy$' >/dev/null || fail "ssh.file without sudo should be owned by the login user"
on_host 'cat /etc/dam-banner' | grep 'managed by dam' >/dev/null || fail "ssh.file with sudo = true did not write /etc"
on_host 'cat /home/deploy/reload-shell' | grep 'bash$' >/dev/null || fail "reload_cmd did not run in the login shell: $(on_host 'cat /home/deploy/reload-shell' 2>&1)"
on_host 'systemctl is-active --quiet dam-ticker' || fail "ssh.systemd_unit not active"
idempotent "ssh kinds"
dam destroy --yes ./infra.dcf | tail -1
on_host '[ ! -f /etc/systemd/system/dam-ticker.service ]' || fail "ssh.systemd_unit left behind"
echo "ssh kinds OK"

echo "### 4. sudo that needs a password"
stack deploy ''
dam apply --yes ./infra.dcf | tail -1
on_host 'rm /etc/sudoers.d/deploy'
if out=$(dam destroy --yes ./infra.dcf 2>&1); then fail "destroy reported success although sudo fails: $(echo "$out" | tail -1)"; fi
echo "$out" | grep "a password is required" >/dev/null || fail "destroy error is not the sudo error: $(echo "$out" | tail -1)"
on_host 'systemctl is-active --quiet dial' || fail "dial should still run after the failed destroy"
on_host "echo 'deploy ALL=(ALL) NOPASSWD: ALL' > /etc/sudoers.d/deploy"
dam destroy --yes ./infra.dcf | tail -1
on_host 'systemctl is-active --quiet dial' && fail "destroy after fixing sudo left dial running"
on_host 'rm /etc/sudoers.d/deploy'
out=$(dam apply --yes ./infra.dcf 2>&1 || true)
echo "$out" | grep "a password is required" >/dev/null || fail "expected a clear sudo error, got: $(echo "$out" | tail -1)"
echo "$out" | grep "post-quantum" >/dev/null && fail "ssh notices leaked into the error"
rm -f infra.dcf
echo "sudo error OK"

echo "DAM SSH SMOKE PASSED"
