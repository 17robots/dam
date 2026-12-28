#!/usr/bin/env bash
# dam with real Podman, handing off to desk: dam-provider-podman creates a network and a
# volume, drift (a volume deleted out of band) is repaired, a local.template_dcf hands the
# names to a desk manifest through DCF `use`, and both tear down cleanly.
#
# Usage: scripts/smoke_podman_and_desk.sh [path/to/dam] [path/to/dam-provider-podman] [path/to/desk]
#   (defaults: build/dam, the plugin beside it, ../desk/build/desk or desk on PATH)
set -euo pipefail

. "$(dirname "$0")/lib/common.sh"
smoke_init podman-desk "${1:-}"
PROV="${2:-$BIN_DIR/dam-provider-podman}"
DESK="${3:-}"
if [[ -z "$DESK" ]]; then
  if [[ -x "$ROOT/../desk/build/desk" ]]; then DESK="$ROOT/../desk/build/desk"; else DESK="$(command -v desk)" || fail "no desk binary (pass its path)"; fi
fi
DAM_DB="$TMP/dam.db"
DESK_DB="$TMP/desk.db"
PROV_PORT="$(free_port)"
NET_NAME="dam_e2e_net_$$"
VOL_NAME="dam_e2e_vol_$$"
on_exit 'podman network rm -f "$NET_NAME"'
on_exit 'podman volume rm -f "$VOL_NAME"'
on_exit '[[ -f "$TMP/infra.dcf" ]] && "$DAM" destroy --yes "$TMP/infra.dcf" --state "$DAM_DB"'
on_exit '"$DESK" down --state "$DESK_DB"'

echo "==> 1. Start pure-Dyn dam-provider-podman plugin on :$PROV_PORT"
start "$PROV" --port "$PROV_PORT"
wait_port "$PROV_PORT" health
curl -sf "http://127.0.0.1:$PROV_PORT/health" | grep '"provider":"podman"' >/dev/null

echo "==> 2. dam provisions REAL Podman network + volume + emits desk_env.dcf"
cat > "$TMP/infra.dcf" <<DCF
name = podman-e2e

providers = [
  { kind = http, name = podman, endpoint = "http://127.0.0.1:$PROV_PORT" }
]

inputs {
  env { type = string, default = prod }
  out_dir { type = string, default = "$TMP/handoff" }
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

"$DAM" apply --yes "$TMP/infra.dcf" --state "$DAM_DB"
podman network exists "$NET_NAME"
podman volume exists "$VOL_NAME"
grep -q "PODMAN_NETWORK = $NET_NAME" "$TMP/handoff/infra_env.dcf"

echo "==> 3. Real Podman drift detection & auto-repair (delete volume externally via podman)"
podman volume rm -f "$VOL_NAME" >/dev/null
"$DAM" plan "$TMP/infra.dcf" --state "$DAM_DB" | grep '1 drift' >/dev/null
"$DAM" apply --yes "$TMP/infra.dcf" --state "$DAM_DB"
podman volume exists "$VOL_NAME"

echo "==> 4. Hand off dam's generated DCF directly into desk via pure DCF \`use\`"
cat > "$TMP/cluster.dcf" <<DCF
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
      use "$TMP/handoff/infra_env.dcf"
    }
  }
]
DCF

"$DESK" apply "$TMP/cluster.dcf" --state "$DESK_DB"
"$DESK" logs prod/app --state "$DESK_DB" | grep "net=$NET_NAME vol=$VOL_NAME" >/dev/null
"$DESK" ui --once --state "$DESK_DB" | grep 'prod/app' >/dev/null

echo "==> 5. Clean teardown of BOTH desk workloads and dam Podman infrastructure"
"$DESK" down --state "$DESK_DB" | grep 'stopped 1 managed instance' >/dev/null
"$DAM" destroy --yes "$TMP/infra.dcf" --state "$DAM_DB" | grep 'destroyed 4 resource' >/dev/null
podman volume exists "$VOL_NAME" && fail "destroy left the volume $VOL_NAME behind"
podman network exists "$NET_NAME" && fail "destroy left the network $NET_NAME behind"

echo "END-TO-END DAM + PODMAN + DESK INTEGRATION PASSED!"
