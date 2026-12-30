# pt1570-pamsguard — WAN 自愈阶梯打包(12-30 拍板,基于 run#6 / 77afcff)
# 源: PAMS-Infra deploy/pamsguard.sh + pamsguard.initd(12-29 199.1 实弹上线版)
# 落盘: 本体 squashfs 只读区 /usr/libexec/pamsguard.sh + /etc/init.d/pamsguard;
#       旋钮/marker 仍在 /root/pamsguard/(overlay,sysupgrade 保留配置幸存):
#       conf(参数覆盖)/DRYRUN(影子)/DISABLED(急停)/simfail(演练)/last_reboot
# 依赖刻意为空: EPON sysfs 路径运行时 glob 发现,发现不到则 STEP2 自动降级
#   (脚本自守,跨 PT1570 机器通用)。
# 逻辑与 199.1 手工部署版零差异(仅头注/服务路径改造),阶梯判据见脚本头注。

include $(TOPDIR)/rules.mk

PKG_NAME:=pt1570-pamsguard
PKG_VERSION:=20261230
PKG_RELEASE:=1

include $(INCLUDE_DIR)/package.mk

define Package/pt1570-pamsguard
  SECTION:=base
  CATEGORY:=Base system
  TITLE:=WAN self-heal ladder for PT1570-R10
  DEPENDS:=+procd
endef

define Package/pt1570-pamsguard/description
  WAN self-heal ladder: 3-probe ping bound to default-route dev x8 fails ->
  ifdown/ifup wan -> epon_deregister (9-byte epoch API, retry x3) ->
  reboot (1h cooldown, persistent marker). Knobs in /root/pamsguard/ survive
  sysupgrade (conf / DRYRUN / DISABLED / simfail).
endef

define Build/Prepare
	$(INSTALL_DIR) $(PKG_BUILD_DIR)
	$(CP) $(CURDIR)/files/pamsguard.sh $(CURDIR)/files/pamsguard.initd $(PKG_BUILD_DIR)/
endef

define Build/Compile
endef

define Package/pt1570-pamsguard/install
	$(INSTALL_DIR) $(1)/usr/libexec
	$(INSTALL_BIN) $(PKG_BUILD_DIR)/pamsguard.sh $(1)/usr/libexec/pamsguard.sh
	$(INSTALL_DIR) $(1)/etc/init.d
	$(INSTALL_BIN) $(PKG_BUILD_DIR)/pamsguard.initd $(1)/etc/init.d/pamsguard
endef

$(eval $(call BuildPackage,pt1570-pamsguard))
