# Toolchain for ogvm's QEMU builds. The base image is pinned by digest and
# every package comes from one dated Ubuntu archive snapshot, so rebuilding
# this image yields the same compiler and the same static libraries.
#
# Ubuntu 22.04 sets the portability floor: the binaries link glibc (2.35)
# dynamically and every other library statically, so they run on any x86_64
# Linux with glibc 2.35 or later (Ubuntu 22.04+, Debian 12+). Changing either
# pin changes the build id.
ARG BASE=ubuntu:22.04@sha256:b000e69a50ff940390233025e7a337fb8469b509e2334fa4d018ac30f3e18cdb

# The snapshot service is HTTPS-only and the base image has no CA bundle. This
# throwaway stage supplies one; apt still verifies the archive signatures.
FROM $BASE AS ca
RUN apt-get update && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends ca-certificates

FROM $BASE
ARG SNAPSHOT=20261201T000000Z
COPY --from=ca /etc/ssl/certs/ca-certificates.crt /etc/ogvm-qemu-bootstrap-ca.crt
# deb-src lines let scripts/deps-source.sh fetch the exact source of every
# statically linked library.
RUN for kind in deb deb-src; do \
      for suite in jammy jammy-updates jammy-security; do \
        echo "$kind https://snapshot.ubuntu.com/ubuntu/$SNAPSHOT $suite main universe"; \
      done; \
    done >/etc/apt/sources.list && \
    printf 'Acquire::https::CAInfo "/etc/ogvm-qemu-bootstrap-ca.crt";\nAcquire::Check-Valid-Until "false";\n' >/etc/apt/apt.conf.d/50ogvm-snapshot && \
    apt-get update && \
    DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
        dpkg-dev gcc libc6-dev libfdt-dev libglib2.0-dev libpcre3-dev libpixman-1-dev libslirp-dev make \
        ninja-build patch pkg-config python3 python3-pip python3-setuptools python3-tomli python3-venv python3-wheel xz-utils zlib1g-dev && \
    rm -rf /var/lib/apt/lists/* && \
    # Only the static archives of these libraries remain, so every lookup
    # (pkg-config or a plain -l) links them statically.
    cd /usr/lib/x86_64-linux-gnu && \
    rm libglib-2.0.so libpcre.so libpixman-1.so libslirp.so libfdt.so libz.so && \
    ls libglib-2.0.a libpcre.a libpixman-1.a libslirp.a libfdt.a libz.a && \
    dpkg-query -W -f '${Package} ${Version} ${source:Package} ${source:Version}\n' >/etc/ogvm-qemu-toolchain.txt
