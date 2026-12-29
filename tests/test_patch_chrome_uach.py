#!/usr/bin/env python3
"""Unit tests for www-client/google-chrome/files/patch-chrome-uach.py."""

from __future__ import annotations

import contextlib
from dataclasses import dataclass, replace
import hashlib
import importlib.util
import io
import mmap
import os
from pathlib import Path
import struct
import subprocess
import sys
import tempfile
from typing import Any, cast
import unittest
from unittest import mock

sys.dont_write_bytecode = True

REPO_ROOT = Path(__file__).resolve().parent.parent
PATCHER_PATH = (
    REPO_ROOT
    / "www-client"
    / "google-chrome"
    / "files"
    / "patch-chrome-uach.py"
)

_SPEC = importlib.util.spec_from_file_location(
    "patch_chrome_uach", PATCHER_PATH
)
assert _SPEC is not None and _SPEC.loader is not None
patcher: Any = importlib.util.module_from_spec(_SPEC)
sys.modules["patch_chrome_uach"] = patcher
_SPEC.loader.exec_module(patcher)

# Virtual address layout for synthetic ELF64 binaries.
RODATA_VA = 0x1000
TEXT_VA = 0x2000
DATA_VA = 0x4000
FUNC2_VA = 0x2300

ANCHOR_DEFAULT = b"kUACHOverrideBlank\x00"


def _mov_byte_rbp(disp: int, val: int) -> bytes:
    return b"\xc6\x85" + struct.pack("<i", disp) + bytes([val])


def _mov_dword_rbp(disp: int, val: int) -> bytes:
    return b"\xc7\x85" + struct.pack("<i", disp) + struct.pack("<I", val)


def _mov_word_rbp(disp: int, val: int) -> bytes:
    return b"\x66\xc7\x85" + struct.pack("<i", disp) + struct.pack("<H", val)


def _lea_reg_rip(reg: int, ins_va: int, target_va: int) -> bytes:
    rex = 0x4C if reg >= 8 else 0x48
    modrm = ((reg & 7) << 3) | 0x05
    disp = target_va - (ins_va + 7)
    return bytes([rex, 0x8D, modrm]) + struct.pack("<i", disp)


def _lea_reg_rbp(reg: int, disp: int) -> bytes:
    rex = 0x4C if reg >= 8 else 0x48
    modrm = 0x80 | ((reg & 7) << 3) | 5
    return bytes([rex, 0x8D, modrm]) + struct.pack("<i", disp)


def _jcc_rel32(op2: int, ins_va: int, target_va: int) -> bytes:
    disp = target_va - (ins_va + 6)
    return bytes([0x0F, op2]) + struct.pack("<i", disp)


def _jmp_rel32(ins_va: int, target_va: int) -> bytes:
    disp = target_va - (ins_va + 5)
    return b"\xe9" + struct.pack("<i", disp)


@dataclass(frozen=True)
class UamFuncConfig:
    """Configuration for assembling a synthetic GetUserAgentMetadata()."""

    func_va: int = TEXT_VA
    base_disp: int = -0x1C0
    out_reg: int = 3
    src_reg: int = 14
    zero_reg: int = 1
    zero_xmm: int = 0
    resume_loads_scratch: bool = True
    resume_has_66: bool = False
    resume_sib_indexed: bool = False
    p3_movups_f3: bool = False
    linux_rex_w: bool = False
    ja_bad_target: bool = False
    rax_read_after_p1: bool = False
    dead_extra_branch_target: bool = False
    dead_small: bool = False
    jump_into_p1a: bool = False
    jump_into_p1b: bool = False
    jump_into_p3: bool = False
    include_linux: bool = True


@dataclass(frozen=True)
class SyntheticElfConfig:
    """Configuration for building a synthetic ELF64 Chrome test binary."""

    rodata: bytes = ANCHOR_DEFAULT
    use_relr: bool = False
    relr_bitmap: bool = False
    relr_bad_order: bool = False
    relr_entsize: int = 8
    rela_entsize: int = 24
    rela_bad_size: bool = False
    include_reloc: bool = True
    include_second_xref: bool = True
    duplicate_uam: bool = False
    elf_class: int = 2
    elf_data: int = 1
    e_machine: int = 62
    anchor_str_offset: int = 1
    uam: UamFuncConfig = UamFuncConfig()


@dataclass(frozen=True)
class _ElfSectionSpec:
    """Metadata and raw bytes for one ELF64 section."""

    name: str
    sh_type: int
    sh_flags: int
    sh_addr: int
    raw: bytes
    sh_addralign: int
    sh_entsize: int = 0


def _pad_buf_to(buf: bytearray, align: int, fill: int) -> None:
    while len(buf) % align != 0:
        buf.append(fill)


def _emit_patch1a(buf: bytearray, cfg: UamFuncConfig) -> tuple[int, int]:
    """Emit Patch 1A window (35B) and return (p1a_mid_va, ud2_jmp_off)."""
    buf.extend(_mov_byte_rbp(cfg.base_disp + 0x17, 5))  # 7B
    p1a_mid_va = cfg.func_va + len(buf)
    buf.extend(_lea_reg_rip(0, p1a_mid_va, RODATA_VA))  # 7B
    buf.extend(b"\x49\x39\xc7")  # cmp r15, rax (3B)
    ja_ok_off = len(buf)
    buf.extend(b"\x77\x10")  # ja +0x10 (2B -> lands on keep_lea)
    buf.extend(_lea_reg_rbp(1, cfg.base_disp + 5))  # lea rcx, [rbp+disp+5]
    buf.extend(b"\x48\x39\xc1")  # cmp rcx, rax (3B)
    ud2_jmp_off = len(buf)
    buf.extend(b"\x0f\x87\x00\x00\x00\x00")  # ja ud2 (6B)
    # Preserved lea r14, [rbp-0x288] (7B)
    buf.extend(_lea_reg_rbp(14, -0x288))
    if cfg.ja_bad_target:
        # Redirect ja into interior of Window A (backwards to p1a_mid_va).
        rel8 = (p1a_mid_va - (cfg.func_va + ja_ok_off + 2)) & 0xFF
        buf[ja_ok_off + 1] = rel8
    return p1a_mid_va, ud2_jmp_off


def _emit_patch1b_and_liveness(
    buf: bytearray, cfg: UamFuncConfig
) -> tuple[int, int, int | None]:
    """Emit Patch 1B ("Linux") and rax liveness tail."""
    p1b_va = cfg.func_va + len(buf)
    if cfg.include_linux:
        if cfg.linux_rex_w:
            buf.append(0x48)
        buf.extend(_mov_dword_rbp(cfg.base_disp, 0x756E694C))
        p1b_mid_va = cfg.func_va + len(buf)
        buf.extend(_mov_word_rbp(cfg.base_disp + 4, 0x0078))
    else:
        p1b_mid_va = cfg.func_va + len(buf)
        buf.extend(b"\x90" * 19)

    if cfg.rax_read_after_p1:
        buf.extend(b"\x48\x89\xc7")  # mov rdi, rax (reads rax!)
        return p1b_va, p1b_mid_va, None

    # cmp byte [r14+0x17], 0; js long_free (skipped); mov rax, [rbp+disp+16]
    buf.extend(b"\x41\x80\x7e\x17\x00")
    js_off = len(buf)
    buf.extend(b"\x0f\x88\x00\x00\x00\x00")
    buf.extend(b"\x48\x8b\x85" + struct.pack("<i", cfg.base_disp + 0x10))
    return p1b_va, p1b_mid_va, js_off


def _emit_interior_jumps(
    buf: bytearray,
    cfg: UamFuncConfig,
    p1a_mid_va: int,
    p1b_mid_va: int,
) -> tuple[int | None, int | None]:
    """Emit optional branches into patch/dead interiors for negative tests."""
    if cfg.jump_into_p1a:
        buf.extend(_jmp_rel32(cfg.func_va + len(buf), p1a_mid_va))
    if cfg.jump_into_p1b:
        buf.extend(_jmp_rel32(cfg.func_va + len(buf), p1b_mid_va))
    p3_mid_jmp_off = None
    if cfg.jump_into_p3:
        p3_mid_jmp_off = len(buf)
        buf.extend(b"\xe9\x00\x00\x00\x00")
    ext_dead_jmp_off = None
    if cfg.dead_extra_branch_target:
        ext_dead_jmp_off = len(buf)
        buf.extend(b"\xe9\x00\x00\x00\x00")
    return p3_mid_jmp_off, ext_dead_jmp_off


