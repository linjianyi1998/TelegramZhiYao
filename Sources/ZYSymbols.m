// ZYSymbols.m
// 1) 解析主程序 Mach-O 导出表（LC_DYLD_INFO_ONLY / LC_DYLD_EXPORTS_TRIE），按子串定位 Swift 符号；
// 2) 函数 Hook：优先 dlsym("MSHookFunction")（越狱环境的 ElleKit / Substrate），
//    否则使用内置 arm64/arm64e 内联 Hook（改写入口 4 条指令为 ldr x16,#8; br x16; .quad target）。
//
// 内置内联 Hook 只在序言前 4 条指令均为非 PC 相对指令时才会安装，否则安全跳过并写日志。

#import "ZYSymbols.h"
#import "ZYLog.h"
#import <mach-o/loader.h>
#import <mach-o/dyld.h>
#import <mach/mach.h>
#import <dlfcn.h>
#import <string.h>
#import <strings.h>
#import <stdlib.h>
#import <sys/mman.h>
#import <unistd.h>
#import <libkern/OSCacheControl.h>

#if defined(__arm64e__) && __has_builtin(__builtin_ptrauth_sign_unauthenticated)
#import <ptrauth.h>
#define ZY_HAS_PTRAUTH 1
#endif

#pragma mark - Pointer helpers

uintptr_t ZYStripPointer(const void *ptr) {
#ifdef ZY_HAS_PTRAUTH
    return (uintptr_t)ptrauth_strip((void *)ptr, ptrauth_key_asia);
#else
    return (uintptr_t)ptr;
#endif
}

uintptr_t ZYSignCodePointer(void *fn) {
#ifdef ZY_HAS_PTRAUTH
    return (uintptr_t)ptrauth_sign_unauthenticated(fn, ptrauth_key_asia, 0);
#else
    return (uintptr_t)fn;
#endif
}

static uint64_t ZYSignBranchPointer(void *ptr) {
#ifdef ZY_HAS_PTRAUTH
    return (uint64_t)ptrauth_sign_unauthenticated(ptr, ptrauth_key_asia, 0);
#else
    return (uint64_t)(uintptr_t)ptr;
#endif
}

#pragma mark - Main image helpers

static uintptr_t ZYTextSizeOfHeader(const struct mach_header_64 *mh) {
    if (mh == NULL || mh->magic != MH_MAGIC_64) {
        return 0;
    }
    const struct load_command *lc = (const struct load_command *)((const uint8_t *)mh + sizeof(struct mach_header_64));
    for (uint32_t i = 0; i < mh->ncmds; i++) {
        if (lc->cmd == LC_SEGMENT_64) {
            const struct segment_command_64 *seg = (const struct segment_command_64 *)lc;
            if (strcmp(seg->segname, "__TEXT") == 0) {
                return (uintptr_t)seg->vmsize;
            }
        }
        if (lc->cmdsize == 0) {
            break;
        }
        lc = (const struct load_command *)((const uint8_t *)lc + lc->cmdsize);
    }
    return 0;
}

static BOOL ZYPathIsDylib(const char *path) {
    if (path == NULL) {
        return YES;
    }
    size_t len = strlen(path);
    return len >= 6 && strcasecmp(path + len - 6, ".dylib") == 0;
}

static const struct mach_header_64 *gResolvedMainHeader = NULL;
static char gResolvedMainPath[1024] = {0};
static int gResolvedMainIndex = -1;
static BOOL gMainResolved = NO;

