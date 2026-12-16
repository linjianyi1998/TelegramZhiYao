// ZYConfig.m
// 配置持久化：NSUserDefaults(suiteName: com.zhyao.telegrampremium)

#import "ZYCommon.h"

static NSString *ZYDefaultsKey(ZYConfigKey key) {
    switch (key) {
        case ZYKeyEnabled:       return @"enabled";
        case ZYKeyPremiumUnlock: return @"premiumUnlock";
        case ZYKeyUnlimitedPin:  return @"unlimitedPin";
        case ZYKeyBlockPaywall:  return @"blockPaywall";
        case ZYKeyVerboseLog:    return @"verboseLog";
    }
    return @"unknown";
}

static BOOL ZYDefaultsFallback(ZYConfigKey key) {
    switch (key) {
        case ZYKeyEnabled:       return YES;
        case ZYKeyPremiumUnlock: return YES;
        case ZYKeyUnlimitedPin:  return YES;
        case ZYKeyBlockPaywall:  return YES;
        case ZYKeyVerboseLog:    return NO;
    }
    return NO;
}

static NSUserDefaults *ZYDefaults(void) {
    static NSUserDefaults *defaults;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        defaults = [[NSUserDefaults alloc] initWithSuiteName:ZY_TWEAK_ID];
        if (defaults == nil) {
            defaults = [NSUserDefaults standardUserDefaults];
        }
        [defaults registerDefaults:@{
            @"enabled":       @YES,
            @"premiumUnlock": @YES,
            @"unlimitedPin":  @YES,
            @"blockPaywall":  @YES,
            @"verboseLog":    @NO,
        }];
    });
    return defaults;
}

BOOL ZYConfigBool(ZYConfigKey key) {
    @try {
        NSString *name = ZYDefaultsKey(key);
        NSUserDefaults *defaults = ZYDefaults();
        if ([defaults objectForKey:name] == nil) {
            return ZYDefaultsFallback(key);
        }
        return [defaults boolForKey:name];
    } @catch (__unused NSException *exception) {
        return ZYDefaultsFallback(key);
    }
}

void ZYConfigSetBool(ZYConfigKey key, BOOL value) {
    @try {
        NSString *name = ZYDefaultsKey(key);
        NSUserDefaults *defaults = ZYDefaults();
        [defaults setBool:value forKey:name];
        [defaults synchronize];
        [[NSNotificationCenter defaultCenter] postNotificationName:ZY_CFG_NOTIFICATION
                                                            object:nil
                                                          userInfo:@{@"key": name, @"value": @(value)}];
    } @catch (__unused NSException *exception) {
    }
}

NSString *ZYConfigKeyName(ZYConfigKey key) {
    return ZYDefaultsKey(key);
}
