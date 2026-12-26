#!/usr/bin/env python3
"""Patch embedder_support::GetUserAgentMetadata() in Chrome for Linux x86-64.

Updates the inline fallback metadata so navigator.userAgentData and Sec-CH-UA-*
headers report platform "Chrome OS" and platformVersion "14541.0.0" even when
--user-agent is set.

Patch stages:
- Patch 1: replaces the inline "Linux" SSO store with "Chrome OS".
- Patch 2: overwrites the 6-byte je (je_va) into kUACHOverrideBlank with NOPs,
  disabling the blank-override path and freeing its body as a dead code cave.
- Patch 3: redirects the platform_version return-move block to a trampoline in
  that freed dead code cave to write "14541.0.0", then jumps back.
"""

from __future__ import annotations

import argparse
import bisect
from dataclasses import dataclass
import errno
import io
import mmap
import os
import stat
import struct
import sys
import tempfile
from typing import Dict, List, Optional, Sequence, Set, Tuple

# NUL-terminated base::Feature name in .rodata anchoring kUACHOverrideBlank.
ANCHOR_STR = b"UACHOverrideBlank\x00"
# 9-byte platform and platformVersion values written via libc++ SSO stores
# (8-byte qword + 2-byte word including NUL). Keep VERSION_BYTES unadorned;
# .scripts/update-chrome.sh parses this exact line.
PLATFORM_BYTES = b"Chrome OS"
VERSION_BYTES = b"14541.0.0"
# libc++ 24-byte short-string length byte (bit 7 = 0 for inline SSO).
SSO_LEN_OFFSET = 0x17
# blink::UserAgentMetadata::platform_version offsets in output and source
# structs during the return-move block.
OUT_PV_OFFSET = 0x60
SRC_PV_OFFSET = 0x30

ELF_MAGIC = b"\x7fELF"
ELFCLASS64 = 2
ELFDATA2LSB = 1
ET_EXEC = 2
ET_DYN = 3
EM_X86_64 = 62

SHT_RELA = 4
SHT_STRTAB = 3
SHT_NOBITS = 8
SHT_RELR = 19
SHF_ALLOC = 0x2
R_X86_64_RELATIVE = 8

MAX_FUNC_BACK = 0x4000
MAX_FUNC_FWD = 0x4000
# Minimum bytes in the freed kUACHOverrideBlank cave for Patch 3's trampoline
# (8-insn body plus trailing 5-byte jmp rel32).
MIN_DEAD_BLOCK = 46

# Register indices used in decoders/emitters:
RAX, RSP, RBP, RSI, RDI = 0, 4, 5, 6, 7


class PatchError(Exception):
    """Raised when the binary cannot be parsed or patched safely."""


@dataclass(frozen=True)
class Section:
    name: str
    sh_type: int
    sh_flags: int
    sh_addr: int
    sh_offset: int
    sh_size: int
    sh_entsize: int

    @property
    def end_addr(self) -> int:
        return self.sh_addr + self.sh_size

    @property
    def end_offset(self) -> int:
        return self.sh_offset + self.sh_size


@dataclass(frozen=True)
class Elf64:
    file_size: int
    sections: List[Section]
    rodata: Section
    text: Section
    alloc_sections: List[Section]

    def vaddr_to_offset(self, va: int, size: int = 1) -> Optional[int]:
        if size < 0:
            return None
        for sec in self.alloc_sections:
            if sec.sh_addr <= va and va + size <= sec.end_addr:
                return sec.sh_offset + (va - sec.sh_addr)
        return None


@dataclass(frozen=True)
class Insn:
    va: int
    size: int
    opcode: int
    twobyte: bool
    rex: int
    has_66: bool
    has_67: bool
    has_f2_f3: bool
    has_seg: bool
    has_lock: bool
    modrm: Optional[int]
    sib: Optional[int]
    disp: int
    imm: int
    target: Optional[int]
    is_cond_jcc: bool
    is_uncond_jmp: bool
    is_call: bool


def _parse_elf_header(
    buf: mmap.mmap, file_size: int
) -> Tuple[int, int, int, int]:
    """Validate ELF64 x86-64 header and return section table metadata."""
    if file_size < 64:
        raise PatchError("File is too small to be an ELF64 binary.")

    (
        e_ident,
        e_type,
        e_machine,
        e_version,
        _e_entry,
        _e_phoff,
        e_shoff,
        _e_flags,
        e_ehsize,
        _e_phentsize,
        _e_phnum,
        e_shentsize,
        e_shnum,
        e_shstrndx,
    ) = struct.unpack_from("<16sHHIQQQIHHHHHH", buf, 0)

    if e_ident[:4] != ELF_MAGIC:
        raise PatchError("Not an ELF binary (bad magic).")
    if e_ident[4] != ELFCLASS64:
        raise PatchError(f"Unsupported ELF class {e_ident[4]} (need ELF64).")
    if e_ident[5] != ELFDATA2LSB:
        raise PatchError("Unsupported ELF endianness (need little-endian).")
    if e_version != 1:
        raise PatchError(f"Unsupported ELF version {e_version}.")
    if e_type not in (ET_EXEC, ET_DYN):
        raise PatchError(f"Unsupported ELF type {e_type} (need EXEC or DYN).")
    if e_machine != EM_X86_64:
        raise PatchError(
            f"Unsupported ELF machine {e_machine} (need EM_X86_64)."
        )
    if e_ehsize < 64:
        raise PatchError(f"Invalid ELF header size {e_ehsize}.")
    if e_shentsize < 64:
        raise PatchError(f"Invalid section header entry size {e_shentsize}.")
    if e_shnum == 0 or e_shoff == 0:
        raise PatchError("ELF binary has no section headers.")
    if e_shoff + e_shnum * e_shentsize > file_size:
        raise PatchError("Section header table extends past end of file.")
    if e_shstrndx >= e_shnum:
        raise PatchError("Section name string table index out of range.")
    return e_shoff, e_shentsize, e_shnum, e_shstrndx


def _parse_raw_section_headers(
    buf: mmap.mmap,
    file_size: int,
    e_shoff: int,
    e_shentsize: int,
    e_shnum: int,
) -> List[Tuple[int, int, int, int, int, int, int]]:
    """Unpack and bounds-check raw ELF64 section header entries."""
    raw_secs: List[Tuple[int, int, int, int, int, int, int]] = []
    for i in range(e_shnum):
        off = e_shoff + i * e_shentsize
        (
            sh_name,
            sh_type,
            sh_flags,
            sh_addr,
            sh_offset,
            sh_size,
            _sh_link,
            _sh_info,
            _sh_addralign,
            sh_entsize,
        ) = struct.unpack_from("<IIQQQQIIQQ", buf, off)
        if sh_type != SHT_NOBITS and sh_offset + sh_size > file_size:
            raise PatchError(f"Section {i} extends past end of file.")
        if (sh_flags & SHF_ALLOC) and sh_addr + sh_size > (1 << 64):
            raise PatchError(f"Section {i} virtual address range overflows.")
        raw_secs.append(
            (sh_name, sh_type, sh_flags, sh_addr, sh_offset, sh_size,
             sh_entsize)
        )
    return raw_secs


def _resolve_section_names(
    buf: mmap.mmap,
    raw_secs: Sequence[Tuple[int, int, int, int, int, int, int]],
    e_shstrndx: int,
) -> List[Section]:
    """Validate .shstrtab and resolve raw section headers into Sections."""
    str_meta = raw_secs[e_shstrndx]
    if str_meta[1] != SHT_STRTAB:
        raise PatchError(".shstrtab section does not have SHT_STRTAB type.")
    str_off = str_meta[4]
    str_end = str_off + str_meta[5]

    sections: List[Section] = []
    for sh_name, sh_type, sh_flags, sh_addr, sh_off, sh_sz, sh_ent in raw_secs:
        name_pos = str_off + sh_name
        if name_pos < str_off or name_pos >= str_end:
            raise PatchError("Section name offset out of .shstrtab bounds.")
        nul = _find_byte(buf, 0, name_pos, str_end)
        if nul == -1:
            raise PatchError("Unterminated section name in .shstrtab.")
        name = bytes(buf[name_pos:nul]).decode("utf-8", errors="replace")
        sections.append(Section(name, sh_type, sh_flags, sh_addr, sh_off,
                                sh_sz, sh_ent))
    return sections


def _parse_section_headers(
    buf: mmap.mmap,
    file_size: int,
    e_shoff: int,
    e_shentsize: int,
    e_shnum: int,
    e_shstrndx: int,
) -> List[Section]:
    """Decode and bounds-check all ELF64 section headers."""
    raw_secs = _parse_raw_section_headers(
        buf, file_size, e_shoff, e_shentsize, e_shnum
    )
    return _resolve_section_names(buf, raw_secs, e_shstrndx)


