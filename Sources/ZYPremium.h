// ZYPremium.h
// 会员伪装 / 置顶限制解除 / 付费墙拦截

#ifndef ZY_PREMIUM_H
#define ZY_PREMIUM_H

#import <Foundation/Foundation.h>

/// 安装全部 Hook（幂等，仅执行一次）。
void ZYInstallPremiumHooks(void);

/// 生成「自检」页文本。
NSString *ZYBuildDiagnostics(void);

/// 是否成功挂钩 Swift 层的会员状态（EnginePeer.isPremium / AccountContextImpl.isPremium）。
BOOL ZYSwiftPremiumHooked(void);

/// Swift 层成功挂钩的符号名列表。
NSArray<NSString *> *ZYSwiftHookedSymbols(void);

/// ObjC Runtime 捕获并接管的会员 Getter 列表（"Class->selector"）。
NSArray<NSString *> *ZYObjCHookedGetters(void);

/// 导出表中检测到的 isPremium getter 符号数量（诊断用）。
NSUInteger ZYExportPremiumGetterCount(void);

#endif
