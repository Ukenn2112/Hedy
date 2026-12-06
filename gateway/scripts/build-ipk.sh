#!/bin/sh
# Package hedy-gateway and luci-app-hedy as .ipk files for opkg, without the
# OpenWrt SDK. Installed this way they survive firmware updates that carry only
# configuration and opkg packages over to the new system.
#   usage: build-ipk.sh [RELEASE]          (package release, default 1)
# Needs build/openwrt/hedy-gateway (scripts/build-openwrt.sh) and po2lmo from a
# LuCI checkout (PO2LMO).
# Environment: ARCH (default arm_cortex-a7_neon-vfpv4), PO2LMO.
set -eu

here=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
release=${1:-1}
arch=${ARCH:-arm_cortex-a7_neon-vfpv4}
version=$(sed -n 's/^#define HEDY_VERSION "\(.*\)"/\1/p' "$here/src/gw.h")
[ -n "$version" ] || { echo "no HEDY_VERSION in src/gw.h" >&2; exit 1; }
[ -x "${PO2LMO:-}" ] || { echo "set PO2LMO to po2lmo from a LuCI checkout" >&2; exit 1; }
bin=$here/build/openwrt/hedy-gateway
[ -x "$bin" ] || { echo "build $bin first (scripts/build-openwrt.sh)" >&2; exit 1; }
out=$here/build/ipk
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
mkdir -p "$out"

# macOS tar would add ._* AppleDouble files; force root ownership in the archives.
export COPYFILE_DISABLE=1
if tar --version 2>/dev/null | grep -q bsdtar; then
	owner="--uid 0 --gid 0 --uname root --gname root --no-mac-metadata --no-xattrs"
else
	owner="--owner=0 --group=0 --numeric-owner"
fi

# pack DIR NAME ARCH: DIR holds the files and CONTROL/
pack() {
	t=$work/pack-$2
	mkdir -p "$t"
	# shellcheck disable=SC2086
	(cd "$1" && tar $owner --exclude ./CONTROL -czf "$t/data.tar.gz" .)
	# shellcheck disable=SC2086
	(cd "$1/CONTROL" && tar $owner -czf "$t/control.tar.gz" .)
	echo 2.0 >"$t/debian-binary"
	ipk=$out/$2_$version-${release}_$3.ipk
	# shellcheck disable=SC2086
	(cd "$t" && tar $owner -czf "$ipk" ./debian-binary ./control.tar.gz ./data.tar.gz)
	echo "$ipk"
}

# hedy-gateway: the daemon and its init script
g=$work/hedy-gateway
mkdir -p "$g/CONTROL" "$g/usr/sbin" "$g/etc/init.d"
cp "$bin" "$g/usr/sbin/hedy-gateway"
cp "$here/openwrt/hedy-gateway.init" "$g/etc/init.d/hedy-gateway"
chmod 755 "$g/usr/sbin/hedy-gateway" "$g/etc/init.d/hedy-gateway"
# Licenses: Hedy's, and libopus's (linked statically into the binary).
opus_copying=$(ls "$here"/build/openwrt/opus/src/opus-*/COPYING 2>/dev/null | head -1)
[ -f "$opus_copying" ] || { echo "no libopus COPYING: build with scripts/build-openwrt.sh first" >&2; exit 1; }
mkdir -p "$g/usr/share/licenses/hedy-gateway"
cp "$here/../LICENSE" "$here/../NOTICE" "$g/usr/share/licenses/hedy-gateway/"
cp "$opus_copying" "$g/usr/share/licenses/hedy-gateway/opus-COPYING"
cat >"$g/CONTROL/control" <<EOF
Package: hedy-gateway
Version: $version-$release
Depends: libc, libopenssl3, libjson-c5, ca-bundle
Architecture: $arch
Section: net
Maintainer: Hedy
License: Apache-2.0 AND BSD-3-Clause
Description: Hedy gateway: the router side of the Hedy iPhone calling and SMS app
EOF
cat >"$g/CONTROL/postinst" <<'EOF'
#!/bin/sh
[ -n "${IPKG_INSTROOT:-}" ] && exit 0
# The state holds pairing secrets; firmware updates recreate directories 0755.
mkdir -p /etc/hedy
chmod 700 /etc/hedy
for d in /etc/hedy/state /etc/hedy/state/devices; do [ ! -d "$d" ] || chmod 700 "$d"; done
grep -qx '/etc/hedy/' /etc/sysupgrade.conf 2>/dev/null || echo /etc/hedy/ >>/etc/sysupgrade.conf
# An upgrade's prerm stopped the gateway: start the new one if it is enabled.
! /etc/init.d/hedy-gateway enabled 2>/dev/null || /etc/init.d/hedy-gateway restart
exit 0
EOF
cat >"$g/CONTROL/prerm" <<'EOF'
#!/bin/sh
[ -n "${IPKG_INSTROOT:-}" ] && exit 0
/etc/init.d/hedy-gateway stop 2>/dev/null
exit 0
EOF
chmod 755 "$g/CONTROL/postinst" "$g/CONTROL/prerm"
pack "$g" hedy-gateway "$arch"

# luci-app-hedy: the page and its zh-cn / ja translations
l=$work/luci-app-hedy
mkdir -p "$l/CONTROL" "$l/usr/lib/lua/luci/i18n"
(cd "$here/openwrt/luci-app-hedy/root" && tar -cf - .) | (cd "$l" && tar -xf -)
"$PO2LMO" "$here/openwrt/luci-app-hedy/po/zh_Hans/hedy.po" "$l/usr/lib/lua/luci/i18n/hedy.zh-cn.lmo"
"$PO2LMO" "$here/openwrt/luci-app-hedy/po/ja/hedy.po" "$l/usr/lib/lua/luci/i18n/hedy.ja.lmo"
mkdir -p "$l/usr/share/licenses/luci-app-hedy"
cp "$here/../LICENSE" "$here/../NOTICE" "$l/usr/share/licenses/luci-app-hedy/"
find "$l" \( -name '._*' -o -name .DS_Store \) -exec rm -f {} +
cat >"$l/CONTROL/control" <<EOF
Package: luci-app-hedy
Version: $version-$release
Depends: luci-base, rpcd-mod-ucode, hedy-gateway
Architecture: all
Section: luci
Maintainer: Hedy
License: Apache-2.0
Description: LuCI page for the Hedy gateway (with zh-cn and ja translations)
EOF
cat >"$l/CONTROL/postinst" <<'EOF'
#!/bin/sh
[ -n "${IPKG_INSTROOT:-}" ] && exit 0
[ ! -f /etc/uci-defaults/luci-hedy ] || { sh /etc/uci-defaults/luci-hedy && rm -f /etc/uci-defaults/luci-hedy; }
/etc/init.d/rpcd reload 2>/dev/null
exit 0
EOF
chmod 755 "$l/CONTROL/postinst"
pack "$l" luci-app-hedy all
