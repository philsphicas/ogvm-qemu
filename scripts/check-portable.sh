#!/bin/bash
# Check that a built archive runs on clean distributions without extra
# packages:
#   scripts/check-portable.sh OUTDIR [IMAGE...]
# Each image (default: Ubuntu 22.04 and 24.04, Debian 12 and 13 and Azure
# Linux 3) gets only the extracted archive, mounted read-only (Azure Linux's
# base image has no tar; ogvm unpacks the archive itself). In each one the
# check:
#   - lists the ogvm devices and machines (the patches are present);
#   - boots SeaBIOS from the archive's share/qemu (relocated data files) with
#     a virtio NIC on user networking (option ROM and libslirp) and a TCP
#     chardev that resolves localhost (glibc's NSS);
#   - starts the armada388 machine under TCG;
#   - runs qemu-img and qemu-io as ogvm does: convert a raw image to qcow2,
#     check it, read its info, copy it back out with dd and write to it.
# With /dev/kvm available it also boots under KVM.
set -euo pipefail

[ $# -ge 1 ] || { echo "usage: $0 OUTDIR [IMAGE...]" >&2; exit 2; }
out=$(cd "$1" && pwd)
shift
images=("$@")
[ ${#images[@]} -gt 0 ] || images=(ubuntu:22.04 ubuntu:24.04 debian:12 debian:13 mcr.microsoft.com/azurelinux/base/core:3.0)
archive=$(ls "$out"/ogvm-qemu-*-linux-x86_64.tar.gz)
[ "$(wc -l <<<"$archive")" = 1 ] || { echo "expected one archive in $out" >&2; exit 1; }
runtime=${CONTAINER_RUNTIME:-$(command -v docker || command -v podman)}
kvm=()
[ -w /dev/kvm ] && kvm=(--device /dev/kvm)
extracted=$(mktemp -d)
trap 'rm -rf "$extracted"' EXIT
tar -C "$extracted" -xzf "$archive"
chmod -R a+rX "$extracted"

# Runs as an unprivileged user in the image, from a directory unrelated to the
# build's prefix.
check='
set -eu
dir=$(echo /qemu/ogvm-qemu-*)
x86=$dir/bin/qemu-system-x86_64 arm=$dir/bin/qemu-system-arm img=$dir/bin/qemu-img io=$dir/bin/qemu-io
$x86 -version | head -1
cd /tmp
printf "ogvm-qemu" >raw && truncate -s 64M raw
$img convert -f raw -O qcow2 raw disk.qcow2
$img check -q disk.qcow2
$img info --output=json disk.qcow2 | grep -q "\"virtual-size\": 67108864"
$io -f qcow2 -c "write -P 0x5a 1M 64k" disk.qcow2 >/dev/null
$img dd -f qcow2 -O raw bs=65536 count=17 if=disk.qcow2 of=copy
[ "$(head -c 9 copy)" = ogvm-qemu ] && [ "$(od -An -tx1 -j 1048576 -N1 copy | tr -d " ")" = 5a ] ||
	{ echo "qemu-img/qemu-io round trip failed" >&2; exit 1; }
echo "qemu-img and qemu-io: qcow2 convert, check, info, dd and write"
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
		-e ACCELS="$accels" -v "$extracted:/qemu:ro" "$image" sh -c "$check"
done
