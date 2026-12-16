// ZYSwiftMeta.m  (v1.0.8：深度探测 + 宽松 getter 识别 + 反射字段解析兜底)
//
// 实测进展：
//   · TelegramUIFramework 中已命中 `AccountContextImpl : AccountContext` 一致性记录
//     （witness=0x112270370，要求数=47）。
//   · 但 witness 表里按「绝对指针 + ldrb w0,[x0,#imm]; ret」找不到候选，
//     反射 FieldDescriptor 解析也得到 0 个存储属性 → 说明 13.2 的 witness 表布局或 getter 形态、
//     以及类描述符的 Fields 偏移与我假设的不同。
//   · v1.0.8 不再盲猜：同时探测 4 种槽位布局（abs(1+i) / abs(i) / rel(1+i) / rel(i)），
//     放宽 getter 形态（允许经中间寄存器取字段、结果经 mov w0 回传），
//     反射字段描述符在多个偏移上尝试解析，并把 witness 表头、协议描述符、类描述符、
//     字段描述符的原始字节 dump 到自检里，便于下一轮精确修正。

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
#define ZY_MAX_CANDIDATES 96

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
    BOOL strict;
    BOOL relative;
    char layout[16];
    char protocolName[64];
} ZYGetterCandidate;

static BOOL gWitnessLocated = NO;
static BOOL gGetterPatched = NO;
static int gWitnessSlot = -1;
static uint32_t gWitnessFieldOffset = 0;
static uintptr_t gWitnessGetterAddr = 0;
static uint32_t gWitnessGetterOrigWord = 0;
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

static const uint8_t *ZYResolveDirect(const uint8_t *field) {
    return field + ZYMetaReadS32(field);
}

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

static NSString *ZYHexDump(const uint8_t *p, size_t len) {
    if (p == NULL || !ZYAddrReadable(p, len)) {
        return @"(不可读)";
    }
    NSMutableArray<NSString *> *parts = [NSMutableArray array];
    for (size_t i = 0; i < len; i += 4) {
        [parts addObject:[NSString stringWithFormat:@"%08x", ZYMetaReadU32(p + i)]];
    }
    return [parts componentsJoinedByString:@" "];
}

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

static int ZYCountStrings(ZYMetaImage *img, const char *needle) {
    const uint8_t *tmp[1];
    int total = 0;
    for (int s = 0; s < img->segCount; s++) {
        const ZYMetaSegment *seg = &img->segs[s];
        const uint8_t *p = seg->addr;
        const uint8_t *end = seg->addr + seg->size;
        size_t needleLen = strlen(needle) + 1;
        while ((size_t)(end - p) >= needleLen) {
            const uint8_t *hit = ZYMemFind(p, (size_t)(end - p), (const uint8_t *)needle, needleLen);
            if (hit == NULL) {
                break;
            }
            total++;
            p = hit + 1;
            if (total > 999) {
                return total;
            }
        }
    }
    (void)tmp;
    return total;
}

static BOOL ZYNameEquals(const uint8_t *namePtr, const char *literal) {
    if (namePtr == NULL || literal == NULL) {
        return NO;
    }
    size_t n = strlen(literal);
    return memcmp(namePtr, literal, n) == 0 && namePtr[n] == '\0';
}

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

