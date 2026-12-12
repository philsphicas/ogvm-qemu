#!/bin/bash
# Print the build id: <QEMU version>-<12 hex digits>. The digits are the
# start of a SHA256 over every input that determines the binaries: the
# upstream release (qemu.meta), the patch series, the build script and the
# toolchain definition. Instances pin this id, and ogvm installs each build at
#   $XDG_DATA_HOME/ogvm/qemu/<build id>/
set -euo pipefail
repo=$(cd "$(dirname "$0")/.." && pwd)
cd "$repo"
version=$(awk -F= '$1 == "upstream_version" { print $2 }' qemu.meta)
[[ $version =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || { echo "invalid qemu.meta" >&2; exit 1; }
digest=$(LC_ALL=C sha256sum qemu.meta patches/*.patch scripts/build.sh toolchain/Dockerfile | sha256sum | cut -c1-12)
echo "$version-$digest"