def parse_elf64(buf: mmap.mmap) -> Elf64:
    """Parse and bounds-check an ELF64 little-endian x86-64 binary."""
    file_size = len(buf)
    e_shoff, e_shentsize, e_shnum, e_shstrndx = _parse_elf_header(
        buf, file_size
    )
    sections = _parse_section_headers(
        buf, file_size, e_shoff, e_shentsize, e_shnum, e_shstrndx
    )
    rodata = _require_section(sections, ".rodata")
    text = _require_section(sections, ".text")
    alloc_sections = [
        s
        for s in sections
        if (
            (s.sh_flags & SHF_ALLOC)
            and s.sh_type != SHT_NOBITS
            and s.sh_size > 0
        )
    ]
    return Elf64(file_size, sections, rodata, text, alloc_sections)


def _find_byte(buf: mmap.mmap, value: int, start: int, end: int) -> int:
    return buf.find(bytes([value]), start, end)


def _require_section(sections: Sequence[Section], name: str) -> Section:
    matches = [s for s in sections if s.name == name]
    if len(matches) != 1:
        raise PatchError(
            f"Expected exactly 1 {name} section, found {len(matches)}."
        )
    sec = matches[0]
    if sec.sh_type == SHT_NOBITS or sec.sh_size == 0:
        raise PatchError(f"Section {name} is empty or NOBITS.")
    return sec


def find_anchor_string_va(buf: mmap.mmap, elf: Elf64) -> int:
    """Locate the unique NUL-terminated UACHOverrideBlank string in .rodata."""
    ro = elf.rodata
    hits: List[int] = []
    idx = ro.sh_offset
    while True:
        pos = buf.find(ANCHOR_STR, idx, ro.end_offset)
        if pos == -1:
            break
        # LLD tail-merges strings (e.g. "kUACHOverrideBlank\0"), so do not
        # require a NUL byte immediately before ANCHOR_STR.
        hits.append(ro.sh_addr + (pos - ro.sh_offset))
        idx = pos + 1
    if len(hits) != 1:
        raise PatchError(
            f"Expected 1 {ANCHOR_STR[:-1]!r} string in .rodata, "
            f"found {len(hits)}."
        )
    return hits[0]


def _scan_rela_section(
    buf: mmap.mmap, sec: Section, target_va: int
) -> List[int]:
    if sec.sh_entsize < 24:
        raise PatchError(
            f"Invalid SHT_RELA sh_entsize {sec.sh_entsize} in {sec.name}."
        )
    if sec.sh_size % sec.sh_entsize != 0:
        raise PatchError(
            f"Section {sec.name} size is not a multiple of sh_entsize."
        )
    needle = struct.pack("<Q", target_va)
    hits: List[int] = []
    idx = sec.sh_offset
    end = sec.end_offset
    while True:
        pos = buf.find(needle, idx, end)
        if pos == -1:
            break
        rel = pos - sec.sh_offset
        if rel % sec.sh_entsize == 16:
            r_offset, r_info, r_addend = struct.unpack_from(
                "<QQq", buf, pos - 16
            )
            if (r_info & 0xFFFFFFFF) == R_X86_64_RELATIVE and (
                r_addend == target_va
            ):
                hits.append(r_offset)
        idx = pos + 1
    return hits


def _scan_relr_section(
    buf: mmap.mmap, elf: Elf64, sec: Section, target_va: int
) -> List[int]:
    """Find SHT_RELR relocation VAs whose target equals target_va."""
    if sec.sh_entsize != 8:
        raise PatchError(
            f"Invalid SHT_RELR sh_entsize {sec.sh_entsize} in {sec.name}."
        )
    if sec.sh_size % 8 != 0:
        raise PatchError(
            f"Section {sec.name} size is not a multiple of 8 bytes."
        )
    if sec.sh_size == 0:
        return []

    nwords = sec.sh_size // 8
    words = struct.unpack_from(f"<{nwords}Q", buf, sec.sh_offset)
    if (words[0] & 1) != 0:
        raise PatchError(
            f"Malformed SHT_RELR in {sec.name}: bitmap before address."
        )

    # Pass 1: compute [min_va, max_va] across 8-byte address words (bit 0 = 0)
    # and 63-slot (63 * 8 byte) bitmap words (bit 0 = 1).
    min_va = words[0]
    max_va = words[0] + 8
    where = 0
    for entry in words:
        if (entry & 1) == 0:
            if entry < min_va:
                min_va = entry
            where = entry + 8
            if where > max_va:
                max_va = where
        else:
            where += 63 * 8
            if where > max_va:
                max_va = where

    # Pass 2: scan only elf.alloc_sections ranges intersecting [min_va, max_va]
    # with buf.find for target_va, then sort and deduplicate cand_vas.
    needle = struct.pack("<Q", target_va)
    cand_vas: List[int] = []
    for s in elf.alloc_sections:
        span_start = max(s.sh_addr, min_va)
        span_end = min(s.end_addr, max_va)
        if span_end - span_start < 8:
            continue
        start_off = s.sh_offset + (span_start - s.sh_addr)
        end_off = s.sh_offset + (span_end - s.sh_addr)
        idx = start_off
        while True:
            pos = buf.find(needle, idx, end_off)
            if pos == -1:
                break
            cand_vas.append(s.sh_addr + (pos - s.sh_offset))
            idx = pos + 1

    if not cand_vas:
        return []
    cand_vas = sorted(set(cand_vas))
    n_cands = len(cand_vas)
    cand_min = cand_vas[0]
    cand_max = cand_vas[-1]

    # Pass 3: re-walk RELR words with bisect.bisect_left, check 8-byte
    # alignment, and test bit (diff >> 3) + 1 (bit 0 marks a bitmap word).
    hits: List[int] = []
    where = 0
    for entry in words:
        if (entry & 1) == 0:
            where = entry
            if cand_min <= where <= cand_max:
                ci = bisect.bisect_left(cand_vas, where)
                if ci < n_cands and cand_vas[ci] == where:
                    hits.append(where)
            where += 8
        else:
            end_where = where + 63 * 8
            if end_where > cand_min and where <= cand_max:
                ci = bisect.bisect_left(cand_vas, where)
                while ci < n_cands:
                    cand = cand_vas[ci]
                    if cand >= end_where:
                        break
                    diff = cand - where
                    if (diff & 7) == 0 and (
                        (entry >> ((diff >> 3) + 1)) & 1
                    ):
                        hits.append(cand)
                    ci += 1
            where = end_where
    return hits


def find_feature_struct_va(buf: mmap.mmap, elf: Elf64, str_va: int) -> int:
    """Find the unique kUACHOverrideBlank BASE_FEATURE struct VA."""
    hits: Set[int] = set()
    for sec in elf.sections:
        if sec.sh_type == SHT_RELA and sec.name != ".rela.plt":
            hits.update(_scan_rela_section(buf, sec, str_va))
        elif (
            (sec.sh_type == SHT_RELR or sec.name == ".relr.dyn")
            and sec.sh_type != SHT_NOBITS
        ):
            hits.update(_scan_relr_section(buf, elf, sec, str_va))
    if len(hits) != 1:
        found = ", ".join(hex(v) for v in sorted(hits)) or "none"
        raise PatchError(
            f"Expected 1 relocation referencing UACHOverrideBlank, "
            f"found {len(hits)} ({found})."
        )
    return next(iter(hits))


def find_rip_lea_xrefs(buf: mmap.mmap, elf: Elf64, target_va: int) -> List[int]:
    """Scan .text for RIP-relative LEA instructions targeting target_va."""
    text = elf.text
    t_off = text.sh_offset
    t_end = text.end_offset
    # 7-byte RIP-relative LEA satisfies VA + 7 + disp == target_va, rewritten
    # as disp == const_c - ioff; clamp [min_ins, max_ins] to signed 32-bit.
    const_c = target_va - text.sh_addr - 7 + t_off
    min_ins = max(t_off, const_c - 0x7FFFFFFF)
    max_ins = min(t_end - 7, const_c + 0x80000000)
    if min_ins > max_ins:
        return []

    pack_u16 = struct.Struct("<H").pack
    unpack_i32 = struct.Struct("<i").unpack_from
    va_base = text.sh_addr - t_off
    hits: List[int] = []
    ins_off = min_ins
    while ins_off <= max_ins:
        # 64 KiB chunks (d_min = d_max & ~0xFFFF) hold upper 16 disp32 bits
        # constant; buf.find matches that 2-byte suffix at ioff + 5..ioff + 7
        # before checking REX (0x48/0x4C), 0x8D, ModRM, and exact disp32.
        d_max = const_c - ins_off
        d_min = d_max & ~0xFFFF
        chunk_max_ins = min(max_ins, ins_off + (d_max - d_min))
        needle = pack_u16((d_max >> 16) & 0xFFFF)
        idx = ins_off + 5
        end_pos = chunk_max_ins + 7
        while True:
            pos = buf.find(needle, idx, end_pos)
            if pos == -1:
                break
            ioff = pos - 5
            rex = buf[ioff]
            if (
                (rex == 0x48 or rex == 0x4C)
                and buf[ioff + 1] == 0x8D
                and (buf[ioff + 2] & 0xC7) == 0x05
            ):
                (disp,) = unpack_i32(buf, ioff + 3)
                if disp == const_c - ioff:
                    hits.append(va_base + ioff)
            idx = pos + 1
        ins_off = chunk_max_ins + 1
    return hits


