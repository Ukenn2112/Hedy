#!/bin/sh
# Cross-compile hedy-gateway for an OpenWrt target.
#   usage: build-openwrt.sh [OUTPUT_DIR]
# Environment:
#   OPENWRT_STAGING   OpenWrt staging_dir (required unless both dirs below are set)
#   TOOLCHAIN_DIR     toolchain directory inside it
#   TARGET_DIR        target directory inside it (has OpenSSL and json-c)
#   CC                cross compiler (default: $TOOLCHAIN_DIR/bin/*-openwrt-linux-gcc)
#   OPUS_CFLAGS       extra flags for libopus (e.g. -mfpu=neon-vfpv4)
set -eu

here=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
out=${1:-$here/build/openwrt}
OPENWRT_STAGING=${OPENWRT_STAGING:-}
TOOLCHAIN_DIR=${TOOLCHAIN_DIR:-$(ls -d "$OPENWRT_STAGING"/toolchain-arm_cortex-a7+neon-vfpv4_* 2>/dev/null | head -1)}
TARGET_DIR=${TARGET_DIR:-$(ls -d "$OPENWRT_STAGING"/target-arm_cortex-a7+neon-vfpv4_* 2>/dev/null | head -1)}
[ -d "$TOOLCHAIN_DIR" ] && [ -d "$TARGET_DIR" ] || { echo "set OPENWRT_STAGING / TOOLCHAIN_DIR / TARGET_DIR" >&2; exit 1; }
CC=${CC:-$(ls "$TOOLCHAIN_DIR"/bin/*-openwrt-linux-gcc | head -1)}
STRIP=${STRIP:-${CC%gcc}strip}
export STAGING_DIR=$TARGET_DIR CC

mkdir -p "$out"
OPUS_CFLAGS=${OPUS_CFLAGS:-"-mfpu=neon-vfpv4"} "$here/scripts/build-opus.sh" "$out/opus"

"$CC" -std=c11 -D_GNU_SOURCE -O2 -Wall -Wextra -Werror \
	-I"$out/opus/include" -I"$out/opus/include/opus" -I"$TARGET_DIR/usr/include" \
	"$here"/src/*.c \
	-L"$TARGET_DIR/usr/lib" -Wl,-rpath-link,"$TARGET_DIR/usr/lib" \
	"$out/opus/lib/libopus.a" -lssl -lcrypto -ljson-c -lm -lpthread \
	-o "$out/hedy-gateway"
"$STRIP" "$out/hedy-gateway"
ls -l "$out/hedy-gateway"
