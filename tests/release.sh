#!/bin/sh
# Local proof of the release packaging and checksum step: package a loki
# binary the way .github/workflows/release.yml does, generate SHA256SUMS from
# inside dist/, and check it from the same directory.
#
#   sh tests/release.sh bin/loki

set -eu

loki=${1:-bin/loki}
case "$loki" in
  /*) ;;
  *) loki=$(pwd)/$loki ;;
esac
if [ ! -x "$loki" ]; then
  echo "no loki at $loki" >&2
  exit 1
fi

version=$("$loki" --version | sed -n 's/^loki \([0-9][^ ]*\) .*/\1/p')
if [ -z "$version" ]; then
  echo "cannot read the loki version from $loki --version" >&2
  exit 1
fi
asset="loki-$version-linux-x86_64.tar.gz"

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT INT TERM

mkdir -p "$work/dist/package"
install -m 0755 "$loki" "$work/dist/package/loki"
tar -czf "$work/dist/$asset" -C "$work/dist/package" loki
tar -tzf "$work/dist/$asset" >/dev/null

mkdir -p "$work/unpack"
tar -xzf "$work/dist/$asset" -C "$work/unpack"
out=$("$work/unpack/loki" --version)
echo "packaged loki answers: $out"

(cd "$work/dist" && sha256sum $asset > SHA256SUMS)
(cd "$work/dist" && sha256sum --check --strict SHA256SUMS)
cat "$work/dist/SHA256SUMS"