def _read_modrm_len(
    buf: mmap.mmap, pos: int, end: int
) -> Tuple[int, Optional[int], int, int]:
    """Return (modrm_byte, sib_byte, extra_bytes_len, disp_signed)."""
    if pos >= end:
        raise PatchError(f"Truncated ModRM byte at offset 0x{pos:x}.")
    modrm = buf[pos]
    mod = (modrm >> 6) & 3
    rm = modrm & 7
    sib: Optional[int] = None
    extra = 1
    disp = 0

    if mod != 3 and rm == 4:
        if pos + extra + 1 > end:
            raise PatchError(f"Truncated SIB byte at offset 0x{pos:x}.")
        sib = buf[pos + extra]
        extra += 1
        base = sib & 7
        if mod == 0 and base == 5:
            if pos + extra + 4 > end:
                raise PatchError(f"Truncated SIB disp32 at offset 0x{pos:x}.")
            (disp,) = struct.unpack_from("<i", buf, pos + extra)
            extra += 4
            return modrm, sib, extra, disp

    if mod == 0 and rm == 5:
        if pos + extra + 4 > end:
            raise PatchError(f"Truncated RIP disp32 at offset 0x{pos:x}.")
        (disp,) = struct.unpack_from("<i", buf, pos + extra)
        extra += 4
    elif mod == 1:
        if pos + extra + 1 > end:
            raise PatchError(f"Truncated disp8 at offset 0x{pos:x}.")
        (disp,) = struct.unpack_from("<b", buf, pos + extra)
        extra += 1
    elif mod == 2:
        if pos + extra + 4 > end:
            raise PatchError(f"Truncated disp32 at offset 0x{pos:x}.")
        (disp,) = struct.unpack_from("<i", buf, pos + extra)
        extra += 4
    return modrm, sib, extra, disp


def _imm_size_1b(
    op: int, modrm: Optional[int], rex_w: bool, has_66: bool
) -> int:
    if op in (0x04, 0x0C, 0x14, 0x1C, 0x24, 0x2C, 0x34, 0x3C, 0x6A, 0xA8,
              0xCD, 0xE4, 0xE5, 0xE6, 0xE7, 0xC0, 0xC1, 0xC6, 0x80, 0x82,
              0x83, 0x6B):
        return 1
    if op in (0x05, 0x0D, 0x15, 0x1D, 0x25, 0x2D, 0x35, 0x3D, 0x68, 0x69,
              0x81, 0xA9, 0xC7):
        return 2 if (has_66 and not rex_w) else 4
    if op == 0xC2:
        return 2
    if op == 0xC8:
        return 3
    if (
        op in (0xF6, 0xF7)
        and modrm is not None
        and ((modrm >> 3) & 7) in (0, 1)
    ):
        if op == 0xF6:
            return 1
        return 2 if (has_66 and not rex_w) else 4
    if 0xB0 <= op <= 0xB7:
        return 1
    if 0xB8 <= op <= 0xBF:
        if rex_w:
            return 8
        return 2 if has_66 else 4
    return 0


def _has_modrm_1b(op: int) -> bool:
    if op in (
        0x00, 0x01, 0x02, 0x03, 0x08, 0x09, 0x0A, 0x0B,
        0x10, 0x11, 0x12, 0x13, 0x18, 0x19, 0x1A, 0x1B,
        0x20, 0x21, 0x22, 0x23, 0x28, 0x29, 0x2A, 0x2B,
        0x30, 0x31, 0x32, 0x33, 0x38, 0x39, 0x3A, 0x3B,
        0x63, 0x69, 0x6B,
        0x80, 0x81, 0x82, 0x83, 0x84, 0x85, 0x86, 0x87,
        0x88, 0x89, 0x8A, 0x8B, 0x8C, 0x8D, 0x8E, 0x8F,
        0xC0, 0xC1, 0xC6, 0xC7,
        0xD0, 0xD1, 0xD2, 0xD3,
        0xF6, 0xF7, 0xFE, 0xFF,
    ):
        return True
    return False


def _has_modrm_2b(op: int) -> bool:
    if 0x10 <= op <= 0x1F:
        return True
    if 0x28 <= op <= 0x2F:
        return True
    if 0x40 <= op <= 0x4F:
        return True
    if 0x50 <= op <= 0x7F:
        return True
    if 0x90 <= op <= 0x9F:
        return True
    if op in (0xA3, 0xA4, 0xA5, 0xAB, 0xAC, 0xAD, 0xAF, 0xB0, 0xB1, 0xB3,
              0xB6, 0xB7, 0xBA, 0xBB, 0xBC, 0xBD, 0xBE, 0xBF, 0xC0, 0xC1,
              0xC2, 0xC3, 0xC4, 0xC5, 0xC6, 0xC7, 0xD0, 0xD1, 0xD2, 0xD3,
              0xD6, 0xEF):
        return True
    return False


def _read_imm(buf: mmap.mmap, pos: int, end: int, n: int) -> int:
    if n == 0:
        return 0
    if pos + n > end:
        raise PatchError(f"Truncated immediate at offset 0x{pos:x}.")
    if n == 1:
        return buf[pos]
    if n == 2:
        return int(struct.unpack_from("<H", buf, pos)[0])
    if n == 3:
        return buf[pos] | (buf[pos + 1] << 8) | (buf[pos + 2] << 16)
    if n == 4:
        return int(struct.unpack_from("<I", buf, pos)[0])
    return int(struct.unpack_from("<Q", buf, pos)[0])


def _read_prefixes(
    buf: mmap.mmap, pos: int, end: int
) -> Tuple[int, int, bool, bool, bool, bool, bool]:
    """Consume legacy and optional REX prefixes."""
    has_66 = False
    has_67 = False
    has_f2_f3 = False
    has_seg = False
    has_lock = False
    rex = 0

    while pos < end and buf[pos] in (
        0x26, 0x2E, 0x36, 0x3E, 0x64, 0x65, 0x66, 0x67, 0xF0, 0xF2, 0xF3
    ):
        pfx = buf[pos]
        if pfx == 0x66:
            has_66 = True
        elif pfx == 0x67:
            has_67 = True
        elif pfx in (0xF2, 0xF3):
            has_f2_f3 = True
        elif pfx == 0xF0:
            has_lock = True
        else:
            has_seg = True
        pos += 1

    if pos < end and 0x40 <= buf[pos] <= 0x4F:
        rex = buf[pos]
        pos += 1
    return pos, rex, has_66, has_67, has_f2_f3, has_seg, has_lock


_NO_OPERAND_1B_OPS = frozenset((
    *range(0x40, 0x60),
    0x90, 0x98, 0x99, 0x9C, 0x9D, 0x9E, 0x9F,
    0xA4, 0xA5, 0xA6, 0xA7, 0xAA, 0xAB, 0xAC, 0xAD,
    0xAE, 0xAF, 0xC9, 0xCC, 0xCF, 0xF4, 0xF8, 0xF9,
    0xFC, 0xFD,
))

_IMM_ONLY_1B_OPS = frozenset((
    0x04, 0x05, 0x0C, 0x0D, 0x14, 0x15, 0x1C, 0x1D,
    0x24, 0x25, 0x2C, 0x2D, 0x34, 0x35, 0x3C, 0x3D,
    0x68, 0x6A, 0xA8, 0xA9, 0xC8, 0xCD, 0xE4, 0xE5, 0xE6, 0xE7,
    *range(0xB0, 0xC0),
))


def _read_rel_target(
    buf: mmap.mmap,
    va: int,
    start: int,
    pos: int,
    end: int,
    size: int,
    label: str,
) -> Tuple[int, int]:
    """Decode a signed rel8/rel32 displacement and return (new_pos, target)."""
    if pos + size > end:
        raise PatchError(f"Truncated {label} at VA 0x{va:x}.")
    if size == 1:
        fmt = "<b"
    elif size == 4:
        fmt = "<i"
    else:
        raise ValueError(f"Unsupported relative branch size: {size}")
    (rel,) = struct.unpack_from(fmt, buf, pos)
    pos += size
    return pos, va + (pos - start) + rel


