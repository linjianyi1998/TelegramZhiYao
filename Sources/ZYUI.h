// ZYUI.h
// 悬浮窗与可视化控制面板

#ifndef ZY_UI_H
#define ZY_UI_H

#import <Foundation/Foundation.h>

/// 确保悬浮窗存在并挂到当前活跃的 UIWindowScene（主线程调用，可重复调用）。
void ZYEnsureOverlayWindow(void);

#endif
