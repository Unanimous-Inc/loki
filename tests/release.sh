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

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT INT TERM

mkdir -p "$work/dist/package"
install -m 0755 "$loki" "$work/dist/package/loki"
tar -czf "$work/dist/loki-linux-x86_64.tar.gz" -C "$work/dist/package" loki
tar -tzf "$work/dist/loki-linux-x86_64.tar.gz" >/dev/null

mkdir -p "$work/unpack"
tar -xzf "$work/dist/loki-linux-x86_64.tar.gz" -C "$work/unpack"
out=$("$work/unpack/loki" --version)
echo "packaged loki answers: $out"

(cd "$work/dist" && sha256sum loki-linux-x86_64.tar.gz > SHA256SUMS)
(cd "$work/dist" && sha256sum --check --strict SHA256SUMS)
cat "$work/dist/SHA256SUMS"
