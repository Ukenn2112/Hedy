#!/bin/sh
# Cross-build a static libopus for an OpenWrt target.
#   usage: build-opus.sh OUTPUT_DIR
# Environment: CC (cross compiler, required), HOST (configure triplet,
# default from `$CC -dumpmachine`), OPUS_CFLAGS (extra flags).
set -eu

OPUS_VERSION=1.5.2
OPUS_SHA256=65c1d2f78b9f2fb20082c38cbe47c951ad5839345876e46941612ee87f9a7ce1
OPUS_URL=https://downloads.xiph.org/releases/opus/opus-$OPUS_VERSION.tar.gz

out=${1:?usage: build-opus.sh OUTPUT_DIR}
: "${CC:?set CC to the cross compiler}"
HOST=${HOST:-$($CC -dumpmachine)}
# The cross binutils, not the host ones (macOS ar silently writes empty archives).
AR=${AR:-${CC%gcc}ar}
RANLIB=${RANLIB:-${CC%gcc}ranlib}
export AR RANLIB
mkdir -p "$out"
out=$(cd "$out" && pwd)

if [ -f "$out/lib/libopus.a" ] && [ -f "$out/.version" ] && [ "$(cat "$out/.version")" = "$OPUS_VERSION $HOST" ]; then
	exit 0
fi

work=$out/src
mkdir -p "$work"
tarball=$work/opus-$OPUS_VERSION.tar.gz
if [ ! -f "$tarball" ]; then
	curl -fsSL -o "$tarball.part" "$OPUS_URL"
	mv "$tarball.part" "$tarball"
fi
sum=$( (sha256sum "$tarball" 2>/dev/null || shasum -a 256 "$tarball") | cut -d' ' -f1)
if [ "$sum" != "$OPUS_SHA256" ]; then
	echo "opus tarball checksum mismatch: $sum" >&2
	rm -f "$tarball"
	exit 1
fi
rm -rf "$work/opus-$OPUS_VERSION"
tar -xzf "$tarball" -C "$work"
cd "$work/opus-$OPUS_VERSION"
# Fixed point: faster than float on Cortex-A7, and the encoder/decoder use NEON
# intrinsics where the compiler supports them.
CFLAGS="-O2 -fPIC ${OPUS_CFLAGS:-}" ./configure --host="$HOST" --prefix="$out" \
	--enable-static --disable-shared --enable-fixed-point --disable-doc --disable-extra-programs \
	--disable-dependency-tracking >"$out/configure.log" 2>&1 || { tail -30 "$out/configure.log" >&2; exit 1; }
make -j"$(getconf _NPROCESSORS_ONLN 2>/dev/null || echo 4)" >"$out/make.log" 2>&1 || { tail -30 "$out/make.log" >&2; exit 1; }
make install >>"$out/make.log" 2>&1
[ "$(wc -c <"$out/lib/libopus.a")" -gt 100000 ] || { echo "libopus.a looks empty" >&2; exit 1; }
echo "$OPUS_VERSION $HOST" >"$out/.version"
echo "libopus $OPUS_VERSION -> $out/lib/libopus.a"
