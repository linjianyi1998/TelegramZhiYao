// ZYSwiftMeta.m
//
// 背景：App Store 版 Telegram 的主程序导出表是剥离的（导出符号总数只有 1 个），
// 无法通过符号名/导出表定位 Swift 函数。但 Swift 元数据仍在，且 `__swift5_proto`
// 保存了所有协议一致性（ProtocolConformanceDescriptor）：
//
//   struct ProtocolConformanceDescriptor {          // 相对指针，均相对各自字段地址
//     int32  Protocol;              // +0   -> ProtocolDescriptor
//     int32  TypeRef;               // +4   -> Nominal Type ContextDescriptor（kind=0 直接引用）
//     int32  WitnessTablePattern;   // +8   -> WitnessTable（__DATA_CONST）
//     uint32 Flags;                 // +12  bits[5:3]=TypeReferenceKind, 其它为标志位
//   };
//
//   ProtocolDescriptor（继承 ContextDescriptor）:
//     uint32 Flags;                 // +0   kind = flags & 0x1F（3=Protocol, 4=Class）
//     int32  Parent;                // +4
//     int32  Name;                  // +8   -> C 字符串
//     uint32 NumRequirementsInSignature; // +12
//     uint32 NumRequirements;            // +16
//     int32  AssociatedTypeNames;        // +20
//
//   WitnessTable: uintptr word[0] = conformance descriptor 指针；
//                 word[1 + i] = 协议第 i 个 requirement 的 witness（协议无继承，按声明顺序）。
//
// 定位 + 接管思路（不修改 witness 表、不碰 ptrauth 签名）：
//   1. 扫描 __swift5_proto（每项是 4 字节相对偏移），按名称匹配
//      `AccountContext`: `AccountContextImpl` 的一致性记录；
//   2. 在 witness 表中寻找形如 `ldrb w0, [x0, #imm]; ret` 的 Bool 存储属性 getter；
//      协议中 Bool 属性只有 isPremium / isFrozen（immediateHasOngoingCall 是闭包计算属性，不是该模式），
//      源码中 isPremium 声明在 isFrozen 之前，字段偏移更小，取偏移最小的候选；
//   3. 直接把该 getter 入口第一条指令改写为 `mov w0, #1`（ret 保持原样），
//      函数体变成 `mov w0,#1; ret`：所有调用方（witness 调用、直接调用、被内联的?) 都返回 true；
//      关闭开关时把原指令写回（4 字节写入，不会覆盖相邻函数，不涉及 PAC）。
//   4. 监听配置通知，实时切换补丁状态。

#import "ZYSwiftMeta.h"
#import "ZYCommon.h"
#import "ZYLog.h"
#import "ZYSymbols.h"
#import <mach-o/loader.h>
#import <mach-o/dyld.h>
#import <mach/mach.h>
#import <mach/vm_region.h>
#import <string.h>
#import <stdlib.h>
#import <unistd.h>

typedef struct {
    const uint8_t *textBase;
    uintptr_t textSize;
    const uint8_t *swiftTypes;
    size_t swiftTypesSize;
    const uint8_t *swiftProto;
    size_t swiftProtoSize;
    BOOL located;
} ZYMetaImage;

static BOOL gWitnessLocated = NO;
static BOOL gGetterPatched = NO;
static int gWitnessSlot = -1;
static uint32_t gWitnessFieldOffset = 0;
static uintptr_t gWitnessGetterAddr = 0;
static uint32_t gWitnessGetterOrigWord = 0;
static uint32_t gWitnessRequirementCount = 0;
static NSUInteger gWitnessConformanceScanned = 0;
static NSString *gWitnessSummary = nil;
static NSLock *gWitnessLock = nil;

// ARM64: mov w0, #1
static const uint32_t kZYMovW0One = 0x52800020u;

static inline uint32_t ZYMetaReadU32(const uint8_t *p) {
    uint32_t v = 0;
    memcpy(&v, p, sizeof(v));
    return v;
}