def _decode_2b_opcode(
    buf: mmap.mmap, va: int, start: int, pos: int, end: int
) -> Tuple[
    int, int, Optional[int], Optional[int], int, int, Optional[int], bool
]:
    """Decode operands following a 0x0F escape byte."""
    if pos >= end:
        raise PatchError(f"Truncated 0F opcode at VA 0x{va:x}.")
    op = buf[pos]
    pos += 1
    modrm: Optional[int] = None
    sib: Optional[int] = None
    disp = 0
    imm = 0
    target: Optional[int] = None
    is_cond_jcc = False

    if 0x80 <= op <= 0x8F:
        pos, target = _read_rel_target(
            buf, va, start, pos, end, 4, "jcc rel32"
        )
        is_cond_jcc = True
    elif op in (0x05, 0x0B, 0x31, 0xA2, 0xC8, 0xC9, 0xCA, 0xCB, 0xCC,
                0xCD, 0xCE, 0xCF):
        pass
    elif _has_modrm_2b(op):
        modrm, sib, mlen, disp = _read_modrm_len(buf, pos, end)
        pos += mlen
        if op in (0x70, 0x71, 0x72, 0x73, 0xA4, 0xAC, 0xBA, 0xC2, 0xC4,
                  0xC5, 0xC6):
            imm = _read_imm(buf, pos, end, 1)
            pos += 1
    else:
        raise PatchError(
            f"Unsupported 2-byte opcode 0F {op:02x} at VA 0x{va:x}."
        )
    return pos, op, modrm, sib, disp, imm, target, is_cond_jcc


def _decode_1b_opcode(
    buf: mmap.mmap,
    va: int,
    start: int,
    pos: int,
    end: int,
    op: int,
    rex_w: bool,
    has_66: bool,
) -> Tuple[
    int,
    Optional[int],
    Optional[int],
    int,
    int,
    Optional[int],
    bool,
    bool,
    bool,
]:
    """Decode operands for a 1-byte x86-64 opcode."""
    modrm: Optional[int] = None
    sib: Optional[int] = None
    disp = 0
    imm = 0
    target: Optional[int] = None
    is_cond_jcc = False
    is_uncond_jmp = False
    is_call = False

    if 0x70 <= op <= 0x7F or 0xE0 <= op <= 0xE3:
        pos, target = _read_rel_target(
            buf, va, start, pos, end, 1, "rel8 branch"
        )
        is_cond_jcc = True
    elif op == 0xEB:
        pos, target = _read_rel_target(
            buf, va, start, pos, end, 1, "jmp rel8"
        )
        is_uncond_jmp = True
    elif op in (0xE8, 0xE9):
        pos, target = _read_rel_target(
            buf, va, start, pos, end, 4, "rel32 branch"
        )
        is_call = op == 0xE8
        is_uncond_jmp = op == 0xE9
    elif op in (0xC3, 0xCB) or op in _NO_OPERAND_1B_OPS:
        pass
    elif op in (0xC2, 0xCA):
        imm = _read_imm(buf, pos, end, 2)
        pos += 2
    elif _has_modrm_1b(op):
        modrm, sib, mlen, disp = _read_modrm_len(buf, pos, end)
        pos += mlen
        imsz = _imm_size_1b(op, modrm, rex_w, has_66)
        imm = _read_imm(buf, pos, end, imsz)
        pos += imsz
        if op == 0xFF and ((modrm >> 3) & 7) in (4, 5):
            is_uncond_jmp = True
        elif op == 0xFF and ((modrm >> 3) & 7) in (2, 3):
            is_call = True
    elif op in _IMM_ONLY_1B_OPS:
        imsz = _imm_size_1b(op, None, rex_w, has_66)
        imm = _read_imm(buf, pos, end, imsz)
        pos += imsz
    else:
        raise PatchError(f"Unsupported opcode {op:02x} at VA 0x{va:x}.")

    return (
        pos, modrm, sib, disp, imm, target, is_cond_jcc, is_uncond_jmp,
        is_call,
    )


def decode_insn(buf: mmap.mmap, elf: Elf64, va: int) -> Insn:
    """Decode one x86-64 instruction inside .text."""
    text = elf.text
    if not (text.sh_addr <= va < text.end_addr):
        raise PatchError(f"Instruction VA 0x{va:x} outside .text.")
    start = text.sh_offset + (va - text.sh_addr)
    end = text.end_offset
    pos, rex, has_66, has_67, has_f2_f3, has_seg, has_lock = _read_prefixes(
        buf, start, end
    )
    if pos >= end:
        raise PatchError(f"Truncated opcode at VA 0x{va:x}.")
    op = buf[pos]
    pos += 1

    twobyte = op == 0x0F
    is_uncond_jmp = False
    is_call = False
    if twobyte:
        pos, op, modrm, sib, disp, imm, target, is_cond_jcc = (
            _decode_2b_opcode(buf, va, start, pos, end)
        )
    else:
        (
            pos,
            modrm,
            sib,
            disp,
            imm,
            target,
            is_cond_jcc,
            is_uncond_jmp,
            is_call,
        ) = _decode_1b_opcode(
            buf, va, start, pos, end, op, bool(rex & 8), has_66
        )

    return Insn(
        va=va,
        size=pos - start,
        opcode=op,
        twobyte=twobyte,
        rex=rex,
        has_66=has_66,
        has_67=has_67,
        has_f2_f3=has_f2_f3,
        has_seg=has_seg,
        has_lock=has_lock,
        modrm=modrm,
        sib=sib,
        disp=disp,
        imm=imm,
        target=target,
        is_cond_jcc=is_cond_jcc,
        is_uncond_jmp=is_uncond_jmp,
        is_call=is_call,
    )


def _is_prologue(buf: mmap.mmap, off: int, end: int) -> bool:
    if off + 4 <= end and buf[off:off + 4] == b"\x55\x48\x89\xe5":
        return True
    if off + 8 <= end and buf[off:off + 8] == (
        b"\xf3\x0f\x1e\xfa\x55\x48\x89\xe5"
    ):
        return True
    return False


def find_enclosing_function(
    buf: mmap.mmap, elf: Elf64, inner_va: int
) -> Optional[Tuple[int, int]]:
    """Find [func_start, func_end) around inner_va using padding/prologue."""
    text = elf.text
    if not (text.sh_addr <= inner_va < text.end_addr):
        return None
    inner_off = text.sh_offset + (inner_va - text.sh_addr)
    back_limit = max(text.sh_offset, inner_off - MAX_FUNC_BACK)
    # Align search start down to 16 bytes for LLVM function alignment.
    cand_off = inner_off & ~0xF
    func_start: Optional[int] = None
    while cand_off >= back_limit:
        if _is_prologue(buf, cand_off, text.end_offset) and (
            cand_off == text.sh_offset or buf[cand_off - 1] == 0xCC
        ):
            func_start = text.sh_addr + (cand_off - text.sh_offset)
            break
        cand_off -= 16
    if func_start is None:
        return None

    fwd_limit = min(text.end_offset, inner_off + MAX_FUNC_FWD)
    scan_off = (inner_off + 16) & ~0xF
    func_end: Optional[int] = None
    while scan_off < fwd_limit:
        if buf[scan_off - 1] == 0xCC and _is_prologue(
            buf, scan_off, text.end_offset
        ):
            end_off = scan_off
            while end_off > inner_off and buf[end_off - 1] == 0xCC:
                end_off -= 1
            func_end = text.sh_addr + (end_off - text.sh_offset)
            break
        scan_off += 16
    if func_end is None:
        # Handle synthetic/tiny binaries ending right after the function.
        end_off = min(text.end_offset, fwd_limit)
        while end_off > inner_off and buf[end_off - 1] == 0xCC:
            end_off -= 1
        func_end = text.sh_addr + (end_off - text.sh_offset)
    if func_end <= inner_va:
        return None
    return (func_start, func_end)


def decode_function(
    buf: mmap.mmap, elf: Elf64, func_start: int, func_end: int
) -> List[Insn]:
    """Decode every instruction in [func_start, func_end)."""
    insns: List[Insn] = []
    va = func_start
    while va < func_end:
        ins = decode_insn(buf, elf, va)
        if va + ins.size > func_end:
            raise PatchError(
                f"Instruction at 0x{va:x} overruns function end "
                f"0x{func_end:x}."
            )
        insns.append(ins)
        va += ins.size
    return insns


def _collect_branch_targets(
    insns: Sequence[Insn], func_start: int, func_end: int
) -> Dict[int, List[int]]:
    targets: Dict[int, List[int]] = {}
    for ins in insns:
        if ins.target is not None and not ins.is_call:
            if func_start <= ins.target < func_end:
                targets.setdefault(ins.target, []).append(ins.va)
    return targets


