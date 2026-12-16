// ZYSwiftMeta.m
//
// 背景：App Store 版 Telegram 的主程序导出表是剥离的（导出符号总数只有 1 个），
// 无法通过符号名/导出表定位 Swift 函数。但 Swift 元数据仍在。
//
// v1.0.3 起不再依赖 `__swift5_proto` 段名（实测 Telegram 13.2 上按段名找不到），
// 改为直接扫描主程序所有可读段里的 Swift 元数据字节：
//
//   1. 扫字符串 "AccountContextImpl"（类名）出现位置；
//   2. 找类型上下文描述符：某 4 字节对齐位置 flags&0x1F == 4(Class)，
//      且 +8 处的相对指针（相对 +8 字段自身）指向该字符串；
//   3. 找一致性记录 ProtocolConformanceDescriptor：
//        +0  相对指针 -> ProtocolDescriptor（kind=3，名字为 "AccountContext"）
//        +4  相对指针 -> 上面的类型描述符（TypeRef，flags bits[5:3]=0 直接类型）
//        +8  相对指针 -> WitnessTable
//        +12 Flags
//      做法：扫所有 4 字节对齐位置，若 pos + *(int32*)pos == 类型描述符地址，
//      则 pos-4 即候选记录起点，验证 Protocol 指向 kind=3 且名字为 AccountContext 的描述符；
//   4. 读 ProtocolDescriptor：+8 是名字相对指针，+12 NumRequirementsInSignature，+16 NumRequirements；
//   5. 读 WitnessTable：word[0]=一致性描述符指针，word[1+i]=第 i 个 requirement 的 witness；
//   6. 遍历槽位找 `ldrb w0,[x0,#imm]; ret`（0x39400000 模板，Rt/Rn=0，紧跟 0xD65F03C0），
//      协议里 Bool 属性只有 isPremium / isFrozen（immediateHasOngoingCall 是闭包计算属性，不会命中），
//      取字段偏移最小的候选（源码中 isPremium 声明在 isFrozen 之前）；
//   7. 不改 witness 表（避免 PAC 签名兼容问题），直接把这个 getter 入口第一条指令原地改写成
//      `mov w0,#1`（0x52800020），原有 ret 保持不变 → 函数变成 `mov w0,#1; ret`，
//      所有调用方（witness 调用 / 直接调用）都拿到 true；关闭开关时写回原指令。
//      4 字节写入不会覆盖相邻函数，只改内存，重启 Telegram 即复原。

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

#define ZY_MAX_SEGMENTS 32

typedef struct {
    char name[17];
    const uint8_t *addr;
    uintptr_t size;
    vm_prot_t prot;
} ZYMetaSegment;

typedef struct {
    const uint8_t *textBase;
    uintptr_t textSize;
    uintptr_t slide;
    ZYMetaSegment segs[ZY_MAX_SEGMENTS];
    int segCount;
    const uint8_t *swiftTypes;
    size_t swiftTypesSize;
    const uint8_t *swiftProto;
    size_t swiftProtoSize;
} ZYMetaImage;

static BOOL gWitnessLocated = NO;
static BOOL gGetterPatched = NO;
static int gWitnessSlot = -1;
static uint32_t gWitnessFieldOffset = 0;
static uintptr_t gWitnessGetterAddr = 0;
static uint32_t gWitnessGetterOrigWord = 0;
static uint32_t gWitnessRequirementCount = 0;
static NSUInteger gWitnessConformanceScanned = 0;
static NSUInteger gWitnessPatternRecords = 0;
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

