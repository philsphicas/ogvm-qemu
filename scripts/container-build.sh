#!/bin/bash
# Build ogvm's QEMU in the pinned toolchain container:
#   scripts/container-build.sh OUTDIR
# Downloads and verifies the upstream QEMU tarball on the host, then runs
# scripts/build.sh in the container without network access. Set
# CONTAINER_RUNTIME to choose docker or podman (default: whichever exists).
# Outputs OUTDIR/ogvm-qemu-<build id>-linux-x86_64.tar.gz,
# OUTDIR/build-manifest.txt and OUTDIR/toolchain.txt (the toolchain image's
# package versions).
set -euo pipefail

[ $# -eq 1 ] || { echo "usage: $0 OUTDIR" >&2; exit 2; }
out=$1
repo=$(cd "$(dirname "$0")/.." && pwd)
field() { awk -F= -v k="$1" '$1 == k { sub(/^[^=]*=/, ""); print; exit }' "$repo/qemu.meta"; }
version=$(field upstream_version)
sha=$(field upstream_sha256)
[[ $version =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] && [[ $sha =~ ^[0-9a-f]{64}$ ]] || { echo "invalid qemu.meta" >&2; exit 1; }

runtime=${CONTAINER_RUNTIME:-}
if [ -z "$runtime" ]; then
	for candidate in docker podman; do
		command -v "$candidate" >/dev/null && { runtime=$candidate; break; }
	done
fi
[ -n "$runtime" ] && command -v "$runtime" >/dev/null ||
	{ echo "a container runtime (docker or podman) is required to build QEMU" >&2; exit 1; }

cache=$repo/.cache
tarballs=$cache/tarballs
mkdir -p "$tarballs"
tarball=$tarballs/qemu-$version.tar.xz
if ! echo "$sha  $tarball" | sha256sum -c --quiet 2>/dev/null; then
	echo "Downloading qemu-$version.tar.xz"
	curl -fsSL --proto '=https' -o "$tarball.part" "https://download.qemu.org/qemu-$version.tar.xz"
	echo "$sha  $tarball.part" | sha256sum -c --quiet || { rm -f "$tarball.part"; echo "qemu-$version.tar.xz does not match its pinned SHA256" >&2; exit 1; }
	mv "$tarball.part" "$tarball"
fi

image=$("$runtime" build -q "$repo/toolchain")
mkdir -p "$out"
out=$(cd "$out" && pwd)
work=$(mktemp -d "$cache/work.XXXXXX")
trap 'rm -rf "$work"' EXIT
userns=()
[ "$(basename "$runtime")" = podman ] && userns=(--userns=keep-id)
# OGVM_QEMU_CPUSET (such as 24-27) confines the build to those host CPUs, and
# its parallelism to their number. nproc inside the container sees only them.
cpuset=()
[ -z "${OGVM_QEMU_CPUSET:-}" ] || cpuset=(--cpuset-cpus "$OGVM_QEMU_CPUSET")
"$runtime" run --rm --network=none --user "$(id -u):$(id -g)" "${userns[@]}" "${cpuset[@]}" \
	-v "$repo:/src:ro" -v "$tarballs:/tarballs:ro" -v "$work:/work" -v "$out:/out" \
	-e HOME=/tmp -e OGVM_QEMU_TARBALLS=/tarballs -e OGVM_QEMU_WORK=/work \
	"$image" nice -n "${OGVM_QEMU_NICE:-10}" /src/scripts/build.sh /out
"$runtime" run --rm --network=none "${cpuset[@]}" "$image" cat /etc/ogvm-qemu-toolchain.txt >"$out/toolchain.txt"
