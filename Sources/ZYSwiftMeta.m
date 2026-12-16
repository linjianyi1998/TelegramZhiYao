// ZYSwiftMeta.m
//
// 定位并接管 Telegram `AccountContextImpl.isPremium` getter（v1.0.7）。
//
// 实测背景：
//   · Telegram 13.2（iOS 16.4.1 版）是多框架结构：Telegram（96KB 壳）、MtProtoKitFramework、
//     SwiftSignalKitFramework、PostboxFramework、TelegramCoreFramework、TelegramUIFramework（103MB）。
//   · 主程序导出表已剥离（符号总数 0），只能靠 Swift 元数据定位。
//   · Swift ABI：ContextDescriptorKind = Module 0, Extension 1, Anonymous 2, Protocol 3,
//     OpaqueType 4, Type_First 16, Class 16, Struct 17, Enum 18。
//   · 相对指针：base + offset；`RelativeIndirectablePointer` 最低 1 位是间接标记：
//     addr = base + (raw & ~1)；raw & 1 时再从 addr 读出真正指针。
//   · v1.0.6 已在 TelegramUIFramework 命中 `AccountContextImpl : AccountContext` 一致性记录
//     （witness=0x114fb8370，要求数=47），但按「绝对指针槽位 + ldrb w0,[x0,#imm]; ret」扫不到候选：
//     新版 Swift 的 witness 表可能是**相对指针**条目（TargetRelativeWitnessTable），
//     且 getter 可能是 `ldrb w8,…; mov w0,w8; ret` 之类形态。
//
// v1.0.7 做法：
//   1. 逐框架找名为 AccountContextImpl 的 Class 上下文描述符（kind=16）；
//   2. 收集**所有**引用该类描述符的一致性记录（__swift5_proto 段遍历 + 字节扫描兜底），
//      记录协议名、要求数、witness 表地址；
//   3. 对每张 witness 表同时按「绝对指针槽位」与「相对指针槽位」两种布局扫描 Bool getter 候选
//      （放宽指令形态：ldrb w0,[x0,#imm]; ret / ldrb w8,[x0,#imm]; mov w0,w8; ret）；
//   4. 用 Swift 反射元数据（FieldDescriptor）读出该类存储属性**声明顺序**的名字，
//      取 Bool 字段（mangled type == "Sb"）序列，与按字段偏移排序的候选一一对应，
//      选出名字为 isPremium 的那个 getter；
//   5. 不动 witness 表（避开 PAC），把该 getter 入口第一条指令原地改写为 `mov w0,#1`（0x52800020），
//      原 ret 不变 → 函数变成返回 true；关闭开关时写回原指令；只改内存，重启 Telegram 自动复原。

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
#define ZY_KIND_CLASS    16u
#define ZY_MAX_CONFORMANCES 16
#define ZY_MAX_CANDIDATES 64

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

typedef struct {
    const uint8_t *record;
    const uint8_t *protocolDesc;
    const uint8_t *typeDesc;
    const uint8_t *witnessTable;
    uint32_t flags;
    uint32_t numRequirements;
    char protocolName[96];
} ZYConformanceInfo;

typedef struct {
    uintptr_t fn;
    uint32_t imm;
    uint32_t slot;
    BOOL relative;
    char protocolName[96];
} ZYGetterCandidate;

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

static NSString *ZYReadCStringBounded(const uint8_t *p, size_t maxLen) {
    if (!ZYAddrReadable(p, 1)) {
        return nil;
    }
    size_t n = 0;
    while (n < maxLen && p[n] != 0) {
        n++;
    }
    if (n == maxLen) {
        return nil;
    }
    return [[NSString alloc] initWithBytes:p length:n encoding:NSUTF8StringEncoding];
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

// 在全部段内找「相对指针（直接 / 低位间接 / 间接解引用）指向 target」的 4 字节对齐位置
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
            return;
        }
        if ((rel & 1) != 0) {
            const uint8_t *cell = pos + (rel & ~(int32_t)1);
            if (ZYAddrReadable(cell, sizeof(uintptr_t))) {
                const uint8_t *indirect = NULL;
                memcpy(&indirect, cell, sizeof(indirect));
                if (indirect == target) {
                    outFields[found++] = pos;
                }
            }
        }
    });
    return found;
}

