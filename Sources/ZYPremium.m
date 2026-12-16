// ZYPremium.m
// 三层会员增强：
//   1) Swift 导出符号 Hook：TelegramCore.EnginePeer.isPremium（public getter）
//      + TelegramUI.AccountContextImpl.isPremium（兜底），强制返回 true；
//   2) ObjC Runtime 扫描：将主程序内返回 BOOL 的 isPremium*/hasPremium* 方法接管；
//   3) 付费墙拦截：present / push / show 路径上拦截 Premium 弹窗与购买页。

#import "ZYPremium.h"
#import "ZYCommon.h"
#import "ZYLog.h"
#import "ZYSymbols.h"
#import "ZYSwiftMeta.h"
#import <objc/runtime.h>
#import <objc/message.h>
#import <mach-o/dyld.h>
#import <string.h>
#import <unistd.h>
#import <stdlib.h>

#pragma mark - State

static void *gOrigEnginePeerIsPremium = NULL;
static void *gOrigAccountContextIsPremium = NULL;
static BOOL gEnginePeerHooked = NO;
static BOOL gAccountContextHooked = NO;

static NSMutableArray<NSString *> *gSwiftHookedNames = nil;
static NSMutableArray<NSString *> *gObjCHookedNames = nil;
static NSUInteger gExportPremiumGetterCount = 0;

static BOOL gProbeDone = NO;
static NSUInteger gExportTotal = 0;
static BOOL gExecAllocOK = NO;
static int gCodePageKR = -1;
static NSArray<NSString *> *gExportIsPremiumNames = nil;
static NSArray<NSString *> *gExportEnginePeerNames = nil;

static BOOL gPaywallHooksInstalled = NO;
static IMP gOrigPresentVC = NULL;
static IMP gOrigPushVC = NULL;
static IMP gOrigShowVC = NULL;

typedef BOOL (*ZYReplGetterFn)(void *, void *);

static void *ZYFunctionAddress(ZYReplGetterFn fn) {
    union {
        ZYReplGetterFn f;
        void *p;
    } u;
    u.f = fn;
    return u.p;
}

static BOOL ZYPremiumActive(void) {
    return ZYConfigBool(ZYKeyEnabled) && (ZYConfigBool(ZYKeyPremiumUnlock) || ZYConfigBool(ZYKeyUnlimitedPin));
}

static BOOL ZYPaywallBlockingActive(void) {
    return ZYConfigBool(ZYKeyEnabled) && (ZYConfigBool(ZYKeyBlockPaywall) || ZYConfigBool(ZYKeyUnlimitedPin));
}

#pragma mark - Swift getter replacements

// TelegramCore.EnginePeer.isPremium.getter：EnginePeer 为大枚举（负载为 TelegramUser 等大结构体），
// 按 Swift ABI 通过 x0 间接传入 self 指针；返回值为 Bool（w0）。
static BOOL ZYReplEnginePeerIsPremium(void *selfPtr, void *unused) {
    if (ZYPremiumActive()) {
        return YES;
    }
    if (gOrigEnginePeerIsPremium != NULL) {
        typedef BOOL (*ZYGetterFn)(void *, void *);
        return ((ZYGetterFn)gOrigEnginePeerIsPremium)(selfPtr, unused);
    }
    return NO;
}

// TelegramUI.AccountContextImpl.isPremium 存储属性 getter（兜底，跨模块直接调用时生效）。
static BOOL ZYReplAccountContextIsPremium(void *selfPtr, void *unused) {
    if (ZYPremiumActive()) {
        return YES;
    }
    if (gOrigAccountContextIsPremium != NULL) {
        typedef BOOL (*ZYGetterFn)(void *, void *);
        return ((ZYGetterFn)gOrigAccountContextIsPremium)(selfPtr, unused);
    }
    return NO;
}

#pragma mark - Swift symbol discovery

