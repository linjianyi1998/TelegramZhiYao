// ZYSwiftMeta.m
//
// 背景（实测结论）：
//   · Telegram 13.2（iOS 16.4.1 版）是多框架结构：Telegram（96KB 壳）、MtProtoKitFramework、
//     SwiftSignalKitFramework、PostboxFramework、TelegramCoreFramework、TelegramUIFramework（103MB）。
//   · 主程序导出表已剥离（符号总数 0），只能靠 Swift 元数据定位。
//   · Swift ABI：ContextDescriptorKind = Module 0, Extension 1, Anonymous 2, Protocol 3,
//     OpaqueType 4, Type_First 16, Class 16, Struct 17, Enum 18。
//   · 相对指针：base + offset（wrapping）；`RelativeIndirectablePointer` 的**最低位**是间接标记：
//       addr = base + (raw & ~1)；若 raw & 1 → 再从 addr 处读出真正的指针。
//     一致性记录里的 Protocol / TypeRef 字段可能是这种可间接指针，v1.0.5 直接按相对指针解析会失败。
//
// 一致性记录布局（ProtocolConformanceDescriptor）：
//     +0  Protocol            可间接相对指针 -> ProtocolDescriptor(kind=3)
//     +4  TypeRef             可间接相对指针 -> Nominal Type ContextDescriptor
//     +8  WitnessTablePattern 直接相对指针   -> WitnessTable（word[0]=一致性描述符，word[1+i]=requirement i）
//     +12 Flags               bits[5:3]=TypeReferenceKind（0=直接类型描述符）
//   ProtocolDescriptor：Flags@0, Parent@4, Name@8(相对), NumRequirementsInSignature@12,
//                       NumRequirements@16, AssociatedTypeNames@20。
//
// 接管方式：不动 witness 表（避开 arm64e PAC 兼容问题），把 isPremium getter 入口第一条指令原地
// 改写为 `mov w0,#1`（0x52800020），原 `ret` 不变 → 函数变成 `mov w0,#1; ret`；
// 关闭开关时写回原指令；4 字节写入不覆盖相邻函数，只改内存，重启 Telegram 自动复原。

#import "ZYSwiftMeta.h"
#import "ZYCommon.h"
#import "ZYLog.h"
#import "ZYSymbols.h"
#import <mach-o/loader.h>
#import <mach-o/dyld.h>
#import <mach/mach.h>
#import <mach/vm_region.h>
#import <string.h>
#import <strings.h>
#import <stdlib.h>
#import <unistd.h>

#define ZY_MAX_SEGMENTS 32
#define ZY_KIND_PROTOCOL 3u
#define ZY_KIND_CLASS    16u   // ContextDescriptorKind::Type_First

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

// 直接相对指针：base + offset
static const uint8_t *ZYResolveDirect(const uint8_t *field) {
    return field + ZYMetaReadS32(field);
}

// 可间接相对指针：base + (raw & ~1)；raw & 1 时从该地址再读出一个指针
static const uint8_t *ZYResolveIndirectable(const uint8_t *field) {
    int32_t raw = ZYMetaReadS32(field);
    const uint8_t *addr = field + (raw & ~(int32_t)1);
    if ((raw & 1) != 0) {
        if (!ZYAddrReadable(addr, sizeof(uintptr_t))) {
            return NULL;
        }
        const uint8_t *indirect = NULL;
        memcpy(&indirect, addr, sizeof(indirect));
        return indirect;
    }
    return addr;
}

// 为任意已加载镜像构造段表
static BOOL ZYCollectSegmentsForHeader(const struct mach_header_64 *mh, ZYMetaImage *img) {
    memset(img, 0, sizeof(*img));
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
    const uint8_t *namePtr = ZYResolveDirect(nameField);
    if (!ZYAddrReadable(namePtr, 1)) {
        return NULL;
    }
    return (const char *)namePtr;
}