def _check_no_interior_jumps(
    targets: Dict[int, List[int]],
    win_start: int,
    win_end: int,
    allow: Set[int],
    label: str,
) -> None:
    for tgt, srcs in targets.items():
        if win_start <= tgt < win_end and tgt not in allow:
            src_list = ", ".join(hex(s) for s in srcs)
            raise PatchError(
                f"{label} window 0x{win_start:x}..0x{win_end:x} has unexpected "
                f"jump target 0x{tgt:x} from {src_list}."
            )


def _modrm_reg(ins: Insn) -> int:
    assert ins.modrm is not None
    reg = (ins.modrm >> 3) & 7
    if ins.rex & 4:
        reg |= 8
    return reg


def _modrm_rm(ins: Insn) -> int:
    assert ins.modrm is not None
    rm = ins.modrm & 7
    if ins.rex & 1:
        rm |= 8
    return rm


def _mem_base_reg(ins: Insn) -> int:
    if ins.sib is not None:
        return (ins.sib & 7) | (8 if (ins.rex & 1) else 0)
    return _modrm_rm(ins)


def _has_no_extra_prefixes(ins: Insn) -> bool:
    return not (ins.has_67 or ins.has_f2_f3 or ins.has_seg or ins.has_lock)


def _is_rbp_disp_mem(ins: Insn) -> bool:
    if ins.modrm is None or ins.has_67 or ins.sib is not None:
        return False
    mod = (ins.modrm >> 6) & 3
    return mod in (1, 2) and _modrm_rm(ins) == RBP


def _is_reg_disp_mem(ins: Insn) -> bool:
    if ins.modrm is None or ins.has_67:
        return False
    mod = (ins.modrm >> 6) & 3
    if mod not in (0, 1, 2):
        return False
    rm3 = ins.modrm & 7
    if mod == 0 and rm3 == 5:
        return False
    if rm3 == 4:
        if ins.sib is None:
            return False
        # Reject indexed addressing (SIB index != 4 or REX.X set) and
        # disp32-only no-base encoding (mod == 0, base == 5).
        if ((ins.sib >> 3) & 7) != 4 or bool(ins.rex & 2):
            return False
        if mod == 0 and (ins.sib & 7) == 5:
            return False
    return True


def _unpack_sso9(value: bytes, label: str) -> Tuple[int, int]:
    """Validate a 9-byte NUL-free SSO string and unpack into (q0, w1)."""
    if len(value) != 9:
        raise PatchError(
            f"{label} must be exactly 9 bytes, got {len(value)}."
        )
    if b"\x00" in value:
        raise PatchError(f"{label} must not contain NUL bytes.")
    q0 = int(struct.unpack_from("<Q", value, 0)[0])
    w1 = int(struct.unpack_from("<H", value[8:] + b"\x00", 0)[0])
    return q0, w1


def _match_insn(
    ins: Insn,
    *,
    opcode: Optional[int] = None,
    opcodes: Optional[Sequence[int]] = None,
    twobyte: bool = False,
    has_66: Optional[bool] = False,
    rex_w: Optional[bool] = None,
    rex_b: Optional[bool] = None,
    no_extra_prefixes: bool = True,
    rbp_disp: bool = False,
    reg_disp: bool = False,
    modrm_reg: Optional[int] = None,
    modrm_reg_raw: Optional[int] = None,
    modrm_rm: Optional[int] = None,
    disp: Optional[int] = None,
    imm: Optional[int] = None,
) -> bool:
    """Match decoded instruction prefixes, opcode, operands, and immediates."""
    if ins.twobyte != twobyte:
        return False
    if opcode is not None and ins.opcode != opcode:
        return False
    if opcodes is not None and ins.opcode not in opcodes:
        return False
    if has_66 is not None and ins.has_66 != has_66:
        return False
    if rex_w is not None and bool(ins.rex & 8) != rex_w:
        return False
    if rex_b is not None and bool(ins.rex & 1) != rex_b:
        return False
    if no_extra_prefixes and not _has_no_extra_prefixes(ins):
        return False
    if rbp_disp and not _is_rbp_disp_mem(ins):
        return False
    if reg_disp and not _is_reg_disp_mem(ins):
        return False
    if modrm_reg is not None:
        if ins.modrm is None or _modrm_reg(ins) != modrm_reg:
            return False
    if modrm_reg_raw is not None:
        if ins.modrm is None or ((ins.modrm >> 3) & 7) != modrm_reg_raw:
            return False
    if modrm_rm is not None:
        if ins.modrm is None or _modrm_rm(ins) != modrm_rm:
            return False
    if disp is not None and ins.disp != disp:
        return False
    if imm is not None and ins.imm != imm:
        return False
    return True


def _is_linux_sso_pair(a: Insn, b: Insn) -> bool:
    """Match adjacent inline mov [rbp+d], 'Linu' and mov word [rbp+d+4], 'x'."""
    return (
        _match_insn(
            a,
            opcode=0xC7,
            rex_w=False,
            rbp_disp=True,
            imm=0x756E694C,
        )
        and _match_insn(
            b,
            opcode=0xC7,
            has_66=True,
            rex_w=False,
            rbp_disp=True,
            disp=a.disp + 4,
            imm=0x0078,
        )
    )


def _emit_rex(w: bool, r: int = 0, b: int = 0) -> bytes:
    val = 0x40
    if w:
        val |= 8
    if r >= 8:
        val |= 4
    if b >= 8:
        val |= 1
    return b"" if val == 0x40 else bytes([val])


def _emit_modrm_disp(reg: int, base: int, disp: int) -> bytes:
    reg3 = reg & 7
    base3 = base & 7
    out = bytearray()
    if disp == 0 and base3 != 5:
        out.append((0 << 6) | (reg3 << 3) | base3)
        if base3 == 4:
            out.append(0x24)
    elif -128 <= disp <= 127:
        out.append((1 << 6) | (reg3 << 3) | base3)
        if base3 == 4:
            out.append(0x24)
        out.extend(struct.pack("<b", disp))
    else:
        out.append((2 << 6) | (reg3 << 3) | base3)
        if base3 == 4:
            out.append(0x24)
        out.extend(struct.pack("<i", disp))
    return bytes(out)


def _emit_movabs(reg: int, val: int) -> bytes:
    return _emit_rex(True, b=reg) + bytes([0xB8 + (reg & 7)]) + struct.pack(
        "<Q", val
    )


def _emit_mov_qword_mem_reg(base: int, disp: int, src: int) -> bytes:
    return (
        _emit_rex(True, r=src, b=base)
        + b"\x89"
        + _emit_modrm_disp(src, base, disp)
    )


def _emit_mov_word_mem_imm(base: int, disp: int, val: int) -> bytes:
    return (
        b"\x66"
        + _emit_rex(False, b=base)
        + b"\xc7"
        + _emit_modrm_disp(0, base, disp)
        + struct.pack("<H", val & 0xFFFF)
    )


def _emit_mov_byte_mem_imm(base: int, disp: int, val: int) -> bytes:
    return (
        _emit_rex(False, b=base)
        + b"\xc6"
        + _emit_modrm_disp(0, base, disp)
        + bytes([val & 0xFF])
    )


def _emit_movups_mem_xmm(base: int, disp: int, xmm: int) -> bytes:
    return (
        _emit_rex(False, r=xmm, b=base)
        + b"\x0f\x11"
        + _emit_modrm_disp(xmm, base, disp)
    )


def _emit_jmp_rel32(src_va: int, dst_va: int) -> bytes:
    rel = dst_va - (src_va + 5)
    if not (-(1 << 31) <= rel < (1 << 31)):
        raise PatchError(
            f"rel32 jump from 0x{src_va:x} to 0x{dst_va:x} out of range."
        )
    return b"\xe9" + struct.pack("<i", rel)


def _is_dead_block_candidate(
    insns: Sequence[Insn],
    idx_by_va: Dict[int, int],
    targets: Dict[int, List[int]],
    xref_va: int,
) -> Tuple[int, int, int]:
    """Locate (je_va, dead_start, dead_end) for kUACHOverrideBlank."""
    if xref_va not in idx_by_va:
        raise PatchError(f"xref 0x{xref_va:x} not aligned to instruction.")
    je_srcs = targets.get(xref_va, [])
    if len(je_srcs) != 1:
        raise PatchError(
            f"Expected 1 branch into kUACHOverrideBlank block "
            f"0x{xref_va:x}, found {len(je_srcs)}."
        )
    je_va = je_srcs[0]
    je_ins = insns[idx_by_va[je_va]]
    if not je_ins.is_cond_jcc or je_ins.size != 6:
        raise PatchError(
            f"Branch to kUACHOverrideBlank at 0x{je_va:x} is not a 6-byte jcc."
        )
    if not (je_ins.twobyte and je_ins.opcode == 0x84):
        raise PatchError(
            f"Branch to kUACHOverrideBlank at 0x{je_va:x} is not je rel32."
        )

    i = idx_by_va[xref_va]
    max_internal_tgt = xref_va
    dead_end: Optional[int] = None
    saw_call = False
    while i < len(insns):
        ins = insns[i]
        if ins.is_call:
            saw_call = True
        if ins.target is not None and not ins.is_call:
            if ins.is_cond_jcc and ins.target > ins.va:
                max_internal_tgt = max(max_internal_tgt, ins.target)
        if ins.is_uncond_jmp and ins.va >= max_internal_tgt:
            dead_end = ins.va + ins.size
            break
        i += 1
    if not saw_call or dead_end is None:
        raise PatchError(
            f"Could not determine dead-block end starting at 0x{xref_va:x}."
        )

    # Confirm no jump from outside the dead block enters its interior.
    for tgt, srcs in targets.items():
        if xref_va < tgt < dead_end:
            outside = [s for s in srcs if not (xref_va <= s < dead_end)]
            if outside:
                src_list = ", ".join(hex(s) for s in outside)
                raise PatchError(
                    f"External branch targets dead block interior 0x{tgt:x} "
                    f"from {src_list}."
                )
    return je_va, xref_va, dead_end