static NSDictionary *ZYFindSwiftGetter(NSString *exactName, NSArray<NSString *> *substrings) {
    void *direct = ZYFindExport(exactName);
    if (direct != NULL) {
        return @{@"name": exactName, @"addr": @((uintptr_t)direct)};
    }
    NSArray<NSDictionary *> *found = ZYScanExports(substrings, 0);
    for (NSDictionary *item in found) {
        NSString *name = item[@"name"];
        if (![name isKindOfClass:[NSString class]]) {
            continue;
        }
        // 只接受 Bool getter：...9isPremiumSbvg
        if ([name hasSuffix:@"Sbvg"]) {
            return item;
        }
    }
    return nil;
}

static void ZYRunEnvironmentProbes(void) {
    if (gProbeDone) {
        return;
    }
    gProbeDone = YES;

    gExportTotal = ZYExportSymbolCount();
    gExecAllocOK = ZYProbeExecAlloc();
    gCodePageKR = ZYProbeCodePageWritable();

    NSArray<NSDictionary *> *premiumItems = ZYScanExports(@[@"isPremium"], 24);
    NSMutableArray<NSString *> *premiumNames = [NSMutableArray array];
    for (NSDictionary *item in premiumItems) {
        NSString *name = item[@"name"];
        if ([name isKindOfClass:[NSString class]]) {
            [premiumNames addObject:name];
        }
    }
    gExportIsPremiumNames = [premiumNames copy];

    NSArray<NSDictionary *> *peerItems = ZYScanExports(@[@"EnginePeer"], 24);
    NSMutableArray<NSString *> *peerNames = [NSMutableArray array];
    for (NSDictionary *item in peerItems) {
        NSString *name = item[@"name"];
        if ([name isKindOfClass:[NSString class]]) {
            [peerNames addObject:name];
        }
    }
    gExportEnginePeerNames = [peerNames copy];

    ZYLog(@"[probe] 导出表符号总数=%lu，mmap RWX=%@，__TEXT 可写探测 kr=%d（0=成功）",
          (unsigned long)gExportTotal, gExecAllocOK ? @"可用" : @"不可用", gCodePageKR);
    if (premiumNames.count > 0) {
        NSUInteger limit = MIN(premiumNames.count, (NSUInteger)5);
        ZYLog(@"[probe] 导出表含 isPremium 的符号 %lu 个，例如：%@",
              (unsigned long)premiumNames.count,
              [premiumNames subarrayWithRange:NSMakeRange(0, limit)]);
    } else {
        ZYLog(@"[probe] 导出表中没有名称含 isPremium 的符号");
    }
    if (peerNames.count > 0) {
        NSUInteger limit = MIN(peerNames.count, (NSUInteger)5);
        ZYLog(@"[probe] 导出表含 EnginePeer 的符号 %lu 个，例如：%@",
              (unsigned long)peerNames.count,
              [peerNames subarrayWithRange:NSMakeRange(0, limit)]);
    } else {
        ZYLog(@"[probe] 导出表中没有名称含 EnginePeer 的符号");
    }
}

