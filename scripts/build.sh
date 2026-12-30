#!/bin/bash
# Build ogvm's QEMU reproducibly from committed inputs:
#   scripts/build.sh OUTDIR
# Run it through scripts/container-build.sh, which supplies the pinned
# toolchain and the verified upstream tarball ($OGVM_QEMU_TARBALLS). Outputs:
#   OUTDIR/ogvm-qemu-<build id>-linux-x86_64.tar.gz
#   OUTDIR/build-manifest.txt
#
# The binaries link glibc dynamically and every other library statically, so
# they need nothing beyond the C library of the toolchain's distribution or
# later. Shipped: qemu-system-x86_64 and qemu-system-arm, with the firmware
# and data files that these two targets can load, and the disk image tools
# that ogvm runs, qemu-img and qemu-io.
set -euo pipefail
umask 022
# PYTHONHASHSEED: the code generators iterate over sets and dicts.
export LC_ALL=C TZ=UTC SOURCE_DATE_EPOCH=946684800 PYTHONHASHSEED=0

[ $# -eq 1 ] || { echo "usage: $0 OUTDIR" >&2; exit 2; }
out=$1
repo=$(cd "$(dirname "$0")/.." && pwd)
tarballs=${OGVM_QEMU_TARBALLS:?set OGVM_QEMU_TARBALLS to the directory holding qemu-<version>.tar.xz}
work=${OGVM_QEMU_WORK:?set OGVM_QEMU_WORK to an empty build directory}
field() { awk -F= -v k="$1" '$1 == k { sub(/^[^=]*=/, ""); print; exit }' "$repo/qemu.meta"; }
version=$(field upstream_version)
sha=$(field upstream_sha256)
id=$("$repo/scripts/build-id.sh")
name=ogvm-qemu-$id

# A fixed source and build path keeps absolute paths out of the binaries.
[ -z "$(ls -A "$work")" ] || { echo "$work is not empty" >&2; exit 1; }
tarball=$tarballs/qemu-$version.tar.xz
echo "$sha  $tarball" | sha256sum -c --quiet || { echo "qemu-$version.tar.xz does not match its pinned SHA256" >&2; exit 1; }
tar -C "$work" -xf "$tarball"
src=$work/qemu-$version
for p in "$repo"/patches/*.patch; do
	# Exact application only: a drifted series fails instead of skipping hunks.
	patch -d "$src" -p1 --quiet --fuzz=0 --forward --batch --no-backup-if-mismatch --reject-file=- <"$p" ||
		{ echo "patch does not apply cleanly: ${p#"$repo/"}" >&2; exit 1; }
done

# Static linking of everything but glibc: the toolchain image has only the
# static archives of the other libraries, and pkg-config --static adds their
# own dependencies (glib's pcre). glibc stays dynamic because its static
# getaddrinfo and getpwnam would load the host's NSS modules, which must match
# the glibc they were built with.
mkdir "$work/bin"
printf '#!/bin/sh\nexec /usr/bin/pkg-config --static "$@"\n' >"$work/bin/pkg-config"
chmod +x "$work/bin/pkg-config"

configure_args=(
	--prefix=/opt/ogvm-qemu --target-list=x86_64-softmmu,arm-softmmu --without-default-features
	--enable-kvm --enable-tcg --enable-slirp --enable-tpm --enable-fdt=system --enable-pixman
	--enable-vhost-net --enable-vhost-kernel --enable-malloc-trim --enable-relocatable
	--enable-tools --disable-guest-agent --disable-docs --disable-download --disable-werror
	--enable-avx2 --enable-avx512bw --enable-lto --extra-cflags="-ffile-prefix-map=$work/="
)
mkdir "$work/build"
(cd "$work/build" && PKG_CONFIG="$work/bin/pkg-config" "$src/configure" "${configure_args[@]}" >configure.log) ||
	{ tail -40 "$work/build/configure.log" >&2; exit 1; }
make -C "$work/build" -s -j"$(nproc)"

# Retained checks, as <target>:<test>. xr17v35x-test is the UART patch's
# qtest. fw_cfg-test has the check that 0066 adds, for the SMBIOS tables,
# ahci-test the one that 0105 adds, for the requests that cont retries, and
# tpm-tis-test the one that 0110 adds, for the RAM of a guest with a TPM.
# boot-serial-test is the existing ARM system-mode TCG check:
# raspi2b executes the 0018 leaf path (A-profile AArch32, 4 KiB pages);
# microbit and stm32vldiscovery are M-profile, so they take the slow path
# and still exercise the 0019 physical hint. None of them is virt-8.2.
for qtest in x86_64:xr17v35x-test x86_64:fw_cfg-test x86_64:ahci-test x86_64:tpm-tis-test arm:boot-serial-test; do
	QTEST_QEMU_BINARY="$work/build/qemu-system-${qtest%%:*}" QTEST_QEMU_IMG="$work/build/qemu-img" \
		"$work/build/tests/qtest/${qtest#*:}" >/dev/null ||
		{ echo "qtest ${qtest#*:} failed" >&2; exit 1; }
done

# QEMU finds its data files relative to its executable (relocatable), so the
# prefix only has to be a non-root directory.
make -C "$work/build" -s install DESTDIR="$work/stage" >/dev/null
stage=$work/stage/opt/ogvm-qemu
root=$work/package/$name
mkdir -p "$root/bin" "$root/share/doc/ogvm-qemu/licenses"
binaries="qemu-system-x86_64 qemu-system-arm qemu-img qemu-io"
for binary in $binaries; do
	strip --strip-all -o "$root/bin/$binary" "$stage/bin/$binary"
done
# Data files that qemu-system-x86_64 and qemu-system-arm can load: firmware
# for the x86 PC and ARM machines, option ROMs and keymaps. Firmware for other
# architectures is left out. The sources of all of them are in the QEMU
# tarball (roms/).
cp -R "$stage/share/qemu" "$root/share/qemu"
(
	cd "$root/share/qemu"
	rm -rf -- QEMU,cgthree.bin QEMU,tcx.bin bamboo.dtb canyonlands.dtb edk2-aarch64-* edk2-loongarch64-* edk2-riscv-* \
		hppa-firmware*.img npcm7xx_bootrom.bin openbios-* opensbi-* palcode-* petalogix-*.dtb qemu-nsis.bmp qemu_vga.ndrv \
		s390-*.img skiboot.lid slof.bin u-boot* vof*.bin trace-events-all
	# Firmware descriptors for removed images.
	for json in firmware/*.json; do
		for image in $(grep -o '"filename": *"[^"]*"' "$json" | cut -d'"' -f4); do
			[ -e "$image" ] || [ -e "$(basename "$image")" ] || { rm -f "$json"; break; }
		done
	done
)

# Licenses: QEMU's, and those of the statically linked libraries.
cp "$src/COPYING" "$src/LICENSE" "$root/share/doc/ogvm-qemu/licenses/"
cp "$src/pc-bios/edk2-licenses.txt" "$root/share/doc/ogvm-qemu/licenses/edk2-licenses.txt" 2>/dev/null || true
static_packages="libglib2.0-0 libpcre3 libpixman-1-0 libslirp0 libfdt1 zlib1g"
for package in $static_packages; do
	cp "/usr/share/doc/$package/copyright" "$root/share/doc/ogvm-qemu/licenses/$package.copyright"
done

needed=$(cd "$root/bin" && readelf -d $binaries | awk '/NEEDED/ { print $5 }' | tr -d '[]' | sort -u | tr '\n' ' ')
glibc=$(cd "$root/bin" && objdump -T $binaries | grep -o 'GLIBC_[0-9.]*' | sort -u -V | tail -1)
for lib in $needed; do
	case $lib in
	libc.so.6 | libm.so.6 | ld-linux-x86-64.so.2) ;;
	*) echo "unexpected shared library dependency: $lib" >&2; exit 1 ;;
	esac
done
{
	echo "build_id=$id"
	echo "upstream_version=$version"
	echo "upstream_sha256=$sha"
	echo "platform=linux-x86_64"
	echo "shared_libraries=${needed% }"
	echo "glibc_minimum=${glibc#GLIBC_}"
	echo "configure=${configure_args[*]}" | sed "s|$work|/work|g"
	echo
	echo "# Patches (SHA256, applied in this order with fuzz 0)"
	(cd "$repo" && sha256sum patches/*.patch)
	echo
	echo "# Statically linked libraries (Ubuntu binary package, source package and version)"
	for package in $static_packages; do
		dpkg-query -W -f '${Package} ${source:Package} ${source:Version}\n' "$package:amd64"
	done
	echo
	echo "# Toolchain"
	gcc --version | head -1
	echo
	echo "# Files (SHA256)"
	(cd "$root" && find . -type f -printf '%P\n' | LC_ALL=C sort | xargs -d '\n' sha256sum)
} >"$work/build-manifest.txt"
cp "$work/build-manifest.txt" "$root/share/doc/ogvm-qemu/build-manifest.txt"

# Reproducible archive: sorted names, fixed owner, mode and time.
mkdir -p "$out"
tar -C "$work/package" --sort=name --owner=0 --group=0 --numeric-owner --mtime=@"$SOURCE_DATE_EPOCH" \
	--mode=u+rw,go-w,go+rX --format=gnu -cf - "$name" | gzip -n -9 >"$out/$name-linux-x86_64.tar.gz"
cp "$work/build-manifest.txt" "$out/build-manifest.txt"
echo "Built $name: $(sha256sum <"$out/$name-linux-x86_64.tar.gz" | cut -d' ' -f1)"
