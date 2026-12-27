include $(TOPDIR)/rules.mk

PKG_NAME:=luci-app-routerha
include ../version.mk
PKG_LICENSE:=MIT
PKG_BUILD_DEPENDS:=luci-base/host
include $(INCLUDE_DIR)/package.mk

define Package/luci-app-routerha
  SECTION:=luci
  CATEGORY:=LuCI
  SUBMENU:=3. Applications
  TITLE:=LuCI for RouterHA
  PKGARCH:=all
  DEPENDS:=+luci-base +luci-mod-status +rpcd-mod-file +routerha
  EXTRA_DEPENDS:=routerha (=$(PKG_VERSION)-r$(PKG_RELEASE))
endef

define Build/Compile
	po2lmo ./po/zh_Hans/routerha.po $(PKG_BUILD_DIR)/routerha.zh-cn.lmo
endef

define Package/luci-app-routerha/install
	$(INSTALL_DIR) $(1)/www $(1)/usr/lib/lua/luci/i18n
	$(CP) ./htdocs/. $(1)/www/
	$(CP) ./root/. $(1)/
	$(INSTALL_DATA) $(PKG_BUILD_DIR)/routerha.zh-cn.lmo $(1)/usr/lib/lua/luci/i18n/
endef

$(eval $(call BuildPackage,luci-app-routerha))