static void ZYInstallSwiftPremiumHooks(void) {
    ZYRunEnvironmentProbes();

    // 1. EnginePeer.isPremium（主目标）
    NSDictionary *peerSym = ZYFindSwiftGetter(@"$s11TelegramCore10EnginePeerO9isPremiumSbvg",
                                              @[@"EnginePeer", @"9isPremium", @"Sbvg"]);
    if (peerSym != nil) {
        void *addr = (void *)[peerSym[@"addr"] unsignedLongLongValue];
        void *orig = NULL;
        if (ZYHookFunction(addr, ZYFunctionAddress(ZYReplEnginePeerIsPremium), &orig)) {
            gOrigEnginePeerIsPremium = orig;
            gEnginePeerHooked = YES;
            [gSwiftHookedNames addObject:peerSym[@"name"]];
            ZYLog(@"[swift] 已挂钩 %@ @ %p，引擎：%@", peerSym[@"name"], addr, ZYHookEngineName());
        } else {
            ZYLog(@"[swift] 找到 %@ @ %p，但 Hook 安装失败（需要越狱环境的 ElleKit 或可写代码页）", peerSym[@"name"], addr);
        }
    } else {
        ZYLog(@"[swift] 未找到 EnginePeer.isPremium 符号（当前 Telegram 版本可能已更名）");
    }

    // 2. AccountContextImpl.isPremium（兜底）
    NSDictionary *accSym = ZYFindSwiftGetter(@"$s11TelegramUI19AccountContextImplC9isPremiumSbvg",
                                             @[@"AccountContextImpl", @"9isPremium", @"Sbvg"]);
    if (accSym != nil) {
        void *addr = (void *)[accSym[@"addr"] unsignedLongLongValue];
        void *orig = NULL;
        if (ZYHookFunction(addr, ZYFunctionAddress(ZYReplAccountContextIsPremium), &orig)) {
            gOrigAccountContextIsPremium = orig;
            gAccountContextHooked = YES;
            [gSwiftHookedNames addObject:accSym[@"name"]];
            ZYLog(@"[swift] 已挂钩 %@ @ %p", accSym[@"name"], addr);
        } else {
            ZYLog(@"[swift] 找到 %@ @ %p，但 Hook 安装失败", accSym[@"name"], addr);
        }
    }

    // 3. 诊断：统计导出表中所有 isPremium Bool getter
    NSArray<NSDictionary *> *allGetters = ZYScanExports(@[@"isPremium", @"Sbvg"], 300);
    gExportPremiumGetterCount = allGetters.count;
    if (allGetters.count > 0) {
        NSMutableArray<NSString *> *names = [NSMutableArray array];
        NSUInteger limit = MIN(allGetters.count, (NSUInteger)6);
        for (NSUInteger i = 0; i < limit; i++) {
            [names addObject:allGetters[i][@"name"]];
        }
        ZYVerboseLog(@"[swift] 导出表 isPremium getter 共 %lu 个，例如：%@",
                     (unsigned long)allGetters.count, [names componentsJoinedByString:@", "]);
    }

    // 4. 导出表被剥离时的主方案：Swift 协议见证表补丁
    BOOL witnessOK = ZYInstallAccountWitnessHook();
    ZYLog(@"[swift] 协议见证表补丁：%@", witnessOK ? @"成功（AccountContextImpl.isPremium 已接管）" : @"未安装");
}

#pragma mark - ObjC runtime sweep

static BOOL ZYClassBelongsMainImage(Class cls) {
    const char *image = class_getImageName(cls);
    const char *mainImage = ZYMainImagePathCString();
    if (image == NULL || mainImage == NULL || mainImage[0] == '\0') {
        return NO;
    }
    return strcmp(image, mainImage) == 0;
}

static BOOL ZYSelectorLooksPremium(SEL sel) {
    if (sel == NULL) {
        return NO;
    }
    const char *name = sel_getName(sel);
    if (name == NULL) {
        return NO;
    }
    if (strcmp(name, "isPremium") == 0 || strcmp(name, "hasPremium") == 0) {
        return YES;
    }
    if (strncmp(name, "isPremium", 9) == 0 || strncmp(name, "hasPremium", 10) == 0) {
        return YES;
    }
    return NO;
}

