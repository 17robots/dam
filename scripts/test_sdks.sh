#!/usr/bin/env bash
# The Automation API clients (sdk/go, sdk/typescript, sdk/python) against a dam
# binary, each with the oldest toolchain it supports, installed by mise.
#
# Usage: scripts/test_sdks.sh [path/to/dam]   (default: build/dam)
set -euo pipefail

GO_VERSION=1.22.12
NODE_VERSION=18.20.8
PYTHON_VERSION=3.9.25

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
dam="${1:-$ROOT/build/dam}"
[[ -x "$dam" ]] || { echo "FAIL: no dam binary at $dam (run just build)" >&2; exit 1; }
DAM_BIN="$(cd "$(dirname "$dam")" && pwd)/$(basename "$dam")"
export DAM_BIN

echo "== Go $GO_VERSION"
(cd "$ROOT/sdk/go" && mise x "go@$GO_VERSION" -- go vet ./... && mise x "go@$GO_VERSION" -- go test -count=1 ./...)
echo "== Node $NODE_VERSION"
(cd "$ROOT/sdk/typescript" && mise x "node@$NODE_VERSION" -- node --test test/)
echo "== Python $PYTHON_VERSION"
(cd "$ROOT/sdk/python" && mise x "python@$PYTHON_VERSION" -- python -m unittest discover -s tests -v)
echo "PASS: SDK tests"
