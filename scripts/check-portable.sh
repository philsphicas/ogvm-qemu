#!/bin/bash
# Check that a built archive runs on clean distributions without extra
# packages:
#   scripts/check-portable.sh OUTDIR [IMAGE...]
# Each image (default: Ubuntu 22.04 and 24.04, Debian 12 and 13 and Azure
# Linux 3) gets the extracted archive and two bare-metal ARM tests, mounted
# read-only. The tests are assembled once on the host with Clang and LLD.
# In each image the check:
#   - lists the devices and machine versions ogvm uses;
#   - boots SeaBIOS from the archive's share/qemu (relocated data files) with
#     a virtio NIC on user networking (option ROM and libslirp) and a TCP
#     chardev that resolves localhost (glibc's NSS);
#   - runs the ARM test on virt-8.2 with MTTCG and two fallback modes, and its
#     Hyp mode stage;
#   - runs the Cortex-M test on mps2-an385;
#   - if the host has huge pages turned off, checks that both programs get some
#     all the same, unless QEMU_HUGE_PAGES=host is set;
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
clang --target=arm-none-eabi -mcpu=cortex-a15 -nostdlib -fuse-ld=lld \
	-Wl,--image-base=0x40010000 -o "$extracted/arm-tcg.elf" "$(dirname "$0")/../tests/arm-tcg.s"
clang --target=arm-none-eabi -mcpu=cortex-a15 -nostdlib -fuse-ld=lld \
	-Wl,--image-base=0x40010000 -o "$extracted/arm-cpu.elf" "$(dirname "$0")/../tests/arm-cpu.s"
clang --target=arm-none-eabi -mcpu=cortex-m3 -mthumb -nostdlib -fuse-ld=lld \
	-Wl,-Ttext=0 -o "$extracted/arm-m.elf" "$(dirname "$0")/../tests/arm-m.s"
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
$x86 -device help | grep -q "\"igb\""
$x86 -device help | grep -q "\"xio3130-downstream\""
$x86 -device pcie-root-port,help | grep -q x-pci-vendor-id=
$x86 -device pcie-root-port,help | grep -q x-pci-device-id=
$x86 -machine help | grep -q "^pc-q35-8.2 "
$arm -device help | grep -q "\"xr17v8358\""
$arm -device pcie-root-port,help | grep -q x-pci-vendor-id=
$arm -device pcie-root-port,help | grep -q x-pci-device-id=
$arm -machine help | grep -q "^virt-8.2 "
$arm -cpu help | grep -q cortex-a15
echo "devices: xr17v8358, pcie-root-port ids, igb, xio3130-downstream, virt-8.2, pc-q35-8.2"
for accel in tcg $ACCELS; do
	rm -f /tmp/bios.log
	timeout 20 $x86 -M pc-q35-8.2 -accel $accel -m 256 -display none -nodefaults -no-reboot \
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
run_arm() {
	rm -f uart
	timeout -k 2 20 "$arm" -display none -no-reboot -serial file:uart "$@" &&
		[ "$(wc -c <uart)" -eq 4 ] && [ "$(cat uart)" = PASS ] ||
		{ echo "expected a clean shutdown and exactly PASS on the first UART" >&2; od -c -N64 uart >&2; exit 1; }
}
check_arm() {
	echo "arm: virt-8.2, cortex-a15, $*"
	run_arm -M virt-8.2,highmem=off -cpu cortex-a15 -smp 2 -m 128 -nodefaults -kernel /qemu/arm-tcg.elf "$@"
}
check_arm -accel tcg,thread=multi
check_arm -accel tcg,thread=multi,one-insn-per-tb=on
check_arm -accel tcg,thread=single -icount shift=0
check_arm -accel tcg -machine virtualization=on
echo "arm: virt-8.2, cortex-a15 without SDIV, UDIV and VFPv4"
run_arm -M virt-8.2,highmem=off -cpu cortex-a15,idiv=off,vfpv4=off -m 128 -nodefaults -kernel /qemu/arm-cpu.elf
echo "arm: mps2-an385, cortex-m3"
run_arm -M mps2-an385 -monitor none -kernel /qemu/arm-m.elf
# Prints the number after $1 in file $2.
number() { grep "^$1" $2 | tr -dc 0-9; }
# How many MB does $program have in huge pages after up to $1 seconds, or as
# soon as it has 32? The loader puts 64 MB into the RAM, and the VM is paused.
huge() {
	$program -m 256 -display none -nodefaults -S 2>/dev/null &
	pid=$!
	for i in $(seq $1); do
		sleep 1
		mb=$(($(number AnonHugePages: /proc/$pid/smaps_rollup) / 1024))
		[ $mb -lt 32 ] || break
	done
	kill $pid
	wait $pid || true
}
for program in ${HUGE:+"$x86 -M pc-q35-8.2 -accel tcg -device loader,file=raw,addr=0x1000000,force-raw=on" \
	"$arm -M virt-8.2,highmem=off -cpu cortex-a15 -device loader,file=raw,addr=0x44000000,force-raw=on"}; do
	failed=$(number thp_collapse_alloc_failed /proc/vmstat)
	huge 60
	if [ $mb -ge 32 ]; then
		echo "huge pages: $mb MB, although the host has them turned off"
	elif [ $(number thp_collapse_alloc_failed /proc/vmstat) -gt $failed ]; then
		echo "huge pages: not checked, because the host has none left"
	else
		echo "expected some huge pages, but got $mb MB" >&2; exit 1
	fi
	export QEMU_HUGE_PAGES=host
	huge 5
	unset QEMU_HUGE_PAGES
	[ $mb -eq 0 ] || { echo "$mb MB in huge pages despite QEMU_HUGE_PAGES=host" >&2; exit 1; }
done
'
# Linux has MADV_COLLAPSE since 6.1.
huge=
if ! grep -q "\[never\]" /sys/kernel/mm/transparent_hugepage/enabled; then
	echo "huge pages: not checked, because they are not turned off on this host"
elif [ "$(printf "6.1\n%s\n" "$(uname -r)" | sort -V | head -1)" != 6.1 ]; then
	echo "huge pages: not checked, because Linux is older than 6.1"
elif grep -qs "^1" /sys/kernel/mm/ksm/run; then
	echo "huge pages: not checked, because this host merges equal pages (KSM)"
else
	huge=1
fi
cpuset=()
[ -z "${OGVM_QEMU_CPUSET:-}" ] || cpuset=(--cpuset-cpus "$OGVM_QEMU_CPUSET")
for image in "${images[@]}"; do
	echo "== $image"
	accels=
	[ ${#kvm[@]} -gt 0 ] && accels=kvm
	"$runtime" run --rm --network=none --user 65534:65534 "${cpuset[@]}" "${kvm[@]}" ${kvm:+--group-add "$(stat -c %g /dev/kvm)"} \
		-e ACCELS="$accels" -e HUGE="$huge" -v "$extracted:/qemu:ro" "$image" sh -c "$check"
done