// getter 识别（宽松）：前 8 条指令内出现 ret、无 bl/blr/b、1~2 条内存读取（ldrb/ldr），
// 且结果寄存器落到 w0（直接 Rt=0 或经 `mov w0, wt`）。strict 表示最典型的
// `ldrb w0,[x0,#imm]; ret` 形态；imm 取基址为 x0 的那次读取偏移。
static BOOL ZYLooksLikeGetter(const uint8_t *fn, uint32_t *outImm, BOOL *outStrict) {
    if (fn == NULL || !ZYAddrReadable(fn, 32)) {
        return NO;
    }
    uint32_t insns[8];
    for (int i = 0; i < 8; i++) {
        insns[i] = ZYMetaReadU32(fn + 4 * (size_t)i);
    }
    int retIdx = -1;
    for (int i = 0; i < 8; i++) {
        if (insns[i] == 0xD65F03C0u) {
            retIdx = i;
            break;
        }
    }
    if (retIdx <= 0) {
        return NO;
    }
    int loadCount = 0;
    int firstLoadIdx = -1;
    uint32_t firstRt = 0;
    uint32_t selfImm = 0xFFFFFFFFu;
    uint32_t anyImm = 0xFFFFFFFFu;
    uint32_t lastRt = 0;
    for (int i = 0; i < retIdx; i++) {
        uint32_t insn = insns[i];
        if ((insn & 0xFC000000u) == 0x94000000u || (insn & 0xFC000000u) == 0x14000000u) {
            return NO; // bl / b
        }
        if ((insn & 0xFFFFFC1Fu) == 0xD63F0000u) {
            return NO; // blr
        }
        BOOL isLoad = NO;
        uint32_t rt = insn & 0x1Fu;
        uint32_t imm = (insn >> 10) & 0xFFFu;
        uint32_t rn = (insn >> 5) & 0x1Fu;
        if ((insn & 0xFFC00000u) == 0x39400000u) { // ldrb Wt,[Xn,#uimm]
            isLoad = YES;
        } else if ((insn & 0xFFC00000u) == 0xB9400000u) { // ldr Wt,[Xn,#uimm]
            isLoad = YES;
        } else if ((insn & 0xFFC00000u) == 0xF9400000u) { // ldr Xt,[Xn,#uimm]
            isLoad = YES;
        }
        if (!isLoad) {
            continue;
        }
        loadCount++;
        if (firstLoadIdx < 0) {
            firstLoadIdx = i;
            firstRt = rt;
            anyImm = imm;
        }
        lastRt = rt;
        if (rn == 0 && selfImm == 0xFFFFFFFFu) {
            selfImm = imm;
        }
    }
    if (loadCount == 0 || loadCount > 2 || firstLoadIdx < 0) {
        return NO;
    }
    BOOL toW0 = (lastRt == 0);
    if (!toW0) {
        for (int j = firstLoadIdx + 1; j < retIdx; j++) {
            uint32_t m = insns[j];
            if ((m & 0xFFFFFC1Fu) == 0x2A0003E0u && ((m >> 16) & 0x1Fu) == lastRt) {
                toW0 = YES;
                break;
            }
        }
    }
    if (!toW0 && firstRt == 0) {
        toW0 = YES;
    }
    if (!toW0) {
        return NO;
    }
    BOOL strict = (retIdx == 1) && ((insns[0] & 0xFFC00000u) == 0x39400000u) && (insns[0] & 0x1Fu) == 0
        && (((insns[0] >> 5) & 0x1Fu) == 0);
    if (outImm != NULL) {
        *outImm = (selfImm != 0xFFFFFFFFu) ? selfImm : anyImm;
    }
    if (outStrict != NULL) {
        *outStrict = strict;
    }
    return YES;
}

static void ZYAddCandidate(ZYGetterCandidate *cands, int *count, int maxCand, uintptr_t fn, uint32_t imm, uint32_t slot, BOOL strict, BOOL relative, const char *layout, const char *protoName) {
    if (*count >= maxCand) {
        return;
    }
    for (int i = 0; i < *count; i++) {
        if (cands[i].fn == fn && cands[i].slot == slot) {
            return;
        }
    }
    ZYGetterCandidate *item = &cands[*count];
    memset(item, 0, sizeof(*item));
    item->fn = fn;
    item->imm = imm;
    item->slot = slot;
    item->strict = strict;
    item->relative = relative;
    if (layout != NULL) {
        strlcpy(item->layout, layout, sizeof(item->layout));
    }
    if (protoName != NULL) {
        strlcpy(item->protocolName, protoName, sizeof(item->protocolName));
    }
    (*count)++;
}