// 宽松解析一致性记录（不校验协议/类型名），用于收集 AccountContextImpl 的全部一致性
static BOOL ZYParseConformanceRecord(const uint8_t *record, ZYConformanceInfo *out) {
    if (record == NULL || !ZYAddrReadable(record, 16)) {
        return NO;
    }
    uint32_t flags = ZYMetaReadU32(record + 12);
    const uint8_t *protoDesc = ZYResolveIndirectable(record + 0);
    const uint8_t *typeDesc = ZYResolveIndirectable(record + 4);
    if (protoDesc == NULL || typeDesc == NULL) {
        return NO;
    }
    const char *protoName = ZYDescriptorName(protoDesc, ZY_KIND_PROTOCOL);
    if (protoName == NULL) {
        return NO;
    }
    if (!ZYAddrReadable(protoDesc, 24)) {
        return NO;
    }
    uint32_t reqs = ZYMetaReadU32(protoDesc + 16);
    if (reqs == 0 || reqs > 4000) {
        return NO;
    }
    const uint8_t *wt = ZYResolveDirect(record + 8);
    if (wt == NULL || !ZYAddrReadable(wt, sizeof(uint64_t))) {
        return NO;
    }
    if (out != NULL) {
        memset(out, 0, sizeof(*out));
        out->record = record;
        out->protocolDesc = protoDesc;
        out->typeDesc = typeDesc;
        out->witnessTable = wt;
        out->flags = flags;
        out->numRequirements = reqs;
        strlcpy(out->protocolName, protoName, sizeof(out->protocolName));
    }
    return YES;
}

// 判断函数是否为 Bool 存储属性 getter：前几条指令里出现 `ldrb Wt,[x0,#imm]` 且随后 ret，
// 结果寄存器要么是 w0，要么通过 `mov w0, wt`（orr w0, wzr, wt）回传。
static BOOL ZYLooksLikeBoolGetter(const uint8_t *fn, uint32_t *outImm) {
    if (fn == NULL || !ZYAddrReadable(fn, 16)) {
        return NO;
    }
    uint32_t insns[4];
    for (int i = 0; i < 4; i++) {
        insns[i] = ZYMetaReadU32(fn + 4 * (size_t)i);
    }
    int retIdx = -1;
    for (int i = 0; i < 4; i++) {
        if (insns[i] == 0xD65F03C0u) { // ret
            retIdx = i;
            break;
        }
    }
    if (retIdx <= 0) {
        return NO;
    }
    for (int i = 0; i < retIdx; i++) {
        uint32_t insn = insns[i];
        // 出现分支/调用说明不是简单 getter
        if ((insn & 0xFC000000u) == 0x94000000u || (insn & 0xFC000000u) == 0x14000000u) {
            return NO;
        }
        if ((insn & 0xFFFFFC1Fu) == 0xD63F0000u) { // blr
            return NO;
        }
        // ldrb Wt, [Xn, #uimm]（0x39400000），要求 Rn == x0
        if ((insn & 0xFFC00000u) == 0x39400000u && ((insn >> 5) & 0x1Fu) == 0) {
            uint32_t rt = insn & 0x1Fu;
            uint32_t imm = (insn >> 10) & 0xFFFu;
            if (rt == 0) {
                if (outImm != NULL) {
                    *outImm = imm;
                }
                return YES;
            }
            for (int j = i + 1; j < retIdx; j++) {
                uint32_t m = insns[j];
                // orr w0, wzr, wt  ==  mov w0, wt
                if ((m & 0xFFFFFC1Fu) == 0x2A0003E0u && ((m >> 16) & 0x1Fu) == rt) {
                    if (outImm != NULL) {
                        *outImm = imm;
                    }
                    return YES;
                }
            }
            return NO;
        }
    }
    return NO;
}

static void ZYAddCandidate(ZYGetterCandidate *cands, int *count, int maxCand, uintptr_t fn, uint32_t imm, uint32_t slot, BOOL relative, const char *protoName) {
    if (*count >= maxCand) {
        return;
    }
    for (int i = 0; i < *count; i++) {
        if (cands[i].fn == fn) {
            return; // 去重
        }
    }
    ZYGetterCandidate *item = &cands[*count];
    memset(item, 0, sizeof(*item));
    item->fn = fn;
    item->imm = imm;
    item->slot = slot;
    item->relative = relative;
    if (protoName != NULL) {
        strlcpy(item->protocolName, protoName, sizeof(item->protocolName));
    }
    (*count)++;
}

