#!/bin/bash
# Fetch the exact Ubuntu source packages of the libraries that a build links
# statically, as recorded in its build manifest:
#   scripts/deps-source.sh BUILD_MANIFEST OUTFILE.tar
# They come from the same archive snapshot as the toolchain. Together with the
# upstream QEMU tarball and this repository, they are the complete
# corresponding source of a release.
set -euo pipefail

[ $# -eq 2 ] || { echo "usage: $0 BUILD_MANIFEST OUTFILE.tar" >&2; exit 2; }
manifest=$(cd "$(dirname "$1")" && pwd)/$(basename "$1")
outfile=$2
repo=$(cd "$(dirname "$0")/.." && pwd)
runtime=${CONTAINER_RUNTIME:-$(command -v docker || command -v podman)}
mapfile -t sources < <(awk '/^# Statically linked libraries/ { on = 1; next } on && NF == 0 { exit } on { print $2 "=" $3 }' "$manifest")
[ ${#sources[@]} -gt 0 ] || { echo "no statically linked libraries in $manifest" >&2; exit 1; }
for s in "${sources[@]}"; do
	[[ $s =~ ^[a-z0-9][a-z0-9.+-]*=[A-Za-z0-9.+:~-]+$ ]] || { echo "invalid source package: $s" >&2; exit 1; }
done

image=$("$runtime" build -q "$repo/toolchain")
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
mkdir "$work/ogvm-qemu-deps-source"
# apt-get needs root for its lists; the files are handed back to the caller.
"$runtime" run --rm -v "$work/ogvm-qemu-deps-source:/out" "$image" sh -c '
	set -e
	apt-get update -qq
	cd /out
	apt-get source -qq --download-only "$@"
	chown -R '"$(id -u):$(id -g)"' /out
' sh "${sources[@]}"
(cd "$work/ogvm-qemu-deps-source" && ls -1 && sha256sum -- * >SHA256SUMS)
tar -C "$work" --sort=name --owner=0 --group=0 --numeric-owner --mtime=@946684800 --format=gnu \
	-cf "$outfile" ogvm-qemu-deps-source
