include $(TOPDIR)/rules.mk

PKG_NAME:=routerha
include ../version.mk
PKG_LICENSE:=MIT
include $(INCLUDE_DIR)/package.mk

define Package/routerha
  SECTION:=net
  CATEGORY:=Network
  TITLE:=RouterHA shared gateway manager
  PKGARCH:=all
  DEPENDS:=+ucode +ucode-mod-uci +ucode-mod-ubus +ucode-mod-uloop +ucode-mod-fs +ucode-mod-socket +kmod-macvlan +ip-full +ip-bridge +iputils-arping +coreutils-timeout
endef

define Package/routerha/conffiles
/etc/config/routerha
/etc/routerha/
endef

define Build/Compile
endef

define Package/routerha/install
	$(CP) ./files/. $(1)/
	$(INSTALL_DATA) ../../LICENSE $(1)/usr/share/routerha/LICENSE
	chmod 0755 $(1)/etc/init.d/routerha $(1)/lib/netifd/proto/rhabackup.sh
	chmod 0700 $(1)/etc/routerha
	chmod 0600 $(1)/etc/config/routerha $(1)/etc/routerha/master.sh $(1)/etc/routerha/backup.sh
	chmod 0644 $(1)/usr/share/routerha/*.uc
endef

define Package/routerha/preinst
#!/bin/sh
[ -z "$$IPKG_INSTROOT" ] && [ "$$PKG_UPGRADE" = 1 ] || exit 0
[ ! -x /etc/init.d/routerha ] || /etc/init.d/routerha stop
endef

define Package/routerha/prerm
#!/bin/sh
[ -z "$$IPKG_INSTROOT" ] && [ "$$PKG_UPGRADE" != 1 ] || exit 0
[ -f /etc/routerha/network-owner ] || exit 0
mkdir -p -m 700 /var/run/routerha/uci
exec /usr/libexec/timeout-coreutils -s KILL 35 /usr/bin/ucode /usr/share/routerha/worker.uc cleanup
endef

$(eval $(call BuildPackage,routerha))
