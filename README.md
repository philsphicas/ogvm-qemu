# ogvm-qemu

ogvm's QEMU: upstream QEMU 9.2.4 plus a small patch series, built
reproducibly and published as a portable Linux x86_64 binary archive. ogvm
downloads the build it pins, checks it against a SHA256 pinned in ogvm and
installs it at `$XDG_DATA_HOME/ogvm/qemu/<build id>/`. ogvm runs every VM
and every disk image operation with it, so hosts need no QEMU packages and
nobody has to build QEMU to use ogvm.

## Patches

[`patches/`](patches) applies to the upstream release in order, with fuzz 0:

| Patches | Change |
|---------|--------|
| 0001 | A model of the Exar XR17V35x PCIe multi-port UARTs (the XR17V8358 16-port cards behind the appliances' RJ45 serial ports). |
| 0002-0005 | SD card: erase high-capacity cards with one write, bulk data transfer, read-ahead, and qtests. |
| 0006-0007 | ARM: flush only what a DACR write changes, rather than the whole TLB. |
| 0008-0009 | The Marvell Orion/Armada SPI controller, and TPM TIS over SPI. |
| 0010 | SD card: flush the backend shortly after writes. |
| 0011-0016 | The `armada388` machine, which boots a CM8100's stock kernel: Armada 38x MPIC, timers, NETA Ethernet, PCIe ports and a Pericom PCIe switch. |
| 0017 | Vendor and device ID properties for `pcie-root-port`, so the OM2200 10G ports sit where the stock udev rules expect them. |

Each patch's commit message explains it.

## Build id

A build id is `<QEMU version>-<12 hex digits>`, such as `9.2.4-374a7dd247f3`.
The digits are the start of a SHA256 over everything that determines the
binaries (`scripts/build-id.sh`):

- `qemu.meta`, the upstream version and tarball SHA256;
- the patches;
- `scripts/build.sh`;
- `toolchain/Dockerfile`.

ogvm instances pin a build id, and a published archive is a function of the
id's inputs only (see [Reproducible builds](#reproducible-builds)), so an id
names exactly one set of binaries. Changing any input gives a new id. Builds
installed under an id are never replaced.

## Portability

The archive runs on x86_64 Linux with glibc 2.34 or later, with no packages to
install. It is tested on Ubuntu 22.04 and 24.04, Debian 12 and 13 and Azure
Linux 3; other distributions with glibc 2.34 or later, such as RHEL 9, should
work but are not tested.

- **glibc stays dynamic** (`libc.so.6`, `libm.so.6`). A fully static glibc
  binary still loads the host's NSS modules for `getaddrinfo` (QEMU resolves
  host names for TCP character devices, which ogvm uses for serial cabling).
  Those modules must come from the same glibc version, so a static glibc
  binary breaks on other distributions.
- **Every other library is linked statically**: glib, pcre, pixman, libslirp,
  libfdt and zlib. The toolchain image keeps only their static archives.
  There are no bundled shared libraries and no rpath.
- **The toolchain is Ubuntu 22.04**, whose glibc 2.35 sets the floor. The
  binaries actually need `GLIBC_2.34`, and `build-manifest.txt` records it.
- **A static musl build was not chosen.** It would avoid the NSS problem too,
  but it moves QEMU off glibc, its primary tested platform, and swaps in
  musl's simpler allocator under allocation-heavy TCG, which runs the CM8100
  (ARM) VMs. The glibc build already meets the portability goal.

`scripts/check-portable.sh` checks every build in fresh `ubuntu:22.04`,
`ubuntu:24.04`, `debian:12`, `debian:13` and Azure Linux 3
(`mcr.microsoft.com/azurelinux/base/core:3.0`) containers. Each runs the
extracted archive as an unprivileged user with no network and no extra
packages:

- it lists the patched devices and machines;
- it runs `qemu-img` and `qemu-io` as ogvm does: it converts a raw image to
  qcow2, checks it, reads its info, writes to it and copies it back out with
  `qemu-img dd`;
- it boots SeaBIOS from the archive's data files with a virtio NIC on user
  networking and a TCP character device that resolves `localhost`;
- it starts the `armada388` machine;
- it also boots under KVM where `/dev/kvm` is available.

The archive ships what ogvm runs:

- `qemu-system-x86_64` and `qemu-system-arm`, which find their data files
  relative to themselves (`share/qemu`): the x86 and ARM firmware, option
  ROMs and keymaps. Firmware for other architectures is left out.
- `qemu-img` and `qemu-io`, with which ogvm creates, checks and edits the
  instances' qcow2 disks.