// 同时按「绝对指针槽位」与「相对指针槽位」两种布局扫描 Bool getter 候选
static void ZYScanWitnessTable(const uint8_t *wt, uint32_t reqs, const char *protoName, ZYGetterCandidate *cands, int *count, int maxCand) {
    if (wt == NULL) {
        return;
    }
    for (uint32_t i = 0; i < reqs; i++) {
        // 布局 1：绝对指针，word[0]=一致性描述符，word[1+i]=witness
        const uint8_t *absEntry = wt + 8 * ((size_t)1 + (size_t)i);
        if (ZYAddrReadable(absEntry, sizeof(uint64_t))) {
            uintptr_t raw = (uintptr_t)ZYMetaReadU64(absEntry);
            uintptr_t fn = ZYStripPointer((void *)raw);
            uint32_t imm = 0;
            if (ZYLooksLikeBoolGetter((const uint8_t *)fn, &imm)) {
                ZYAddCandidate(cands, count, maxCand, fn, imm, i, NO, protoName);
            }
        }
        // 布局 2：相对指针（TargetRelativeWitnessTable），entry+offset 即函数地址
        const uint8_t *relEntry = wt + 4 * ((size_t)1 + (size_t)i);
        if (ZYAddrReadable(relEntry, sizeof(int32_t))) {
            int32_t rel = ZYMetaReadS32(relEntry);
            const uint8_t *fn = relEntry + rel;
            uint32_t imm = 0;
            if (ZYLooksLikeBoolGetter(fn, &imm)) {
                ZYAddCandidate(cands, count, maxCand, (uintptr_t)fn, imm, i, YES, protoName);
            }
        }
    }
}

