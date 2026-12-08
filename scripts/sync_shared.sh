#!/usr/bin/env bash
# Keeps the files shared verbatim across the 17robots tools in step. dam holds the
# canonical copy; draw, desk, dial and door must be checked out next to it.
#
#   scripts/sync_shared.sh          copy dam's versions into the sibling repos
#   scripts/sync_shared.sh --check  exit 1 (and show the diff) when any copy differs
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
PARENT="$(dirname "$ROOT")"
FILES="core/self_update.dyn core/self_update.sh core/self_update_test.dyn scripts/arm64_sysroot.sh scripts/self_update_e2e.sh"
REPOS="draw desk dial door"
CHECK=0
[ "${1:-}" = "--check" ] && CHECK=1

status=0
for repo in $REPOS; do
  dir="$PARENT/$repo"
  if [ ! -d "$dir/core" ]; then
    echo "skip $repo: not checked out at $dir"
    continue
  fi
  for f in $FILES; do
    if cmp -s "$ROOT/$f" "$dir/$f"; then continue; fi
    if [ $CHECK = 1 ]; then
      echo "differs: $repo/$f"
      diff -u "$ROOT/$f" "$dir/$f" 2>/dev/null | head -40 || true
      status=1
    else
      cp "$ROOT/$f" "$dir/$f"
      echo "updated $repo/$f"
    fi
  done
done
[ $CHECK = 1 ] && [ $status = 0 ] && echo "shared files in sync"
exit $status