static void ZYSweepObjCPremiumGetters(void) {
    unsigned int classCount = 0;
    Class *classes = objc_copyClassList(&classCount);
    if (classes == NULL) {
        return;
    }
    unsigned int replaced = 0;
    for (unsigned int i = 0; i < classCount; i++) {
        Class cls = classes[i];
        if (cls == Nil || !ZYClassBelongsMainImage(cls)) {
            continue;
        }
        const char *clsName = class_getName(cls);
        if (clsName == NULL || strncmp(clsName, "ZY", 2) == 0) {
            continue;
        }
        unsigned int methodCount = 0;
        Method *methods = class_copyMethodList(cls, &methodCount);
        if (methods == NULL) {
            continue;
        }
        for (unsigned int j = 0; j < methodCount; j++) {
            Method method = methods[j];
            SEL sel = method_getName(method);
            if (!ZYSelectorLooksPremium(sel)) {
                continue;
            }
            if (method_getNumberOfArguments(method) != 2) { // self + _cmd
                continue;
            }
            const char *retType = method_getTypeEncoding(method);
            if (retType == NULL || (retType[0] != 'B' && retType[0] != 'c')) {
                continue;
            }
            IMP origImp = method_getImplementation(method);
            if (origImp == NULL) {
                continue;
            }
            SEL capturedSel = sel;
            BOOL (^block)(id) = ^BOOL(id selfObject) {
                if (ZYPremiumActive()) {
                    return YES;
                }
                typedef BOOL (*ZYOrigGetter)(id, SEL);
                return ((ZYOrigGetter)origImp)(selfObject, capturedSel);
            };
            IMP newImp = imp_implementationWithBlock(block);
            if (newImp == NULL) {
                continue;
            }
            method_setImplementation(method, newImp);
            replaced++;
            [gObjCHookedNames addObject:[NSString stringWithFormat:@"%s -> %s", clsName, sel_getName(sel)]];
        }
        free(methods);
    }
    free(classes);
    ZYLog(@"[objc] 扫描完成：接管 %u 个 ObjC 会员 Getter", replaced);
}

#pragma mark - Paywall interception

static BOOL ZYLooksLikePaywall(id object) {
    if (object == nil || ![object isKindOfClass:[UIViewController class]]) {
        return NO;
    }
    Class cls = [object class];
    const char *name = class_getName(cls);
    if (name != NULL) {
        NSString *clsName = [NSString stringWithUTF8String:name];
        if ([clsName containsString:@"Premium"] || [clsName containsString:@"Paywall"]) {
            return YES;
        }
    }
    NSString *title = nil;
    @try {
        title = [(UIViewController *)object title];
    } @catch (__unused NSException *exception) {
        title = nil;
    }
    if ([title isKindOfClass:[NSString class]] && title.length > 0) {
        NSString *lower = [title lowercaseString];
        if ([lower containsString:@"telegram premium"] || [lower containsString:@"premium"]) {
            return YES;
        }
    }
    return NO;
}

static void ZYReplPresentViewController(UIViewController *selfVC, SEL _cmd, UIViewController *vc, BOOL animated, id completion) {
    if (ZYPaywallBlockingActive() && ZYLooksLikePaywall(vc)) {
        ZYLog(@"[paywall] 已拦截 present：%@", NSStringFromClass([vc class]));
        return;
    }
    if (gOrigPresentVC != NULL) {
        typedef void (*ZYFn)(id, SEL, UIViewController *, BOOL, id);
        ((ZYFn)gOrigPresentVC)(selfVC, _cmd, vc, animated, completion);
    }
}

static void ZYReplPushViewController(UINavigationController *selfNav, SEL _cmd, UIViewController *vc, BOOL animated) {
    if (ZYPaywallBlockingActive() && ZYLooksLikePaywall(vc)) {
        ZYLog(@"[paywall] 已拦截 push：%@", NSStringFromClass([vc class]));
        return;
    }
    if (gOrigPushVC != NULL) {
        typedef void (*ZYFn)(id, SEL, UIViewController *, BOOL);
        ((ZYFn)gOrigPushVC)(selfNav, _cmd, vc, animated);
    }
}

static void ZYReplShowViewController(UIViewController *selfVC, SEL _cmd, UIViewController *vc, id sender) {
    if (ZYPaywallBlockingActive() && ZYLooksLikePaywall(vc)) {
        ZYLog(@"[paywall] 已拦截 show：%@", NSStringFromClass([vc class]));
        return;
    }
    if (gOrigShowVC != NULL) {
        typedef void (*ZYFn)(id, SEL, UIViewController *, id);
        ((ZYFn)gOrigShowVC)(selfVC, _cmd, vc, sender);
    }
}