// 解析类描述符的反射字段描述符，拿到存储属性声明顺序的名字与 mangled 类型名
static void ZYParseFieldDescriptor(const uint8_t *classDesc, NSMutableArray<NSString *> *outNames, NSMutableArray<NSString *> *outTypes) {
    if (classDesc == NULL || !ZYAddrReadable(classDesc, 20)) {
        return;
    }
    // TypeContextDescriptor：Flags@0, Parent@4, Name@8, AccessFunction@12, Fields@16
    const uint8_t *fields = ZYResolveDirect(classDesc + 16);
    if (fields == NULL || !ZYAddrReadable(fields, 16)) {
        return;
    }
    // FieldDescriptor：MangledTypeName@0, Superclass@4, Kind u16@8, FieldRecordSize u16@10, NumFields u32@12
    uint16_t recordSize = (uint16_t)(ZYMetaReadU32(fields + 8) & 0xFFFFu);
    uint16_t kindBits = (uint16_t)((ZYMetaReadU32(fields + 8) >> 16) & 0xFFFFu);
    uint32_t numFields = ZYMetaReadU32(fields + 12);
    (void)kindBits;
    if (recordSize < 12 || numFields == 0 || numFields > 1024) {
        return;
    }
    for (uint32_t i = 0; i < numFields; i++) {
        const uint8_t *record = fields + 16 + (size_t)i * recordSize;
        if (!ZYAddrReadable(record, 12)) {
            break;
        }
        // FieldRecord：Flags u32@0, MangledTypeName 相对@4, FieldName 相对@8
        const uint8_t *typeNamePtr = ZYResolveDirect(record + 4);
        const uint8_t *fieldNamePtr = ZYResolveDirect(record + 8);
        NSString *typeName = ZYReadCStringBounded(typeNamePtr, 128);
        NSString *fieldName = ZYReadCStringBounded(fieldNamePtr, 128);
        if (typeName == nil || fieldName == nil) {
            continue;
        }
        [outNames addObject:fieldName];
        [outTypes addObject:typeName];
    }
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

    ZYConformanceInfo conformances[ZY_MAX_CONFORMANCES];
    int conformanceCount = 0;
    const uint8_t *classDesc = NULL;
    int totalStringHits = 0;
    int totalTypeDescs = 0;

    // 逐框架收集：类描述符 + 引用它的一致性记录
    uint32_t imageCount = _dyld_image_count();
    for (uint32_t idx = 0; idx < imageCount; idx++) {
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
            continue;
        }
        ZYMetaImage img;
        if (!ZYCollectSegmentsForHeader((const struct mach_header_64 *)hdr, &img)) {
            continue;
        }
        NSString *base = [[NSString stringWithUTF8String:imgPath] lastPathComponent];

        const uint8_t *descs[8];
        int stringHits = 0;
        int descCount = ZYFindContextDescriptors(&img, "AccountContextImpl", ZY_KIND_CLASS, descs, 8, &stringHits);
        totalStringHits += stringHits;
        totalTypeDescs += descCount;
        if (descCount > 0 && classDesc == NULL) {
            classDesc = descs[0];
        }

        int foundHere = 0;
        // 路径 A：__swift5_proto 段
        if (img.swiftProto != NULL && img.swiftProtoSize >= 4) {
            size_t entryCount = img.swiftProtoSize / 4;
            for (size_t e = 0; e < entryCount && conformanceCount < ZY_MAX_CONFORMANCES; e++) {
                const uint8_t *record = ZYResolveDirect(img.swiftProto + e * 4);
                if (!ZYAddrReadable(record, 16)) {
                    continue;
                }
                const uint8_t *typeDesc = ZYResolveIndirectable(record + 4);
                BOOL matches = NO;
                for (int d = 0; d < descCount; d++) {
                    if (typeDesc == descs[d]) {
                        matches = YES;
                        break;
                    }
                }
                if (!matches) {
                    continue;
                }
                ZYConformanceInfo info;
                if (ZYParseConformanceRecord(record, &info)) {
                    conformances[conformanceCount++] = info;
                    foundHere++;
                }
            }
        }
        // 路径 B：字节扫描（相对指针指向类描述符的位置，record = pos-4）
        if (foundHere == 0) {
            for (int d = 0; d < descCount && conformanceCount < ZY_MAX_CONFORMANCES; d++) {
                const uint8_t *fields[32];
                int fieldCount = ZYFindRelativePointersTo(&img, descs[d], fields, 32);
                for (int f = 0; f < fieldCount && conformanceCount < ZY_MAX_CONFORMANCES; f++) {
                    ZYConformanceInfo info;
                    if (ZYParseConformanceRecord(fields[f] - 4, &info)) {
                        conformances[conformanceCount++] = info;
                        foundHere++;
                    }
                }
            }
        }

        [reportLines addObject:[NSString stringWithFormat:@"%@：types=%luB proto=%luB 字符串=%d 类描述符=%d 一致性记录=%d",
                                base, (unsigned long)img.swiftTypesSize, (unsigned long)img.swiftProtoSize,
                                stringHits, descCount, foundHere]];
    }

    [summary appendFormat:@"逐框架扫描（%lu 个镜像，字符串命中合计=%d，类描述符合计=%d）：\n",
     (unsigned long)reportLines.count, totalStringHits, totalTypeDescs];
    for (NSString *line in reportLines) {
        [summary appendFormat:@"  · %@\n", line];
    }

    if (conformanceCount == 0 || classDesc == NULL) {
        [summary appendString:@"未找到 AccountContextImpl 类描述符或其一致性记录\n"];
        gWitnessSummary = [summary copy];
        ZYLog(@"[witness] 未找到 AccountContextImpl 一致性记录");
        return NO;
    }

    NSMutableString *confText = [NSMutableString string];
    for (int i = 0; i < conformanceCount; i++) {
        [confText appendFormat:@"%@%s(reqs=%u wt=0x%lx)%@", i == 0 ? @"" : @"、",
         conformances[i].protocolName, conformances[i].numRequirements,
         (unsigned long)(uintptr_t)conformances[i].witnessTable,
         (i + 1 == conformanceCount) ? @"" : @""];
    }
    [summary appendFormat:@"AccountContextImpl 一致性记录 %d 条：%@\n", conformanceCount, confText];

    // 反射：存储属性声明顺序
    NSMutableArray<NSString *> *fieldNames = [NSMutableArray array];
    NSMutableArray<NSString *> *fieldTypes = [NSMutableArray array];
    ZYParseFieldDescriptor(classDesc, fieldNames, fieldTypes);
    NSMutableArray<NSString *> *boolFields = [NSMutableArray array];
    for (NSUInteger i = 0; i < fieldNames.count && i < fieldTypes.count; i++) {
        if ([fieldTypes[i] isEqualToString:@"Sb"]) {
            [boolFields addObject:fieldNames[i]];
        }
    }
    NSUInteger nameLimit = MIN(fieldNames.count, (NSUInteger)40);
    NSMutableArray<NSString *> *shownNames = [NSMutableArray array];
    for (NSUInteger i = 0; i < nameLimit; i++) {
        [shownNames addObject:fieldNames[i]];
    }
    [summary appendFormat:@"字段反射：存储属性 %lu 个（前 %lu 个：%@）\n",
     (unsigned long)fieldNames.count, (unsigned long)nameLimit, [shownNames componentsJoinedByString:@", "]];
    [summary appendFormat:@"Bool 字段（声明顺序）：%@\n", [boolFields componentsJoinedByString:@", "]];

    // 扫描各 witness 表的 Bool getter 候选（优先 AccountContext 协议）
    ZYGetterCandidate cands[ZY_MAX_CANDIDATES];
    int candCount = 0;
    for (int pass = 0; pass < 2; pass++) {
        for (int i = 0; i < conformanceCount; i++) {
            BOOL isAccountContext = (strcmp(conformances[i].protocolName, "AccountContext") == 0);
            if ((pass == 0) != isAccountContext) {
                continue;
            }
            ZYScanWitnessTable(conformances[i].witnessTable, conformances[i].numRequirements,
                               conformances[i].protocolName, cands, &candCount, ZY_MAX_CANDIDATES);
        }
        if (candCount > 0) {
            break; // 优先用 AccountContext 协议的结果
        }
    }

    // 按字段偏移升序排序
    for (int i = 1; i < candCount; i++) {
        ZYGetterCandidate key = cands[i];
        int j = i - 1;
        while (j >= 0 && cands[j].imm > key.imm) {
            cands[j + 1] = cands[j];
            j--;
        }
        cands[j + 1] = key;
    }

    NSMutableArray<NSString *> *candTexts = [NSMutableArray array];
    for (int i = 0; i < candCount; i++) {
        NSString *mapped = (i < (int)boolFields.count) ? boolFields[(NSUInteger)i] : @"?";
        [candTexts addObject:[NSString stringWithFormat:@"imm=0x%x fn=0x%lx slot=%u proto=%s %@→字段=%@",
                              cands[i].imm, (unsigned long)cands[i].fn, cands[i].slot,
                              cands[i].protocolName, cands[i].relative ? @"(相对) " : @"", mapped]];
    }
    [summary appendFormat:@"Bool getter 候选 %d 个（按字段偏移升序）：%@\n",
     candCount, [candTexts componentsJoinedByString:@"; "]];

    if (candCount == 0) {
        [summary appendString:@"未在 witness 表中找到 Bool 存储属性 getter 候选\n"];
        gWitnessSummary = [summary copy];
        ZYLog(@"[witness] 未找到 Bool getter 候选（一致性记录 %d 条）", conformanceCount);
        return NO;
    }

    // 选定 isPremium：反射 Bool 字段顺序里 isPremium 的下标 → 候选下标；数量不匹配时取偏移最小者
    int chosenIdx = 0;
    NSString *mapNote = @"启发式（偏移最小）";
    NSUInteger isPremiumIdx = [boolFields indexOfObject:@"isPremium"];
    if (isPremiumIdx != NSNotFound && (int)boolFields.count == candCount && isPremiumIdx < (NSUInteger)candCount) {
        chosenIdx = (int)isPremiumIdx;
        mapNote = @"字段名映射 isPremium";
    } else if (isPremiumIdx == 0) {
        chosenIdx = 0;
        mapNote = @"isPremium 排在首位";
    }

    ZYGetterCandidate chosen = cands[chosenIdx];
    gWitnessSlot = (int)chosen.slot;
    gWitnessFieldOffset = chosen.imm;
    gWitnessGetterAddr = chosen.fn;
    gWitnessGetterOrigWord = ZYMetaReadU32((const uint8_t *)chosen.fn);
    gWitnessRequirementCount = 0;
    for (int i = 0; i < conformanceCount; i++) {
        if (strcmp(conformances[i].protocolName, chosen.protocolName) == 0) {
            gWitnessRequirementCount = conformances[i].numRequirements;
            break;
        }
    }
    gWitnessLocated = YES;

    [summary appendFormat:@"选定 isPremium getter=0x%lx（%@，witness slot=%u，字段偏移=0x%x，原指令=0x%08x）\n",
     (unsigned long)chosen.fn, mapNote, chosen.slot, chosen.imm, gWitnessGetterOrigWord];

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

    [summary appendFormat:@"getter 入口指令改写：%@\n", patched ? @"已生效（mov w0,#1 替换首指令）" : @"未生效（代码页不可写或开关关闭）"];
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