def _build_patch1a_payload(base_disp: int) -> bytes:
    """Build Patch 1A's SSO length + 9-byte platform string store sequence."""
    q0, w1 = _unpack_sso9(PLATFORM_BYTES, "PLATFORM_BYTES")
    len_disp = base_disp + SSO_LEN_OFFSET
    return (
        _emit_mov_byte_mem_imm(RBP, len_disp, len(PLATFORM_BYTES))
        + _emit_movabs(RAX, q0)
        + _emit_mov_qword_mem_reg(RBP, base_disp, RAX)
        + _emit_mov_word_mem_imm(RBP, base_disp + 8, w1)
    )


def _validate_patch1a_window(
    insns: Sequence[Insn],
    sso_idx: int,
    win_a_end_idx: int,
    func_start: int,
    win_a_end: int,
) -> None:
    """Ensure Window A only holds dead overlap checks and clean ja exits."""
    for i in range(sso_idx + 1, win_a_end_idx):
        ins = insns[i]
        is_ja = ins.is_cond_jcc and (
            (not ins.twobyte and ins.opcode == 0x77)
            or (ins.twobyte and ins.opcode == 0x87)
        )
        if is_ja:
            tgt = ins.target
            if tgt is None or (func_start <= tgt < win_a_end):
                raise PatchError(
                    f"Unexpected ja target in Patch 1A at 0x{ins.va:x}."
                )
        elif not _match_insn(ins, opcodes=(0x8D, 0x39)):
            raise PatchError(
                f"Unexpected instruction at 0x{ins.va:x} in Patch 1 window."
            )


def _locate_patch1_windows(
    insns: Sequence[Insn], func_start: int
) -> Tuple[int, int, int, int, int, int]:
    """Locate and validate Patch 1A and 1B windows around the 'Linux' write."""
    linu_idx: Optional[int] = None
    for i in range(len(insns) - 1):
        if _is_linux_sso_pair(insns[i], insns[i + 1]):
            if linu_idx is not None:
                raise PatchError("Multiple 'Linux' SSO writes found.")
            linu_idx = i
    if linu_idx is None:
        raise PatchError("Could not find inline 'Linux' SSO write.")

    base_disp = insns[linu_idx].disp
    len_disp = base_disp + SSO_LEN_OFFSET
    sso_idx: Optional[int] = None
    for i in range(linu_idx - 1, max(-1, linu_idx - 16), -1):
        if _match_insn(
            insns[i],
            opcode=0xC6,
            rex_w=False,
            rbp_disp=True,
            disp=len_disp,
            imm=5,
        ):
            sso_idx = i
            break
    if sso_idx is None:
        raise PatchError(
            "Could not find SSO length=5 store matching 'Linux' write."
        )

    # Allow an optional lea rXX, [rbp+disp] to stay intact right before "Linu".
    win_a_end_idx = linu_idx
    if linu_idx - 1 > sso_idx:
        prev = insns[linu_idx - 1]
        if _match_insn(prev, opcode=0x8D, rbp_disp=True):
            win_a_end_idx = linu_idx - 1
            if _modrm_reg(prev) == RAX:
                raise PatchError(
                    "Preserved LEA before 'Linux' writes rax; cannot clobber."
                )

    win_a_start = insns[sso_idx].va
    win_a_end = insns[win_a_end_idx].va
    win_b_start = insns[linu_idx].va
    win_b_end = insns[linu_idx + 1].va + insns[linu_idx + 1].size

    _validate_patch1a_window(
        insns, sso_idx, win_a_end_idx, func_start, win_a_end
    )
    return linu_idx, base_disp, win_a_start, win_a_end, win_b_start, win_b_end


def _find_patch1_plan(
    insns: Sequence[Insn],
    targets: Dict[int, List[int]],
    func_start: int,
    func_end: int,
) -> List[Tuple[int, bytes]]:
    """Build inline patches replacing 'Linux' with 'Chrome OS'."""
    (
        linu_idx,
        base_disp,
        win_a_start,
        win_a_end,
        win_b_start,
        win_b_end,
    ) = _locate_patch1_windows(insns, func_start)

    _check_no_interior_jumps(
        targets, win_a_start, win_a_end, {win_a_start}, "Patch 1A"
    )
    _check_no_interior_jumps(
        targets, win_b_start, win_b_end, set(), "Patch 1B"
    )

    # Verify rax is not read after Window B before being overwritten.
    _verify_reg_dead_after_patch1(insns, linu_idx + 2)

    code_a = _build_patch1a_payload(base_disp)
    win_a_size = win_a_end - win_a_start
    if len(code_a) > win_a_size:
        raise PatchError(
            f"Patch 1A payload ({len(code_a)} bytes) exceeds window "
            f"({win_a_size} bytes)."
        )
    padded_a = code_a + b"\x90" * (win_a_size - len(code_a))
    padded_b = b"\x90" * (win_b_end - win_b_start)
    return [(win_a_start, padded_a), (win_b_start, padded_b)]


def _is_safe_after_patch1_insn(ins: Insn) -> bool:
    """Return True if ins does not read rax along the post-Patch-1 path."""
    # cmp byte ptr [rXX+disp], imm8 (base != rax)
    if (
        _match_insn(ins, opcode=0x80, modrm_reg_raw=7, reg_disp=True)
        and _mem_base_reg(ins) != RAX
    ):
        return True
    # Long-string free sequence using rdi/rsi (not rax).
    return (
        _match_insn(ins, opcode=0x8B, rbp_disp=True, modrm_reg=RDI)
        or _match_insn(ins, opcode=0xBE, has_66=None, rex_w=True)
        or _match_insn(ins, opcode=0x23, rbp_disp=True, modrm_reg=RSI)
    )


def _verify_reg_dead_after_patch1(
    insns: Sequence[Insn], start_idx: int
) -> None:
    """Confirm rax is overwritten before read after Patch 1."""
    idx_by_va = {ins.va: i for i, ins in enumerate(insns)}
    visited: Set[int] = set()
    work = [start_idx]
    while work:
        i = work.pop()
        while i < len(insns):
            if i in visited:
                break
            visited.add(i)
            ins = insns[i]
            # mov rax/eax, [rbp+disp] overwrites rax safely.
            if _match_insn(ins, opcode=0x8B, rbp_disp=True, modrm_reg=RAX):
                break
            if _is_safe_after_patch1_insn(ins):
                i += 1
                continue
            # Follow js rel32 (long_free path) and fallthrough.
            if ins.is_cond_jcc and ins.target is not None:
                t_idx = idx_by_va.get(ins.target)
                if t_idx is None:
                    raise PatchError(
                        f"Cannot prove rax dead past branch at 0x{ins.va:x}."
                    )
                work.append(t_idx)
                i += 1
                continue
            if ins.is_uncond_jmp and ins.target is not None:
                t_idx = idx_by_va.get(ins.target)
                if t_idx is None:
                    raise PatchError(
                        f"Cannot prove rax dead past jmp at 0x{ins.va:x}."
                    )
                i = t_idx
                continue
            if ins.is_call:
                # Non-variadic SysV ABI callees clobber rax (variadic read al).
                break
            raise PatchError(
                f"Cannot verify rax is dead at 0x{ins.va:x} after Patch 1."
            )


