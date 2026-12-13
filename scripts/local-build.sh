#!/bin/bash
# Build ogvm's QEMU in the pinned container and install it where ogvm looks:
#   scripts/local-build.sh
#   -> $XDG_DATA_HOME/ogvm/qemu/<build id>/bin/{qemu-system-x86_64,qemu-system-arm,qemu-img,qemu-io}
# ogvm's `make qemu` runs this. The build is reproducible, so the result is
# bit-identical to the published archive of the same build id; ogvm
# downloads that archive itself when a build is missing, so building is
# never required. An installed build is never replaced: instances pin it.
set -euo pipefail

repo=$(cd "$(dirname "$0")/.." && pwd)
command -v flock >/dev/null || { echo "missing tool: flock" >&2; exit 1; }
id=$("$repo/scripts/build-id.sh")
data=${XDG_DATA_HOME:-$HOME/.local/share}

# ogvm executes what this installs: everything is private to the invoking
# user, and the cache directories must be the user's own and not writable by
# others (ogvm checks the same before it runs a build).
umask 077
private_dir() {
	local dir=$1
	if [ -L "$dir" ] || { [ -e "$dir" ] && [ ! -d "$dir" ]; }; then
		echo "not a directory: $dir" >&2; exit 1
	fi
	[ -d "$dir" ] || mkdir -m 0700 "$dir"
	[ "$(stat -c %u "$dir")" = "$(id -u)" ] || { echo "not owned by you: $dir" >&2; exit 1; }
	(( (8#$(stat -c %a "$dir")) & 8#022 )) && { echo "writable by group or others: $dir" >&2; exit 1; }
	return 0
}
target=$data/ogvm/qemu/$id
[ -d "$data" ] || mkdir -p "$data"
private_dir "$data/ogvm"
private_dir "$data/ogvm/qemu"
[ ! -L "$target.lock" ] || { echo "$target.lock must not be a symlink" >&2; exit 1; }
# The same per-build lock as ogvm's download, held through publication.
exec 9>"$target.lock"
flock -n 9 || { echo "another install of QEMU $id is running" >&2; exit 1; }
if [ -e "$target" ] || [ -L "$target" ]; then
	echo "QEMU $id is already installed: $target"
	exit 0
fi

work=$(mktemp -d "$data/ogvm/qemu/.build-$id.XXXXXX")
trap 'rm -rf "$work"' EXIT
echo "Building QEMU $id"
"$repo/scripts/container-build.sh" "$work/out"
mkdir "$work/extract"
tar -C "$work/extract" --no-same-owner --no-same-permissions -xzf "$work/out/ogvm-qemu-$id-linux-x86_64.tar.gz"
mv "$work/extract/ogvm-qemu-$id" "$target"
echo "Installed $target"
sha256sum "$work/out/ogvm-qemu-$id-linux-x86_64.tar.gz"