static void ZYInstallPaywallHooks(void) {
    if (gPaywallHooksInstalled) {
        return;
    }
    gPaywallHooksInstalled = YES;

    Method method = class_getInstanceMethod([UIViewController class], NSSelectorFromString(@"presentViewController:animated:completion:"));
    if (method != NULL) {
        gOrigPresentVC = method_setImplementation(method, (IMP)ZYReplPresentViewController);
    }
    method = class_getInstanceMethod([UIViewController class], NSSelectorFromString(@"showViewController:sender:"));
    if (method != NULL) {
        gOrigShowVC = method_setImplementation(method, (IMP)ZYReplShowViewController);
    }
    method = class_getInstanceMethod([UINavigationController class], NSSelectorFromString(@"pushViewController:animated:"));
    if (method != NULL) {
        gOrigPushVC = method_setImplementation(method, (IMP)ZYReplPushViewController);
    }
    ZYLog(@"[paywall] 付费墙拦截钩子已安装：present=%@ push=%@ show=%@",
          gOrigPresentVC != NULL ? @"OK" : @"-",
          gOrigPushVC != NULL ? @"OK" : @"-",
          gOrigShowVC != NULL ? @"OK" : @"-");
}

#pragma mark - Public API

void ZYInstallPremiumHooks(void) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        gSwiftHookedNames = [NSMutableArray array];
        gObjCHookedNames = [NSMutableArray array];

        ZYLog(@"[init] 开始安装 Hook（MSHookFunction=%@）", ZYMSHookAvailable() ? @"可用" : @"不可用");
        ZYInstallPaywallHooks();
        ZYSweepObjCPremiumGetters();
        ZYInstallSwiftPremiumHooks();
        ZYLog(@"[init] Hook 安装完成：Swift=%lu 个符号，ObjC=%lu 个方法，引擎=%@，Swift 会员=%@",
              (unsigned long)gSwiftHookedNames.count,
              (unsigned long)gObjCHookedNames.count,
              ZYHookEngineName() ?: @"无",
              ZYSwiftPremiumHooked() ? @"已生效" : @"未生效");
    });
}

BOOL ZYSwiftPremiumHooked(void) {
    return gEnginePeerHooked || gAccountContextHooked || ZYAccountWitnessHookInstalled();
}

NSArray<NSString *> *ZYSwiftHookedSymbols(void) {
    return [gSwiftHookedNames copy] ?: @[];
}

NSArray<NSString *> *ZYObjCHookedGetters(void) {
    return [gObjCHookedNames copy] ?: @[];
}

NSUInteger ZYExportPremiumGetterCount(void) {
    return gExportPremiumGetterCount;
}

