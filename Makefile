# TelegramZhiYao —— Telegram iOS 本地会员增强插件（作者：知遥）
#
# 默认分发方式：GitHub Actions 用 xcrun clang 直接编译独立 dylib（见 .github/workflows/build.yml），
# 用 TrollFools 注入或注入解密 IPA。
#
# 本 Makefile 仅供已安装 Theos 的越狱环境（Dopamine rootless / ElleKit）使用：
#   THEOS_PACKAGE_SCHEME=rootless make package

ARCHS = arm64 arm64e
TARGET = iphone:clang:latest:15.0
THEOS_PACKAGE_SCHEME ?= rootless
INSTALL_TARGET_PROCESSES = Telegram

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = TelegramZhiYao
TelegramZhiYao_FILES = $(wildcard Sources/*.m)
TelegramZhiYao_CFLAGS = -fobjc-arc -O2 -I Sources
TelegramZhiYao_FRAMEWORKS = UIKit Foundation QuartzCore CoreGraphics

include $(THEOS_MAKE_PATH)/tweak.mk