static const uint8_t *ZYMemFind(const uint8_t *haystack, size_t hayLen, const uint8_t *needle, size_t needleLen) {
    if (needleLen == 0 || hayLen < needleLen) {
        return NULL;
    }
    const uint8_t *end = haystack + hayLen - needleLen + 1;
    for (const uint8_t *p = haystack; p < end; p++) {
        if (p[0] == needle[0] && memcmp(p, needle, needleLen) == 0) {
            return p;
        }
    }
    return NULL;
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

static BOOL ZYAddrReadable(const uint8_t *p, size_t minLen) {
    if (p == NULL) {
        return NO;
    }
    vm_prot_t prot = 0;
    vm_address_t regionStart = 0;
    vm_size_t regionSize = 0;
    if (!ZYQueryRegionProtection((uintptr_t)p, &prot, &regionStart, &regionSize)) {
        return NO;
    }
    if ((prot & VM_PROT_READ) == 0) {
        return NO;
    }
    uintptr_t v = (uintptr_t)p;
    uintptr_t regionEnd = (uintptr_t)regionStart + (uintptr_t)regionSize;
    return v >= (uintptr_t)regionStart && (uintptr_t)(regionEnd - v) >= (uintptr_t)minLen;
}

static BOOL ZYCollectSegments(ZYMetaImage *img) {
    memset(img, 0, sizeof(*img));
    // 不信任 _dyld_get_image_header(0)：实测注入环境下 index 0 是插件 dylib 自己，改用解析出的主程序镜像
    const struct mach_header_64 *mh = ZYMainImageHeader();
    if (mh == NULL || mh->magic != MH_MAGIC_64) {
        return NO;
    }
    const struct load_command *lc = (const struct load_command *)((const uint8_t *)mh + sizeof(struct mach_header_64));
    for (uint32_t i = 0; i < mh->ncmds; i++) {
        if (lc->cmd == LC_SEGMENT_64) {
            const struct segment_command_64 *seg = (const struct segment_command_64 *)lc;
            if (strcmp(seg->segname, "__TEXT") == 0) {
                img->slide = (uintptr_t)mh - (uintptr_t)seg->vmaddr;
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
            const char *segName = seg->segname;
            if (strcmp(segName, "__PAGEZERO") != 0 && strcmp(segName, "__LINKEDIT") != 0
                && seg->vmsize > 0 && img->segCount < ZY_MAX_SEGMENTS) {
                uintptr_t addr = img->slide + (uintptr_t)seg->vmaddr;
                vm_prot_t prot = 0;
                if (ZYQueryRegionProtection(addr, &prot, NULL, NULL) && (prot & VM_PROT_READ) != 0) {
                    ZYMetaSegment *item = &img->segs[img->segCount];
                    memset(item, 0, sizeof(*item));
                    strlcpy(item->name, segName, sizeof(item->name));
                    item->addr = (const uint8_t *)addr;
                    item->size = (uintptr_t)seg->vmsize;
                    item->prot = prot;
                    img->segCount++;
                }
            }
            const struct section_64 *sects = (const struct section_64 *)((const uint8_t *)seg + sizeof(struct segment_command_64));
            for (uint32_t s = 0; s < seg->nsects; s++) {
                const char *sectName = sects[s].sectname;
                if (strcmp(sectName, "__swift5_types") == 0) {
                    img->swiftTypes = (const uint8_t *)(img->slide + (uintptr_t)sects[s].addr);
                    img->swiftTypesSize = (size_t)sects[s].size;
                } else if (strcmp(sectName, "__swift5_proto") == 0) {
                    img->swiftProto = (const uint8_t *)(img->slide + (uintptr_t)sects[s].addr);
                    img->swiftProtoSize = (size_t)sects[s].size;
                }
            }
        }
        if (lc->cmdsize == 0) {
            break;
        }
        lc = (const struct load_command *)((const uint8_t *)lc + lc->cmdsize);
    }
    return img->segCount > 0;
}

typedef void (^ZYScanBlock)(const uint8_t *pos);

// 在 img 的所有可读段内做 4 字节对齐扫描
static void ZYScanAligned(ZYMetaImage *img, ZYScanBlock block) {
    for (int s = 0; s < img->segCount; s++) {
        const ZYMetaSegment *seg = &img->segs[s];
        const uint8_t *start = seg->addr;
        const uint8_t *end = seg->addr + seg->size;
        for (const uint8_t *p = start; p + 4 <= end; p += 4) {
            block(p);
        }
    }
}

// 在 img 的段内搜索带结尾 \0 的 C 字符串（允许任意字节对齐）
static int ZYFindStrings(ZYMetaImage *img, const char *needle, const uint8_t **outAddrs, int maxOut) {
    size_t needleLen = strlen(needle) + 1;
    int found = 0;
    for (int s = 0; s < img->segCount && found < maxOut; s++) {
        const ZYMetaSegment *seg = &img->segs[s];
        const uint8_t *p = seg->addr;
        const uint8_t *end = seg->addr + seg->size;
        while (found < maxOut && (size_t)(end - p) >= needleLen) {
            const uint8_t *hit = ZYMemFind(p, (size_t)(end - p), (const uint8_t *)needle, needleLen);
            if (hit == NULL) {
                break;
            }
            outAddrs[found++] = hit;
            p = hit + 1;
        }
    }
    return found;
}

static BOOL ZYNameEquals(const uint8_t *namePtr, const char *literal) {
    if (namePtr == NULL || literal == NULL) {
        return NO;
    }
    size_t n = strlen(literal);
    return memcmp(namePtr, literal, n) == 0 && namePtr[n] == '\0';
}

// 读上下文描述符名字（+8 相对指针），要求 flags kind 匹配
static const char *ZYDescriptorName(const uint8_t *desc, uint32_t requiredKind) {
    if (!ZYAddrReadable(desc, 12)) {
        return NULL;
    }
    uint32_t flags = ZYMetaReadU32(desc);
    if ((flags & 0x1Fu) != requiredKind) {
        return NULL;
    }
    const uint8_t *nameField = desc + 8;
    const uint8_t *namePtr = nameField + ZYMetaReadS32(nameField);
    if (!ZYAddrReadable(namePtr, 1)) {
        return NULL;
    }
    return (const char *)namePtr;
}

// 根据名字找上下文描述符（kind: 3=Protocol, 4=Class）
static int ZYFindContextDescriptors(ZYMetaImage *img, const char *literal, uint32_t kind, const uint8_t **outDescs, int maxOut) {
    const uint8_t *strAddrs[8];
    int strCount = ZYFindStrings(img, literal, strAddrs, 8);
    if (strCount == 0) {
        return 0;
    }
    const uint8_t * const *strPtr = strAddrs; // 块内不能直接引用 C 数组，改用指针
    __block int found = 0;
    NSMutableArray<NSNumber *> *seen = [NSMutableArray array];
    ZYScanAligned(img, ^(const uint8_t *pos) {
        if (found >= maxOut) {
            return;
        }
        uint32_t flags = ZYMetaReadU32(pos);
        if ((flags & 0x1Fu) != kind) {
            return;
        }
        const uint8_t *nameField = pos + 8;
        const uint8_t *namePtr = nameField + ZYMetaReadS32(nameField);
        for (int i = 0; i < strCount; i++) {
            if (namePtr != strPtr[i]) {
                continue;
            }
            if (!ZYAddrReadable(namePtr, 256)) {
                return;
            }
            if (!ZYNameEquals(namePtr, literal)) {
                return;
            }
            NSNumber *key = @((uintptr_t)pos);
            if (![seen containsObject:key]) {
                [seen addObject:key];
                outDescs[found++] = pos;
            }
            return;
        }
    });
    return found;
}

// 在全部段内找「相对指针指向 target」的 4 字节对齐位置（pos + *(int32*)pos == target）
static int ZYFindRelativePointersTo(ZYMetaImage *img, const uint8_t *target, const uint8_t **outFields, int maxOut) {
    __block int found = 0;
    ZYScanAligned(img, ^(const uint8_t *pos) {
        if (found >= maxOut) {
            return;
        }
        int32_t rel = ZYMetaReadS32(pos);
        if ((const uint8_t *)pos + rel == target) {
            outFields[found++] = pos;
        }
    });
    return found;
}

typedef struct {
    const uint8_t *record;      // ProtocolConformanceDescriptor
    const uint8_t *protocolDesc;
    const uint8_t *typeDesc;
    const uint8_t *witnessTable;
    uint32_t flags;
    uint32_t numRequirements;
} ZYConformanceInfo;

// 验证 record 是否合法的一致性记录（Protocol 指向 kind=3 且名为 AccountContext，TypeRef 指向 typeDesc）
static BOOL ZYValidateConformanceRecord(const uint8_t *record, const uint8_t *typeDesc, ZYConformanceInfo *outInfo) {
    if (!ZYAddrReadable(record, 16)) {
        return NO;
    }
    uint32_t flags = ZYMetaReadU32(record + 12);
    uint32_t refKind = (flags >> 3) & 0x7u;
    if (refKind != 0) {
        return NO; // 只处理 DirectTypeDescriptor
    }
    const uint8_t *protoDesc = record + ZYMetaReadS32(record + 0);
    const uint8_t *typeRef = record + ZYMetaReadS32(record + 4);
    if (typeRef != typeDesc) {
        return NO;
    }
    const char *protoName = ZYDescriptorName(protoDesc, 3);
    if (protoName == NULL || !ZYNameEquals((const uint8_t *)protoName, "AccountContext")) {
        return NO;
    }
    if (!ZYAddrReadable(protoDesc, 24)) {
        return NO;
    }
    const uint8_t *wt = (record + 8) + ZYMetaReadS32(record + 8);
    uint32_t reqs = ZYMetaReadU32(protoDesc + 16);
    if (wt == NULL || reqs == 0 || reqs > 4000) {
        return NO;
    }
    if (outInfo != NULL) {
        memset(outInfo, 0, sizeof(*outInfo));
        outInfo->record = record;
        outInfo->protocolDesc = protoDesc;
        outInfo->typeDesc = typeDesc;
        outInfo->witnessTable = wt;
        outInfo->flags = flags;
        outInfo->numRequirements = reqs;
    }
    return YES;
}

// 路径 A：按 __swift5_proto 段遍历（如果该段存在）
static BOOL ZYFindConformanceViaProtoSection(ZYMetaImage *img, ZYConformanceInfo *outInfo) {
    if (img->swiftProto == NULL || img->swiftProtoSize < 4) {
        return NO;
    }
    size_t entryCount = img->swiftProtoSize / 4;
    for (size_t idx = 0; idx < entryCount; idx++) {
        const uint8_t *field = img->swiftProto + idx * 4;
        const uint8_t *record = field + ZYMetaReadS32(field);
        if (!ZYAddrReadable(record, 16)) {
            continue;
        }
        gWitnessConformanceScanned++;
        uint32_t flags = ZYMetaReadU32(record + 12);
        if (((flags >> 3) & 0x7u) != 0) {
            continue;
        }
        const uint8_t *pDesc = record + ZYMetaReadS32(record + 0);
        const uint8_t *tDesc = record + ZYMetaReadS32(record + 4);
        const char *pName = ZYDescriptorName(pDesc, 3);
        const char *tName = ZYDescriptorName(tDesc, 4);
        if (pName == NULL || tName == NULL) {
            continue;
        }
        if (strcmp(pName, "AccountContext") == 0 && strcmp(tName, "AccountContextImpl") == 0) {
            if (ZYValidateConformanceRecord(record, tDesc, outInfo)) {
                return YES;
            }
        }
    }
    return NO;
}

// 路径 B：纯字节扫描（不依赖 section 名）
static BOOL ZYFindConformanceViaScan(ZYMetaImage *img, ZYConformanceInfo *outInfo, int *outTypeDescCount, int *outRecordCandidateCount) {
    const uint8_t *typeDescs[8];
    int typeCount = ZYFindContextDescriptors(img, "AccountContextImpl", 4, typeDescs, 8);
    if (outTypeDescCount != NULL) {
        *outTypeDescCount = typeCount;
    }
    if (typeCount == 0) {
        return NO;
    }
    int recordCandidates = 0;
    for (int t = 0; t < typeCount; t++) {
        const uint8_t *fields[32];
        int fieldCount = ZYFindRelativePointersTo(img, typeDescs[t], fields, 32);
        for (int f = 0; f < fieldCount; f++) {
            const uint8_t *record = fields[f] - 4; // TypeRef 字段在 record+4
            recordCandidates++;
            if (ZYValidateConformanceRecord(record, typeDescs[t], outInfo)) {
                gWitnessPatternRecords = (NSUInteger)recordCandidates;
                if (outRecordCandidateCount != NULL) {
                    *outRecordCandidateCount = recordCandidates;
                }
                return YES;
            }
        }
    }
    gWitnessPatternRecords = (NSUInteger)recordCandidates;
    if (outRecordCandidateCount != NULL) {
        *outRecordCandidateCount = recordCandidates;
    }
    return NO;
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
    if (!ZYCollectSegments(&img)) {
        [summary appendString:@"Swift 元数据：主程序段扫描失败（__TEXT 缺失）\n"];
        gWitnessSummary = [summary copy];
        ZYLog(@"[witness] 主程序段扫描失败，跳过");
        return NO;
    }

    NSMutableArray<NSString *> *segTexts = [NSMutableArray array];
    for (int s = 0; s < img.segCount; s++) {
        [segTexts addObject:[NSString stringWithFormat:@"%s=0x%lx(%luKB)", img.segs[s].name,
                             (unsigned long)img.segs[s].size, (unsigned long)(img.segs[s].size / 1024)]];
    }
    [summary appendFormat:@"主程序段：%@\n", [segTexts componentsJoinedByString:@" "]];
    [summary appendFormat:@"__swift5_types=%@(%luB) __swift5_proto=%@(%luB)\n",
     img.swiftTypes != NULL ? @"有" : @"无", (unsigned long)img.swiftTypesSize,
     img.swiftProto != NULL ? @"有" : @"无", (unsigned long)img.swiftProtoSize];

    ZYConformanceInfo info;
    memset(&info, 0, sizeof(info));
    BOOL found = ZYFindConformanceViaProtoSection(&img, &info);
    if (found) {
        [summary appendString:@"一致性定位：__swift5_proto 段扫描\n"];
    } else {
        int typeDescCount = 0;
        int recordCandidates = 0;
        found = ZYFindConformanceViaScan(&img, &info, &typeDescCount, &recordCandidates);
        [summary appendFormat:@"一致性定位（字节扫描）：AccountContextImpl 类型描述符=%d 个，候选记录=%d 条 → %@\n",
         typeDescCount, recordCandidates, found ? @"命中" : @"未命中"];
    }

    if (!found) {
        [summary appendString:@"未找到 AccountContextImpl : AccountContext 一致性记录\n"];
        gWitnessSummary = [summary copy];
        ZYLog(@"[witness] 未找到 AccountContextImpl:AccountContext 一致性");
        return NO;
    }
    gWitnessRequirementCount = info.numRequirements;

    size_t tableBytes = (size_t)(1 + info.numRequirements) * sizeof(uint64_t);
    if (!ZYAddrReadable(info.witnessTable, tableBytes)) {
        [summary appendFormat:@"witness 表 0x%lx 不可读（需要 %zu 字节），放弃\n",
         (unsigned long)(uintptr_t)info.witnessTable, tableBytes];
        gWitnessSummary = [summary copy];
        ZYLog(@"[witness] witness 表地址不可读：%p", info.witnessTable);
        return NO;
    }

    const uint64_t *words = (const uint64_t *)info.witnessTable;
    NSMutableArray<NSString *> *candTexts = [NSMutableArray array];
    int bestSlot = -1;
    uint32_t bestImm = 0xFFFFFFFFu;
    uintptr_t bestFn = 0;

    for (uint32_t i = 0; i < info.numRequirements; i++) {
        uintptr_t raw = (uintptr_t)ZYMetaReadU64((const uint8_t *)&words[1 + i]);
        uintptr_t fn = ZYStripPointer((void *)raw);
        if (!ZYAddrReadable((const uint8_t *)fn, 8)) {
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

    [summary appendFormat:@"AccountContextImpl:AccountContext 要求数=%u；witness=0x%lx；Bool getter 候选 %lu 个：%@\n",
     info.numRequirements, (unsigned long)(uintptr_t)info.witnessTable,
     (unsigned long)candTexts.count, [candTexts componentsJoinedByString:@", "]];

    if (bestSlot < 0) {
        [summary appendString:@"未找到形如 ldrb w0,[x0,#imm]; ret 的 Bool 存储属性 getter\n"];
        gWitnessSummary = [summary copy];
        ZYLog(@"[witness] 未找到 Bool getter 候选（要求数=%u）", info.numRequirements);
        return NO;
    }

    gWitnessSlot = bestSlot;
    gWitnessFieldOffset = bestImm;
    gWitnessGetterAddr = bestFn;
    gWitnessGetterOrigWord = ZYMetaReadU32((const uint8_t *)bestFn);
    gWitnessLocated = YES;

    [summary appendFormat:@"已定位 isPremium getter=0x%lx（witness slot=%d，字段偏移=0x%x，原指令=0x%08x）\n",
     (unsigned long)bestFn, bestSlot, bestImm, gWitnessGetterOrigWord];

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

    [summary appendFormat:@"getter 入口指令改写：%@\n", patched ? @"已生效（mov w0,#1 替换 ldrb）" : @"未生效（代码页不可写或开关关闭）"];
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