NSString *ZYBuildDiagnostics(void) {
    NSMutableString *text = [NSMutableString string];
    NSBundle *bundle = [NSBundle mainBundle];
    NSDictionary *info = bundle.infoDictionary ?: @{};
    UIDevice *device = [UIDevice currentDevice];

    [text appendFormat:@"==== 知遥插件自检 v%@ ====\n", ZY_VERSION];
    [text appendFormat:@"设备：%@（%@），%@ %@\n", device.model, device.name, device.systemName, device.systemVersion];
    [text appendFormat:@"Telegram：%@ (%@)\n",
     info[@"CFBundleShortVersionString"] ?: @"?",
     info[@"CFBundleVersion"] ?: @"?"];
    [text appendFormat:@"Bundle：%@\n", bundle.bundleIdentifier ?: @"?"];
    [text appendFormat:@"进程：pid=%d  %@\n", getpid(), NSProcessInfo.processInfo.processName];

    [text appendString:@"\n[镜像定位]\n"];
    const char *mainPath = ZYMainImagePathCString();
    NSString *mainBase = mainPath[0] ? [[NSString stringWithUTF8String:mainPath] lastPathComponent] : @"（未解析到）";
    [text appendFormat:@"主程序镜像：#%d %@\n", ZYMainImageIndex(), mainBase];
    [text appendFormat:@"关键镜像：%@\n", ZYImagesSummary()];

    [text appendString:@"\n[注入环境]\n"];
    [text appendFormat:@"MSHookFunction：%@\n", ZYMSHookAvailable() ? @"可用（ElleKit/Substrate）" : @"不可用"];
    [text appendFormat:@"Hook 引擎：%@\n", ZYHookEngineName() ?: @"尚未安装"];
    [text appendFormat:@"导出表符号总数：%lu\n", (unsigned long)gExportTotal];
    [text appendFormat:@"mmap RWX：%@\n", gExecAllocOK ? @"可用" : @"不可用"];
    [text appendFormat:@"__TEXT 可写探测：%@\n", gCodePageKR == 0 ? @"成功（可内联 Hook）" : [NSString stringWithFormat:@"失败（kr=%d）", gCodePageKR]];
    [text appendFormat:@"含 isPremium 的导出：%lu 个\n", (unsigned long)gExportIsPremiumNames.count];
    NSUInteger pLimit = MIN(gExportIsPremiumNames.count, (NSUInteger)6);
    for (NSUInteger i = 0; i < pLimit; i++) {
        [text appendFormat:@"  · %@\n", gExportIsPremiumNames[i]];
    }
    [text appendFormat:@"含 EnginePeer 的导出：%lu 个\n", (unsigned long)gExportEnginePeerNames.count];
    NSUInteger eLimit = MIN(gExportEnginePeerNames.count, (NSUInteger)6);
    for (NSUInteger i = 0; i < eLimit; i++) {
        [text appendFormat:@"  · %@\n", gExportEnginePeerNames[i]];
    }
    [text appendFormat:@"isPremium getter(Sbvg) 符号：%lu 个\n", (unsigned long)gExportPremiumGetterCount];

    [text appendString:@"\n[Swift 会员 Hook]\n"];
    [text appendFormat:@"EnginePeer.isPremium（导出符号）：%@\n", gEnginePeerHooked ? @"已挂钩" : @"未挂钩"];
    [text appendFormat:@"AccountContextImpl.isPremium（导出符号）：%@\n", gAccountContextHooked ? @"已挂钩" : @"未挂钩"];
    [text appendFormat:@"AccountContextImpl.isPremium（协议见证表定位+代码补丁）：%@\n", ZYAccountWitnessHookInstalled() ? (ZYAccountWitnessGetterPatched() ? @"已接管（生效中）" : @"已定位（当前开关关闭）") : @"未接管"];
    [text appendString:ZYAccountWitnessHookSummary()];
    [text appendString:@"\n"];
    NSArray<NSString *> *swiftNames = ZYSwiftHookedSymbols();
    for (NSString *name in swiftNames) {
        [text appendFormat:@"  ✓ %@\n", name];
    }

    [text appendString:@"\n[ObjC 会员 Getter]\n"];
    NSArray<NSString *> *objcNames = ZYObjCHookedGetters();
    [text appendFormat:@"已接管 %lu 个\n", (unsigned long)objcNames.count];
    NSUInteger objcLimit = MIN(objcNames.count, (NSUInteger)12);
    for (NSUInteger i = 0; i < objcLimit; i++) {
        [text appendFormat:@"  ✓ %@\n", objcNames[i]];
    }

    [text appendString:@"\n[付费墙拦截]\n"];
    [text appendFormat:@"present/push/show 钩子：%@\n", gPaywallHooksInstalled ? @"已安装" : @"未安装"];

    [text appendString:@"\n[当前配置]\n"];
    [text appendFormat:@"总开关=%@  会员解锁=%@  无限置顶=%@  拦截付费墙=%@  详细日志=%@\n",
     ZYConfigBool(ZYKeyEnabled) ? @"开" : @"关",
     ZYConfigBool(ZYKeyPremiumUnlock) ? @"开" : @"关",
     ZYConfigBool(ZYKeyUnlimitedPin) ? @"开" : @"关",
     ZYConfigBool(ZYKeyBlockPaywall) ? @"开" : @"关",
     ZYConfigBool(ZYKeyVerboseLog) ? @"开" : @"关"];

    [text appendFormat:@"\n[最近日志]\n%@\n", ZYLogJoinedText(12)];
    return text;
}
