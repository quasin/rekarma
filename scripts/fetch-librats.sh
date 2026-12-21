#!/usr/bin/env bash
# Build librats from source for each target and vendor the result into
# vendor/librats/<arch>-<os>-<abi>/ (include/ + librats.a).
#
# Nothing from librats is committed: vendor/ is generated, gitignored, and
# (re)created here — install.sh calls this script. Run it once after a clone,
# before `zig build`; rerun it to bump the pin. Pass targets to build a subset:
#
#     bash scripts/fetch-librats.sh aarch64-linux-gnu
#
# The prebuilt release archives (librats-linux-x64-*.zip) are built with the
# CMake defaults, and RATS_BITTORRENT — the whole bittorrent stack, magnet links
# included — is OFF by default: their rats_bt_* entry points are stubs that
# return RATS_ERR_NOT_ENABLED. `--magnet` needs a library that really has that
# stack, so the archive is not enough and the source build below turns the
# option on.
#
# From 4.0.0 on, librats is built on libdegitx, which is a git submodule and so
# absent from librats' source tarball. Its code is fetched separately at the
# commit the 4.0.0 tree pins (the gitlink in the tag), and its headers and one
# static archive per built component are vendored beside librats' own: a static
# librats.a does not contain them, and the headers it exports include them.
#
# The C++ compiler is Zig's own (`zig c++ -target <triple>`), not a cross-GCC:
# it needs no root, and it emits objects against Zig's bundled libc++, which is
# what the final binary links. That is also what makes the archive portable
# across architectures — a GCC-built one pulls in the system libstdc++/__cxx11
# ABI and cannot enter a cross-target link at all.
#
# The source tarball has no .git, so librats' CMake would fall back to the
# hardcoded 1.0.0.0 and `rats_version()` would report that whatever the pin
# says — `rekarma --version` then lies about the library it was built from.
# -DRATS_VERSION_OVERRIDE is the knob the project provides for tarball builds;
# the installed version.h is read back below so a build that ignored it fails
# here instead of printing a false version.
set -euo pipefail

LIBRATS_VERSION="4.0.0"
URL="https://github.com/librats/librats/archive/refs/tags/${LIBRATS_VERSION}.tar.gz"
SHA256="41502c494490f077b98c785d5a47a32b12672b9777f0c2c000da1e6675aaf98f"

# The libdegitx submodule commit librats 4.0.0 points at (gitlink
# external/libdegitx); a source tarball does not include it.
LIBDEGITX_COMMIT="344dd135671aba954e47833a4e76e2a132a69524"
LIBDEGITX_URL="https://github.com/DEgITx/libdegitx/archive/${LIBDEGITX_COMMIT}.tar.gz"
LIBDEGITX_SHA256="8ea65c48ba8fca623fd4676445fabd8d12e8e19a59e2414976ad007ecaead0ae"