const struct mach_header_64 *ZYMainImageHeader(void) {
    if (gMainResolved) {
        return gResolvedMainHeader;
    }
    gMainResolved = YES;

    // 关键原则：不信任 index 0，也不盲信 _NSGetExecutablePath（可能存在启动壳 stub）。
    // 在所有 .app/ 内、非 Frameworks、非 .dylib 的镜像里，取 __TEXT 最大者 —— 真实 Telegram 主程序
    // 的 __TEXT 是几十 MB 级别，而启动壳/插件 dylib 只有几十~几百 KB。
    uint32_t count = _dyld_image_count();
    int bestIdx = -1;
    uintptr_t bestSize = 0;

    for (uint32_t i = 0; i < count; i++) {
        const char *name = _dyld_get_image_name(i);
        const struct mach_header *h = _dyld_get_image_header(i);
        if (name == NULL || h == NULL || h->magic != MH_MAGIC_64) {
            continue;
        }
        if (ZYPathIsDylib(name)) {
            continue;
        }
        if (strstr(name, ".app/") == NULL || strstr(name, "/Frameworks/") != NULL) {
            continue;
        }
        uintptr_t textSize = ZYTextSizeOfHeader((const struct mach_header_64 *)h);
        if (textSize > bestSize) {
            bestSize = textSize;
            bestIdx = (int)i;
        }
    }

    // 兜底 1：任意非 dylib 镜像里 __TEXT 最大者
    if (bestIdx < 0) {
        for (uint32_t i = 0; i < count; i++) {
            const char *name = _dyld_get_image_name(i);
            const struct mach_header *h = _dyld_get_image_header(i);
            if (name == NULL || h == NULL || h->magic != MH_MAGIC_64 || ZYPathIsDylib(name)) {
                continue;
            }
            uintptr_t textSize = ZYTextSizeOfHeader((const struct mach_header_64 *)h);
            if (textSize > bestSize) {
                bestSize = textSize;
                bestIdx = (int)i;
            }
        }
    }

    // 兜底 2：index 0
    if (bestIdx < 0) {
        const struct mach_header *h = _dyld_get_image_header(0);
        if (h != NULL && h->magic == MH_MAGIC_64) {
            bestIdx = 0;
        }
    }

    if (bestIdx >= 0) {
        gResolvedMainHeader = (const struct mach_header_64 *)_dyld_get_image_header((uint32_t)bestIdx);
        gResolvedMainIndex = bestIdx;
        const char *p = _dyld_get_image_name((uint32_t)bestIdx);
        if (p != NULL) {
            strlcpy(gResolvedMainPath, p, sizeof(gResolvedMainPath));
        }
    }
    return gResolvedMainHeader;
}

const char *ZYMainImagePathCString(void) {
    ZYMainImageHeader();
    return gResolvedMainPath;
}

int ZYMainImageIndex(void) {
    ZYMainImageHeader();
    return gResolvedMainIndex;
}

NSString *ZYImagesSummary(void) {
    NSMutableArray<NSString *> *items = [NSMutableArray array];
    uint32_t count = _dyld_image_count();
    for (uint32_t i = 0; i < count && items.count < 14; i++) {
        const char *name = _dyld_get_image_name(i);
        const struct mach_header *h = _dyld_get_image_header(i);
        if (name == NULL || h == NULL || h->magic != MH_MAGIC_64) {
            continue;
        }
        BOOL interesting = (strstr(name, ".app/") != NULL) || (strstr(name, "Telegram") != NULL);
        if (!interesting) {
            continue;
        }
        uintptr_t textSize = ZYTextSizeOfHeader((const struct mach_header_64 *)h);
        NSString *nsName = [NSString stringWithUTF8String:name];
        NSString *base = [nsName lastPathComponent];
        [items addObject:[NSString stringWithFormat:@"#%u %@ __TEXT=0x%lx", i, base, (unsigned long)textSize]];
    }
    return items.count > 0 ? [items componentsJoinedByString:@" | "] : @"（无 .app/ 或 Telegram 相关镜像）";
}

static const struct mach_header_64 *ZYMainHeader(void) {
    return ZYMainImageHeader();
}

static uintptr_t ZYMainTextSize(void) {
    const struct mach_header_64 *mh = ZYMainHeader();
    if (mh == NULL) {
        return 0;
    }
    const struct load_command *lc = (const struct load_command *)((const uint8_t *)mh + sizeof(struct mach_header_64));
    for (uint32_t i = 0; i < mh->ncmds; i++) {
        if (lc->cmd == LC_SEGMENT_64) {
            const struct segment_command_64 *seg = (const struct segment_command_64 *)lc;
            if (strcmp(seg->segname, "__TEXT") == 0) {
                return (uintptr_t)seg->vmsize;
            }
        }
        if (lc->cmdsize == 0) {
            break;
        }
        lc = (const struct load_command *)((const uint8_t *)lc + lc->cmdsize);
    }
    return 0;
}

#pragma mark - Export trie

