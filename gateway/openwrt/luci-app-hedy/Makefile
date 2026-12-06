# LuCI page for the Hedy gateway. Build it from a LuCI feed checkout or the
# OpenWrt SDK (copy this directory to feeds/luci/applications/); luci.mk
# installs root/ and turns po/ into luci-i18n-hedy-* language packages.
include $(TOPDIR)/rules.mk

LUCI_TITLE:=LuCI page for the Hedy gateway
LUCI_DEPENDS:=+luci-base
LUCI_PKGARCH:=all
PKG_LICENSE:=Apache-2.0

include ../../luci.mk

# call BuildPackage - OpenWrt buildroot signature
