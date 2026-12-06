#!/bin/bash
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
output="$root/.mtp-dependencies"
work="$(mktemp -d "${TMPDIR:-/tmp}/andbridge-mtp.XXXXXX")"
trap 'rm -rf "$work"' EXIT

fetch() {
    local archive="$1" checksum="$2"
    shift 2
    if [[ -n "${MTP_SOURCE_ARCHIVES:-}" ]]; then
        cp "$MTP_SOURCE_ARCHIVES/$archive" "$work/"
    else
        for url in "$@"; do
            if /usr/bin/curl --proto '=https' --fail --location --silent --show-error \
                --connect-timeout 15 --max-time 120 "$url" -o "$work/$archive"; then
                break
            fi
        done
    fi
    printf '%s  %s\n' "$checksum" "$work/$archive" | /usr/bin/shasum -a 256 -c -
}

usb_version=1.0.30
mtp_version=1.1.23
fetch "libusb-$usb_version.tar.bz2" fea36f34f9156400209595e300840767ab1a385ede1dc7ee893015aea9c6dbaf \
    "https://github.com/libusb/libusb/releases/download/v$usb_version/libusb-$usb_version.tar.bz2"
fetch "libmtp-$mtp_version.tar.gz" 74a2b6e8cb4a0304e95b995496ea3ac644c29371649b892b856e22f12a0bdeed \
    "https://downloads.sourceforge.net/project/libmtp/libmtp/$mtp_version/libmtp-$mtp_version.tar.gz" \
    "https://deb.debian.org/debian/pool/main/libm/libmtp/libmtp_$mtp_version.orig.tar.gz"

jobs="$(/usr/sbin/sysctl -n hw.logicalcpu 2>/dev/null || echo 4)"
sdk="$(xcrun --sdk macosx --show-sdk-path)"
export CC="$(xcrun --sdk macosx --find clang)"
export MACOSX_DEPLOYMENT_TARGET=10.15
mkdir -p "$output/include" "$output/lib"

if ! pkg_config="$(command -v pkg-config)"; then
    pkgconf_version=3.0.11
    fetch "pkgconf-$pkgconf_version.tar.xz" d0cd841bc8e55b9da888106c00dc256d05b7d1d8e5a46f4be4eb4c5125bd2dc4 \
        "https://distfiles.ariadne.space/pkgconf/pkgconf-$pkgconf_version.tar.xz"
    tar xf "$work/pkgconf-$pkgconf_version.tar.xz" -C "$work"
    pkg_config="$work/pkgconf-$pkgconf_version/pkgconf"
    (
        cd "$work/pkgconf-$pkgconf_version"
        CFLAGS="-O2 -isysroot $sdk" LDFLAGS="-isysroot $sdk" ./configure --disable-shared
        make -j "$jobs" pkgconf
    )
fi

usb_libraries=()
mtp_libraries=()
for arch in arm64 x86_64; do
    build="$work/$arch"
    prefix="$build/install"
    mkdir -p "$build"
    tar xf "$work/libusb-$usb_version.tar.bz2" -C "$build"
    tar xf "$work/libmtp-$mtp_version.tar.gz" -C "$build"

    export CFLAGS="-O2 -arch $arch -isysroot $sdk"
    export LDFLAGS="-arch $arch -isysroot $sdk"
    (
        cd "$build/libusb-$usb_version"
        ./configure --host="$arch-apple-darwin" --prefix="$prefix" --enable-static --disable-shared
        make -j "$jobs" -C libusb
        make -C libusb install
    )
    (
        cd "$build/libmtp-$mtp_version"
        PKG_CONFIG="$pkg_config" PKG_CONFIG_LIBDIR="$prefix/lib/pkgconfig" \
            LIBUSB_CFLAGS="-I$prefix/include/libusb-1.0" \
            LIBUSB_LIBS="$prefix/lib/libusb-1.0.a -framework IOKit -framework CoreFoundation -framework Security" \
            ./configure --host="$arch-apple-darwin" --prefix="$prefix" --enable-static --disable-shared --disable-mtpz
        make -j "$jobs" -C src
        make -C src install
    )
    usb_libraries+=("$prefix/lib/libusb-1.0.a")
    mtp_libraries+=("$prefix/lib/libmtp.a")
done

xcrun lipo -create "${usb_libraries[@]}" -output "$output/lib/libusb-1.0.a"
xcrun lipo -create "${mtp_libraries[@]}" -output "$output/lib/libmtp.a"
cp "$prefix/include/libmtp.h" "$output/include/"
echo "Built libmtp and libusb for Apple silicon and Intel."