# The triples build.zig looks for; keep in sync with README/AGENTS.md. riscv64
# is supported through the libdegitx patch below.
DEFAULT_TARGETS=(x86_64-linux-gnu aarch64-linux-gnu riscv64-linux-gnu)
targets=("$@")
[ ${#targets[@]} -eq 0 ] && targets=("${DEFAULT_TARGETS[@]}")

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
tmp_dir="$(mktemp -d)"
trap 'rm -rf "$tmp_dir"' EXIT

for tool in cmake make curl tar zig patch; do
    command -v "$tool" >/dev/null || {
        echo "$tool is required to build librats from source" >&2
        exit 1
    }
done

fetch() {
    local url="$1" dest="$2" want="$3"
    echo "Fetching $url"
    curl -fsSL -o "$dest" "$url"
    local actual
    actual="$(sha256sum "$dest" | awk '{print $1}')"
    if [ "$actual" != "$want" ]; then
        echo "sha256 mismatch for $url: expected $want, got $actual" >&2
        exit 1
    fi
}

fetch "$URL" "$tmp_dir/librats.tar.gz" "$SHA256"
fetch "$LIBDEGITX_URL" "$tmp_dir/libdegitx.tar.gz" "$LIBDEGITX_SHA256"

tar -xzf "$tmp_dir/librats.tar.gz" -C "$tmp_dir"
tar -xzf "$tmp_dir/libdegitx.tar.gz" -C "$tmp_dir"
src_dir="$tmp_dir/librats-${LIBRATS_VERSION}"
degitx_dir="$tmp_dir/libdegitx-${LIBDEGITX_COMMIT}"

# libdegitx's crc32 kernel is marked __attribute__((target("sse4.2"))), which
# Clang 22 (the compiler Zig 0.17's `zig c++` ships) no longer treats as
# implying the `crc32` feature that _mm_crc32_* requires. The x86 attribute is
# the only one that needs the extra feature; ARM's target("crc") is fine.
sed -i 's/target("sse4\.2")/target("sse4.2,crc32")/' "$degitx_dir/src/degitx/core/crc.cpp"

# libdegitx rejects any architecture but x64/x86/arm64/armv7 with a hard #error
# in platform.hpp, but its instruction-set-specific code all has a portable
# fallback (slicing-by-8 CRC, scalar crypto), so riscv64 is only a missing arch
# branch: the arch macro itself, the CpuArch enum, the Linux detection (its
# #else arm64 branch would otherwise be compiled on riscv) and an asm hint
# (`yield` is ARM). The patch is applied for every target — it only adds a
# branch nothing else can take.
patch --batch -p1 -d "$degitx_dir" < "$repo_root/scripts/libdegitx-riscv64.patch"

for target in "${targets[@]}"; do
    echo "Building librats $LIBRATS_VERSION for $target"
    build_dir="$tmp_dir/build-$target"

    # cmake wants a single compiler path, and the target has to ride along, so
    # each target gets a two-line wrapper.
    printf '#!/bin/sh\nexec zig cc -target %s "$@"\n' "$target" >"$tmp_dir/cc-$target"
    printf '#!/bin/sh\nexec zig c++ -target %s "$@"\n' "$target" >"$tmp_dir/cxx-$target"
    chmod +x "$tmp_dir/cc-$target" "$tmp_dir/cxx-$target"

    # RATS_BITTORRENT is the point of building here (magnet/bittorrent);
    # 4.0.0 split the old RATS_SEARCH_FEATURES into RATS_BITTORRENT and
    # RATS_DHT_SPIDER and refuses the old name. Tests, the reference client and
    # the examples are not part of the library we vendor. Static only: the
    # binary must not need librats.so at runtime. -g0: `zig c++` emits debug info
    # by default, which turns ~8 MB of archive into ~80 MB and lands in the
    # binary. -Wno-c2y-extensions: libdegitx's encoding.cpp uses __COUNTER__,
    # which Clang 22 (Zig 0.17.1) flags as a C2y extension under -Werror —
    # unrelated to the target, but it fails the riscv64 build.
    cmake -S "$src_dir" -B "$build_dir" \
        -DCMAKE_SYSTEM_NAME=Linux \
        -DCMAKE_SYSTEM_PROCESSOR="${target%%-*}" \
        -DCMAKE_C_COMPILER="$tmp_dir/cc-$target" \
        -DCMAKE_CXX_COMPILER="$tmp_dir/cxx-$target" \
        -DCMAKE_BUILD_TYPE=Release \
        -DCMAKE_C_FLAGS="-g0" \
        -DCMAKE_CXX_FLAGS="-g0 -Wno-c2y-extensions" \
        -DRATS_VERSION_OVERRIDE="$LIBRATS_VERSION" \
        -DRATS_DEGITX_SOURCE_DIR="$degitx_dir" \
        -DRATS_BITTORRENT=ON \
        -DRATS_STORAGE=ON \
        -DRATS_BUILD_TESTS=OFF \
        -DRATS_BUILD_CLIENT=OFF \
        -DRATS_BUILD_EXAMPLES=OFF \
        -DRATS_STATIC_LIBRARY=ON \
        -DRATS_SHARED_LIBRARY=OFF >/dev/null

    cmake --build "$build_dir" -j"$(nproc)" >/dev/null

    # `cmake --install` is what puts the generated librats/util/version.h (and
    # features.h) beside the public headers; the release archive ships neither
    # (the old fetch script had to supply a hand-written features.h).
    cmake --install "$build_dir" --prefix "$tmp_dir/prefix-$target" >/dev/null

    # The linked library must report the pinned tag, or --version lies.
    version_h="$tmp_dir/prefix-$target/include/librats/util/version.h"
    major="${LIBRATS_VERSION%%.*}"
    rest="${LIBRATS_VERSION#*.}"
    minor="${rest%%.*}"
    patch="${rest#*.}"
    for want in "MAJOR $major" "MINOR $minor" "PATCH $patch"; do
        field="${want%% *}"
        value="${want##* }"
        grep -q "LIBRATS_VERSION_${field} ${value}\$" "$version_h" || {
            echo "version.h does not say $field=$value:" >&2
            grep "LIBRATS_VERSION_${field} " "$version_h" >&2
            exit 1
        }
    done

    # Replace any earlier unpack rather than merging into it, so a version bump
    # cannot leave stale headers behind.
    vendor_dir="$repo_root/vendor/librats/$target"
    rm -rf "$vendor_dir"
    mkdir -p "$vendor_dir"
    cp -r "$tmp_dir/prefix-$target/include" "$vendor_dir/include"
    cp "$tmp_dir/prefix-$target/lib/librats.a" "$vendor_dir/librats.a"
    # libdegitx is installed as one archive per component; copy them all so
    # build.zig can link the ones librats references. A static librats.a only
    # references their symbols, and its headers include degitx's.
    cp "$tmp_dir/prefix-$target"/lib/libdegitx_*.a "$vendor_dir/"
    echo "  vendor/librats/$target ($(du -h "$vendor_dir/librats.a" | cut -f1) + libdegitx)"
done

echo "Vendored librats $LIBRATS_VERSION for: ${targets[*]}"
