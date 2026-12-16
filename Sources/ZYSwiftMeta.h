// ZYSwiftMeta.h
// Swift 元数据（协议见证表）定位：导出表被剥离时，通过 __swift5_proto 找到
// `AccountContextImpl : AccountContext` 的一致性记录与 witness 表，
// 定位并替换 `isPremium` 的 Bool 存储属性 getter 槽位。

#ifndef ZY_SWIFT_META_H
#define ZY_SWIFT_META_H

#import <Foundation/Foundation.h>

/// 是否已成功定位并接管（定位到 AccountContextImpl.isPremium getter）。
BOOL ZYAccountWitnessHookInstalled(void);

/// getter 入口指令当前是否处于 `mov w0,#1` 补丁状态。
BOOL ZYAccountWitnessGetterPatched(void);

/// 按当前开关状态应用 / 还原 getter 代码补丁。
void ZYAccountWitnessApplyState(void);

/// 安装协议见证表补丁（幂等）。返回是否成功。
BOOL ZYInstallAccountWitnessHook(void);

/// 自检用的多行诊断文本（段信息、一致性扫描、候选项、结果）。
NSString *ZYAccountWitnessHookSummary(void);

/// 已补丁的字段偏移（0 表示无效/未知），供诊断展示。
uint32_t ZYAccountWitnessFieldOffset(void);

#endif