def _emit_resume_insn(buf: bytearray, cfg: UamFuncConfig) -> None:
    """Emit the resume instruction following Patch 3."""
    if cfg.resume_sib_indexed:
        # mov rdx, [r14 + rdx*8 + 0x58] (REX.WB=0x49, SIB=0xd6)
        buf.extend(b"\x49\x8b\x54\xd6\x58")
    elif cfg.resume_has_66:
        # mov dx, [src_reg + 0x58] (16-bit override; leaves upper bits live)
        buf.extend(
            b"\x66"
            + patcher._emit_rex(False, r=2, b=cfg.src_reg)
            + b"\x8b"
            + patcher._emit_modrm_disp(2, cfg.src_reg, 0x58)
        )
    elif cfg.resume_loads_scratch:
        buf.extend(
            patcher._emit_rex(True, r=2, b=cfg.src_reg)
            + b"\x8b"
            + patcher._emit_modrm_disp(2, cfg.src_reg, 0x58)
        )
    else:
        buf.extend(b"\x48\x83\xc2\x01")


def _emit_patch2_and_patch3(
    buf: bytearray, cfg: UamFuncConfig
) -> tuple[int, int]:
    """Emit Patch 2 branch, Patch 3 zeroing sequence, and resume insn."""
    # Patch 2: cmp r15b, 1; je dead_block
    buf.extend(b"\x41\x80\xff\x01")
    je_dead_off = len(buf)
    buf.extend(b"\x0f\x84\x00\x00\x00\x00")

    # Patch 3: zero [out+0x60..0x77] and [src+0x30..0x47]
    buf.extend(
        patcher._emit_mov_qword_mem_reg(cfg.out_reg, 0x70, cfg.zero_reg)
    )
    p3_mid_va = cfg.func_va + len(buf)
    if cfg.p3_movups_f3:
        buf.append(0xF3)  # movss instead of movups
    buf.extend(
        patcher._emit_movups_mem_xmm(cfg.out_reg, 0x60, cfg.zero_xmm)
    )
    buf.extend(
        patcher._emit_mov_qword_mem_reg(cfg.src_reg, 0x40, cfg.zero_reg)
    )
    buf.extend(
        patcher._emit_movups_mem_xmm(cfg.src_reg, 0x30, cfg.zero_xmm)
    )
    _emit_resume_insn(buf, cfg)
    return je_dead_off, p3_mid_va


def _emit_dead_block(
    buf: bytearray,
    cfg: UamFuncConfig,
    feat_va: int,
    epilogue_va: int,
) -> tuple[int, int]:
    """Emit the dead block anchored by lea rdi, [rip + feat_va]."""
    dead_va = cfg.func_va + len(buf)
    buf.extend(_lea_reg_rip(7, dead_va, feat_va))
    if cfg.dead_small:
        buf.extend(b"\xe8\x00\x00\x00\x00")  # call IsEnabled
        buf.extend(_jmp_rel32(cfg.func_va + len(buf), epilogue_va))
        return dead_va, dead_va + 7

    buf.extend(b"\xe8\x00\x00\x00\x00")  # call IsEnabled
    buf.extend(b"\x84\xc0")  # test al, al
    arm2_jcc_off = len(buf)
    buf.extend(b"\x75\x00")  # jne arm2
    buf.extend(_lea_reg_rbp(6, -0x2D0))
    buf.extend(b"\x48\x89\xdf")  # mov rdi, rbx
    buf.extend(b"\xe8\x00\x00\x00\x00")  # call copy_ctor
    buf.extend(_jmp_rel32(cfg.func_va + len(buf), epilogue_va))
    dead_mid_va = cfg.func_va + len(buf)
    buf[arm2_jcc_off + 1] = dead_mid_va - (cfg.func_va + arm2_jcc_off + 2)
    buf.extend(b"\xba\xe8\x00\x00\x00")  # mov edx, 0xe8
    buf.extend(b"\x48\x89\xdf")  # mov rdi, rbx
    buf.extend(b"\x31\xf6")  # xor esi, esi
    buf.extend(b"\xe8\x00\x00\x00\x00")  # call memset
    buf.extend(_jmp_rel32(cfg.func_va + len(buf), epilogue_va))
    return dead_va, dead_mid_va


def _patch_rel32_branches(
    buf: bytearray,
    func_va: int,
    fixups: list[tuple[int, int, int]],
) -> None:
    """Backpatch deferred rel32 branch displacements in place."""
    for instr_off, opcode_len, target_va in fixups:
        disp = target_va - (func_va + instr_off + opcode_len + 4)
        struct.pack_into("<i", buf, instr_off + opcode_len, disp)


def _build_uam_func(
    feat_va: int, cfg: UamFuncConfig = UamFuncConfig()
) -> bytes:
    """Assemble a synthetic GetUserAgentMetadata()-like x86-64 function."""
    buf = bytearray(b"\x55\x48\x89\xe5")  # push rbp; mov rbp, rsp
    p1a_mid_va, ud2_jmp_off = _emit_patch1a(buf, cfg)
    p1b_va, p1b_mid_va, js_off = _emit_patch1b_and_liveness(buf, cfg)
    p3_mid_jmp_off, ext_dead_jmp_off = _emit_interior_jumps(
        buf, cfg, p1a_mid_va, p1b_mid_va
    )
    je_dead_off, p3_mid_va = _emit_patch2_and_patch3(buf, cfg)

    epilogue_va = cfg.func_va + len(buf)
    buf.extend(b"\x5d\xc3")  # pop rbp; ret

    ud2_va = cfg.func_va + len(buf)
    buf.extend(b"\x0f\x0b")  # ud2

    long_free_va = cfg.func_va + len(buf)
    # Safe long-free block ending in call + jmp back to mov rax, [rbp+...]
    buf.extend(b"\x48\x8b\xbd" + struct.pack("<i", -0x288))  # mov rdi, [rbp..]
    buf.extend(b"\xe8\x00\x00\x00\x00")  # call free
    buf.extend(_jmp_rel32(cfg.func_va + len(buf), p1b_va + 19 + 5 + 6))

    dead_va, dead_mid_va = _emit_dead_block(buf, cfg, feat_va, epilogue_va)

    fixups: list[tuple[int, int, int]] = [
        (ud2_jmp_off, 2, ud2_va),
        (je_dead_off, 2, dead_va),
    ]
    if js_off is not None:
        fixups.append((js_off, 2, long_free_va))
    if p3_mid_jmp_off is not None:
        fixups.append((p3_mid_jmp_off, 1, p3_mid_va))
    if ext_dead_jmp_off is not None:
        fixups.append((ext_dead_jmp_off, 1, dead_mid_va))
    _patch_rel32_branches(buf, cfg.func_va, fixups)
    _pad_buf_to(buf, 16, 0xCC)
    return bytes(buf)


def _build_second_xref_func(feat_va: int, func_va: int = FUNC2_VA) -> bytes:
    """Assemble a dummy UserAgentOverride function referencing feat_va."""
    buf = bytearray()
    buf.extend(b"\x55\x48\x89\xe5")  # push rbp; mov rbp, rsp
    buf.extend(_lea_reg_rip(7, func_va + len(buf), feat_va))
    buf.extend(b"\xe8\x00\x00\x00\x00")  # call IsEnabled
    buf.extend(b"\x5d\xc3")  # pop rbp; ret
    _pad_buf_to(buf, 16, 0xCC)
    return bytes(buf)


