// ZYMain.m
// 入口：仅对 Telegram 主程序生效；安装 Hook、启动悬浮窗。

#import "ZYCommon.h"
#import "ZYLog.h"
#import "ZYPremium.h"
#import "ZYUI.h"
#import "ZYSymbols.h"
#import <UIKit/UIKit.h>
#import <unistd.h>
#import <sys/utsname.h>

static NSString *ZYDeviceMachine(void) {
    struct utsname systemInfo;
    if (uname(&systemInfo) == 0) {
        NSString *machine = [NSString stringWithUTF8String:systemInfo.machine];
        return machine.length > 0 ? machine : @"?";
    }
    return @"?";
}

static void ZYObserveAndScheduleOverlay(void) {
    NSNotificationCenter *center = [NSNotificationCenter defaultCenter];

    [center addObserverForName:UIApplicationDidFinishLaunchingNotification
                        object:nil
                         queue:[NSOperationQueue mainQueue]
                    usingBlock:^(__unused NSNotification *note) {
                        ZYEnsureOverlayWindow();
                    }];
    [center addObserverForName:UISceneDidActivateNotification
                        object:nil
                         queue:[NSOperationQueue mainQueue]
                    usingBlock:^(__unused NSNotification *note) {
                        ZYEnsureOverlayWindow();
                    }];
    [center addObserverForName:UIApplicationDidBecomeActiveNotification
                        object:nil
                         queue:[NSOperationQueue mainQueue]
                    usingBlock:^(__unused NSNotification *note) {
                        ZYEnsureOverlayWindow();
                    }];

    // 兜底：延迟重试，兼容启动早期 scene 尚未就绪的情况
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.8 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        ZYEnsureOverlayWindow();
    });
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        ZYEnsureOverlayWindow();
    });
}

__attribute__((constructor)) static void ZYTelegramZhiYaoInit(void) {
    @autoreleasepool {
        NSString *bundleId = [[NSBundle mainBundle] bundleIdentifier];
        if (![bundleId isEqualToString:ZY_TG_BUNDLE_ID]) {
            // 被误注入到其它 App 时保持静默
            return;
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            @autoreleasepool {
                UIDevice *device = [UIDevice currentDevice];
                NSDictionary *info = [[NSBundle mainBundle] infoDictionary] ?: @{};
                ZYLog(@"==== TelegramZhiYao v%@ 已加载（作者：%@） ====", ZY_VERSION, ZY_AUTHOR);
                ZYLog(@"设备：%@ (%@) · %@ %@ · Telegram %@ (%@)",
                      device.model, ZYDeviceMachine(), device.systemName, device.systemVersion,
                      info[@"CFBundleShortVersionString"] ?: @"?", info[@"CFBundleVersion"] ?: @"?");
                const char *mainPath = ZYMainImagePathCString();
                ZYLog(@"主程序镜像：#%d %@", ZYMainImageIndex(),
                      mainPath[0] ? [[NSString stringWithUTF8String:mainPath] lastPathComponent] : @"（未解析到）");
                ZYInstallPremiumHooks();
                ZYObserveAndScheduleOverlay();
            }
        });
    }
}