// 探测一种槽位布局：stride=8/4，baseIndex=1/0，relative=绝对/相对；统计可读代码数并收集 getter 候选
static void ZYProbeWitnessLayout(const uint8_t *wt, uint32_t reqs, int stride, int baseIndex, BOOL relative,
                                 const char *layoutName, const char *protoName,
                                 ZYGetterCandidate *cands, int *candCount, int maxCand, int *outReadable) {
    if (wt == NULL) {
        if (outReadable != NULL) {
            *outReadable = 0;
        }
        return;
    }
    int readable = 0;
    for (uint32_t i = 0; i < reqs; i++) {
        const uint8_t *entry = wt + (size_t)stride * ((size_t)baseIndex + (size_t)i);
        uintptr_t fn = 0;
        if (relative) {
            if (!ZYAddrReadable(entry, sizeof(int32_t))) {
                continue;
            }
            int32_t rel = ZYMetaReadS32(entry);
            fn = (uintptr_t)(entry + rel);
        } else {
            if (!ZYAddrReadable(entry, sizeof(uint64_t))) {
                continue;
            }
            uintptr_t raw = (uintptr_t)ZYMetaReadU64(entry);
            fn = ZYStripPointer((void *)raw);
        }
        if (!ZYAddrReadable((const uint8_t *)fn, 4)) {
            continue;
        }
        readable++;
        uint32_t imm = 0;
        BOOL strict = NO;
        if (ZYLooksLikeGetter((const uint8_t *)fn, &imm, &strict)) {
            ZYAddCandidate(cands, candCount, maxCand, fn, imm, i, strict, relative, layoutName, protoName);
        }
    }
    if (outReadable != NULL) {
        *outReadable = readable;
    }
}

