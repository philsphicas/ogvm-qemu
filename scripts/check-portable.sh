#!/bin/bash
# Check that a built archive runs on clean distributions without extra
# packages:
#   scripts/check-portable.sh OUTDIR [IMAGE...]
# Each image (default: Ubuntu 22.04 and 24.04, Debian 12 and 13) gets only the
# extracted archive. In each one the check:
#   - lists the ogvm devices and machines (the patches are present);
#   - boots SeaBIOS from the archive's share/qemu (relocated data files) with
#     a virtio NIC on user networking (option ROM and libslirp) and a TCP
#     chardev that resolves localhost (glibc's NSS);
#   - starts the armada388 machine under TCG.
# With /dev/kvm available it also boots under KVM.
set -euo pipefail

[ $# -ge 1 ] || { echo "usage: $0 OUTDIR [IMAGE...]" >&2; exit 2; }
out=$(cd "$1" && pwd)
shift
images=("$@")
[ ${#images[@]} -gt 0 ] || images=(ubuntu:22.04 ubuntu:24.04 debian:12 debian:13)
archive=$(ls "$out"/ogvm-qemu-*-linux-x86_64.tar.gz)
[ "$(wc -l <<<"$archive")" = 1 ] || { echo "expected one archive in $out" >&2; exit 1; }
runtime=${CONTAINER_RUNTIME:-$(command -v docker || command -v podman)}
kvm=()
[ -w /dev/kvm ] && kvm=(--device /dev/kvm)

# Runs as an unprivileged user in the image, from a directory unrelated to the
# build's prefix.
check='
set -eu
mkdir /tmp/x && tar -C /tmp/x -xzf /archive.tar.gz
dir=$(echo /tmp/x/ogvm-qemu-*)
x86=$dir/bin/qemu-system-x86_64 arm=$dir/bin/qemu-system-arm
$x86 -version | head -1
$x86 -device help | grep -q "\"xr17v8358\""
$x86 -device pcie-root-port,help | grep -q x-pci-vendor-id=
$arm -machine help | grep -q "^armada388 "
for accel in tcg $ACCELS; do
	rm -f /tmp/bios.log
	timeout 20 $x86 -M q35 -accel $accel -m 256 -display none -nodefaults -no-reboot \
		-netdev user,id=n0,net=10.0.9.0/24,restrict=on -device virtio-net-pci,netdev=n0 \
		-chardev socket,id=c0,host=localhost,port=0,server=on,wait=off -serial chardev:c0 \
		-chardev file,id=dbg,path=/tmp/bios.log -device isa-debugcon,iobase=0x402,chardev=dbg &
	pid=$!
	for i in $(seq 100); do grep -q "Booting from" /tmp/bios.log 2>/dev/null && break; sleep 0.2; done
	kill $pid 2>/dev/null || true
	wait $pid || true
	grep -q "^SeaBIOS (version" /tmp/bios.log && grep -q "Booting from" /tmp/bios.log ||
		{ echo "SeaBIOS did not boot under $accel" >&2; cat /tmp/bios.log >&2; exit 1; }
	echo "x86_64 $accel: SeaBIOS booted with a virtio NIC"
done
timeout 5 $arm -M armada388 -display none -nodefaults -no-reboot && { echo "armada388 exited" >&2; exit 1; } || [ $? = 124 ] ||
	{ echo "armada388 did not start" >&2; exit 1; }
echo "arm: armada388 started"
'
for image in "${images[@]}"; do
	echo "== $image"
	accels=
	[ ${#kvm[@]} -gt 0 ] && accels=kvm
	"$runtime" run --rm --network=none --user 65534:65534 "${kvm[@]}" ${kvm:+--group-add "$(stat -c %g /dev/kvm)"} \
		-e ACCELS="$accels" -v "$archive:/archive.tar.gz:ro" "$image" sh -c "$check"
done
