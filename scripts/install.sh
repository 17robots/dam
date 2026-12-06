#!/usr/bin/env bash
set -euo pipefail

REPO="17robots/dam"
BIN_DIR="${DAM_INSTALL_DIR:-$HOME/.local/bin}"
VERSION="${DAM_VERSION:-latest}"

OS="$(uname -s)"
ARCH="$(uname -m)"
case "$OS-$ARCH" in
  Linux-x86_64)  LABEL="linux-x86_64" ;;
  Darwin-arm64)  LABEL="macos-aarch64" ;;
  *) echo "Unsupported platform: $OS-$ARCH" >&2; exit 1 ;;
esac

if [ "$VERSION" = "latest" ]; then
  TAG="$(curl -fsSL "https://api.github.com/repos/$REPO/releases/latest" | sed -n 's/.*"tag_name": *"\([^"]*\)".*/\1/p' | head -n1)"
else
  TAG="v${VERSION#v}"
fi
VER="${TAG#v}"
URL="https://github.com/$REPO/releases/download/$TAG/dam-$VER-$LABEL.tar.gz"

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
echo "Downloading dam $TAG ($LABEL)..."
curl -fsSL "$URL" -o "$TMP/dam.tar.gz"
tar -xzf "$TMP/dam.tar.gz" -C "$TMP"
mkdir -p "$BIN_DIR"
for bin in "$TMP/dam-$VER-$LABEL/bin/"*; do
  install -m 755 "$bin" "$BIN_DIR/$(basename "$bin")"
done
echo "Installed dam $TAG (+ providers) -> $BIN_DIR"
"$BIN_DIR/dam" version