def _build_text_section(feat_va: int, cfg: SyntheticElfConfig) -> bytes:
    """Assemble the synthetic .text section with optional duplicate/xref."""
    text = bytearray(_build_uam_func(feat_va, cfg.uam))
    if cfg.duplicate_uam:
        while (TEXT_VA + len(text)) % 16 != 0:
            text.append(0xCC)
        dup_va = TEXT_VA + len(text)
        dup_cfg = replace(cfg.uam, func_va=dup_va)
        text.extend(_build_uam_func(feat_va, dup_cfg))
    if cfg.include_second_xref:
        while (TEXT_VA + len(text)) < FUNC2_VA:
            text.append(0xCC)
        text.extend(_build_second_xref_func(feat_va, func_va=FUNC2_VA))
    return bytes(text)


def _build_reloc_section(
    feat_va: int, str_va: int, cfg: SyntheticElfConfig
) -> tuple[str, int, int, bytes]:
    """Build .rela.dyn or .relr.dyn section metadata and payload bytes."""
    rel_name = ".relr.dyn" if cfg.use_relr else ".rela.dyn"
    rel_type = 19 if cfg.use_relr else 4
    rel_entsize = cfg.relr_entsize if cfg.use_relr else cfg.rela_entsize
    rel_bytes = bytearray()
    if not cfg.include_reloc:
        return rel_name, rel_type, rel_entsize, bytes(rel_bytes)

    if cfg.use_relr:
        if cfg.relr_bad_order:
            rel_bytes.extend(struct.pack("<Q", 0x3))
        elif cfg.relr_bitmap:
            # Base even entry at DATA_VA, then bitmap marking bit 1 (+8).
            rel_bytes.extend(struct.pack("<Q", DATA_VA))
            rel_bytes.extend(struct.pack("<Q", (1 << 1) | 1))
        else:
            rel_bytes.extend(struct.pack("<Q", feat_va))
    else:
        ent = struct.pack("<QQq", feat_va, 8, str_va)
        if cfg.rela_entsize > 24:
            ent += b"\x00" * (cfg.rela_entsize - 24)
        rel_bytes.extend(ent)
        if cfg.rela_bad_size:
            rel_bytes.extend(b"\x00" * 4)
    return rel_name, rel_type, rel_entsize, bytes(rel_bytes)


def _pack_elf64(
    sections: list[_ElfSectionSpec], cfg: SyntheticElfConfig
) -> bytes:
    """Pack section payloads, section header table, and ELF64 header."""
    shstr_names = ["", *(s.name for s in sections), ".shstrtab"]
    shstr = bytearray()
    name_offs: list[int] = []
    for name in shstr_names:
        name_offs.append(len(shstr))
        shstr.extend(name.encode("utf-8") + b"\x00")

    payload = bytearray(64)
    sec_offs: list[int] = []
    for sec in sections:
        _pad_buf_to(payload, 16, 0)
        sec_offs.append(len(payload))
        payload.extend(sec.raw)
    shstr_off = len(payload)
    payload.extend(shstr)

    _pad_buf_to(payload, 8, 0)
    shoff = len(payload)

    shdrs: list[tuple[int, ...]] = [(0, 0, 0, 0, 0, 0, 0, 0, 0, 0)]
    for idx, sec in enumerate(sections, start=1):
        shdrs.append(
            (
                name_offs[idx],
                sec.sh_type,
                sec.sh_flags,
                sec.sh_addr,
                sec_offs[idx - 1],
                len(sec.raw),
                0,
                0,
                sec.sh_addralign,
                sec.sh_entsize,
            )
        )
    shdrs.append(
        (name_offs[-1], 3, 0, 0, shstr_off, len(shstr), 0, 0, 1, 0)
    )
    for sh in shdrs:
        payload.extend(struct.pack("<IIQQQQIIQQ", *sh))

    e_ident = (
        b"\x7fELF"
        + bytes([cfg.elf_class, cfg.elf_data, 1, 0])
        + b"\x00" * 8
    )
    struct.pack_into(
        "<16sHHIQQQIHHHHHH",
        payload,
        0,
        e_ident,
        3,  # ET_DYN
        cfg.e_machine,
        1,
        TEXT_VA,
        0,
        shoff,
        0,
        64,
        0,
        0,
        64,
        len(shdrs),
        len(sections) + 1,
    )
    return bytes(payload)


def build_synthetic_elf(
    cfg: SyntheticElfConfig = SyntheticElfConfig(),
) -> bytes:
    """Build a minimal valid ELF64 binary for testing patch-chrome-uach.py."""
    str_va = RODATA_VA + cfg.anchor_str_offset
    feat_va = DATA_VA + (8 if cfg.relr_bitmap else 0)
    data_bytes = bytearray(0x20)
    if cfg.use_relr and cfg.include_reloc:
        struct.pack_into("<Q", data_bytes, feat_va - DATA_VA, str_va)

    text = _build_text_section(feat_va, cfg)
    rel_name, rel_type, rel_entsize, rel_bytes = _build_reloc_section(
        feat_va, str_va, cfg
    )
    sections = [
        _ElfSectionSpec(".rodata", 1, 2, RODATA_VA, cfg.rodata, 16),
        _ElfSectionSpec(".text", 1, 6, TEXT_VA, text, 16),
        _ElfSectionSpec(
            ".data.rel.ro", 1, 3, DATA_VA, bytes(data_bytes), 8
        ),
        _ElfSectionSpec(
            rel_name, rel_type, 2, 0, rel_bytes, 8, rel_entsize
        ),
    ]
    return _pack_elf64(sections, cfg)


def _sha256(path: Path) -> str:
    return hashlib.sha256(path.read_bytes()).hexdigest()


