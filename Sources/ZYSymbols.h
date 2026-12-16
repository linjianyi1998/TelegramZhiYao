// ZYSymbols.h
// Swift 导出符号枚举 + 函数级 Hook 引擎（优先 ElleKit/Substrate，其次内置 arm64 内联 Hook）

#ifndef ZY_SYMBOLS_H
#define ZY_SYMBOLS_H

#import <Foundation/Foundation.h>

/// 扫描主程序（Telegram 可执行文件）导出表，返回 @{@"name": NSString, @"addr": NSNumber}。
/// requiredSubstrings 非空时，符号名必须同时包含全部子串才返回；为空则返回全部（上限 maxCount，0 表示不限制）。
NSArray<NSDictionary *> *ZYScanExports(NSArray<NSString *> *requiredSubstrings, NSUInteger maxCount);

/// 导出表里的符号总数（所有 terminal 节点，含 data / reexport）。
NSUInteger ZYExportSymbolCount(void);

/// 先 dlsym，失败再从主程序导出表按名字精确查找。
void *ZYFindExport(NSString *exactName);

/// 函数级 Hook。成功时 originalOut 返回可调用原函数的跳板指针。
BOOL ZYHookFunction(void *target, void *replacement, void **originalOut);

/// 当前可用的 Hook 引擎描述（未使用前返回 nil）。
NSString *ZYHookEngineName(void);

/// 系统是否提供 MSHookFunction（ElleKit / Substrate / libhooker）。
BOOL ZYMSHookAvailable(void);

/// 探测：mmap RWX 是否可用。
BOOL ZYProbeExecAlloc(void);

/// 探测：主程序 __TEXT 首页能否被 vm_protect 成可写（测完立即恢复，不写入内容）。返回 kern_return_t。
int ZYProbeCodePageWritable(void);

/// 写入一个 32 位指令字到代码页（自动 vm_protect、恢复 RX 并刷新指令缓存）。需要可写代码页环境。
BOOL ZYWriteCodeWord(void *addr, uint32_t word);

/// 指针去签名（arm64e）。
uintptr_t ZYStripPointer(const void *ptr);

/// 给代码指针做 ptrauth 签名（arm64e，key=asia，diversity=0；非 arm64e 原样返回）。
uintptr_t ZYSignCodePointer(void *fn);

#endif
