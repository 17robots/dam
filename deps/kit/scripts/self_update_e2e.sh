#!/usr/bin/env bash
# End-to-end self-update check against the real GitHub releases: copy BIN into a
# scratch prefix, install the newest published release over it with
# `self-update VERSION --force`, and check the replaced binary runs and reports it.
# The release repo is 17robots/<basename of BIN>.
# Usage: bash deps/kit/scripts/self_update_e2e.sh BIN
set -euo pipefail
BIN="${1:?usage: self_update_e2e.sh BIN}"
name="$(basename "$BIN")"
latest="$(curl -fsSI "https://github.com/17robots/$name/releases/latest" | tr -d '\r' |
  awk 'tolower($1) == "location:" { print $2 }' | sed 's#.*/tag/v##')"
[ -n "$latest" ] || { echo "could not resolve the latest $name release" >&2; exit 1; }
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/bin"
cp "$BIN" "$tmp/bin/$name"
chmod +x "$tmp/bin/$name"
"$tmp/bin/$name" self-update --check
"$tmp/bin/$name" self-update "$latest" --force
got="$("$tmp/bin/$name" version | awk '{ print $2 }')"
if [ "$got" != "$latest" ]; then
  echo "after self-update, $name reports '$got', expected $latest" >&2
  exit 1
fi
echo "self-update e2e OK ($name $latest)"