// 根据名字找上下文描述符（kind: 3=Protocol, 16=Class）
static int ZYFindContextDescriptors(ZYMetaImage *img, const char *literal, uint32_t kind, const uint8_t **outDescs, int maxOut, int *outStringHits) {
    const uint8_t *strAddrs[8];
    int strCount = ZYFindStrings(img, literal, strAddrs, 8);
    if (outStringHits != NULL) {
        *outStringHits = strCount;
    }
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
        const uint8_t *namePtr = ZYResolveDirect(nameField);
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

// 在全部段内找「相对指针（直接或可间接低位）指向 target」的 4 字节对齐位置
static int ZYFindRelativePointersTo(ZYMetaImage *img, const uint8_t *target, const uint8_t **outFields, int maxOut) {
    __block int found = 0;
    ZYScanAligned(img, ^(const uint8_t *pos) {
        if (found >= maxOut) {
            return;
        }
        int32_t rel = ZYMetaReadS32(pos);
        if ((const uint8_t *)pos + rel == target
            || (const uint8_t *)pos + (rel & ~(int32_t)1) == target) {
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

// 验证 record 是否为 AccountContextImpl : AccountContext 的一致性记录；失败时给出原因
static BOOL ZYValidateConformanceRecord(const uint8_t *record,
                                        const uint8_t *expectedTypeDesc,
                                        NSString **outReason,
                                        ZYConformanceInfo *outInfo) {
    if (!ZYAddrReadable(record, 16)) {
        if (outReason != NULL) {
            *outReason = @"记录地址不可读";
        }
        return NO;
    }
    uint32_t flags = ZYMetaReadU32(record + 12);
    uint32_t refKind = (flags >> 3) & 0x7u;

    const uint8_t *protoDesc = ZYResolveIndirectable(record + 0);
    const uint8_t *typeDesc = ZYResolveIndirectable(record + 4);
    if (protoDesc == NULL || typeDesc == NULL) {
        if (outReason != NULL) {
            *outReason = @"Protocol/TypeRef 指针无法解析";
        }
        return NO;
    }

    const char *typeName = ZYDescriptorName(typeDesc, ZY_KIND_CLASS);
    if (typeName == NULL) {
        if (outReason != NULL) {
            *outReason = [NSString stringWithFormat:@"TypeRef 0x%lx 不是 Class 描述符（kind≠16）", (unsigned long)(uintptr_t)typeDesc];
        }
        return NO;
    }
    const char *protoName = ZYDescriptorName(protoDesc, ZY_KIND_PROTOCOL);
    if (protoName == NULL) {
        if (outReason != NULL) {
            *outReason = [NSString stringWithFormat:@"Protocol 0x%lx 不是协议描述符（kind≠3）", (unsigned long)(uintptr_t)protoDesc];
        }
        return NO;
    }
    if (strcmp(typeName, "AccountContextImpl") != 0) {
        if (outReason != NULL) {
            *outReason = [NSString stringWithFormat:@"TypeRef 名=「%s」≠AccountContextImpl", typeName];
        }
        return NO;
    }
    if (expectedTypeDesc != NULL && typeDesc != expectedTypeDesc) {
        if (outReason != NULL) {
            *outReason = @"TypeRef 与扫描到的类描述符不一致";
        }
        return NO;
    }
    if (strcmp(protoName, "AccountContext") != 0) {
        if (outReason != NULL) {
            *outReason = [NSString stringWithFormat:@"协议名=「%s」≠AccountContext", protoName];
        }
        return NO;
    }
    if (refKind != 0) {
        if (outReason != NULL) {
            *outReason = [NSString stringWithFormat:@"flags=0x%x refKind=%u 非直接类型", flags, refKind];
        }
        return NO;
    }
    if (!ZYAddrReadable(protoDesc, 24)) {
        if (outReason != NULL) {
            *outReason = @"协议描述符不可读";
        }
        return NO;
    }
    uint32_t reqs = ZYMetaReadU32(protoDesc + 16);
    const uint8_t *wt = ZYResolveDirect(record + 8);
    if (reqs == 0 || reqs > 4000) {
        if (outReason != NULL) {
            *outReason = [NSString stringWithFormat:@"要求数异常=%u", reqs];
        }
        return NO;
    }
    if (!ZYAddrReadable(wt, (size_t)(1 + reqs) * sizeof(uint64_t))) {
        if (outReason != NULL) {
            *outReason = [NSString stringWithFormat:@"witness 表 0x%lx 不可读（需要 %u 项）", (unsigned long)(uintptr_t)wt, reqs + 1];
        }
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
static BOOL ZYFindConformanceViaProtoSection(ZYMetaImage *img, ZYConformanceInfo *outInfo, NSUInteger *outScanned, NSMutableArray<NSString *> *outNotes) {
    if (img->swiftProto == NULL || img->swiftProtoSize < 4) {
        return NO;
    }
    NSUInteger scanned = 0;
    BOOL hit = NO;
    size_t entryCount = img->swiftProtoSize / 4;
    for (size_t idx = 0; idx < entryCount; idx++) {
        const uint8_t *field = img->swiftProto + idx * 4;
        const uint8_t *record = ZYResolveDirect(field);
        if (!ZYAddrReadable(record, 16)) {
            continue;
        }
        scanned++;
        // 快速筛：TypeRef 是否为名为 AccountContextImpl 的 Class 描述符
        const uint8_t *typeDesc = ZYResolveIndirectable(record + 4);
        const char *typeName = ZYDescriptorName(typeDesc, ZY_KIND_CLASS);
        if (typeName == NULL || strcmp(typeName, "AccountContextImpl") != 0) {
            continue;
        }
        NSString *reason = nil;
        if (ZYValidateConformanceRecord(record, NULL, &reason, outInfo)) {
            hit = YES;
            break;
        }
        if (outNotes != nil && outNotes.count < 4) {
            [outNotes addObject:[NSString stringWithFormat:@"proto段记录@0x%lx：%@", (unsigned long)(uintptr_t)record, reason ?: @"未知原因"]];
        }
    }
    if (outScanned != NULL) {
        *outScanned = scanned;
    }
    return hit;
}

// 路径 B：纯字节扫描（不依赖 section 名）
static BOOL ZYFindConformanceViaScan(ZYMetaImage *img, ZYConformanceInfo *outInfo, int *outStringHits, int *outTypeDescCount, int *outRecordCandidateCount, NSMutableArray<NSString *> *outNotes) {
    const uint8_t *typeDescs[8];
    int stringHits = 0;
    int typeCount = ZYFindContextDescriptors(img, "AccountContextImpl", ZY_KIND_CLASS, typeDescs, 8, &stringHits);
    if (outStringHits != NULL) {
        *outStringHits = stringHits;
    }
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
            NSString *reason = nil;
            if (ZYValidateConformanceRecord(record, typeDescs[t], &reason, outInfo)) {
                if (outRecordCandidateCount != NULL) {
                    *outRecordCandidateCount = recordCandidates;
                }
                return YES;
            }
            if (outNotes != nil && outNotes.count < 4) {
                [outNotes addObject:[NSString stringWithFormat:@"候选记录@0x%lx：%@", (unsigned long)(uintptr_t)record, reason ?: @"未知原因"]];
            }
        }
    }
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
    NSMutableArray<NSString *> *reportLines = [NSMutableArray array];

    ZYConformanceInfo info;
    memset(&info, 0, sizeof(info));
    BOOL found = NO;
    NSString *foundImageName = nil;

    // 逐个扫描 .app/ 内的非 .dylib 镜像（Telegram 壳 + 各 Telegram*Framework）
    uint32_t imageCount = _dyld_image_count();
    for (uint32_t idx = 0; idx < imageCount && !found; idx++) {
        const char *imgPath = _dyld_get_image_name(idx);
        const struct mach_header *hdr = _dyld_get_image_header(idx);
        if (imgPath == NULL || hdr == NULL || hdr->magic != MH_MAGIC_64) {
            continue;
        }
        if (strstr(imgPath, ".app/") == NULL) {
            continue;
        }
        size_t pathLen = strlen(imgPath);
        if (pathLen >= 6 && strcasecmp(imgPath + pathLen - 6, ".dylib") == 0) {
            continue; // 跳过注入的 dylib 插件
        }
        ZYMetaImage img;
        if (!ZYCollectSegmentsForHeader((const struct mach_header_64 *)hdr, &img)) {
            continue;
        }
        NSString *base = [[NSString stringWithUTF8String:imgPath] lastPathComponent];
        NSMutableArray<NSString *> *notes = [NSMutableArray array];

        NSUInteger protoScanned = 0;
        BOOL hit = ZYFindConformanceViaProtoSection(&img, &info, &protoScanned, notes);
        int stringHits = 0, typeDesc = 0, recordCand = 0;
        if (!hit) {
            hit = ZYFindConformanceViaScan(&img, &info, &stringHits, &typeDesc, &recordCand, notes);
        }

        NSMutableString *line = [NSMutableString stringWithFormat:
                                 @"%@：types=%luB proto=%luB proto扫描=%lu 字符串=%d 类描述符=%d 候选记录=%d → %@",
                                 base, (unsigned long)img.swiftTypesSize, (unsigned long)img.swiftProtoSize,
                                 (unsigned long)protoScanned, stringHits, typeDesc, recordCand, hit ? @"命中" : @"未命中"];
        for (NSString *note in notes) {
            [line appendFormat:@"；%@", note];
        }
        [reportLines addObject:line];

        if (hit) {
            found = YES;
            foundImageName = base;
            break;
        }
    }

    [summary appendFormat:@"逐框架扫描（%lu 个镜像）：\n", (unsigned long)reportLines.count];
    for (NSString *line in reportLines) {
        [summary appendFormat:@"  · %@\n", line];
    }

    if (!found) {
        [summary appendString:@"未在所有框架中找到 AccountContextImpl : AccountContext 一致性记录\n"];
        gWitnessSummary = [summary copy];
        ZYLog(@"[witness] 未找到 AccountContextImpl:AccountContext 一致性");
        return NO;
    }
    gWitnessRequirementCount = info.numRequirements;
    [summary appendFormat:@"命中框架：%@；witness=0x%lx；要求数=%u\n",
     foundImageName, (unsigned long)(uintptr_t)info.witnessTable, info.numRequirements];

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

    [summary appendFormat:@"Bool getter 候选 %lu 个：%@\n",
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