static BOOL ZYReadULEB128(const uint8_t **pp, const uint8_t *end, uint64_t *out) {
    uint64_t result = 0;
    int shift = 0;
    const uint8_t *p = *pp;
    while (p < end) {
        uint8_t byte = *p++;
        result |= (uint64_t)(byte & 0x7fu) << shift;
        if ((byte & 0x80u) == 0) {
            *pp = p;
            *out = result;
            return YES;
        }
        shift += 7;
        if (shift >= 64) {
            return NO;
        }
    }
    return NO;
}

static BOOL ZYNameMatchesC(const char *name, NSArray<NSString *> *filters) {
    if (name == NULL) {
        return NO;
    }
    if (filters.count == 0) {
        return YES;
    }
    for (NSString *filter in filters) {
        const char *needle = filter.UTF8String;
        if (needle == NULL || needle[0] == '\0' || strstr(name, needle) == NULL) {
            return NO;
        }
    }
    return YES;
}

// 导出表节点格式（ld64/lld 一致）：
//   uleb128 terminalSize（无符号信息时为 0）
//   [terminal data: uleb flags (+ uleb address / reexport 数据)]
//   uint8  childCount
//   重复 childCount 次：edge 字符串（\0 结尾） + uleb128 子节点偏移（相对 trie 起点）
// 注意：子节点不在父节点内联，而是用相对 trie 起点的 ULEB 偏移指向。
static void ZYWalkTrie(const uint8_t *trieStart,
                       const uint8_t *trieEnd,
                       uint64_t nodeOffset,
                       char *prefix,
                       size_t prefixLen,
                       size_t prefixCap,
                       NSArray<NSString *> *filters,
                       uintptr_t base,
                       uintptr_t textLow,
                       uintptr_t textHigh,
                       NSMutableArray<NSDictionary *> *out,
                       NSUInteger *terminalCounter,
                       NSUInteger maxCount,
                       int depth) {
    if (depth > 1024) {
        return;
    }
    if (out != nil && maxCount > 0 && out.count >= maxCount) {
        return;
    }
    uint64_t trieSize = (uint64_t)(trieEnd - trieStart);
    if (nodeOffset >= trieSize) {
        return;
    }

    const uint8_t *p = trieStart + (size_t)nodeOffset;
    uint64_t terminalSize = 0;
    if (!ZYReadULEB128(&p, trieEnd, &terminalSize)) {
        return;
    }
    const uint8_t *termEnd = p + (size_t)terminalSize;
    if (termEnd > trieEnd || termEnd < p) {
        return;
    }

    if (terminalSize > 0) {
        const uint8_t *q = p;
        uint64_t flags = 0;
        if (ZYReadULEB128(&q, termEnd, &flags)) {
            if (terminalCounter != NULL) {
                *terminalCounter += 1;
            }
            uint64_t kind = flags & 0x3u; // 0 = regular, 1 = thread-local, 2 = absolute
            BOOL reexport = (flags & 0x08u) != 0;
            if (out != nil && !reexport && (kind == 0 || kind == 2)) {
                uint64_t offset = 0;
                if (ZYReadULEB128(&q, termEnd, &offset)) {
                    uintptr_t addr = (kind == 2) ? (uintptr_t)offset : (base + (uintptr_t)offset);
                    BOOL inRange = (kind == 2) || (addr >= textLow && addr < textHigh);
                    if (inRange && prefix[0] != '\0' && ZYNameMatchesC(prefix, filters)) {
                        NSString *name = [NSString stringWithUTF8String:prefix];
                        if (name != nil) {
                            [out addObject:@{@"name": name, @"addr": @(addr)}];
                        }
                    }
                }
            }
        }
    }

    const uint8_t *cursor = termEnd;
    if (cursor >= trieEnd) {
        return;
    }
    uint8_t childCount = *cursor++;
    for (uint8_t i = 0; i < childCount; i++) {
        if (out != nil && maxCount > 0 && out.count >= maxCount) {
            return;
        }
        if (cursor >= trieEnd) {
            return;
        }
        size_t edgeLen = strnlen((const char *)cursor, (size_t)(trieEnd - cursor));
        if (cursor + edgeLen >= trieEnd) {
            return;
        }
        const uint8_t *edge = cursor;
        cursor += edgeLen + 1;
        uint64_t childOffset = 0;
        if (!ZYReadULEB128(&cursor, trieEnd, &childOffset)) {
            return;
        }
        if (prefixLen + edgeLen >= prefixCap) {
            continue;
        }
        memcpy(prefix + prefixLen, edge, edgeLen);
        prefix[prefixLen + edgeLen] = '\0';
        ZYWalkTrie(trieStart, trieEnd, childOffset, prefix, prefixLen + edgeLen, prefixCap,
                   filters, base, textLow, textHigh, out, terminalCounter, maxCount, depth + 1);
        prefix[prefixLen] = '\0';
    }
}