def _find_patch3_site(
    insns: Sequence[Insn],
) -> Tuple[int, int, int, int, int]:
    """Locate the unique platform_version return-move block."""
    site_idx: Optional[int] = None
    out_reg = 0
    zero_reg = 0
    zero_xmm = 0
    src_reg = 0

    for i in range(len(insns) - 4):
        a, b, c, d = insns[i:i + 4]
        if (
            _match_insn(
                a,
                opcode=0x89,
                rex_w=True,
                reg_disp=True,
                disp=OUT_PV_OFFSET + 0x10,
            )
            and _match_insn(
                b,
                twobyte=True,
                opcode=0x11,
                reg_disp=True,
                modrm_rm=_modrm_rm(a),
                disp=OUT_PV_OFFSET,
            )
            and _match_insn(
                c,
                opcode=0x89,
                rex_w=True,
                reg_disp=True,
                modrm_reg=_modrm_reg(a),
                disp=SRC_PV_OFFSET + 0x10,
            )
            and _match_insn(
                d,
                twobyte=True,
                opcode=0x11,
                reg_disp=True,
                modrm_rm=_modrm_rm(c),
                modrm_reg=_modrm_reg(b),
                disp=SRC_PV_OFFSET,
            )
        ):
            if site_idx is not None:
                raise PatchError(
                    "Multiple platform_version return-move blocks found."
                )
            site_idx = i
            out_reg = _modrm_rm(a)
            zero_reg = _modrm_reg(a)
            zero_xmm = _modrm_reg(b)
            src_reg = _modrm_rm(c)

    if site_idx is None:
        raise PatchError(
            "Could not find platform_version return-move block."
        )
    return site_idx, out_reg, zero_reg, zero_xmm, src_reg


def _build_patch3_trampoline_body(
    out_reg: int,
    src_reg: int,
    zero_reg: int,
    zero_xmm: int,
    scratch: int,
) -> bytes:
    """Build Patch 3's trampoline body (excluding the trailing jmp rel32)."""
    q0, w1 = _unpack_sso9(VERSION_BYTES, "VERSION_BYTES")
    return (
        _emit_movups_mem_xmm(out_reg, OUT_PV_OFFSET, zero_xmm)
        + _emit_movabs(scratch, q0)
        + _emit_mov_qword_mem_reg(out_reg, OUT_PV_OFFSET, scratch)
        + _emit_mov_word_mem_imm(out_reg, OUT_PV_OFFSET + 8, w1)
        + _emit_mov_qword_mem_reg(out_reg, OUT_PV_OFFSET + 0x10, zero_reg)
        + _emit_mov_byte_mem_imm(
            out_reg, OUT_PV_OFFSET + SSO_LEN_OFFSET, len(VERSION_BYTES)
        )
        + _emit_mov_qword_mem_reg(src_reg, SRC_PV_OFFSET + 0x10, zero_reg)
        + _emit_movups_mem_xmm(src_reg, SRC_PV_OFFSET, zero_xmm)
    )


def _find_patch3_plan(
    insns: Sequence[Insn],
    targets: Dict[int, List[int]],
    dead_start: int,
    dead_end: int,
) -> List[Tuple[int, bytes]]:
    """Build jmp trampoline setting metadata.platform_version to VERSION."""
    site_idx, out_reg, zero_reg, zero_xmm, src_reg = _find_patch3_site(insns)

    site_start = insns[site_idx].va
    after_ins = insns[site_idx + 4]
    resume_va = after_ins.va
    win_size = resume_va - site_start
    if win_size < 5:
        raise PatchError(
            f"Patch 3 jump window too small ({win_size} bytes)."
        )

    _check_no_interior_jumps(targets, site_start, resume_va, {site_start},
                             "Patch 3")

    # Pick a scratch GPR that resume_va unconditionally overwrites before read.
    if not (
        _match_insn(after_ins, opcode=0x8B, reg_disp=True, modrm_rm=src_reg)
        and _modrm_reg(after_ins) not in (out_reg, src_reg, zero_reg, RSP)
    ):
        raise PatchError(
            f"Instruction at resume VA 0x{resume_va:x} does not overwrite "
            f"a safe scratch register (expected mov reg, [src+disp])."
        )
    scratch = _modrm_reg(after_ins)

    # Emit trampoline into the dead kUACHOverrideBlank block.
    tramp_body = _build_patch3_trampoline_body(
        out_reg, src_reg, zero_reg, zero_xmm, scratch
    )
    jmp_back = _emit_jmp_rel32(dead_start + len(tramp_body), resume_va)
    trampoline = tramp_body + jmp_back
    dead_size = dead_end - dead_start
    if len(trampoline) > dead_size:
        raise PatchError(
            f"Patch 3 trampoline ({len(trampoline)} bytes) exceeds dead block "
            f"({dead_size} bytes)."
        )
    padded_tramp = trampoline + b"\xcc" * (dead_size - len(trampoline))
    jmp_site = _emit_jmp_rel32(site_start, dead_start) + b"\x90" * (
        win_size - 5
    )
    return [(site_start, jmp_site), (dead_start, padded_tramp)]


def _analyze_candidate(
    buf: mmap.mmap, elf: Elf64, xref_va: int
) -> Optional[Tuple[int, List[Tuple[int, bytes]]]]:
    """Return patches if xref_va is GetUserAgentMetadata(), else None."""
    bounds = find_enclosing_function(buf, elf, xref_va)
    if bounds is None:
        return None
    func_start, func_end = bounds
    try:
        insns = decode_function(buf, elf, func_start, func_end)
    except PatchError:
        return None
    idx_by_va = {ins.va: i for i, ins in enumerate(insns)}
    if xref_va not in idx_by_va:
        return None

    # Disambiguate against UserAgentOverride by requiring 'Linu'+'x\0' write.
    has_linux = any(
        _is_linux_sso_pair(insns[i], insns[i + 1])
        for i in range(len(insns) - 1)
    )
    if not has_linux:
        return None

    targets = _collect_branch_targets(insns, func_start, func_end)
    je_va, dead_start, dead_end = _is_dead_block_candidate(
        insns, idx_by_va, targets, xref_va
    )
    if dead_end - dead_start < MIN_DEAD_BLOCK:
        raise PatchError(
            f"Dead block 0x{dead_start:x}..0x{dead_end:x} is too small "
            f"({dead_end - dead_start} bytes, need >= {MIN_DEAD_BLOCK})."
        )

    patches: List[Tuple[int, bytes]] = []
    patches.extend(_find_patch1_plan(insns, targets, func_start, func_end))
    # Patch 2: 6-byte NOP over je_va disables kUACHOverrideBlank and frees its
    # body as a dead code cave for Patch 3's trampoline.
    patches.append((je_va, b"\x90" * 6))
    patches.extend(_find_patch3_plan(insns, targets, dead_start, dead_end))
    return func_start, patches


def _has_patched_platform_insns(
    buf: mmap.mmap, elf: Elf64, insns: Sequence[Insn]
) -> bool:
    """Match Patch 1A's emitted SSO len + platform string byte sequence."""
    _unpack_sso9(PLATFORM_BYTES, "PLATFORM_BYTES")
    if len(insns) < 4:
        return False
    func_end = insns[-1].va + insns[-1].size
    for i in range(len(insns) - 3):
        a = insns[i]
        if not _match_insn(
            a,
            opcode=0xC6,
            rex_w=False,
            rbp_disp=True,
            imm=len(PLATFORM_BYTES),
        ):
            continue
        expected = _build_patch1a_payload(a.disp - SSO_LEN_OFFSET)
        if a.va + len(expected) > func_end:
            continue
        off = elf.vaddr_to_offset(a.va, len(expected))
        if off is not None and buf[off:off + len(expected)] == expected:
            return True
    return False


def _extract_trampoline_regs(
    t0: Insn, t1: Insn, t4: Insn, t6: Insn
) -> Optional[Tuple[int, int, int, int, int]]:
    """Validate trampoline anchor insns and return register tuple."""
    if not (
        _match_insn(
            t0, twobyte=True, opcode=0x11, reg_disp=True, disp=OUT_PV_OFFSET
        )
        and _match_insn(t1, opcodes=range(0xB8, 0xC0), rex_w=True)
        and _match_insn(t4, opcode=0x89, rex_w=True, reg_disp=True)
        and _match_insn(t6, opcode=0x89, rex_w=True, reg_disp=True)
    ):
        return None
    out_reg = _mem_base_reg(t0)
    zero_xmm = _modrm_reg(t0)
    scratch = (t1.opcode - 0xB8) | (8 if (t1.rex & 1) else 0)
    zero_reg = _modrm_reg(t4)
    src_reg = _mem_base_reg(t6)
    return out_reg, src_reg, zero_reg, zero_xmm, scratch


