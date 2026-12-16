// ZYLog.m

#import "ZYLog.h"
#import "ZYCommon.h"
#import <unistd.h>
#import <sys/time.h>
#import <time.h>

static NSMutableArray<NSString *> *gLogLines;
static NSLock *gLogLock;
static NSString *gLogPath;

static void ZYLogInitIfNeeded(void) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        gLogLines = [NSMutableArray array];
        gLogLock = [[NSLock alloc] init];
        gLogPath = [NSTemporaryDirectory() stringByAppendingPathComponent:@"zhyao_telegram.log"];
    });
}

static NSString *ZYLogTimestamp(void) {
    struct timeval tv;
    gettimeofday(&tv, NULL);
    struct tm tmBuf;
    localtime_r(&tv.tv_sec, &tmBuf);
    return [NSString stringWithFormat:@"%02d:%02d:%02d.%03d",
            tmBuf.tm_hour, tmBuf.tm_min, tmBuf.tm_sec, (int)(tv.tv_usec / 1000)];
}

static void ZYLogAppend(NSString *message) {
    ZYLogInitIfNeeded();
    NSString *line = [NSString stringWithFormat:@"[%@] %@", ZYLogTimestamp(), message];

    [gLogLock lock];
    [gLogLines addObject:line];
    if (gLogLines.count > 400) {
        [gLogLines removeObjectsInRange:NSMakeRange(0, gLogLines.count - 400)];
    }
    [gLogLock unlock];

    dispatch_async(dispatch_get_main_queue(), ^{
        [[NSNotificationCenter defaultCenter] postNotificationName:ZY_LOG_NOTIFICATION object:nil];
    });

    // 写文件（异步串行队列，失败不影响主流程）
    static dispatch_queue_t logQueue;
    static dispatch_once_t queueOnce;
    dispatch_once(&queueOnce, ^{
        logQueue = dispatch_queue_create("com.zhyao.telegrampremium.log", DISPATCH_QUEUE_SERIAL);
    });
    dispatch_async(logQueue, ^{
        @autoreleasepool {
            @try {
                NSFileManager *fm = [NSFileManager defaultManager];
                NSDictionary *attrs = [fm attributesOfItemAtPath:gLogPath error:nil];
                if (attrs != nil && [[attrs objectForKey:NSFileSize] unsignedLongLongValue] > 256 * 1024) {
                    [fm removeItemAtPath:gLogPath error:nil];
                }
                NSData *data = [[line stringByAppendingString:@"\n"] dataUsingEncoding:NSUTF8StringEncoding];
                if (![fm fileExistsAtPath:gLogPath]) {
                    [data writeToFile:gLogPath atomically:YES];
                } else {
                    NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:gLogPath];
                    @try {
                        [fh seekToEndOfFile];
                        [fh writeData:data];
                    } @finally {
                        [fh closeFile];
                    }
                }
            } @catch (__unused NSException *exception) {
            }
        }
    });
}

void ZYLog(NSString *format, ...) {
    @autoreleasepool {
        va_list args;
        va_start(args, format);
        NSString *message = [[NSString alloc] initWithFormat:format arguments:args];
        va_end(args);
        if (message == nil) {
            return;
        }
        NSLog(@"[ZhiYao] %@", message);
        ZYLogAppend(message);
    }
}

void ZYVerboseLog(NSString *format, ...) {
    if (!ZYConfigBool(ZYKeyVerboseLog)) {
        return;
    }
    @autoreleasepool {
        va_list args;
        va_start(args, format);
        NSString *message = [[NSString alloc] initWithFormat:format arguments:args];
        va_end(args);
        if (message == nil) {
            return;
        }
        ZYLogAppend([@"[V] " stringByAppendingString:message]);
    }
}

NSArray<NSString *> *ZYLogSnapshot(void) {
    ZYLogInitIfNeeded();
    [gLogLock lock];
    NSArray<NSString *> *copy = [gLogLines copy];
    [gLogLock unlock];
    return copy;
}

NSString *ZYLogJoinedText(NSUInteger maxLines) {
    NSArray<NSString *> *all = ZYLogSnapshot();
    if (maxLines > 0 && all.count > maxLines) {
        all = [all subarrayWithRange:NSMakeRange(all.count - maxLines, maxLines)];
    }
    return [all componentsJoinedByString:@"\n"];
}

NSString *ZYLogFilePath(void) {
    ZYLogInitIfNeeded();
    return gLogPath;
}

void ZYLogClear(void) {
    ZYLogInitIfNeeded();
    [gLogLock lock];
    [gLogLines removeAllObjects];
    [gLogLock unlock];
    [[NSFileManager defaultManager] removeItemAtPath:gLogPath error:nil];
}
