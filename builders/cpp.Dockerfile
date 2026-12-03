# The C/C++ builder image: cross-compile, then bundle the shared-library closure.
#
# A bookworm base so the glibc matches the device, and a cross toolchain so no
# qemu is needed. The image leaves an unpacked tree: the engine asserts the glibc
# floor and writes the deterministic tarball, so that logic lives in one tested
# place rather than in every Dockerfile.
FROM debian:bookworm

# The cross toolchain package names, passed explicitly by the adapter rather than
# derived here — a wrong derivation silently installs the native compiler.
ARG CROSS_GCC=gcc-x86-64-linux-gnu
ARG CROSS_GXX=g++-x86-64-linux-gnu
ARG CROSS_BINUTILS=binutils-x86-64-linux-gnu
ARG CROSS_PREFIX=x86_64-linux-gnu-
ARG MULTIARCH=x86_64-linux-gnu
ARG DEB_ARCH=amd64
ARG GLIBC_FLOOR=2.36
ARG BUILD_CMD="make"
ARG LIBS=""
# System build dependencies, space-separated apt names. `name:arch` installs the
# target architecture's package: that is what a cross build of a project with
# libraries (headers + pkg-config) needs. Empty keeps the image as it was.
ARG APT_DEPS=""

RUN dpkg --add-architecture ${DEB_ARCH} && apt-get update && apt-get install -y --no-install-recommends \
      ${CROSS_GCC} ${CROSS_GXX} ${CROSS_BINUTILS} \
      make cmake ninja-build pkg-config ca-certificates tar binutils ${APT_DEPS} \
    && rm -rf /var/lib/apt/lists/*

# Point the project's build at the cross compiler, so a plain `make` works.
ENV CC=${CROSS_PREFIX}gcc
ENV CXX=${CROSS_PREFIX}g++
ENV AR=${CROSS_PREFIX}ar
# pkg-config must answer for the target, never the host: a cross build that finds
# host headers compiles and then fails at link, or links something the device
# cannot load.
ENV PKG_CONFIG_LIBDIR=/usr/lib/${MULTIARCH}/pkgconfig:/usr/share/pkgconfig
ENV PKG_CONFIG_PATH=
ENV PKG_CONFIG_SYSROOT_DIR=/

WORKDIR /src
COPY . /src

# Run the project's build, then stage what it produced. The recipe's build step
# is expected to write into /out/app.
RUN /bin/sh -c "$BUILD_CMD" && \
    mkdir -p /out/stage && \
    if [ -d /out/app ]; then cp -a /out/app/. /out/stage/; fi

# Bundle the shared-library closure of everything staged, minus the glibc core
# the device rootfs already provides. readelf, never ldd: ldd would try to run a
# foreign binary.
#
# The closure is iterative: a bundled library has its own NEEDED entries
# (libbrotlidec needs libbrotlicommon), and one pass would ship an adb that fails
# to load on the device with "cannot open shared object file". Repeat until a pass
# adds nothing, with a bound so a cyclic graph cannot spin.
RUN set -e; \
    if [ -n "$LIBS" ]; then \
      mkdir -p /out/stage/lib; \
      for pass in 1 2 3 4 5 6; do \
        added=0; \
        for f in $(find /out/stage -type f \( -perm -u+x -o -name '*.so*' \)); do \
          for lib in $(readelf -d --wide "$f" 2>/dev/null | grep -o 'Shared library: \[[^]]*\]' | sed 's/.*\[//; s/\]//'); do \
            case "$lib" in libc.so*|libm.so*|libpthread.so*|libdl.so*|librt.so*|libgcc_s.so*|libstdc++.so*|ld-linux*) continue;; esac; \
            [ -e "/out/stage/lib/$lib" ] && continue; \
            src=$(find /usr/lib/${MULTIARCH} /lib/${MULTIARCH} -name "$lib" 2>/dev/null | head -1); \
            if [ -n "$src" ]; then cp -L "$src" "/out/stage/lib/$lib"; added=1; fi; \
          done; \
        done; \
        [ "$added" = 0 ] && break; \
      done; \
    fi

FROM scratch
COPY --from=0 /out/stage/ /out/stage/
