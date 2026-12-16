// ZYLog.h
// 轻量日志：内存环形缓冲（供面板展示） + 临时目录文件（供反馈排查）

#ifndef ZY_LOG_H
#define ZY_LOG_H

#import <Foundation/Foundation.h>

void ZYLog(NSString *format, ...) NS_FORMAT_FUNCTION(1, 2);
void ZYVerboseLog(NSString *format, ...) NS_FORMAT_FUNCTION(1, 2);
NSArray<NSString *> *ZYLogSnapshot(void);
NSString *ZYLogJoinedText(NSUInteger maxLines);
NSString *ZYLogFilePath(void);
void ZYLogClear(void);

#endif
