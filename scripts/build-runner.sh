#!/usr/bin/env bash
# Copyright (c) 2026 the wine-wayland-desktop contributors
# Build the unsigned Wine runner from the checkout pinned by wine.lock and package it as <name>.tar.zst. SPDX-License-Identifier: LGPL-2.1-or-later
# Usage: build-runner.sh --wine-src DIR --out DIR [--name NAME] [--jobs N] [--configure-arg ARG]... [--skip-lock-check]
# Steps: lock check -> out-of-tree configure (the flags the runner was tested with) -> make -> make install into a staging dir -> install the launch broker as bin/wine and bin/wineserver (originals kept as *-real) -> write BUILD-INFO -> smoke test -> tar.zst + sha256.
# --configure-arg is appended to configure (for example --without-x); the final arguments are recorded in BUILD-INFO inside the runner.
# Only the Wine source and the tools named by the script are read; the host's Wine prefixes and bottles are never touched. Nothing is signed.
# Output: OUT/<name>.tar.zst, OUT/<name>.tar.zst.sha256, OUT/BUILD-INFO.txt; scratch dirs OUT/build and OUT/stage are kept for inspection.
set -euo pipefail
root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
src='' out='' name='' jobs=$(nproc) skip_lock=0
extra=()
die() { echo "build-runner: $*" >&2; exit 1; }
while (($#)); do
    case $1 in
        --wine-src) src=${2:?}; shift 2 ;;
        --out) out=${2:?}; shift 2 ;;
        --name) name=${2:?}; shift 2 ;;
        --jobs) jobs=${2:?}; shift 2 ;;
        --configure-arg) extra+=("${2:?}"); shift 2 ;;
        --skip-lock-check) skip_lock=1; shift ;;
        -h|--help) sed -n 2,9p "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 0 ;;
        *) die "unknown argument: $1" ;;
    esac
done
[[ -n $src && -n $out ]] || die 'Usage: build-runner.sh --wine-src DIR --out DIR [--name NAME] [--jobs N] [--configure-arg ARG]... [--skip-lock-check]'
[[ $jobs =~ ^[1-9][0-9]*$ ]] || die "--jobs must be a positive integer: $jobs"
src=$(cd -- "$src" && pwd)
mkdir -p -- "$out"
out=$(cd -- "$out" && pwd)
for tool in gcc make flex bison pkg-config x86_64-w64-mingw32-gcc i686-w64-mingw32-gcc zstd tar sha256sum git; do
    command -v "$tool" >/dev/null || die "missing tool: $tool"
done
if ((skip_lock)); then echo 'warning: wine.lock check skipped' >&2; else bash "$root/scripts/check-wine-source.sh" "$src"; fi

commit=$(git -C "$src" rev-parse HEAD)
tree=$(git -C "$src" rev-parse 'HEAD^{tree}')
epoch=$(git -C "$src" log -1 --format=%ct)
version=$(sed -n 's/^Wine version //p' "$src/VERSION")
[[ -n $name ]] || name="wine-${version}-wayland-${commit:0:7}-amd64"
export SOURCE_DATE_EPOCH=$epoch
build=$out/build stage=$out/stage runner=$stage/usr
rm -rf -- "$build" "$stage" "$out/$name".tar.zst*
mkdir -p -- "$build" "$stage"