static NSArray<NSDictionary *> *ZYScanExportsInternal(NSArray<NSString *> *requiredSubstrings,
                                                      NSUInteger maxCount,
                                                      NSUInteger *terminalCounter) {
    NSMutableArray<NSDictionary *> *result = [NSMutableArray array];
    const struct mach_header_64 *mh = ZYMainHeader();
    if (mh == NULL || mh->magic != MH_MAGIC_64) {
        ZYLog(@"[符号] 主程序 Mach-O 头无效");
        return result;
    }

    uint32_t exportOff = 0;
    uint32_t exportSize = 0;
    const struct load_command *lc = (const struct load_command *)((const uint8_t *)mh + sizeof(struct mach_header_64));
    for (uint32_t i = 0; i < mh->ncmds; i++) {
        if (lc->cmd == LC_DYLD_INFO_ONLY || lc->cmd == LC_DYLD_INFO) {
            const struct dyld_info_command *info = (const struct dyld_info_command *)lc;
            if (info->export_size > 0) {
                exportOff = info->export_off;
                exportSize = info->export_size;
            }
        } else if (lc->cmd == LC_DYLD_EXPORTS_TRIE) {
            const struct linkedit_data_command *linkedit = (const struct linkedit_data_command *)lc;
            if (linkedit->datasize > 0) {
                exportOff = linkedit->dataoff;
                exportSize = linkedit->datasize;
            }
        }
        if (lc->cmdsize == 0) {
            break;
        }
        lc = (const struct load_command *)((const uint8_t *)lc + lc->cmdsize);
    }

    if (exportOff == 0 || exportSize < 8) {
        ZYLog(@"[符号] 主程序没有导出表 (export_off=0)");
        return result;
    }

    const uint8_t *trieStart = (const uint8_t *)mh + exportOff;
    const uint8_t *trieEnd = trieStart + exportSize;
    uintptr_t base = (uintptr_t)mh;
    uintptr_t textSize = ZYMainTextSize();
    if (textSize == 0) {
        textSize = (uintptr_t)exportSize + 0x1000000; // 兜底范围
    }

    char *prefix = (char *)calloc(1, 2048);
    if (prefix == NULL) {
        return result;
    }
    @try {
        ZYWalkTrie(trieStart, trieEnd, 0, prefix, 0, 2048, requiredSubstrings,
                   base, base, base + textSize, result, terminalCounter, maxCount, 0);
    } @catch (__unused NSException *exception) {
        ZYLog(@"[符号] 导出表解析异常");
    }
    free(prefix);
    return result;
}

NSArray<NSDictionary *> *ZYScanExports(NSArray<NSString *> *requiredSubstrings, NSUInteger maxCount) {
    return ZYScanExportsInternal(requiredSubstrings, maxCount, NULL);
}

NSUInteger ZYExportSymbolCount(void) {
    NSUInteger counter = 0;
    // 用不可能命中的过滤串：只统计 terminal 数量，不收集结果
    ZYScanExportsInternal(@[@"\x01__zy_never_match__"], 0, &counter);
    return counter;
}

void *ZYFindExport(NSString *exactName) {
    if (exactName.length == 0) {
        return NULL;
    }
    void *symbol = dlsym(RTLD_DEFAULT, exactName.UTF8String);
    if (symbol != NULL) {
        return symbol;
    }
    if ([exactName hasPrefix:@"$s"] || [exactName hasPrefix:@"_$s"]) {
        // 从导出表兜底查找
        NSArray<NSDictionary *> *found = ZYScanExports(@[exactName], 1);
        if (found.count > 0) {
            NSDictionary *item = found.firstObject;
            if ([item[@"name"] isEqualToString:exactName]) {
                return (void *)[item[@"addr"] unsignedLongLongValue];
            }
        }
    }
    return NULL;
}