static inline int32_t ZYMetaReadS32(const uint8_t *p) {
    int32_t v = 0;
    memcpy(&v, p, sizeof(v));
    return v;
}

static inline uint64_t ZYMetaReadU64(const uint8_t *p) {
    uint64_t v = 0;
    memcpy(&v, p, sizeof(v));
    return v;
}

static BOOL ZYInTextRange(const ZYMetaImage *img, const uint8_t *p, size_t minLen) {
    if (p == NULL || img->textBase == NULL || img->textSize == 0) {
        return NO;
    }
    uintptr_t v = (uintptr_t)p;
    uintptr_t lo = (uintptr_t)img->textBase;
    uintptr_t hi = lo + img->textSize;
    if (v < lo || v >= hi) {
        return NO;
    }
    if (minLen > 0 && (uintptr_t)(hi - v) < (uintptr_t)minLen) {
        return NO;
    }
    return YES;
}

static BOOL ZYDescriptorIsNamed(const ZYMetaImage *img, const uint8_t *desc, const char *literal, uint32_t requiredKind) {
    if (!ZYInTextRange(img, desc, 12)) {
        return NO;
    }
    uint32_t flags = ZYMetaReadU32(desc);
    uint32_t kind = flags & 0x1Fu;
    if (requiredKind != 0 && kind != requiredKind) {
        return NO;
    }
    size_t literalLen = strlen(literal);
    const uint8_t *nameField = desc + 8;
    if (!ZYInTextRange(img, nameField, 4 + literalLen + 1)) {
        return NO;
    }
    const uint8_t *namePtr = nameField + ZYMetaReadS32(nameField);
    if (!ZYInTextRange(img, namePtr, literalLen + 1)) {
        return NO;
    }
    return memcmp(namePtr, literal, literalLen) == 0 && namePtr[literalLen] == '\0';
}

static BOOL ZYLocateMetaSections(ZYMetaImage *img) {
    memset(img, 0, sizeof(*img));
    const struct mach_header_64 *mh = (const struct mach_header_64 *)_dyld_get_image_header(0);
    if (mh == NULL || mh->magic != MH_MAGIC_64) {
        return NO;
    }
    uintptr_t slide = 0;
    const struct load_command *lc = (const struct load_command *)((const uint8_t *)mh + sizeof(struct mach_header_64));
    for (uint32_t i = 0; i < mh->ncmds; i++) {
        if (lc->cmd == LC_SEGMENT_64) {
            const struct segment_command_64 *seg = (const struct segment_command_64 *)lc;
            if (strcmp(seg->segname, "__TEXT") == 0) {
                slide = (uintptr_t)mh - (uintptr_t)seg->vmaddr;
                img->textSize = (uintptr_t)seg->vmsize;
            }
        }
        if (lc->cmdsize == 0) {
            break;
        }
        lc = (const struct load_command *)((const uint8_t *)lc + lc->cmdsize);
    }
    img->textBase = (const uint8_t *)mh;
    if (img->textSize == 0) {
        return NO;
    }

    lc = (const struct load_command *)((const uint8_t *)mh + sizeof(struct mach_header_64));
    for (uint32_t i = 0; i < mh->ncmds; i++) {
        if (lc->cmd == LC_SEGMENT_64) {
            const struct segment_command_64 *seg = (const struct segment_command_64 *)lc;
            const struct section_64 *sects = (const struct section_64 *)((const uint8_t *)seg + sizeof(struct segment_command_64));
            for (uint32_t s = 0; s < seg->nsects; s++) {
                const char *sectName = sects[s].sectname;
                if (strcmp(sectName, "__swift5_types") == 0) {
                    img->swiftTypes = (const uint8_t *)(slide + (uintptr_t)sects[s].addr);
                    img->swiftTypesSize = (size_t)sects[s].size;
                } else if (strcmp(sectName, "__swift5_proto") == 0) {
                    img->swiftProto = (const uint8_t *)(slide + (uintptr_t)sects[s].addr);
                    img->swiftProtoSize = (size_t)sects[s].size;
                }
            }
        }
        if (lc->cmdsize == 0) {
            break;
        }
        lc = (const struct load_command *)((const uint8_t *)lc + lc->cmdsize);
    }
    img->located = (img->swiftProto != NULL && img->swiftProtoSize >= 4);
    return img->located;
}

