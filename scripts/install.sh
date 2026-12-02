#!/bin/sh
# Install a prebuilt zharness (zh) binary from GitHub Releases.
#
#   curl -fsSL https://raw.githubusercontent.com/chy3xyz/zharness/master/scripts/install.sh | sh
#
# Environment:
#   VERSION=v0.2.0        release tag (default: latest)
#   PREFIX=~/.local       install prefix; the binary lands in $PREFIX/bin/zh
#   ZHARNESS_REPO=o/r     repository override (forks)
#   ZHARNESS_OS / ZHARNESS_ARCH  override platform detection (testing)
set -eu

repo="${ZHARNESS_REPO:-chy3xyz/zharness}"
version="${VERSION:-latest}"
prefix="${PREFIX:-$HOME/.local}"

os="${ZHARNESS_OS:-$(uname -s)}"
arch="${ZHARNESS_ARCH:-$(uname -m)}"

case "$os" in
  Darwin) os_name=macos ;;
  Linux) os_name=linux ;;
  *) echo "unsupported OS: $os" >&2; exit 1 ;;
esac

case "$arch" in
  arm64|aarch64) arch_name=aarch64 ;;
  x86_64|amd64) arch_name=x86_64 ;;
  *) echo "unsupported architecture: $arch" >&2; exit 1 ;;
esac

artifact="zharness-${os_name}-${arch_name}"
base="${ZHARNESS_BASE_URL:-https://github.com/${repo}}"
if [ "$version" = latest ]; then
  url="${base}/releases/latest/download/${artifact}"
else
  url="${base}/releases/download/${version}/${artifact}"
fi

if [ "${1:-}" = "--print-url" ]; then
  echo "$url"
  exit 0
fi

command -v curl >/dev/null 2>&1 || { echo "curl is required" >&2; exit 1; }

dest="${prefix}/bin"
tmp="${TMPDIR:-/tmp}/zharness-install.$$"
mkdir -p "$dest"
echo "downloading $url"
curl -fL --retry 3 -o "$tmp" "$url"
chmod +x "$tmp"
mv "$tmp" "$dest/zh"
echo "installed $dest/zh"
