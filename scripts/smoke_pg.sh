#!/usr/bin/env bash
# dam PostgreSQL remote state (--pg-url) against a throwaway postgres:16 container:
#
#   1. a password holding '@', ':', '/' and '%' (percent-encoded in the URL, as for
#      libpq) and an encoded database name connect: apply pushes the state, a plan
#      with no local copy pulls it (no changes), `dam state pull` reads it back;
#   2. the same password unencoded, a wrong password and a malformed escape fail,
#      and no error prints the password.
#
# Needs podman and the postgres:16 image (DAM_PG_IMAGE overrides it; pulled if
# missing). Publishes the container on a free loopback port.
#
# Usage: scripts/smoke_pg.sh [path/to/dam]
set -euo pipefail

command -v podman >/dev/null 2>&1 || { echo "skipped: podman not found"; exit 0; }
. "$(dirname "$0")/lib/common.sh"
smoke_init pg "${1:-}"
IMG="${DAM_PG_IMAGE:-docker.io/library/postgres:16}"
CTR="dam-smoke-pg-$$-$RANDOM"
PORT="$(free_port)"
PASS='p@ss:w/rd%41-s3cret'
PASS_ENC='p%40ss%3Aw%2Frd%2541-s3cret'
DB='dam/state'
DB_ENC='dam%2Fstate'
URL="postgres://dam:$PASS_ENC@127.0.0.1:$PORT/$DB_ENC"

on_exit 'podman rm -f "$CTR"'
podman run -d --name "$CTR" -p "127.0.0.1:$PORT:5432" \
  -e POSTGRES_USER=dam -e POSTGRES_PASSWORD="$PASS" -e POSTGRES_DB="$DB" \
  "$IMG" >/dev/null || fail "cannot start $IMG"
# The image restarts the server after its init scripts: wait for the final one, on TCP.
for i in $(seq 1 120); do
  if podman exec "$CTR" pg_isready -h 127.0.0.1 -U dam -d "$DB" >/dev/null 2>&1 \
    && podman logs "$CTR" 2>&1 | grep -q 'PostgreSQL init process complete'; then break; fi
  [[ $i -lt 120 ]] || { podman logs "$CTR" >&2; fail "postgres did not start"; }
  sleep 0.5
done
wait_tcp "$PORT"

mkdir -p "$TMP/w"
cat >"$TMP/w/infra.dcf" <<EOF
name = pg-smoke
resources {
  f {
    kind = local.file
    path = "$TMP/w/out.txt"
    content = hello
  }
}
EOF
w() { (cd "$TMP/w" && "$DAM" "$@"); }

echo "==> 1. a password with '@', ':', '/' and '%' connects, percent-encoded"
expect_ok 'applied run 1 \(created 1' w apply infra.dcf --pg-url "$URL"
rows="$(podman exec "$CTR" psql -U dam -d "$DB" -tAc "SELECT count(*) FROM dam_remote_state WHERE stack_key = 'pg-smoke'")"
[[ "$rows" == 1 ]] || fail "apply did not push the state to postgres (rows: $rows)"
rm -rf "$TMP/w/.dam"
expect_ok '0 create, 0 update, 0 drift, 0 destroy, 1 unchanged' w plan infra.dcf --pg-url "$URL"
w state pull infra.dcf --pg-url "$URL" --out pulled.db >/dev/null 2>&1 || fail "state pull over --pg-url failed"
[[ -s "$TMP/w/pulled.db" ]] || fail "state pull wrote nothing"

echo "==> 2. unencoded, wrong and malformed: errors that never print the password"
for bad in "postgres://dam:$PASS@127.0.0.1:$PORT/$DB_ENC" \
  "postgres://dam:wrong-s3cret@127.0.0.1:$PORT/$DB_ENC" \
  "postgres://dam:p%4s3cret@127.0.0.1:$PORT/$DB_ENC" \
  "postgres://dam:p%zzs3cret@127.0.0.1:$PORT/$DB_ENC"; do
  expect_fail 'error:' w plan infra.dcf --pg-url "$bad"
  expect_no 's3cret' w plan infra.dcf --pg-url "$bad"
done
expect_fail 'invalid --pg-url: a malformed percent-escape in the password' w plan infra.dcf --pg-url "postgres://dam:p%4s3cret@127.0.0.1:$PORT/$DB_ENC"
expect_fail 'PostgreSQL authentication failed' w plan infra.dcf --pg-url "postgres://dam:wrong-s3cret@127.0.0.1:$PORT/$DB_ENC"

echo "smoke_pg: all checks passed"
