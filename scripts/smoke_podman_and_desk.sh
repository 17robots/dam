#!/usr/bin/env bash
set -euo pipefail

DAM="${1:-./build/dam}"
PROV="${2:-./build/dam-provider-podman}"
DESK="${3:-/home/mdray/17robots/desk/build/desk}"

TMP_DIR="$(mktemp -d /tmp/dam-podman-desk.XXXXXX)"
DAM_DB="$TMP_DIR/dam.db"
DESK_DB="$TMP_DIR/desk.db"
PROV_PORT="18935"
PROV_PID=""
NET_NAME="dam_e2e_net_$$"
VOL_NAME="dam_e2e_vol_$$"

cleanup() {
  "$DESK" down --state "$DESK_DB" >/dev/null 2>&1 || true
  if [[ -f "$TMP_DIR/infra.dcf" ]]; then
    "$DAM" destroy "$TMP_DIR/infra.dcf" --state "$DAM_DB" >/dev/null 2>&1 || true
  fi
  if [[ -n "$PROV_PID" ]]; then
    kill "$PROV_PID" 2>/dev/null || true
    wait "$PROV_PID" 2>/dev/null || true
  fi
  podman volume rm -f "$VOL_NAME" >/dev/null 2>&1 || true
  podman network rm -f "$NET_NAME" >/dev/null 2>&1 || true
  rm -rf "$TMP_DIR"
}
trap cleanup EXIT

echo "==> 1. Start pure-Dyn dam-provider-podman plugin on :$PROV_PORT"
"$PROV" --port "$PROV_PORT" >"$TMP_DIR/provider.log" 2>&1 &
PROV_PID=$!
for _ in $(seq 1 30); do
  if curl -sf "http://127.0.0.1:$PROV_PORT/health" >/dev/null 2>&1; then
    break
  fi
  sleep 0.1
done
curl -sf "http://127.0.0.1:$PROV_PORT/health" | grep '"provider":"podman"' >/dev/null

echo "==> 2. dam provisions REAL Podman network + volume + emits desk_env.dcf"
cat > "$TMP_DIR/infra.dcf" <<DCF
name = podman-e2e

providers = [
  { kind = http, name = podman, endpoint = "http://127.0.0.1:$PROV_PORT" }
]

inputs {
  env { type = string, default = prod }
  out_dir { type = string, default = "$TMP_DIR/handoff" }
}

resources {
  handoff_dir {
    kind = local.dir
    props {
      path = "\${input.out_dir}"
    }
  }

  app_net {
    kind = podman.network
    props {
      name = "$NET_NAME"
    }
  }

  app_vol {
    kind = podman.volume
    props {
      name = "$VOL_NAME"
    }
  }

  desk_env_dcf {
    kind = local.template_dcf
    props {
      path = "\${ref.handoff_dir.path}/infra_env.dcf"
      data {
        INFRA_ENV = "\${input.env}"
        PODMAN_NETWORK = "\${ref.app_net.name}"
        PODMAN_VOLUME = "\${ref.app_vol.name}"
        PODMAN_MOUNTPOINT = "\${ref.app_vol.mountpoint}"
      }
    }
  }
}

outputs {
  network = "\${ref.app_net.name}"
  volume = "\${ref.app_vol.name}"
  mountpoint = "\${ref.app_vol.mountpoint}"
  desk_env_file = "\${ref.desk_env_dcf.path}"
}
DCF

"$DAM" apply "$TMP_DIR/infra.dcf" --state "$DAM_DB"
podman network exists "$NET_NAME"
podman volume exists "$VOL_NAME"
grep -q "PODMAN_NETWORK = $NET_NAME" "$TMP_DIR/handoff/infra_env.dcf"

echo "==> 3. Real Podman drift detection & auto-repair (delete volume externally via podman)"
podman volume rm -f "$VOL_NAME" >/dev/null
"$DAM" plan "$TMP_DIR/infra.dcf" --state "$DAM_DB" | grep '1 drift' >/dev/null
"$DAM" apply "$TMP_DIR/infra.dcf" --state "$DAM_DB"
podman volume exists "$VOL_NAME"

echo "==> 4. Hand off dam's generated DCF directly into desk via pure DCF \`use\`"
cat > "$TMP_DIR/cluster.dcf" <<DCF
name = dam-plus-desk
provider = local
workloads = [
  {
    name = app
    namespace = prod
    runtime = process
    cmd = [/bin/sh, "-c", "echo net=\$PODMAN_NETWORK vol=\$PODMAN_VOLUME && sleep 60"]
    replicas = 1
    env {
      use "$TMP_DIR/handoff/infra_env.dcf"
    }
  }
]
DCF

"$DESK" apply "$TMP_DIR/cluster.dcf" --state "$DESK_DB"
"$DESK" logs prod/app --state "$DESK_DB" | grep "net=$NET_NAME vol=$VOL_NAME" >/dev/null
"$DESK" ui --once --state "$DESK_DB" | grep 'prod/app' >/dev/null

echo "==> 5. Clean teardown of BOTH desk workloads and dam Podman infrastructure"
"$DESK" down --state "$DESK_DB" | grep 'stopped 1 managed instance' >/dev/null
"$DAM" destroy "$TMP_DIR/infra.dcf" --state "$DAM_DB" | grep 'destroyed 4 resource' >/dev/null
! podman volume exists "$VOL_NAME"
! podman network exists "$NET_NAME"

echo "END-TO-END DAM + PODMAN + DESK INTEGRATION PASSED!"