`qemu-bridge-helper` is not shipped. It attaches a VM to a host bridge, which
needs `CAP_NET_ADMIN`, so it only works installed setuid root (or with that
file capability) in a root-owned location, with the bridge ACL in
`/etc/qemu/bridge.conf`. A copy unpacked into a user's cache can be neither,
and installing one is the distribution's job. ogvm therefore uses the
distribution's helper for `--nic bridge:NAME` only; its protocol (pass a TAP
file descriptor over a socket) is stable across QEMU versions. `--nic
tap:NAME`, on a persistent TAP the administrator creates for the user, needs
no helper or QEMU package at all.

## Layout

| Path | Contents |
|------|----------|
| `qemu.meta` | Upstream QEMU version and tarball SHA256. |
| `patches/` | The patch series. |
| `toolchain/Dockerfile` | The pinned toolchain: Ubuntu 22.04 by digest, packages from one dated `snapshot.ubuntu.com` snapshot. |
| `scripts/build.sh` | Builds from the committed inputs. It runs inside the container without network. It patches, configures, builds, runs the qtests that the patches add (XR17V35x, SD card, DACR and `armada388`), and packages the archive. |
| `scripts/container-build.sh` | Fetches and verifies the upstream tarball, then runs `build.sh` in the toolchain container. |
| `scripts/build-id.sh` | Prints the build id. |
| `scripts/check-portable.sh` | The clean-distribution check described above. |
| `scripts/deps-source.sh` | Fetches the exact Ubuntu sources of the statically linked libraries. |
| `scripts/local-build.sh` | Builds and installs into ogvm's cache. ogvm's `make qemu` runs it. |
| `expected.sha256` | The archive the current inputs must reproduce. CI fails on any difference. |

## Reproducible builds

The archive is a function of the build id's inputs. These are fixed:

- the source and build paths in the container, with `-ffile-prefix-map`;
- `SOURCE_DATE_EPOCH`, `PYTHONHASHSEED`, `LC_ALL` and `TZ`;
- the archive's member order, owners, modes and times.

Two independent builds give byte-identical archives, and CI checks every
build against `expected.sha256`:

```bash
scripts/container-build.sh out      # needs docker or podman, about 5 minutes
(cd out && sha256sum -c ../expected.sha256)
```

## Releases

CI (`.github/workflows/build.yml`) builds and checks every push. Pushing a
`v*` tag publishes a release, one per published build id, with:

- `ogvm-qemu-<build id>-linux-x86_64.tar.gz`, the binaries and data files;
- `build-manifest.txt`, which records:
  - the build id, the upstream tarball and the patch SHA256s;
  - the configure options;
  - the static libraries' package versions;
  - the shared libraries and glibc floor;
  - the SHA256 of every file in the archive;
- `SHA256SUMS`;
- the complete corresponding source:
  - `qemu-<version>.tar.xz`, upstream QEMU, which includes the sources of the
    shipped firmware (`roms/`);
  - `ogvm-qemu-<tag>-source.tar.gz`, this repository;
  - `ogvm-qemu-<tag>-deps-source.tar`, the Ubuntu source packages of the
    statically linked libraries;
  - `toolchain-packages.txt`, the toolchain's exact package versions.

ogvm pins the tag, the commit, the build id and the archive's SHA256. The
archive downloads anonymously from
`https://github.com/philsphicas/ogvm-qemu/releases/download/<tag>/<asset>`.

## Changing QEMU

1. Edit `patches/` (or `qemu.meta`, `scripts/build.sh` or the toolchain).
   `scripts/build-id.sh` then prints a new id.
2. Build twice and check that the archives match: `scripts/container-build.sh
   out/a` and `out/b`.
3. Run `scripts/check-portable.sh out/a`.
4. Record the archive's SHA256 in `expected.sha256`.
5. Commit, push, tag `vN`, then update ogvm's QEMU manifest.

`scripts/local-build.sh` installs a build for local testing. ogvm's `make
qemu` runs it from the commit that ogvm pins, or from `OGVM_QEMU_DIR`.

## License

The patches, like QEMU, are under the GNU General Public License: the files
they add are GPL-2.0-or-later, as their headers state. Everything else in
this repository is GPL-2.0-only; see [COPYING](COPYING). The archive also
carries:

- QEMU's `COPYING` and `LICENSE`;
- the license of each statically linked library: glib (LGPL-2.1+), pcre
  (BSD), pixman (MIT), libslirp (BSD-3-Clause), libfdt (GPL-2.0+ or
  BSD-2-Clause) and zlib (Zlib);
- `edk2-licenses.txt`.

The corresponding source of each release's binaries, including the
LGPL-licensed glib that is linked statically, is published with the release
itself.