class TestPatchChromeUach(unittest.TestCase):
    def _write_temp(self, td: str, name: str, data: bytes, mode: int = 0o755
                    ) -> Path:
        p = Path(td) / name
        p.write_bytes(data)
        os.chmod(p, mode)
        return p

    def _assert_fail_closed(
        self,
        data: bytes,
        expected_error: str,
        *,
        expected_rc: int = 1,
        cli_args: tuple[str, ...] = (),
    ) -> None:
        with tempfile.TemporaryDirectory() as td:
            p = self._write_temp(td, "chrome", data)
            err = io.StringIO()
            with contextlib.redirect_stderr(err):
                rc = patcher.main([*cli_args, str(p)])
        self.assertEqual(rc, expected_rc)
        self.assertIn(expected_error, err.getvalue())

    def test_round_trip_rela_check_dry_run_idempotent(self) -> None:
        raw = build_synthetic_elf(SyntheticElfConfig(use_relr=False))
        with tempfile.TemporaryDirectory() as td:
            p = self._write_temp(td, "chrome", raw, mode=0o751)
            orig_hash = _sha256(p)

            # --check on unpatched -> exit 1
            out = io.StringIO()
            with contextlib.redirect_stdout(out):
                rc = patcher.main(["--check", str(p)])
            self.assertEqual(rc, 1)
            self.assertIn("unpatched", out.getvalue())

            # --dry-run -> exit 0, untouched
            out = io.StringIO()
            with contextlib.redirect_stdout(out):
                rc = patcher.main(["--dry-run", str(p)])
            self.assertEqual(rc, 0)
            self.assertIn("dry-run OK", out.getvalue())
            self.assertEqual(_sha256(p), orig_hash)

            # Patch mode -> exit 0, preserves mode, updates bytes
            out = io.StringIO()
            with contextlib.redirect_stdout(out):
                rc = patcher.main([str(p)])
            self.assertEqual(rc, 0)
            self.assertEqual(os.stat(p).st_mode & 0o777, 0o751)
            patched_hash = _sha256(p)
            self.assertNotEqual(patched_hash, orig_hash)

            patched_bytes = p.read_bytes()
            self.assertIn(b"Chrome O", patched_bytes)
            self.assertIn(b"14541.0.", patched_bytes)
            self.assertNotIn(b"Linu", patched_bytes)

            # --check on patched -> exit 0
            out = io.StringIO()
            with contextlib.redirect_stdout(out):
                rc = patcher.main(["--check", str(p)])
            self.assertEqual(rc, 0)
            self.assertIn("already patched", out.getvalue())

            # Re-running patch mode is idempotent.
            out = io.StringIO()
            with contextlib.redirect_stdout(out):
                rc = patcher.main([str(p)])
            self.assertEqual(rc, 0)
            self.assertEqual(_sha256(p), patched_hash)

    def test_round_trip_relr_even_and_bitmap(self) -> None:
        for bitmap in (False, True):
            with self.subTest(bitmap=bitmap):
                raw = build_synthetic_elf(
                    SyntheticElfConfig(use_relr=True, relr_bitmap=bitmap)
                )
                with tempfile.TemporaryDirectory() as td:
                    p = self._write_temp(td, "chrome", raw)
                    with contextlib.redirect_stdout(io.StringIO()):
                        self.assertEqual(patcher.main([str(p)]), 0)
                        self.assertEqual(patcher.main(["--check", str(p)]), 0)

    def test_non_default_registers(self) -> None:
        # Use out_reg=r12, src_reg=r13, zero_reg=r8, zero_xmm=1, disp=-0x200
        raw = build_synthetic_elf(
            SyntheticElfConfig(
                uam=UamFuncConfig(
                    base_disp=-0x200,
                    out_reg=12,
                    src_reg=13,
                    zero_reg=8,
                    zero_xmm=1,
                )
            )
        )
        with tempfile.TemporaryDirectory() as td:
            p = self._write_temp(td, "chrome", raw)
            with contextlib.redirect_stdout(io.StringIO()):
                self.assertEqual(patcher.main([str(p)]), 0)
                self.assertEqual(patcher.main(["--check", str(p)]), 0)

    def test_fail_closed_elf_header_errors(self) -> None:
        overflow_shdr = bytearray(build_synthetic_elf())
        shoff = struct.unpack_from("<Q", overflow_shdr, 40)[0]
        # Set .data.rel.ro (section 3) sh_addr near 2**64 so addr+size wraps.
        struct.pack_into(
            "<Q", overflow_shdr, shoff + 3 * 64 + 16, (1 << 64) - 8
        )
        cases = [
            ("empty", b"", "File is empty"),
            ("non_elf", b"not-an-elf" * 10, "Not an ELF binary"),
            (
                "truncated",
                b"\x7fELF" + b"\x00" * 10,
                "too small to be an ELF64 binary",
            ),
            (
                "elf32",
                build_synthetic_elf(SyntheticElfConfig(elf_class=1)),
                "Unsupported ELF class 1",
            ),
            (
                "big_endian",
                build_synthetic_elf(SyntheticElfConfig(elf_data=2)),
                "Unsupported ELF endianness",
            ),
            (
                "arm64",
                build_synthetic_elf(SyntheticElfConfig(e_machine=183)),
                "Unsupported ELF machine 183",
            ),
            (
                "shdr_past_eof",
                build_synthetic_elf()[:-4],
                "Section header table extends past end of file",
            ),
            (
                "addr_overflow",
                bytes(overflow_shdr),
                "virtual address range overflows",
            ),
        ]
        for label, data, expected in cases:
            with self.subTest(label=label):
                self._assert_fail_closed(
                    data, expected, expected_rc=2, cli_args=("--check",)
                )

    def test_fail_closed_anchor_and_reloc_errors(self) -> None:
        cases = [
            (
                "missing_anchor",
                build_synthetic_elf(SyntheticElfConfig(rodata=b"nope\x00")),
                "UACHOverrideBlank' string in .rodata, found 0",
            ),
            (
                "duplicate_anchor",
                build_synthetic_elf(
                    SyntheticElfConfig(
                        rodata=(
                            b"kUACHOverrideBlank\x00kUACHOverrideBlank\x00"
                        )
                    )
                ),
                "UACHOverrideBlank' string in .rodata, found 2",
            ),
            (
                "missing_reloc",
                build_synthetic_elf(SyntheticElfConfig(include_reloc=False)),
                "relocation referencing UACHOverrideBlank, found 0",
            ),
            (
                "bad_rela_entsize",
                build_synthetic_elf(
                    SyntheticElfConfig(use_relr=False, rela_entsize=16)
                ),
                "Invalid SHT_RELA sh_entsize 16",
            ),
            (
                "bad_rela_size",
                build_synthetic_elf(
                    SyntheticElfConfig(use_relr=False, rela_bad_size=True)
                ),
                "size is not a multiple of sh_entsize",
            ),
            (
                "bad_relr_entsize",
                build_synthetic_elf(
                    SyntheticElfConfig(use_relr=True, relr_entsize=16)
                ),
                "Invalid SHT_RELR sh_entsize 16",
            ),
            (
                "bad_relr_order",
                build_synthetic_elf(
                    SyntheticElfConfig(use_relr=True, relr_bad_order=True)
                ),
                "bitmap before address",
            ),
        ]
        for label, data, expected in cases:
            with self.subTest(label=label):
                self._assert_fail_closed(data, expected)

    def test_fail_closed_cfg_and_liveness_errors(self) -> None:
        cases = [
            (
                "no_linux",
                build_synthetic_elf(
                    SyntheticElfConfig(uam=UamFuncConfig(include_linux=False))
                ),
                "Could not locate GetUserAgentMetadata()",
            ),
            (
                "duplicate_uam",
                build_synthetic_elf(SyntheticElfConfig(duplicate_uam=True)),
                "Ambiguous GetUserAgentMetadata() candidates",
            ),
            (
                "small_dead",
                build_synthetic_elf(
                    SyntheticElfConfig(uam=UamFuncConfig(dead_small=True))
                ),
                "is too small (",
            ),
            (
                "ext_dead_jmp",
                build_synthetic_elf(
                    SyntheticElfConfig(
                        uam=UamFuncConfig(dead_extra_branch_target=True)
                    )
                ),
                "External branch targets dead block interior",
            ),
            (
                "jmp_p1a",
                build_synthetic_elf(
                    SyntheticElfConfig(uam=UamFuncConfig(jump_into_p1a=True))
                ),
                "Patch 1A window",
            ),
            (
                "jmp_p1b",
                build_synthetic_elf(
                    SyntheticElfConfig(uam=UamFuncConfig(jump_into_p1b=True))
                ),
                "Patch 1B window",
            ),
            (
                "jmp_p3",
                build_synthetic_elf(
                    SyntheticElfConfig(uam=UamFuncConfig(jump_into_p3=True))
                ),
                "Patch 3 window",
            ),
            (
                "rax_live",
                build_synthetic_elf(
                    SyntheticElfConfig(
                        uam=UamFuncConfig(rax_read_after_p1=True)
                    )
                ),
                "Cannot verify rax is dead",
            ),
            (
                "no_safe_scratch",
                build_synthetic_elf(
                    SyntheticElfConfig(
                        uam=UamFuncConfig(resume_loads_scratch=False)
                    )
                ),
                "does not overwrite a safe scratch register",
            ),
            (
                "resume_has_66",
                build_synthetic_elf(
                    SyntheticElfConfig(uam=UamFuncConfig(resume_has_66=True))
                ),
                "does not overwrite a safe scratch register",
            ),
            (
                "resume_sib_indexed",
                build_synthetic_elf(
                    SyntheticElfConfig(
                        uam=UamFuncConfig(resume_sib_indexed=True)
                    )
                ),
                "does not overwrite a safe scratch register",
            ),
            (
                "p3_movups_f3",
                build_synthetic_elf(
                    SyntheticElfConfig(uam=UamFuncConfig(p3_movups_f3=True))
                ),
                "Could not find platform_version return-move block",
            ),
            (
                "linux_rex_w",
                build_synthetic_elf(
                    SyntheticElfConfig(uam=UamFuncConfig(linux_rex_w=True))
                ),
                "Could not locate GetUserAgentMetadata()",
            ),
            (
                "ja_bad_target",
                build_synthetic_elf(
                    SyntheticElfConfig(uam=UamFuncConfig(ja_bad_target=True))
                ),
                "Unexpected ja target in Patch 1A",
            ),
        ]
        for label, data, expected in cases:
            with self.subTest(label=label):
                self._assert_fail_closed(data, expected)

    def test_symlink_and_directory_rejected(self) -> None:
        raw = build_synthetic_elf()
        with tempfile.TemporaryDirectory() as td:
            real = self._write_temp(td, "real", raw)
            link = Path(td) / "link"
            os.symlink(real, link)
            err = io.StringIO()
            with contextlib.redirect_stderr(err):
                self.assertEqual(patcher.main([str(link)]), 1)
            self.assertIn("symlink", err.getvalue())

            err = io.StringIO()
            with contextlib.redirect_stderr(err):
                self.assertEqual(patcher.main([td]), 1)
            self.assertIn("regular file", err.getvalue())

    def test_already_patched_rejects_unrelated_bytes(self) -> None:
        # Build a decoy with movups + movabs "14541.0." + bare 0x09 byte,
        # without the real Patch 1/Patch 3 instruction sequences.
        raw = build_synthetic_elf(
            SyntheticElfConfig(uam=UamFuncConfig(include_linux=False))
        )
        data = bytearray(raw)
        buf = bytearray(b"\x55\x48\x89\xe5")
        buf.extend(b"\x0f\x11\x43\x60")  # movups [rbx+0x60], xmm0
        buf.extend(b"\x48\xba" + b"14541.0.")  # movabs rdx, "14541.0."
        buf.extend(b"\x09\x00")  # bare 0x09 byte
        buf.extend(b"\x5d\xc3")
        # Replace .text with the decoy function.
        shoff = struct.unpack_from("<Q", data, 40)[0]
        t_off = struct.unpack_from("<Q", data, shoff + 2 * 64 + 24)[0]
        t_sz = struct.unpack_from("<Q", data, shoff + 2 * 64 + 32)[0]
        buf.extend(b"\xcc" * max(0, t_sz - len(buf)))
        data[t_off:t_off + t_sz] = buf[:t_sz]
        self._assert_fail_closed(
            bytes(data),
            "Could not locate GetUserAgentMetadata() among 0",
            expected_rc=2,
            cli_args=("--check",),
        )

    def test_fchmod_after_write_and_toctou_rejected(self) -> None:
        raw = build_synthetic_elf()
        with tempfile.TemporaryDirectory() as td:
            p = self._write_temp(td, "chrome", raw, mode=0o751)
            with open(p, "rb") as f:
                with mmap.mmap(f.fileno(), 0, access=mmap.ACCESS_READ) as mm:
                    _status, patches, elf = patcher.plan_patches(mm)

            events: list[str] = []
            real_copy = patcher._copy_from_fd
            real_fchmod = os.fchmod
            real_fsync = os.fsync

            def track_copy(src_fd: int, dst: io.BufferedWriter) -> None:
                events.append("copy")
                real_copy(src_fd, dst)

            def track_fchmod(fd: int, mode: int) -> None:
                events.append("fchmod")
                real_fchmod(fd, mode)

            def track_fsync(fd: int) -> None:
                events.append("fsync")
                real_fsync(fd)

            with (
                mock.patch.object(patcher, "_copy_from_fd", track_copy),
                mock.patch.object(patcher.os, "fchmod", track_fchmod),
                mock.patch.object(patcher.os, "fsync", track_fsync),
            ):
                patcher.apply_patches_atomic(str(p), elf, patches, 0o751)
            self.assertEqual(events, ["copy", "fchmod", "fsync"])

            # Simulate target replacement between open and os.replace.
            orig_fd, _ = patcher._open_regular_nofollow(str(p))
            try:
                other = self._write_temp(td, "other", raw)
                os.replace(other, p)
                with self.assertRaises(patcher.PatchError):
                    patcher.apply_patches_atomic(
                        str(p), elf, patches, 0o751, src_fd=orig_fd
                    )
            finally:
                os.close(orig_fd)
            leftovers = [
                n for n in os.listdir(td) if n.startswith(".patch-uach-")
            ]
            self.assertEqual(leftovers, [])

    def test_atomic_failure_cleans_up_temp_file(self) -> None:
        raw = build_synthetic_elf()
        with tempfile.TemporaryDirectory() as td:
            p = self._write_temp(td, "chrome", raw)
            orig_hash = _sha256(p)
            with open(p, "rb") as f:
                with mmap.mmap(f.fileno(), 0, access=mmap.ACCESS_READ) as mm:
                    status, patches, elf = patcher.plan_patches(mm)
            self.assertEqual(status, "unpatched")
            with mock.patch.object(
                patcher.os, "replace", side_effect=OSError("disk full")
            ):
                with self.assertRaises(OSError):
                    patcher.apply_patches_atomic(str(p), elf, patches, 0o755)
            self.assertEqual(_sha256(p), orig_hash)
            leftovers = [
                n for n in os.listdir(td) if n.startswith(".patch-uach-")
            ]
            self.assertEqual(leftovers, [])

    def _decode_insns(self, code: bytes) -> list[Any]:
        sec = patcher.Section(".text", 1, 6, TEXT_VA, 0, len(code), 0)
        elf = patcher.Elf64(len(code), [sec], sec, sec, [sec])
        insns: list[Any] = []
        with tempfile.TemporaryFile() as f:
            f.write(code)
            f.flush()
            with mmap.mmap(f.fileno(), 0, access=mmap.ACCESS_READ) as mm:
                va = TEXT_VA
                while va < TEXT_VA + len(code):
                    ins = patcher.decode_insn(mm, elf, va)
                    insns.append(ins)
                    va += ins.size
        return insns

    def test_decode_insn_67_uses_32bit_modrm_and_sib(self) -> None:
        # 67 8b 04 24: mov eax, [esp] (4 bytes, SIB=0x24, disp=0).
        ins_sib = self._decode_insns(b"\x67\x8b\x04\x24")[0]
        self.assertEqual(ins_sib.size, 4)
        self.assertEqual(ins_sib.sib, 0x24)
        self.assertEqual(ins_sib.disp, 0)
        self.assertTrue(ins_sib.has_67)

        # 67 8b 06: mov eax, [esi] (3 bytes, disp=0; trailing bytes must not
        # be consumed as a 16-bit disp16).
        insns = self._decode_insns(b"\x67\x8b\x06\x90\x90")
        self.assertEqual(len(insns), 3)
        self.assertEqual(insns[0].size, 3)
        self.assertIsNone(insns[0].sib)
        self.assertEqual(insns[0].disp, 0)
        self.assertTrue(insns[0].has_67)

    def test_verify_reg_dead_after_patch1_cmp_80_operands(self) -> None:
        # mov rax, [rbp-0x1b0] overwrites rax safely.
        kill_rax = b"\x48\x8b\x85" + struct.pack("<i", -0x1B0)

        rejected = [
            ("sib_rsp_plus_rax", b"\x80\x3c\x04\x00"),
            ("redundant_sib_rax", b"\x80\x3c\x20\x00"),
            ("reg_ah_mod3", b"\x80\xfc\x00"),
        ]
        for label, cmp_bytes in rejected:
            with self.subTest(rejected=label):
                insns = self._decode_insns(cmp_bytes + kill_rax)
                with self.assertRaises(patcher.PatchError):
                    patcher._verify_reg_dead_after_patch1(insns, 0)

        accepted = [
            ("sib_rsp_disp", b"\x80\x7c\x24\x17\x00"),
            ("r14_disp", b"\x41\x80\x7e\x17\x00"),
        ]
        for label, cmp_bytes in accepted:
            with self.subTest(accepted=label):
                insns = self._decode_insns(cmp_bytes + kill_rax)
                patcher._verify_reg_dead_after_patch1(insns, 0)

    def test_rejects_invalid_sso_lengths_and_nul_bytes(self) -> None:
        raw = build_synthetic_elf()
        cases = [
            ("platform_8b", "PLATFORM_BYTES", b"Chrome O"),
            ("platform_10b", "PLATFORM_BYTES", b"Chrome OS!"),
            ("platform_11b", "PLATFORM_BYTES", b"Chrome OS!!"),
            ("platform_nul", "PLATFORM_BYTES", b"Chrome\x00OS"),
            ("version_8b", "VERSION_BYTES", b"14541.0."),
            ("version_10b", "VERSION_BYTES", b"15117.11.0"),
            ("version_11b", "VERSION_BYTES", b"15117.111.0"),
            ("version_nul", "VERSION_BYTES", b"14541\x000.0"),
        ]
        with tempfile.TemporaryDirectory() as td:
            p = self._write_temp(td, "chrome", raw)
            orig_hash = _sha256(p)
            for label, attr, bad_val in cases:
                with self.subTest(label=label):
                    with self.assertRaises(patcher.PatchError):
                        patcher._unpack_sso9(bad_val, attr)
                    err = io.StringIO()
                    with (
                        mock.patch.object(patcher, attr, bad_val),
                        contextlib.redirect_stderr(err),
                    ):
                        rc = patcher.main([str(p)])
                    self.assertEqual(rc, 1)
                    self.assertIn("Error:", err.getvalue())
                    self.assertEqual(_sha256(p), orig_hash)

    def test_idempotency_rejects_mutated_patch_or_jump(self) -> None:
        raw = build_synthetic_elf()
        with tempfile.TemporaryDirectory() as td:
            p = self._write_temp(td, "chrome", raw)
            with contextlib.redirect_stdout(io.StringIO()):
                self.assertEqual(patcher.main([str(p)]), 0)
            patched = p.read_bytes()

            # Mutate the last character of Patch 1A's platform word store.
            mut_p1a = bytearray(patched)
            p1a_needle = b"Chrome O"
            p1a_pos = mut_p1a.index(p1a_needle)
            word_pos = mut_p1a.index(b"S\x00", p1a_pos)
            mut_p1a[word_pos] = ord("X")

            # Mutate the last character of Patch 3's version word store.
            mut_p3 = bytearray(patched)
            p3_needle = b"14541.0."
            p3_pos = mut_p3.index(p3_needle)
            vword_pos = mut_p3.index(b"0\x00", p3_pos)
            mut_p3[vword_pos] = ord("9")

            # Mutate Patch 3's trailing jmp rel32 to jump outside the function.
            mut_jmp = bytearray(patched)
            jmp_pos = mut_jmp.index(b"\xe9", p3_pos + 8)
            struct.pack_into("<i", mut_jmp, jmp_pos + 1, 0x1000)

            for label, mutated in (
                ("mutated_p1a", bytes(mut_p1a)),
                ("mutated_p3_body", bytes(mut_p3)),
                ("out_of_bounds_jmp", bytes(mut_jmp)),
            ):
                with self.subTest(label=label):
                    mp = self._write_temp(td, f"{label}.bin", mutated)
                    err = io.StringIO()
                    with contextlib.redirect_stderr(err):
                        rc = patcher.main(["--check", str(mp)])
                    self.assertEqual(rc, 2)
                    self.assertIn("Error:", err.getvalue())

    def test_scan_relr_edge_cases(self) -> None:
        def run_relr(
            raw: bytes,
            relr_sec: Any,
            alloc_secs: list[Any],
            target_va: int,
        ) -> list[int]:
            elf = patcher.Elf64(
                len(raw),
                [relr_sec, *alloc_secs],
                alloc_secs[0],
                alloc_secs[0],
                alloc_secs,
            )
            with tempfile.TemporaryFile() as f:
                f.write(raw)
                f.flush()
                with mmap.mmap(
                    f.fileno(), 0, access=mmap.ACCESS_READ
                ) as mm:
                    return cast(
                        list[int],
                        patcher._scan_relr_section(
                            mm, elf, relr_sec, target_va
                        ),
                    )

        target_va = RODATA_VA + 0x10
        needle = struct.pack("<Q", target_va)

        # Empty .relr.dyn returns [].
        data_sec = patcher.Section(".data", 1, 3, DATA_VA, 0, 64, 0)
        empty_relr = patcher.Section(".relr.dyn", 19, 2, 0, 0, 0, 8)
        self.assertEqual(
            run_relr(b"\x00" * 64, empty_relr, [data_sec], target_va), []
        )

        # Multiple bitmap hits, direct even hit, unaligned decoy, unset bit,
        # and out-of-range target.
        data = bytearray(0x600)
        for rel in (0x00, 0x08, 0x10, 0x18, 0x23, 0x1F8, 0x208, 0x500):
            data[rel:rel + 8] = needle
        # Even entry at DATA_VA (+0x00), bitmap 1 sets bits 0 (+0x08),
        # 2 (+0x18), 3 (+0x20), and 62 (+0x1F8) while leaving bit 1 (+0x10)
        # unset; bitmap 2 sets bit 1 (+0x208).
        bm1 = (1 << 1) | (1 << 3) | (1 << 4) | (1 << 63) | 1
        bm2 = (1 << 2) | 1
        relr_bytes = struct.pack("<3Q", DATA_VA, bm1, bm2)
        raw = bytes(data) + relr_bytes
        data_sec = patcher.Section(".data", 1, 3, DATA_VA, 0, len(data), 0)
        relr_sec = patcher.Section(
            ".relr.dyn", 19, 2, 0, len(data), len(relr_bytes), 8
        )
        self.assertEqual(
            run_relr(raw, relr_sec, [data_sec], target_va),
            [
                DATA_VA,
                DATA_VA + 0x08,
                DATA_VA + 0x18,
                DATA_VA + 0x1F8,
                DATA_VA + 0x208,
            ],
        )

        # Target only present outside [min_va, max_va) returns [].
        out_data = bytearray(0x600)
        out_data[0x500:0x508] = needle
        out_relr = struct.pack("<Q", DATA_VA)
        out_raw = bytes(out_data) + out_relr
        out_relr_sec = patcher.Section(
            ".relr.dyn", 19, 2, 0, len(out_data), len(out_relr), 8
        )
        self.assertEqual(
            run_relr(out_raw, out_relr_sec, [data_sec], target_va), []
        )

        # Overlapping alloc_sections must not duplicate hits.
        overlap_a = patcher.Section(".data.a", 1, 3, DATA_VA, 0, 0x40, 0)
        overlap_b = patcher.Section(
            ".data.b", 1, 3, DATA_VA + 0x08, 0x08, 0x40, 0
        )
        single_relr = struct.pack("<2Q", DATA_VA, (1 << 1) | 1)
        ov_raw = bytes(data[:0x48]) + single_relr
        ov_relr_sec = patcher.Section(
            ".relr.dyn", 19, 2, 0, 0x48, len(single_relr), 8
        )
        self.assertEqual(
            run_relr(ov_raw, ov_relr_sec, [overlap_a, overlap_b], target_va),
            [DATA_VA, DATA_VA + 0x08],
        )

        # Overlapping repeating needle bytes (idx = pos + 1).
        rep_target = 0x0101010101010101
        rep_data = b"\x01" * 24
        rep_relr = struct.pack("<2Q", DATA_VA, (1 << 1) | (1 << 2) | 1)
        rep_raw = rep_data + rep_relr
        rep_data_sec = patcher.Section(".data", 1, 3, DATA_VA, 0, 24, 0)
        rep_relr_sec = patcher.Section(
            ".relr.dyn", 19, 2, 0, 24, len(rep_relr), 8
        )
        self.assertEqual(
            run_relr(rep_raw, rep_relr_sec, [rep_data_sec], rep_target),
            [DATA_VA, DATA_VA + 8, DATA_VA + 16],
        )

    def test_find_rip_lea_xrefs_edge_cases(self) -> None:
        def run_lea(
            code: bytes,
            text_va: int,
            target_va: int,
            text_off: int = 16,
        ) -> list[int]:
            raw = (b"\xcc" * text_off) + code
            sec = patcher.Section(
                ".text", 1, 6, text_va, text_off, len(code), 0
            )
            elf = patcher.Elf64(len(raw), [sec], sec, sec, [sec])
            with tempfile.TemporaryFile() as f:
                f.write(raw)
                f.flush()
                with mmap.mmap(
                    f.fileno(), 0, access=mmap.ACCESS_READ
                ) as mm:
                    return cast(
                        list[int],
                        patcher.find_rip_lea_xrefs(mm, elf, target_va),
                    )

        def ref_scan(code: bytes, text_va: int, target_va: int) -> list[int]:
            out: list[int] = []
            for i in range(max(0, len(code) - 6)):
                if (
                    code[i] in (0x48, 0x4C)
                    and code[i + 1] == 0x8D
                    and (code[i + 2] & 0xC7) == 0x05
                ):
                    (disp,) = struct.unpack_from("<i", code, i + 3)
                    if text_va + i + 7 + disp == target_va:
                        out.append(text_va + i)
            return out

        # Short .text (< 7 bytes) returns [].
        for n in (1, 6):
            self.assertEqual(run_lea(b"\x90" * n, TEXT_VA, DATA_VA), [])

        # Positive/negative displacements, 64 KiB page boundaries, both REX
        # prefixes, and decoys verified against reference scan.
        base_va = 0x100000
        target_va = 0x110020
        code = bytearray(b"\x90" * 0x20100)
        placements = [
            (0x00019, 0),   # disp = +0x10000 (0x48)
            (0x00020, 8),   # disp = +0xFFFF  (0x4C)
            (0x10019, 7),   # disp = 0        (0x48)
            (0x10020, 15),  # disp = -7       (0x4C)
            (0x20019, 3),   # disp = -0x10000 (0x48)
            (0x20020, 11),  # disp = -0x10007 (0x4C)
        ]
        for off, reg in placements:
            code[off:off + 7] = _lea_reg_rip(reg, base_va + off, target_va)
        # Non-matching decoys (wrong REX 0x49, non-RIP ModRM 0x45).
        decoy = bytearray(_lea_reg_rip(0, base_va + 0x100, target_va))
        decoy[0] = 0x49
        code[0x100:0x107] = decoy
        decoy2 = bytearray(_lea_reg_rip(0, base_va + 0x120, target_va))
        decoy2[2] = 0x45
        code[0x120:0x127] = decoy2

        expected = [base_va + off for off, _ in placements]
        self.assertEqual(run_lea(bytes(code), base_va, target_va), expected)
        self.assertEqual(ref_scan(bytes(code), base_va, target_va), expected)

        # Exact disp == -1 and disp == -0x10001 boundaries.
        for disp in (-1, -0x10001):
            with self.subTest(disp=disp):
                ins = _lea_reg_rip(0, base_va, base_va + 7 + disp)
                self.assertEqual(
                    run_lea(ins, base_va, base_va + 7 + disp), [base_va]
                )

        # Signed 32-bit displacement limits.
        hi_base = 0x100000000
        for disp, should_hit in (
            (0x7FFFFFFF, True),
            (0x80000000, False),
            (-0x80000000, True),
            (-0x80000001, False),
        ):
            with self.subTest(limit_disp=disp):
                if should_hit:
                    ins = _lea_reg_rip(0, hi_base, hi_base + 7 + disp)
                    want = [hi_base]
                else:
                    ins = b"\x48\x8d\x05" + struct.pack("<I", disp & 0xFFFFFFFF)
                    want = []
                self.assertEqual(
                    run_lea(ins, hi_base, hi_base + 7 + disp), want
                )

        # Overlapping high-16-bit byte runs (b"\x00\x00" and b"\xff\xff").
        for fill, disp in ((0x00, 0x00000000), (0xFF, -0x00000001)):
            with self.subTest(fill=hex(fill)):
                buf = bytearray([fill] * 32)
                off = 8
                tgt = base_va + off + 7 + disp
                buf[off:off + 7] = _lea_reg_rip(12, base_va + off, tgt)
                self.assertEqual(
                    run_lea(bytes(buf), base_va, tgt), [base_va + off]
                )

    def test_cli_help(self) -> None:
        proc = subprocess.run(
            [sys.executable, "-B", str(PATCHER_PATH), "--help"],
            capture_output=True,
            check=False,
            text=True,
        )
        self.assertEqual(proc.returncode, 0)
        self.assertIn("--check", proc.stdout)
        self.assertIn("--dry-run", proc.stdout)
        self.assertIn("CHROME_BINARY", proc.stdout)
        self.assertIn(patcher.PLATFORM_BYTES.decode("ascii"), proc.stdout)
        self.assertIn(patcher.VERSION_BYTES.decode("ascii"), proc.stdout)

        with (
            mock.patch.object(patcher, "PLATFORM_BYTES", b"Test OS 9"),
            mock.patch.object(patcher, "VERSION_BYTES", b"99999.0.0"),
        ):
            desc = patcher._build_parser().description or ""
        self.assertIn('"Test OS 9"', desc)
        self.assertIn('"99999.0.0"', desc)

    def test_match_insn_predicates(self) -> None:
        # mov [rbp-0x10], r8  -> 4c 89 45 f0 (REX.WR=0x4C, op=0x89)
        ins_rbp = self._decode_insns(b"\x4c\x89\x45\xf0")[0]
        self.assertTrue(
            patcher._match_insn(
                ins_rbp,
                opcode=0x89,
                opcodes=(0x89, 0x8B),
                rex_w=True,
                rex_b=False,
                rbp_disp=True,
                reg_disp=True,
                modrm_reg=8,
                modrm_reg_raw=0,
                modrm_rm=patcher.RBP,
                disp=-0x10,
            )
        )
        # Negative cases on opcode, opcodes, twobyte, has_66, REX, ModRM, disp.
        self.assertFalse(patcher._match_insn(ins_rbp, opcode=0x8B))
        self.assertFalse(patcher._match_insn(ins_rbp, opcodes=(0x8B, 0x8D)))
        self.assertFalse(patcher._match_insn(ins_rbp, twobyte=True))
        self.assertFalse(patcher._match_insn(ins_rbp, has_66=True))
        self.assertFalse(patcher._match_insn(ins_rbp, rex_w=False))
        self.assertFalse(patcher._match_insn(ins_rbp, rex_b=True))
        self.assertFalse(patcher._match_insn(ins_rbp, modrm_reg=0))
        self.assertFalse(patcher._match_insn(ins_rbp, modrm_reg_raw=1))
        self.assertFalse(patcher._match_insn(ins_rbp, modrm_rm=3))
        self.assertFalse(patcher._match_insn(ins_rbp, disp=-0x20))
        self.assertFalse(patcher._match_insn(ins_rbp, imm=1))

        # 2-byte movups [r12+0x60], xmm1 -> 41 0f 11 4c 24 60 (SIB base=r12)
        ins_movups = self._decode_insns(b"\x41\x0f\x11\x4c\x24\x60")[0]
        self.assertTrue(
            patcher._match_insn(
                ins_movups,
                twobyte=True,
                opcode=0x11,
                rex_w=False,
                rex_b=True,
                reg_disp=True,
                modrm_reg=1,
                disp=0x60,
            )
        )
        self.assertFalse(
            patcher._match_insn(ins_movups, twobyte=True, rbp_disp=True)
        )

        # Extra prefixes (0x67, 0xF2, 0xF3, 0x64 seg, 0xF0 lock) rejected by
        # default and accepted only when no_extra_prefixes=False.
        for label, raw in (
            ("addr67", b"\x67\x8b\x45\xf0"),
            ("repne_f2", b"\xf2\x0f\x11\x43\x60"),
            ("rep_f3", b"\xf3\x0f\x11\x43\x60"),
            ("fs_seg", b"\x64\x8b\x45\xf0"),
            ("lock_f0", b"\xf0\x89\x45\xf0"),
        ):
            with self.subTest(prefix=label):
                ins = self._decode_insns(raw)[0]
                self.assertFalse(
                    patcher._match_insn(ins, twobyte=ins.twobyte)
                )
                self.assertTrue(
                    patcher._match_insn(
                        ins, twobyte=ins.twobyte, no_extra_prefixes=False
                    )
                )

        # reg_disp rejects RIP-relative, SIB-indexed, and SIB disp32-only.
        for label, raw in (
            ("rip_rel", b"\x48\x8b\x05\x00\x00\x00\x00"),
            ("sib_indexed", b"\x49\x8b\x54\xd6\x58"),
            ("sib_disp32_only", b"\x48\x8b\x04\x25\x00\x00\x00\x00"),
        ):
            with self.subTest(bad_reg_disp=label):
                ins = self._decode_insns(raw)[0]
                self.assertFalse(patcher._match_insn(ins, reg_disp=True))

        # No-ModRM instruction (movabs rax, imm64) rejects ModRM filters.
        ins_movabs = self._decode_insns(
            b"\x48\xb8" + struct.pack("<Q", 0x1122334455667788)
        )[0]
        self.assertTrue(
            patcher._match_insn(
                ins_movabs,
                opcodes=range(0xB8, 0xC0),
                rex_w=True,
                imm=0x1122334455667788,
            )
        )
        self.assertFalse(patcher._match_insn(ins_movabs, modrm_reg=0))
        self.assertFalse(patcher._match_insn(ins_movabs, modrm_reg_raw=0))
        self.assertFalse(patcher._match_insn(ins_movabs, modrm_rm=0))

    def test_read_rel_target_and_truncated_branches(self) -> None:
        # Direct _read_rel_target checks for signed rel8 and rel32.
        raw = b"\x74\x05\xeb\xfc\xe8" + struct.pack("<i", -0x10)
        with tempfile.TemporaryFile() as f:
            f.write(raw)
            f.flush()
            with mmap.mmap(f.fileno(), 0, access=mmap.ACCESS_READ) as mm:
                pos, tgt = patcher._read_rel_target(
                    mm, TEXT_VA, 0, 1, len(raw), 1, "rel8 branch"
                )
                self.assertEqual((pos, tgt), (2, TEXT_VA + 2 + 5))

                pos, tgt = patcher._read_rel_target(
                    mm, TEXT_VA + 2, 2, 3, len(raw), 1, "jmp rel8"
                )
                self.assertEqual((pos, tgt), (4, TEXT_VA + 2 + 2 - 4))

                pos, tgt = patcher._read_rel_target(
                    mm, TEXT_VA + 4, 4, 5, len(raw), 4, "rel32 branch"
                )
                self.assertEqual((pos, tgt), (9, TEXT_VA + 4 + 5 - 0x10))

                with self.assertRaisesRegex(
                    patcher.PatchError, "Truncated rel32 branch"
                ):
                    patcher._read_rel_target(
                        mm, TEXT_VA + 4, 4, 5, 8, 4, "rel32 branch"
                    )
                with self.assertRaises(ValueError):
                    patcher._read_rel_target(
                        mm, TEXT_VA, 0, 1, len(raw), 2, "bad"
                    )

        # Full decode_insn checks for valid rel8 and rel32 branches.
        valid_cases = [
            ("jcc_rel8", b"\x74\xfe", 2, TEXT_VA, True, False, False),
            ("jmp_rel8", b"\xeb\x10", 2, TEXT_VA + 0x12, False, True, False),
            (
                "call_rel32",
                b"\xe8" + struct.pack("<i", 0x20),
                5,
                TEXT_VA + 0x25,
                False,
                False,
                True,
            ),
            (
                "jmp_rel32",
                b"\xe9" + struct.pack("<i", -5),
                5,
                TEXT_VA,
                False,
                True,
                False,
            ),
            (
                "jcc_rel32",
                b"\x0f\x84" + struct.pack("<i", 0x30),
                6,
                TEXT_VA + 0x36,
                True,
                False,
                False,
            ),
        ]
        for label, code, sz, want_tgt, is_jcc, is_jmp, is_call in valid_cases:
            with self.subTest(valid=label):
                ins = self._decode_insns(code)[0]
                self.assertEqual(ins.size, sz)
                self.assertEqual(ins.target, want_tgt)
                self.assertEqual(ins.is_cond_jcc, is_jcc)
                self.assertEqual(ins.is_uncond_jmp, is_jmp)
                self.assertEqual(ins.is_call, is_call)

        # Truncated rel8 and rel32 branches fail closed with PatchError.
        trunc_cases = [
            ("jcc_rel8", b"\x74", "Truncated rel8 branch"),
            ("jmp_rel8", b"\xeb", "Truncated jmp rel8"),
            ("call_rel32", b"\xe8\x01\x02\x03", "Truncated rel32 branch"),
            ("jmp_rel32", b"\xe9\x01\x02", "Truncated rel32 branch"),
            ("jcc_rel32", b"\x0f\x84\x01\x02\x03", "Truncated jcc rel32"),
        ]
        for label, code, msg in trunc_cases:
            with self.subTest(truncated=label):
                with self.assertRaisesRegex(patcher.PatchError, msg):
                    self._decode_insns(code)

    def test_patch1_and_patch3_emitter_verifier_agreement(self) -> None:
        def check_buf(code: bytes) -> tuple[Any, list[Any], bytes]:
            sec = patcher.Section(".text", 1, 6, TEXT_VA, 0, len(code), 0)
            elf = patcher.Elf64(len(code), [sec], sec, sec, [sec])
            insns = self._decode_insns(code)
            return elf, insns, code

        # Patch 1A emitter <-> _has_patched_platform_insns agreement across
        # disp8 (-0x20) and disp32 (-0x1C0) stack displacements.
        for base_disp in (-0x20, -0x1C0):
            with self.subTest(patch1_base_disp=base_disp):
                code = patcher._build_patch1a_payload(base_disp)
                elf, insns, raw = check_buf(code)
                with tempfile.TemporaryFile() as f:
                    f.write(raw)
                    f.flush()
                    with mmap.mmap(
                        f.fileno(), 0, access=mmap.ACCESS_READ
                    ) as mm:
                        self.assertTrue(
                            patcher._has_patched_platform_insns(mm, elf, insns)
                        )

                mut = bytearray(raw)
                mut[-2] ^= 0x01  # flip last platform character
                mut_elf, mut_insns, mut_raw = check_buf(bytes(mut))
                with tempfile.TemporaryFile() as f:
                    f.write(mut_raw)
                    f.flush()
                    with mmap.mmap(
                        f.fileno(), 0, access=mmap.ACCESS_READ
                    ) as mm:
                        self.assertFalse(
                            patcher._has_patched_platform_insns(
                                mm, mut_elf, mut_insns
                            )
                        )

        # Patch 3 emitter <-> _has_patched_trampoline agreement across standard
        # and extended/SIB (r12/r13/r8/xmm1/r10) registers.
        reg_sets = [
            ("std_regs", 3, 6, 1, 0, 2),
            ("ext_sib_regs", 12, 13, 8, 1, 10),
        ]
        for label, out_r, src_r, zero_r, zero_x, scratch in reg_sets:
            with self.subTest(patch3=label):
                body = patcher._build_patch3_trampoline_body(
                    out_r, src_r, zero_r, zero_x, scratch
                )
                # Prepend a 5-byte jmp to body, and jump back to TEXT_VA.
                t0_va = TEXT_VA + 5
                jmp_in = patcher._emit_jmp_rel32(TEXT_VA, t0_va)
                jmp_back = patcher._emit_jmp_rel32(
                    t0_va + len(body), TEXT_VA
                )
                code = jmp_in + body + jmp_back
                func_start = TEXT_VA
                func_end = TEXT_VA + len(code)
                elf, insns, raw = check_buf(code)
                targets = {t0_va: [TEXT_VA]}
                with tempfile.TemporaryFile() as f:
                    f.write(raw)
                    f.flush()
                    with mmap.mmap(
                        f.fileno(), 0, access=mmap.ACCESS_READ
                    ) as mm:
                        self.assertTrue(
                            patcher._has_patched_trampoline(
                                mm, elf, insns, 2, targets, func_start,
                                func_end,
                            )
                        )
                        # Reject when trampoline entry is not a branch target.
                        self.assertFalse(
                            patcher._has_patched_trampoline(
                                mm, elf, insns, 2, {}, func_start, func_end
                            )
                        )
                        # Reject when trailing jmp exits the function.
                        self.assertFalse(
                            patcher._has_patched_trampoline(
                                mm, elf, insns, 2, targets, TEXT_VA + 1,
                                func_end,
                            )
                        )

                # Reject when a byte inside the trampoline body is mutated.
                mut = bytearray(raw)
                mut[5 + len(body) - 1] ^= 0x01
                mut_elf, mut_insns, mut_raw = check_buf(bytes(mut))
                with tempfile.TemporaryFile() as f:
                    f.write(mut_raw)
                    f.flush()
                    with mmap.mmap(
                        f.fileno(), 0, access=mmap.ACCESS_READ
                    ) as mm:
                        self.assertFalse(
                            patcher._has_patched_trampoline(
                                mm, mut_elf, mut_insns, 2, targets,
                                func_start, func_end,
                            )
                        )


if __name__ == "__main__":
    unittest.main()