// 在多个偏移上尝试解析反射 FieldDescriptor，成功返回偏移（-1 表示失败）
static int ZYParseFieldDescriptorAny(const uint8_t *classDesc, NSMutableArray<NSString *> *outNames, NSMutableArray<NSString *> *outTypes, NSString **outFieldHex) {
    static const int offsets[] = {16, 12, 20, 24};
    for (int k = 0; k < 4; k++) {
        int off = offsets[k];
        const uint8_t *fields = ZYResolveDirect(classDesc + off);
        if (fields == NULL || !ZYAddrReadable(fields, 16)) {
            continue;
        }
        if (k == 0 && outFieldHex != NULL) {
            *outFieldHex = ZYHexDump(fields, 64);
        }
        uint32_t kindAndSize = ZYMetaReadU32(fields + 8);
        uint16_t recordSize = (uint16_t)(kindAndSize & 0xFFFFu);
        uint32_t numFields = ZYMetaReadU32(fields + 12);
        if (recordSize < 12 || recordSize > 64 || numFields == 0 || numFields > 1024) {
            continue;
        }
        NSMutableArray<NSString *> *names = [NSMutableArray array];
        NSMutableArray<NSString *> *types = [NSMutableArray array];
        for (uint32_t i = 0; i < numFields; i++) {
            const uint8_t *record = fields + 16 + (size_t)i * recordSize;
            if (!ZYAddrReadable(record, 12)) {
                break;
            }
            NSString *typeName = ZYReadCStringBounded(ZYResolveDirect(record + 4), 128);
            NSString *fieldName = ZYReadCStringBounded(ZYResolveDirect(record + 8), 128);
            if (typeName == nil || fieldName == nil) {
                continue;
            }
            [names addObject:fieldName];
            [types addObject:typeName];
        }
        if (names.count > 0) {
            [outNames addObjectsFromArray:names];
            [outTypes addObjectsFromArray:types];
            return off;
        }
    }
    if (outFieldHex != NULL && *outFieldHex == nil) {
        const uint8_t *fields = ZYResolveDirect(classDesc + 16);
        *outFieldHex = ZYHexDump(fields, 64);
    }
    return -1;
}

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
    int totalIsPremiumStrings = 0;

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
        int isPremiumStrings = ZYCountStrings(&img, "isPremium");
        totalStringHits += stringHits;
        totalTypeDescs += descCount;
        totalIsPremiumStrings += isPremiumStrings;
        if (descCount > 0 && classDesc == NULL) {
            classDesc = descs[0];
        }

        int foundHere = 0;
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

        [reportLines addObject:[NSString stringWithFormat:@"%@：types=%luB proto=%luB 字符串=%d 类描述符=%d 一致性记录=%d isPremium字符串=%d",
                                base, (unsigned long)img.swiftTypesSize, (unsigned long)img.swiftProtoSize,
                                stringHits, descCount, foundHere, isPremiumStrings]];
    }

    [summary appendFormat:@"逐框架扫描（%lu 个镜像，AccountContextImpl 字符串合计=%d，类描述符合计=%d，isPremium 字符串合计=%d）：\n",
     (unsigned long)reportLines.count, totalStringHits, totalTypeDescs, totalIsPremiumStrings];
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
        [confText appendFormat:@"%@%s(reqs=%u wt=0x%lx)", i == 0 ? @"" : @"、",
         conformances[i].protocolName, conformances[i].numRequirements,
         (unsigned long)(uintptr_t)conformances[i].witnessTable];
    }
    [summary appendFormat:@"AccountContextImpl 一致性记录 %d 条：%@\n", conformanceCount, confText];

    // 反射字段
    NSMutableArray<NSString *> *fieldNames = [NSMutableArray array];
    NSMutableArray<NSString *> *fieldTypes = [NSMutableArray array];
    NSString *fieldHex = nil;
    int fieldOffset = ZYParseFieldDescriptorAny(classDesc, fieldNames, fieldTypes, &fieldHex);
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
    [summary appendFormat:@"类描述符 hex(32B)：%@\n", ZYHexDump(classDesc, 32)];
    [summary appendFormat:@"字段描述符(+16) hex(64B)：%@\n", fieldHex ?: @"(无)"];
    [summary appendFormat:@"字段反射：偏移=%@，存储属性 %lu 个（前 %lu 个：%@）\n",
     fieldOffset >= 0 ? [NSString stringWithFormat:@"+%d", fieldOffset] : @"解析失败",
     (unsigned long)fieldNames.count, (unsigned long)nameLimit, [shownNames componentsJoinedByString:@", "]];
    [summary appendFormat:@"Bool 字段（声明顺序）：%@\n", [boolFields componentsJoinedByString:@", "]];

    // 4 种槽位布局探测
    ZYGetterCandidate cands[ZY_MAX_CANDIDATES];
    int candCount = 0;
    int readableAbs1 = 0, readableAbs0 = 0, readableRel1 = 0, readableRel0 = 0;
    const ZYConformanceInfo *primary = &conformances[0];
    for (int i = 0; i < conformanceCount; i++) {
        if (strcmp(conformances[i].protocolName, "AccountContext") == 0) {
            primary = &conformances[i];
            break;
        }
    }
    ZYProbeWitnessLayout(primary->witnessTable, primary->numRequirements, 8, 1, NO, "abs(1+i)", primary->protocolName, cands, &candCount, ZY_MAX_CANDIDATES, &readableAbs1);
    ZYProbeWitnessLayout(primary->witnessTable, primary->numRequirements, 8, 0, NO, "abs(i)", primary->protocolName, cands, &candCount, ZY_MAX_CANDIDATES, &readableAbs0);
    ZYProbeWitnessLayout(primary->witnessTable, primary->numRequirements, 4, 1, YES, "rel(1+i)", primary->protocolName, cands, &candCount, ZY_MAX_CANDIDATES, &readableRel1);
    ZYProbeWitnessLayout(primary->witnessTable, primary->numRequirements, 4, 0, YES, "rel(i)", primary->protocolName, cands, &candCount, ZY_MAX_CANDIDATES, &readableRel0);

    [summary appendFormat:@"布局探测（可读代码数/%u）：abs(1+i)=%d abs(i)=%d rel(1+i)=%d rel(i)=%d\n",
     primary->numRequirements, readableAbs1, readableAbs0, readableRel1, readableRel0];
    [summary appendFormat:@"witness 表头 hex(u32×16)：%@\n", ZYHexDump(primary->witnessTable, 64)];
    [summary appendFormat:@"协议描述符 hex(32B)：%@\n", ZYHexDump(primary->protocolDesc, 32)];

    // 优先严格形态，其次宽松；按字段偏移升序
    for (int i = 0; i < candCount; i++) {
        if (cands[i].strict) {
            for (int j = 0; j < candCount; j++) {
                if (!cands[j].strict && cands[i].fn == cands[j].fn && cands[i].slot == cands[j].slot) {
                    cands[j].strict = YES;
                }
            }
        }
    }
    // 若存在严格候选，则丢弃宽松候选
    int strictCount = 0;
    for (int i = 0; i < candCount; i++) {
        if (cands[i].strict) {
            strictCount++;
        }
    }
    if (strictCount > 0) {
        int kept = 0;
        for (int i = 0; i < candCount; i++) {
            if (cands[i].strict) {
                cands[kept++] = cands[i];
            }
        }
        candCount = kept;
    }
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
        [candTexts addObject:[NSString stringWithFormat:@"imm=0x%x fn=0x%lx slot=%u layout=%s %@→字段=%@",
                              cands[i].imm, (unsigned long)cands[i].fn, cands[i].slot,
                              cands[i].layout, cands[i].strict ? @"[严格] " : @"[宽松] ", mapped]];
    }
    [summary appendFormat:@"Bool getter 候选 %d 个（按字段偏移升序）：%@\n",
     candCount, [candTexts componentsJoinedByString:@"; "]];

    if (candCount == 0) {
        // 逐槽位采样，暴露真实布局与函数形态
        NSMutableArray<NSString *> *slotSamples = [NSMutableArray array];
        uint32_t sampleCount = MIN(primary->numRequirements, (uint32_t)6);
        for (uint32_t i = 0; i < sampleCount; i++) {
            const uint8_t *entry8 = primary->witnessTable + 8 * ((size_t)1 + (size_t)i);
            const uint8_t *entry4 = primary->witnessTable + 4 * ((size_t)1 + (size_t)i);
            NSString *absRaw = ZYAddrReadable(entry8, 8) ? [NSString stringWithFormat:@"0x%016llx", (unsigned long long)ZYMetaReadU64(entry8)] : @"?";
            NSString *relRaw = ZYAddrReadable(entry4, 4) ? [NSString stringWithFormat:@"0x%08x", ZYMetaReadU32(entry4)] : @"?";
            uintptr_t absFn = ZYStripPointer((void *)(uintptr_t)ZYMetaReadU64(entry8));
            NSString *absInsns = ZYAddrReadable((const uint8_t *)absFn, 16) ? ZYHexDump((const uint8_t *)absFn, 16) : @"(不可读)";
            int32_t relVal = ZYMetaReadS32(entry4);
            const uint8_t *relFn = entry4 + relVal;
            NSString *relInsns = ZYAddrReadable(relFn, 16) ? ZYHexDump(relFn, 16) : @"(不可读)";
            [slotSamples addObject:[NSString stringWithFormat:@"slot%u: abs=%@ insns=%@ | rel=%@ insns=%@",
                                    i, absRaw, absInsns, relRaw, relInsns]];
        }
        [summary appendFormat:@"槽位采样：%@\n", [slotSamples componentsJoinedByString:@"; "]];
        [summary appendString:@"未在 witness 表中找到 getter 候选（见上方布局探测与槽位采样）\n"];
        gWitnessSummary = [summary copy];
        ZYLog(@"[witness] 未找到 getter 候选（一致性记录 %d 条）", conformanceCount);
        return NO;
    }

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
    gWitnessLocated = YES;

    [summary appendFormat:@"选定 isPremium getter=0x%lx（%@，layout=%s，slot=%u，字段偏移=0x%x，原指令=0x%08x）\n",
     (unsigned long)chosen.fn, mapNote, chosen.layout, chosen.slot, chosen.imm, gWitnessGetterOrigWord];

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