def _has_patched_trampoline(
    buf: mmap.mmap,
    elf: Elf64,
    insns: Sequence[Insn],
    movabs_idx: int,
    targets: Dict[int, List[int]],
    func_start: int,
    func_end: int,
) -> bool:
    """Verify Patch 3's 8-insn trampoline body + in-function jmp at t0."""
    if movabs_idx == 0 or movabs_idx + 8 > len(insns):
        return False
    t0, t1, _t2, _t3, t4, _t5, t6, _t7, t8 = insns[
        movabs_idx - 1:movabs_idx + 8
    ]
    if t0.va not in targets:
        return False
    if not (
        t8.is_uncond_jmp
        and t8.target is not None
        and func_start <= t8.target < func_end
    ):
        return False
    regs = _extract_trampoline_regs(t0, t1, t4, t6)
    if regs is None:
        return False
    expected = _build_patch3_trampoline_body(*regs)
    if t0.va + len(expected) != t8.va:
        return False
    off = elf.vaddr_to_offset(t0.va, len(expected))
    return off is not None and buf[off:off + len(expected)] == expected


def _is_already_patched(buf: mmap.mmap, elf: Elf64) -> bool:
    """Detect a binary previously patched by this script."""
    text = elf.text
    _unpack_sso9(VERSION_BYTES, "VERSION_BYTES")
    pv_q0 = VERSION_BYTES[:8]

    idx = text.sh_offset
    matches = 0
    while True:
        pos = buf.find(pv_q0, idx, text.end_offset)
        if pos == -1:
            break
        idx = pos + 1
        if pos < text.sh_offset + 2:
            continue
        if (
            buf[pos - 2] not in (0x48, 0x49)
            or not (0xB8 <= buf[pos - 1] <= 0xBF)
        ):
            continue
        ins_va = text.sh_addr + (pos - 2 - text.sh_offset)
        bounds = find_enclosing_function(buf, elf, ins_va)
        if bounds is None:
            continue
        func_start, func_end = bounds
        try:
            insns = decode_function(buf, elf, func_start, func_end)
        except PatchError:
            continue
        idx_by_va = {ins.va: i for i, ins in enumerate(insns)}
        movabs_idx = idx_by_va.get(ins_va)
        if movabs_idx is None:
            continue
        targets = _collect_branch_targets(insns, func_start, func_end)
        if _has_patched_platform_insns(
            buf, elf, insns
        ) and _has_patched_trampoline(
            buf, elf, insns, movabs_idx, targets, func_start, func_end
        ):
            matches += 1
    return matches == 1


def plan_patches(buf: mmap.mmap) -> Tuple[str, List[Tuple[int, bytes]], Elf64]:
    """Return (status, patches, elf) for 'patched' or 'unpatched'."""
    _unpack_sso9(PLATFORM_BYTES, "PLATFORM_BYTES")
    _unpack_sso9(VERSION_BYTES, "VERSION_BYTES")
    elf = parse_elf64(buf)
    str_va = find_anchor_string_va(buf, elf)
    feat_va = find_feature_struct_va(buf, elf, str_va)
    xrefs = find_rip_lea_xrefs(buf, elf, feat_va)

    candidates: List[Tuple[int, List[Tuple[int, bytes]]]] = []
    for xref_va in xrefs:
        res = _analyze_candidate(buf, elf, xref_va)
        if res is not None:
            candidates.append(res)

    if len(candidates) == 1:
        # Ensure all patch byte ranges fit in .text and do not overlap.
        patches = sorted(candidates[0][1], key=lambda item: item[0])
        prev_end = elf.text.sh_addr
        for va, data in patches:
            if va < prev_end or va + len(data) > elf.text.end_addr:
                raise PatchError(
                    f"Patch range 0x{va:x}..0x{va + len(data):x} overlaps or "
                    f"escapes .text."
                )
            prev_end = va + len(data)
        return "unpatched", patches, elf

    if len(candidates) > 1:
        addrs = ", ".join(hex(c[0]) for c in candidates)
        raise PatchError(
            f"Ambiguous GetUserAgentMetadata() candidates: {addrs}."
        )

    if _is_already_patched(buf, elf):
        return "patched", [], elf

    raise PatchError(
        f"Could not locate GetUserAgentMetadata() among {len(xrefs)} "
        f"kUACHOverrideBlank xrefs."
    )


def _copy_from_fd(src_fd: int, dst: io.BufferedWriter) -> None:
    os.lseek(src_fd, 0, os.SEEK_SET)
    while True:
        chunk = os.read(src_fd, 4 * 1024 * 1024)
        if not chunk:
            break
        dst.write(chunk)


def apply_patches_atomic(
    path: str,
    elf: Elf64,
    patches: Sequence[Tuple[int, bytes]],
    mode: int,
    src_fd: Optional[int] = None,
) -> None:
    """Copy src_fd (or path) with patches to a temp file and replace path."""
    parent = os.path.dirname(os.path.abspath(path))
    fd, tmp_path = tempfile.mkstemp(prefix=".patch-uach-", dir=parent)
    owns_src = False
    try:
        if src_fd is None:
            src_fd, _ = _open_regular_nofollow(path)
            owns_src = True
        src_st = os.fstat(src_fd)
        if src_st.st_size != elf.file_size:
            raise PatchError("Target file size changed before patching.")
        with os.fdopen(fd, "wb") as dst:
            fd = -1
            _copy_from_fd(src_fd, dst)
            for va, data in patches:
                off = elf.vaddr_to_offset(va, len(data))
                if off is None:
                    raise PatchError(
                        f"Cannot map patch VA 0x{va:x} to file offset."
                    )
                dst.seek(off)
                dst.write(data)
            dst.flush()
            # Apply mode after writes so setuid/setgid bits are preserved.
            os.fchmod(dst.fileno(), mode)
            os.fsync(dst.fileno())
        cur_st = os.lstat(path)
        if (
            cur_st.st_dev != src_st.st_dev
            or cur_st.st_ino != src_st.st_ino
        ):
            raise PatchError("Target file was replaced during patching.")
        os.replace(tmp_path, path)
        tmp_path = ""
    finally:
        if owns_src and src_fd is not None:
            os.close(src_fd)
        if fd >= 0:
            os.close(fd)
        if tmp_path:
            try:
                os.unlink(tmp_path)
            except OSError:
                pass


def _open_regular_nofollow(path: str) -> Tuple[int, int]:
    flags = os.O_RDONLY | os.O_NOFOLLOW
    try:
        fd = os.open(path, flags)
    except OSError as exc:
        if exc.errno == errno.ELOOP:
            raise PatchError(f"Refusing to follow symlink: {path}") from exc
        raise PatchError(f"Cannot open {path}: {exc}") from exc
    try:
        st = os.fstat(fd)
    except BaseException:
        os.close(fd)
        raise
    if not stat.S_ISREG(st.st_mode):
        os.close(fd)
        raise PatchError(f"Target is not a regular file: {path}")
    return fd, stat.S_IMODE(st.st_mode)


def _build_parser() -> argparse.ArgumentParser:
    platform = PLATFORM_BYTES.decode("ascii", errors="replace")
    version = VERSION_BYTES.decode("ascii", errors="replace")
    parser = argparse.ArgumentParser(
        description=(
            "Patch embedder_support::GetUserAgentMetadata() in a Linux "
            "x86-64 Chrome binary so User-Agent Client Hints report "
            f'platform "{platform}" and platformVersion "{version}" with '
            "--user-agent."
        )
    )
    mode_grp = parser.add_mutually_exclusive_group()
    mode_grp.add_argument(
        "--check",
        action="store_true",
        help="Check without modifying: exit 0 if patched, 1 if unpatched, "
        "2 on error.",
    )
    mode_grp.add_argument(
        "--dry-run",
        action="store_true",
        help="Verify all patches can be applied without modifying the binary.",
    )
    parser.add_argument("path", metavar="CHROME_BINARY")
    return parser


def main(argv: Optional[Sequence[str]] = None) -> int:
    parser = _build_parser()
    args = parser.parse_args(argv)
    err_rc = 2 if args.check else 1

    try:
        fd, mode = _open_regular_nofollow(args.path)
        try:
            st = os.fstat(fd)
            if st.st_size == 0:
                raise PatchError("File is empty.")
            with mmap.mmap(fd, 0, access=mmap.ACCESS_READ) as mm:
                status, patches, elf = plan_patches(mm)

            if status == "patched":
                print(f"{args.path}: already patched.")
                return 0

            if args.check:
                print(f"{args.path}: unpatched ({len(patches)} edits ready).")
                return 1

            if args.dry_run:
                print(
                    f"{args.path}: dry-run OK ({len(patches)} edits ready): "
                    + ", ".join(f"0x{va:x}({len(d)}B)" for va, d in patches)
                )
                return 0

            apply_patches_atomic(args.path, elf, patches, mode, src_fd=fd)
        finally:
            os.close(fd)
        print(
            f"{args.path}: patched ({len(patches)} edits): "
            + ", ".join(f"0x{va:x}({len(d)}B)" for va, d in patches)
        )
        return 0
    except PatchError as exc:
        print(f"Error: {exc}", file=sys.stderr)
        return err_rc
    except OSError as exc:
        print(f"Error: {exc}", file=sys.stderr)
        return err_rc


if __name__ == "__main__":
    sys.exit(main())