static BOOL ZYQueryRegionProtection(uintptr_t addr, vm_prot_t *outProt, vm_address_t *outRegionStart, vm_size_t *outRegionSize) {
    vm_address_t region = (vm_address_t)addr;
    vm_size_t regionSize = 0;
    vm_region_basic_info_data_64_t info;
    mach_msg_type_number_t count = VM_REGION_BASIC_INFO_COUNT_64;
    mach_port_t objectName = MACH_PORT_NULL;
    kern_return_t kr = vm_region_64(mach_task_self(), &region, &regionSize, VM_REGION_BASIC_INFO_64,
                                    (vm_region_info_t)&info, &count, &objectName);
    if (objectName != MACH_PORT_NULL) {
        mach_port_deallocate(mach_task_self(), objectName);
    }
    if (kr != KERN_SUCCESS) {
        return NO;
    }
    if (outProt != NULL) {
        *outProt = info.protection;
    }
    if (outRegionStart != NULL) {
        *outRegionStart = region;
    }
    if (outRegionSize != NULL) {
        *outRegionSize = regionSize;
    }
    return YES;
}

static BOOL ZYRangeMappedReadable(uintptr_t addr, size_t len) {
    vm_prot_t prot = 0;
    vm_address_t regionStart = 0;
    vm_size_t regionSize = 0;
    if (!ZYQueryRegionProtection(addr, &prot, &regionStart, &regionSize)) {
        return NO;
    }
    if ((prot & VM_PROT_READ) == 0) {
        return NO;
    }
    uintptr_t end = addr + len;
    uintptr_t regionEnd = (uintptr_t)regionStart + (uintptr_t)regionSize;
    return addr >= (uintptr_t)regionStart && end <= regionEnd;
}

// 根据开关把 getter 入口指令在 `mov w0,#1` 与原指令间切换
static void ZYApplyGetterPatchLocked(BOOL active) {
    if (!gWitnessLocated || gWitnessGetterAddr == 0) {
        return;
    }
    BOOL want = active && ZYConfigBool(ZYKeyEnabled) && (ZYConfigBool(ZYKeyPremiumUnlock) || ZYConfigBool(ZYKeyUnlimitedPin));
    if (want == gGetterPatched) {
        return;
    }
    uint32_t word = want ? kZYMovW0One : gWitnessGetterOrigWord;
    if (ZYWriteCodeWord((void *)gWitnessGetterAddr, word)) {
        gGetterPatched = want;
        ZYVerboseLog(@"[witness] getter 代码补丁 -> %@ (0x%08x)", want ? @"开启" : @"关闭", word);
    } else {
        ZYLog(@"[witness] 写入 getter 代码失败（代码页不可写）");
    }
}

void ZYAccountWitnessApplyState(void) {
    if (gWitnessLock == nil) {
        return;
    }
    [gWitnessLock lock];
    ZYApplyGetterPatchLocked(ZYConfigBool(ZYKeyPremiumUnlock) || ZYConfigBool(ZYKeyUnlimitedPin));
    [gWitnessLock unlock];
}

