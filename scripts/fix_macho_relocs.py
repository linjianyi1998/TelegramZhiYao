#!/usr/bin/env python3
"""重排 Mach-O 64 对象文件里的 ARM64 重定位：把 ARM64_RELOC_ADDEND 挪到其配对的基础重定位之前。

背景：Linux 上的 clang 生成的 Mach-O 对象里，数据重定位的 addend 通过「基础重定位 + ADDEND 重定位」
成对出现，且顺序是「基础在前、ADDEND 在后」。Apple ld64 两种顺序都能接受，但 lld（ld64.lld）
的 parseRelocations 假定 ADDEND 记录紧挨在基础记录**之前**，否则会把 ADDEND 当成独立重定位去校验，
报 "INVALID relocation has width 8 bytes, but must be 0 bytes"。

本脚本只做重定位条目顺序交换，不改任何其它内容。

用法: python3 scripts/fix_macho_relocs.py <obj1.o> [obj2.o ...]
"""

import struct
import sys

MH_MAGIC_64 = 0xFEEDFACF
LC_SEGMENT_64 = 0x19
ARM64_RELOC_ADDEND = 9


def fix_object(path: str) -> int:
    with open(path, "rb") as f:
        data = bytearray(f.read())
    magic = struct.unpack_from("<I", data, 0)[0]
    if magic != MH_MAGIC_64:
        print(f"[fix] {path}: 非 Mach-O 64，跳过")
        return 0
    ncmds = struct.unpack_from("<I", data, 16)[0]
    off = 32
    total_swaps = 0
    for _ in range(ncmds):
        cmd, cmdsize = struct.unpack_from("<II", data, off)
        if cmd == LC_SEGMENT_64:
            nsects = struct.unpack_from("<I", data, off + 64)[0]
            sec_off = off + 72
            for _s in range(nsects):
                reloff, nreloc = struct.unpack_from("<II", data, sec_off + 56)
                if nreloc and reloff:
                    ents = []
                    for i in range(nreloc):
                        ents.append(struct.unpack_from("<iI", data, reloff + 8 * i))
                    arr = ents[:]
                    i = 0
                    while i < len(arr) - 1:
                        a_addr, a_info = arr[i]
                        b_addr, b_info = arr[i + 1]
                        a_type = (a_info >> 28) & 0xF
                        b_type = (b_info >> 28) & 0xF
                        if b_type == ARM64_RELOC_ADDEND and a_type != ARM64_RELOC_ADDEND and a_addr == b_addr:
                            arr[i], arr[i + 1] = arr[i + 1], arr[i]
                            total_swaps += 1
                            i += 2
                            continue
                        i += 1
                    if arr != ents:
                        for i, (addr, info) in enumerate(arr):
                            struct.pack_into("<iI", data, reloff + 8 * i, addr, info)
                sec_off += 80
        if cmdsize == 0:
            break
        off += cmdsize
    if total_swaps:
        with open(path, "wb") as f:
            f.write(data)
    print(f"[fix] {path}: 交换 {total_swaps} 对 ADDEND 重定位")
    return total_swaps


def main(argv):
    if len(argv) < 2:
        print(__doc__)
        return 2
    total = 0
    for p in argv[1:]:
        try:
            total += fix_object(p)
        except Exception as exc:  # noqa: BLE001
            print(f"[fix] {p}: 处理失败 {exc}")
            return 1
    print(f"[fix] 完成，共交换 {total} 对")
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv))