# The flags of the tested local runner: 64-bit unix side with 32-bit PE (WoW64), no tests, no winemenubuilder, no OSS/OpenCL.
args=(--enable-archs=i386,x86_64 --disable-tests --disable-winemenubuilder --without-oss --without-opencl --prefix=/usr "${extra[@]}")
(cd "$build" && "$src/configure" "${args[@]}") > "$out/configure.log" 2>&1 || { tail -30 "$out/configure.log" >&2; die 'configure failed'; }
# The fork's features hide behind optional libraries: fail loudly instead of shipping a runner without them.
grep -q '^#define SONAME_LIBDBUS_1 ' "$build/include/config.h" || die 'configure did not find libdbus (tray and toast bridge): development package missing?'
# The winewayland.drv Makefile is generated even when the driver is disabled, so check configure's own notice (configure.ac WINE_NOTICE_WITH(wayland)).
! grep -q "the Wayland driver won't be supported" "$out/configure.log" || die 'configure disabled winewayland.drv: wayland-client, wayland-scanner, xkbcommon or xkbregistry development package missing?'
make -C "$build" -j"$jobs" > "$out/make.log" 2>&1 || { tail -40 "$out/make.log" >&2; die 'make failed'; }
make -C "$build" DESTDIR="$stage" install > "$out/install.log" 2>&1 || { tail -30 "$out/install.log" >&2; die 'make install failed'; }
for f in bin/wine bin/wineserver lib/wine/x86_64-unix/winewayland.so lib/wine/x86_64-unix/win32u.so lib/wine/x86_64-windows/wpnapps.dll; do
    [[ -e $runner/$f ]] || die "installed runner lacks $f"
done

# Launch broker: wine and wineserver become the broker, the originals keep their names with a -real suffix.
rm -rf -- "$out/broker"
mkdir -p -- "$out/broker"
# Copy the source so a stale binary left in the source tree is never picked up (make VPATH would reuse it).
cp -- "$root/broker/wine-dispatch.c" "$root/broker/Makefile" "$out/broker/"
make -C "$out/broker" > "$out/broker.log" 2>&1 || { tail -30 "$out/broker.log" >&2; die 'broker build failed'; }
mv -- "$runner/bin/wine" "$runner/bin/wine-real"
mv -- "$runner/bin/wineserver" "$runner/bin/wineserver-real"
install -m 755 "$out/broker/wine-dispatch" "$runner/bin/wine-dispatch"
ln -s wine-dispatch "$runner/bin/wine"
ln -s wine-dispatch "$runner/bin/wineserver"
# Wine 11 WoW64 installs no wine64; Bottles and the tested local runner address 64-bit prefixes through bin/wine64.
[[ -e $runner/bin/wine64 || -L $runner/bin/wine64 ]] || ln -s wine "$runner/bin/wine64"

{
    echo "name: $name"
    echo "wine_version: $version"
    echo "wine_commit: $commit"
    echo "wine_tree: $tree"
    echo "wine_lock: $(grep -E '^(commit|tree|base_commit)=' "$root/wine.lock" | tr '\n' ' ')"
    echo "product_commit: $(git -C "$root" rev-parse HEAD 2>/dev/null || echo unknown)"
    echo "build_date_utc: $(date -u -d "@$epoch" +%FT%TZ) (SOURCE_DATE_EPOCH = Wine commit time)"
    echo "configure: ${args[*]}"
    echo "gcc: $(gcc --version | head -1)"
    echo "mingw: $(x86_64-w64-mingw32-gcc --version | head -1)"
    echo "glibc: $(ldd --version | head -1)"
    echo "signed: no (unsigned general runner; local signing is a separate user step)"
} > "$runner/BUILD-INFO.txt"
cp -- "$runner/BUILD-INFO.txt" "$out/BUILD-INFO.txt"

smoke=$("$runner/bin/wine-real" --version) || die 'wine-real --version failed'
[[ $smoke == "wine-${version}"* ]] || die "unexpected wine-real --version: $smoke"

tar --sort=name --owner=0 --group=0 --numeric-owner --mtime="@$epoch" --transform "s,^\./,$name/," -C "$runner" -cf - . | zstd -19 -T0 -q -o "$out/$name.tar.zst"
(cd "$out" && sha256sum "$name.tar.zst" > "$name.tar.zst.sha256")
echo "OK $out/$name.tar.zst ($(du -h "$out/$name.tar.zst" | cut -f1)) $smoke"
