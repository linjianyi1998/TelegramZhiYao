// ZYCommon.h
// TelegramZhiYao —— Telegram iOS 本地会员增强插件（作者：知遥）
// 目标环境：iOS 15.0+ / arm64 & arm64e；适配 iOS 16.4.1 · iPhone 14 Pro

#ifndef ZY_COMMON_H
#define ZY_COMMON_H

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>

#define ZY_VERSION      @"1.0.5"
#define ZY_AUTHOR       @"知遥"
#define ZY_GITHUB       @"linjianyi1998"
#define ZY_REPO         @"TelegramZhiYao"
#define ZY_TWEAK_ID     @"com.zhyao.telegrampremium"
#define ZY_TG_BUNDLE_ID @"ph.telegra.Telegraph"

#define ZY_LOG_NOTIFICATION @"com.zhyao.telegrampremium.logchanged"
#define ZY_CFG_NOTIFICATION @"com.zhyao.telegrampremium.cfgchanged"

// 功能开关（同时用作 UISwitch 的 tag）
typedef NS_ENUM(NSInteger, ZYConfigKey) {
    ZYKeyEnabled = 100,      // 总开关
    ZYKeyPremiumUnlock,      // 解锁 Telegram 会员（本地）
    ZYKeyUnlimitedPin,       // 无限置顶（解除客户端置顶上限 + 拦截付费墙）
    ZYKeyBlockPaywall,       // 拦截会员付费墙
    ZYKeyVerboseLog,         // 详细日志
};

#ifdef __cplusplus
extern "C" {
#endif

BOOL ZYConfigBool(ZYConfigKey key);
void ZYConfigSetBool(ZYConfigKey key, BOOL value);
NSString *ZYConfigKeyName(ZYConfigKey key);

// 更新日志纯文本（关于页与更新日志页共用）
NSString *ZYChangelogText(void);

#ifdef __cplusplus
}
#endif

#endif