#pragma mark - Probes

BOOL ZYProbeExecAlloc(void) {
    void *mem = mmap(NULL, 4096, PROT_READ | PROT_WRITE | PROT_EXEC, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
    if (mem == MAP_FAILED) {
        return NO;
    }
    munmap(mem, 4096);
    return YES;
}

int ZYProbeCodePageWritable(void) {
    const struct mach_header_64 *mh = ZYMainHeader();
    if (mh == NULL) {
        return (int)KERN_FAILURE;
    }
    size_t pageSize = (size_t)sysconf(_SC_PAGESIZE);
    if (pageSize == 0) {
        pageSize = 16384;
    }
    kern_return_t kr = vm_protect(mach_task_self(), (vm_address_t)mh, (vm_size_t)pageSize, FALSE,
                                  VM_PROT_READ | VM_PROT_WRITE | VM_PROT_COPY);
    if (kr == KERN_SUCCESS) {
        // 立即恢复为只读可执行，不写入任何内容
        vm_protect(mach_task_self(), (vm_address_t)mh, (vm_size_t)pageSize, FALSE,
                   VM_PROT_READ | VM_PROT_EXECUTE);
    }
    return (int)kr;
}

#pragma mark - Hook engine

typedef void (*ZYMSHookFunctionRef)(void *symbol, void *replace, void **result);

static ZYMSHookFunctionRef gMSHookFunction = NULL;
static BOOL gMSHookChecked = NO;
static NSString *gHookEngineName = nil;

BOOL ZYMSHookAvailable(void) {
    if (!gMSHookChecked) {
        gMSHookChecked = YES;
        gMSHookFunction = (ZYMSHookFunctionRef)dlsym(RTLD_DEFAULT, "MSHookFunction");
    }
    return gMSHookFunction != NULL;
}

NSString *ZYHookEngineName(void) {
    return gHookEngineName;
}

static BOOL ZYInstructionIsPCRelative(uint32_t insn) {
    if ((insn & 0xFC000000u) == 0x14000000u) return YES; // B
    if ((insn & 0xFC000000u) == 0x94000000u) return YES; // BL
    if ((insn & 0xFF000010u) == 0x54000000u) return YES; // B.cond
    if ((insn & 0x7E000000u) == 0x34000000u) return YES; // CBZ / CBNZ
    if ((insn & 0x7E000000u) == 0x36000000u) return YES; // TBZ / TBNZ
    if ((insn & 0x9F000000u) == 0x10000000u) return YES; // ADR / ADRP
    if ((insn & 0x3B000000u) == 0x18000000u) return YES; // LDR (literal)
    if ((insn & 0xFE000000u) == 0xD6000000u) return YES; // BR / BLR / RET / ERET
    return NO;
}

static void *ZYAllocExecutable(size_t size) {
    size_t pageSize = (size_t)sysconf(_SC_PAGESIZE);
    if (pageSize == 0) {
        pageSize = 16384;
    }
    size = (size + pageSize - 1) & ~(pageSize - 1);
    void *mem = mmap(NULL, size, PROT_READ | PROT_WRITE | PROT_EXEC, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
    if (mem == MAP_FAILED) {
        return NULL;
    }
    return mem;
}

static BOOL ZYMakeWritable(void *address, size_t length) {
    size_t pageSize = (size_t)sysconf(_SC_PAGESIZE);
    if (pageSize == 0) {
        pageSize = 16384;
    }
    uintptr_t start = (uintptr_t)address & ~(uintptr_t)(pageSize - 1);
    uintptr_t end = ((uintptr_t)address + length + pageSize - 1) & ~(uintptr_t)(pageSize - 1);
    vm_size_t size = (vm_size_t)(end - start);

    kern_return_t kr = vm_protect(mach_task_self(), (vm_address_t)start, size, FALSE,
                                  VM_PROT_READ | VM_PROT_WRITE | VM_PROT_COPY);
    if (kr == KERN_SUCCESS) {
        return YES;
    }
    kr = vm_protect(mach_task_self(), (vm_address_t)start, size, FALSE,
                    VM_PROT_READ | VM_PROT_WRITE | VM_PROT_EXECUTE);
    if (kr == KERN_SUCCESS) {
        return YES;
    }
    ZYLog(@"[hook] vm_protect 失败 (kr=%d) @ %p，无法写入代码页（非越狱环境属正常现象）", kr, address);
    return NO;
}

static void ZYRestoreExecutable(void *address, size_t length) {
    size_t pageSize = (size_t)sysconf(_SC_PAGESIZE);
    if (pageSize == 0) {
        pageSize = 16384;
    }
    uintptr_t start = (uintptr_t)address & ~(uintptr_t)(pageSize - 1);
    uintptr_t end = ((uintptr_t)address + length + pageSize - 1) & ~(uintptr_t)(pageSize - 1);
    vm_protect(mach_task_self(), (vm_address_t)start, (vm_size_t)(end - start), FALSE,
               VM_PROT_READ | VM_PROT_EXECUTE);
    sys_icache_invalidate((void *)start, (size_t)(end - start));
}

// 内置内联 Hook：入口前 4 条指令搬移到跳板，然后改写为 ldr x16,#8; br x16; .quad target
static BOOL ZYBuiltinHook(void *targetAddr, void *replacement, void **originalOut) {
    uint32_t *target = (uint32_t *)targetAddr;
    uint32_t saved[4];
    for (int i = 0; i < 4; i++) {
        saved[i] = target[i];
        if (ZYInstructionIsPCRelative(saved[i])) {
            ZYLog(@"[hook] 跳过 %p：函数入口含 PC 相对指令 (0x%08x)，内置 Hook 仅支持简单序言", targetAddr, saved[i]);
            return NO;
        }
    }
    // 全 0 / 明显非法指令（未映射内存）保护
    if (saved[0] == 0 || saved[0] == 0xFFFFFFFFu) {
        ZYLog(@"[hook] 跳过 %p：入口指令异常 (0x%08x)", targetAddr, saved[0]);
        return NO;
    }

    uint32_t *trampoline = (uint32_t *)ZYAllocExecutable(64);
    if (trampoline == NULL) {
        ZYLog(@"[hook] 分配可执行跳板失败（mmap RWX 被拒）");
        return NO;
    }
    for (int i = 0; i < 4; i++) {
        trampoline[i] = saved[i];
    }
    trampoline[4] = 0x58000050u; // ldr x16, #8
    trampoline[5] = 0xD61F0200u; // br  x16
    uint64_t backLiteral = ZYSignBranchPointer((uint8_t *)targetAddr + 16);
    memcpy(&trampoline[6], &backLiteral, sizeof(backLiteral));

    uint32_t patch[4];
    patch[0] = 0x58000050u; // ldr x16, #8
    patch[1] = 0xD61F0200u; // br  x16
    uint64_t targetLiteral = ZYSignBranchPointer(replacement);
    memcpy(&patch[2], &targetLiteral, sizeof(targetLiteral));

    if (!ZYMakeWritable(targetAddr, 16)) {
        munmap(trampoline, 4096);
        return NO;
    }
    memcpy(target, patch, 16);
    ZYRestoreExecutable(targetAddr, 16);
    sys_icache_invalidate(trampoline, 64);

    if (originalOut != NULL) {
        *originalOut = trampoline;
    }
    gHookEngineName = @"内置 arm64 内联 Hook";
    return YES;
}

BOOL ZYWriteCodeWord(void *addr, uint32_t word) {
    if (addr == NULL) {
        return NO;
    }
    if (!ZYMakeWritable(addr, sizeof(uint32_t))) {
        return NO;
    }
    memcpy(addr, &word, sizeof(word));
    ZYRestoreExecutable(addr, sizeof(uint32_t));
    return YES;
}

BOOL ZYHookFunction(void *target, void *replacement, void **originalOut) {
    if (target == NULL || replacement == NULL) {
        return NO;
    }
    target = (void *)ZYStripPointer(target);

    if (ZYMSHookAvailable()) {
        void *orig = NULL;
        gMSHookFunction(target, replacement, &orig);
        if (orig != NULL) {
            if (originalOut != NULL) {
                *originalOut = orig;
            }
            gHookEngineName = @"ElleKit/Substrate MSHookFunction";
            return YES;
        }
        ZYLog(@"[hook] MSHookFunction 返回空跳板，改用内置引擎");
    }
    return ZYBuiltinHook(target, replacement, originalOut);
}