BOOL ZYInstallAccountWitnessHook(void) {
    if (gWitnessLocated) {
        return YES;
    }
    if (gWitnessLock == nil) {
        gWitnessLock = [[NSLock alloc] init];
    }
    NSMutableString *summary = [NSMutableString string];
    ZYMetaImage img;
    if (!ZYLocateMetaSections(&img)) {
        [summary appendString:@"Swift 元数据：未找到 __TEXT / __swift5_proto\n"];
        gWitnessSummary = [summary copy];
        ZYLog(@"[witness] 未找到 __swift5_proto，跳过见证表方案");
        return NO;
    }
    [summary appendFormat:@"Swift 元数据段：__swift5_types=%@(%luB) __swift5_proto=%@(%luB)\n",
     img.swiftTypes != NULL ? @"有" : @"无", (unsigned long)img.swiftTypesSize,
     img.swiftProto != NULL ? @"有" : @"无", (unsigned long)img.swiftProtoSize];

    const uint8_t *wtFound = NULL;
    uint32_t foundReqs = 0;
    NSMutableArray<NSString *> *samples = [NSMutableArray array];

    size_t entryCount = img.swiftProtoSize / 4;
    for (size_t idx = 0; idx < entryCount; idx++) {
        const uint8_t *field = img.swiftProto + idx * 4;
        const uint8_t *record = field + ZYMetaReadS32(field);
        if (!ZYInTextRange(&img, record, 16)) {
            continue;
        }
        uint32_t flags = ZYMetaReadU32(record + 12);
        uint32_t refKind = (flags >> 3) & 0x7u;
        if (refKind != 0) {
            continue; // 只处理 DirectTypeDescriptor
        }
        const uint8_t *pDesc = record + ZYMetaReadS32(record + 0);
        const uint8_t *tDesc = record + ZYMetaReadS32(record + 4);
        if (!ZYInTextRange(&img, pDesc, 24) || !ZYInTextRange(&img, tDesc, 12)) {
            continue;
        }
        if ((ZYMetaReadU32(pDesc) & 0x1Fu) != 3 || (ZYMetaReadU32(tDesc) & 0x1Fu) != 4) {
            continue;
        }
        gWitnessConformanceScanned++;

        BOOL isAccountContext = ZYDescriptorIsNamed(&img, pDesc, "AccountContext", 3);
        BOOL isAccountImpl = isAccountContext && ZYDescriptorIsNamed(&img, tDesc, "AccountContextImpl", 4);

        if (samples.count < 3 && gWitnessConformanceScanned <= 64) {
            const uint8_t *pn = (pDesc + 8) + ZYMetaReadS32(pDesc + 8);
            const uint8_t *tn = (tDesc + 8) + ZYMetaReadS32(tDesc + 8);
            if (ZYInTextRange(&img, pn, 1) && ZYInTextRange(&img, tn, 1)) {
                char pb[64] = {0};
                char tb[64] = {0};
                strlcpy(pb, (const char *)pn, sizeof(pb));
                strlcpy(tb, (const char *)tn, sizeof(tb));
                [samples addObject:[NSString stringWithFormat:@"%s:%s", tb, pb]];
            }
        }

        if (isAccountImpl) {
            foundReqs = ZYMetaReadU32(pDesc + 16);
            wtFound = (record + 8) + ZYMetaReadS32(record + 8);
            break;
        }
    }

    [summary appendFormat:@"一致性扫描：共 %lu 条（示例：%@）\n",
     (unsigned long)gWitnessConformanceScanned, [samples componentsJoinedByString:@", "]];

    if (wtFound == NULL || foundReqs == 0 || foundReqs > 2000) {
        [summary appendString:@"未找到 AccountContextImpl : AccountContext 一致性记录\n"];
        gWitnessSummary = [summary copy];
        ZYLog(@"[witness] 未找到 AccountContextImpl:AccountContext 一致性（扫描 %lu 条）",
              (unsigned long)gWitnessConformanceScanned);
        return NO;
    }
    gWitnessRequirementCount = foundReqs;

    size_t tableBytes = (size_t)(1 + foundReqs) * sizeof(uint64_t);
    if (!ZYRangeMappedReadable((uintptr_t)wtFound, tableBytes)) {
        [summary appendFormat:@"witness 表地址 0x%lx 不可读，放弃\n", (unsigned long)(uintptr_t)wtFound];
        gWitnessSummary = [summary copy];
        ZYLog(@"[witness] witness 表地址不可读：%p", wtFound);
        return NO;
    }

    const uint64_t *words = (const uint64_t *)wtFound;
    NSMutableArray<NSString *> *candTexts = [NSMutableArray array];
    int bestSlot = -1;
    uint32_t bestImm = 0xFFFFFFFFu;
    uintptr_t bestFn = 0;

    for (uint32_t i = 0; i < foundReqs; i++) {
        uintptr_t raw = (uintptr_t)ZYMetaReadU64((const uint8_t *)&words[1 + i]);
        uintptr_t fn = ZYStripPointer((void *)raw);
        if (!ZYInTextRange(&img, (const uint8_t *)fn, 8)) {
            continue;
        }
        const uint8_t *code = (const uint8_t *)fn;
        uint32_t i0 = ZYMetaReadU32(code);
        // ldrb Wt, [Xn, #uimm]：0x39400000 模板；要求 Wt=w0(0)、Xn=x0(0)
        if ((i0 & 0xFFC00000u) != 0x39400000u) {
            continue;
        }
        if ((i0 & 0x3FFu) != 0) {
            continue;
        }
        uint32_t i1 = ZYMetaReadU32(code + 4);
        if (i1 != 0xD65F03C0u) {
            continue; // 必须紧跟 ret
        }
        uint32_t imm = (i0 >> 10) & 0xFFFu;
        [candTexts addObject:[NSString stringWithFormat:@"slot=%u imm=0x%x", i, imm]];
        if (imm < bestImm) {
            bestImm = imm;
            bestSlot = (int)i;
            bestFn = fn;
        }
    }

    [summary appendFormat:@"AccountContextImpl:AccountContext 要求数=%u；Bool getter 候选 %lu 个：%@\n",
     foundReqs, (unsigned long)candTexts.count, [candTexts componentsJoinedByString:@", "]];

    if (bestSlot < 0) {
        [summary appendString:@"未找到形如 ldrb w0,[x0,#imm]; ret 的 Bool 存储属性 getter\n"];
        gWitnessSummary = [summary copy];
        ZYLog(@"[witness] 未找到 Bool getter 候选（要求数=%u）", foundReqs);
        return NO;
    }

    gWitnessSlot = bestSlot;
    gWitnessFieldOffset = bestImm;
    gWitnessGetterAddr = bestFn;
    gWitnessGetterOrigWord = ZYMetaReadU32((const uint8_t *)bestFn);
    gWitnessLocated = YES;

    [summary appendFormat:@"已定位 isPremium getter=0x%lx（witness slot=%d，字段偏移=0x%x，原指令=0x%08x）\n",
     (unsigned long)bestFn, bestSlot, bestImm, gWitnessGetterOrigWord];

    // 注册配置变化监听：实时打补丁 / 还原指令
    [[NSNotificationCenter defaultCenter] addObserverForName:ZY_CFG_NOTIFICATION
                                                      object:nil
                                                       queue:nil
                                                  usingBlock:^(__unused NSNotification *note) {
                                                      ZYAccountWitnessApplyState();
                                                  }];

    [gWitnessLock lock];
    ZYApplyGetterPatchLocked(ZYConfigBool(ZYKeyPremiumUnlock) || ZYConfigBool(ZYKeyUnlimitedPin));
    BOOL patched = gGetterPatched;
    [gWitnessLock unlock];

    [summary appendFormat:@"getter 入口指令改写：%@（mov w0,#1 替换 ldrb）\n", patched ? @"已生效" : @"未生效（代码页不可写或开关关闭）"];
    gWitnessSummary = [summary copy];
    ZYLog(@"[witness] %@", summary);
    return YES;
}

BOOL ZYAccountWitnessHookInstalled(void) {
    return gWitnessLocated;
}

BOOL ZYAccountWitnessGetterPatched(void) {
    return gGetterPatched;
}

NSString *ZYAccountWitnessHookSummary(void) {
    return gWitnessSummary ?: @"未执行";
}

uint32_t ZYAccountWitnessFieldOffset(void) {
    return gWitnessFieldOffset;
}
