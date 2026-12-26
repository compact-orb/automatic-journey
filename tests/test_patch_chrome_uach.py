#!/usr/bin/env python3
"""Unit tests for www-client/google-chrome/files/patch-chrome-uach.py."""

from __future__ import annotations

import contextlib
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
from typing import Any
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


def _build_uam_func(
    feat_va: int,
    *,
    func_va: int = TEXT_VA,
    base_disp: int = -0x1C0,
    out_reg: int = 3,
    src_reg: int = 14,
    zero_reg: int = 1,
    zero_xmm: int = 0,
    resume_loads_scratch: bool = True,
    resume_has_66: bool = False,
    resume_sib_indexed: bool = False,
    p3_movups_f3: bool = False,
    linux_rex_w: bool = False,
    ja_bad_target: bool = False,
    rax_read_after_p1: bool = False,
    dead_extra_branch_target: bool = False,
    dead_small: bool = False,
    jump_into_p1a: bool = False,
    jump_into_p1b: bool = False,
    jump_into_p3: bool = False,
    include_linux: bool = True,
) -> bytes:
    """Assemble a synthetic GetUserAgentMetadata()-like x86-64 function."""
    buf = bytearray()

    def cur_va() -> int:
        return func_va + len(buf)

    def pad_to_16() -> None:
        while len(buf) % 16 != 0:
            buf.append(0xCC)

    # Prologue: push rbp; mov rbp, rsp
    buf.extend(b"\x55\x48\x89\xe5")
    # Patch 1A window: mov byte [rbp+disp+0x17], 5 + dead overlap check (35B).
    buf.extend(_mov_byte_rbp(base_disp + 0x17, 5))  # 7B
    p1a_mid_va = cur_va()
    buf.extend(_lea_reg_rip(0, cur_va(), RODATA_VA))  # 7B
    buf.extend(b"\x49\x39\xc7")  # cmp r15, rax (3B)
    ja_ok_off = len(buf)
    buf.extend(b"\x77\x10")  # ja +0x10 (2B -> lands on keep_lea)
    buf.extend(_lea_reg_rbp(1, base_disp + 5))  # lea rcx, [rbp+disp+5] (7B)
    buf.extend(b"\x48\x39\xc1")  # cmp rcx, rax (3B)
    ud2_jmp_off = len(buf)
    buf.extend(b"\x0f\x87\x00\x00\x00\x00")  # ja ud2 (6B)
    # Preserved lea r14, [rbp-0x288] (7B)
    buf.extend(_lea_reg_rbp(14, -0x288))
    if ja_bad_target:
        # Redirect ja into interior of Window A (backwards to p1a_mid_va).
        buf[ja_ok_off + 1] = (p1a_mid_va - (func_va + ja_ok_off + 2)) & 0xFF
    # Patch 1B window: "Linu" + "x\0" (19B)
    p1b_va = cur_va()
    if include_linux:
        if linux_rex_w:
            buf.append(0x48)
        buf.extend(_mov_dword_rbp(base_disp, 0x756E694C))
        p1b_mid_va = cur_va()
        buf.extend(_mov_word_rbp(base_disp + 4, 0x0078))
    else:
        p1b_mid_va = cur_va()
        buf.extend(b"\x90" * 19)

    if rax_read_after_p1:
        buf.extend(b"\x48\x89\xc7")  # mov rdi, rax (reads rax!)
    else:
        # cmp byte [r14+0x17], 0; js long_free (skipped); mov rax, [rbp+disp+16]
        buf.extend(b"\x41\x80\x7e\x17\x00")
        js_off = len(buf)
        buf.extend(b"\x0f\x88\x00\x00\x00\x00")
        buf.extend(b"\x48\x8b\x85" + struct.pack("<i", base_disp + 0x10))

    # Optional test branches targeting interiors to verify fail-closed checks.
    if jump_into_p1a:
        buf.extend(_jmp_rel32(cur_va(), p1a_mid_va))
    if jump_into_p1b:
        buf.extend(_jmp_rel32(cur_va(), p1b_mid_va))
    p3_mid_jmp_off = None
    if jump_into_p3:
        p3_mid_jmp_off = len(buf)
        buf.extend(b"\xe9\x00\x00\x00\x00")
    ext_dead_jmp_off = None
    if dead_extra_branch_target:
        ext_dead_jmp_off = len(buf)
        buf.extend(b"\xe9\x00\x00\x00\x00")

    # Patch 2: cmp r15b, 1; je dead_block
    buf.extend(b"\x41\x80\xff\x01")
    je_dead_off = len(buf)
    buf.extend(b"\x0f\x84\x00\x00\x00\x00")

    # Patch 3: zero [out+0x60..0x77] and [src+0x30..0x47]
    buf.extend(
        patcher._emit_mov_qword_mem_reg(out_reg, 0x70, zero_reg)
    )
    p3_mid_va = cur_va()
    if p3_movups_f3:
        buf.append(0xF3)  # movss instead of movups
    buf.extend(
        patcher._emit_movups_mem_xmm(out_reg, 0x60, zero_xmm)
    )
    buf.extend(
        patcher._emit_mov_qword_mem_reg(src_reg, 0x40, zero_reg)
    )
    buf.extend(
        patcher._emit_movups_mem_xmm(src_reg, 0x30, zero_xmm)
    )
    # resume_va: safe load, 16-bit load, SIB-indexed load, or add rdx, 1.
    if resume_sib_indexed:
        # mov rdx, [r14 + rdx*8 + 0x58] (REX.WB=0x49, SIB=0xd6)
        buf.extend(b"\x49\x8b\x54\xd6\x58")
    elif resume_has_66:
        # mov dx, [src_reg + 0x58] (16-bit override; leaves upper bits live)
        buf.extend(
            b"\x66"
            + patcher._emit_rex(False, r=2, b=src_reg)
            + b"\x8b"
            + patcher._emit_modrm_disp(2, src_reg, 0x58)
        )
    elif resume_loads_scratch:
        buf.extend(
            patcher._emit_rex(True, r=2, b=src_reg)
            + b"\x8b"
            + patcher._emit_modrm_disp(2, src_reg, 0x58)
        )
    else:
        buf.extend(b"\x48\x83\xc2\x01")

    epilogue_va = cur_va()
    buf.extend(b"\x5d\xc3")  # pop rbp; ret

    ud2_va = cur_va()
    buf.extend(b"\x0f\x0b")  # ud2

    long_free_va = cur_va()
    # Safe long-free block ending in call + jmp back to mov rax, [rbp+...]
    buf.extend(b"\x48\x8b\xbd" + struct.pack("<i", -0x288))  # mov rdi, [rbp..]
    buf.extend(b"\xe8\x00\x00\x00\x00")  # call free
    buf.extend(_jmp_rel32(cur_va(), p1b_va + 19 + 5 + 6))

    # Dead block anchored by lea rdi, [rip + feat_va]
    dead_va = cur_va()
    buf.extend(_lea_reg_rip(7, cur_va(), feat_va))
    if dead_small:
        buf.extend(b"\xe8\x00\x00\x00\x00")  # call IsEnabled
        buf.extend(_jmp_rel32(cur_va(), epilogue_va))
        dead_mid_va = dead_va + 7
    else:
        buf.extend(b"\xe8\x00\x00\x00\x00")  # call IsEnabled
        buf.extend(b"\x84\xc0")  # test al, al
        arm2_jcc_off = len(buf)
        buf.extend(b"\x75\x00")  # jne arm2
        buf.extend(_lea_reg_rbp(6, -0x2D0))
        buf.extend(b"\x48\x89\xdf")  # mov rdi, rbx
        buf.extend(b"\xe8\x00\x00\x00\x00")  # call copy_ctor
        buf.extend(_jmp_rel32(cur_va(), epilogue_va))
        dead_mid_va = cur_va()
        buf[arm2_jcc_off + 1] = dead_mid_va - (func_va + arm2_jcc_off + 2)
        buf.extend(b"\xba\xe8\x00\x00\x00")  # mov edx, 0xe8
        buf.extend(b"\x48\x89\xdf")  # mov rdi, rbx
        buf.extend(b"\x31\xf6")  # xor esi, esi
        buf.extend(b"\xe8\x00\x00\x00\x00")  # call memset
        buf.extend(_jmp_rel32(cur_va(), epilogue_va))

    # Patch relative branches.
    struct.pack_into(
        "<i", buf, ud2_jmp_off + 2, ud2_va - (func_va + ud2_jmp_off + 6)
    )
    if not rax_read_after_p1:
        struct.pack_into(
            "<i", buf, js_off + 2, long_free_va - (func_va + js_off + 6)
        )
    struct.pack_into(
        "<i", buf, je_dead_off + 2, dead_va - (func_va + je_dead_off + 6)
    )
    if p3_mid_jmp_off is not None:
        struct.pack_into(
            "<i",
            buf,
            p3_mid_jmp_off + 1,
            p3_mid_va - (func_va + p3_mid_jmp_off + 5),
        )
    if ext_dead_jmp_off is not None:
        struct.pack_into(
            "<i",
            buf,
            ext_dead_jmp_off + 1,
            dead_mid_va - (func_va + ext_dead_jmp_off + 5),
        )
    pad_to_16()
    return bytes(buf)


def _build_second_xref_func(feat_va: int, func_va: int = FUNC2_VA) -> bytes:
    """Assemble a dummy UserAgentOverride function referencing feat_va."""
    buf = bytearray()
    buf.extend(b"\x55\x48\x89\xe5")  # push rbp; mov rbp, rsp
    buf.extend(_lea_reg_rip(7, func_va + len(buf), feat_va))
    buf.extend(b"\xe8\x00\x00\x00\x00")  # call IsEnabled
    buf.extend(b"\x5d\xc3")  # pop rbp; ret
    while len(buf) % 16 != 0:
        buf.append(0xCC)
    return bytes(buf)


def build_synthetic_elf(
    *,
    rodata: bytes = ANCHOR_DEFAULT,
    use_relr: bool = False,
    relr_bitmap: bool = False,
    relr_bad_order: bool = False,
    relr_entsize: int = 8,
    rela_entsize: int = 24,
    rela_bad_size: bool = False,
    include_reloc: bool = True,
    include_second_xref: bool = True,
    duplicate_uam: bool = False,
    elf_class: int = 2,
    elf_data: int = 1,
    e_machine: int = 62,
    anchor_str_offset: int = 1,
    uam_kwargs: dict | None = None,
) -> bytes:
    """Build a minimal valid ELF64 binary for testing patch-chrome-uach.py."""
    str_va = RODATA_VA + anchor_str_offset
    feat_va = DATA_VA + (8 if relr_bitmap else 0)
    data_bytes = bytearray(0x20)
    if use_relr and include_reloc:
        struct.pack_into("<Q", data_bytes, feat_va - DATA_VA, str_va)

    kw = dict(uam_kwargs or {})
    uam_bytes = _build_uam_func(feat_va, **kw)
    text = bytearray(uam_bytes)
    if duplicate_uam:
        while (TEXT_VA + len(text)) % 16 != 0:
            text.append(0xCC)
        dup_va = TEXT_VA + len(text)
        text.extend(_build_uam_func(feat_va, func_va=dup_va, **kw))
    if include_second_xref:
        while (TEXT_VA + len(text)) < FUNC2_VA:
            text.append(0xCC)
        text.extend(_build_second_xref_func(feat_va, func_va=FUNC2_VA))

    rel_name = ".relr.dyn" if use_relr else ".rela.dyn"
    rel_type = 19 if use_relr else 4
    rel_entsize = relr_entsize if use_relr else rela_entsize
    rel_bytes = bytearray()
    if include_reloc:
        if use_relr:
            if relr_bad_order:
                rel_bytes.extend(struct.pack("<Q", 0x3))
            elif relr_bitmap:
                # Base even entry at DATA_VA, then bitmap marking bit 1 (+8).
                rel_bytes.extend(struct.pack("<Q", DATA_VA))
                rel_bytes.extend(struct.pack("<Q", (1 << 1) | 1))
            else:
                rel_bytes.extend(struct.pack("<Q", feat_va))
        else:
            ent = struct.pack("<QQq", feat_va, 8, str_va)
            if rela_entsize > 24:
                ent += b"\x00" * (rela_entsize - 24)
            rel_bytes.extend(ent)
            if rela_bad_size:
                rel_bytes.extend(b"\x00" * 4)

    shstr_names = [
        "", ".rodata", ".text", ".data.rel.ro", rel_name, ".shstrtab"
    ]
    shstr = bytearray()
    name_offs = []
    for n in shstr_names:
        name_offs.append(len(shstr))
        shstr.extend(n.encode("utf-8") + b"\x00")

    payload = bytearray(64)

    def append_sec(raw: bytes, align: int = 16) -> int:
        while len(payload) % align != 0:
            payload.append(0)
        off = len(payload)
        payload.extend(raw)
        return off

    ro_off = append_sec(rodata)
    text_off = append_sec(bytes(text))
    data_off = append_sec(bytes(data_bytes))
    rel_off = append_sec(bytes(rel_bytes))
    shstr_off = append_sec(bytes(shstr), align=1)

    while len(payload) % 8 != 0:
        payload.append(0)
    shoff = len(payload)

    shdrs = [
        (0, 0, 0, 0, 0, 0, 0, 0, 0, 0),
        (name_offs[1], 1, 2, RODATA_VA, ro_off, len(rodata), 0, 0, 16, 0),
        (name_offs[2], 1, 6, TEXT_VA, text_off, len(text), 0, 0, 16, 0),
        (name_offs[3], 1, 3, DATA_VA, data_off, len(data_bytes), 0, 0, 8, 0),
        (
            name_offs[4],
            rel_type,
            2,
            0,
            rel_off,
            len(rel_bytes),
            0,
            0,
            8,
            rel_entsize,
        ),
        (name_offs[5], 3, 0, 0, shstr_off, len(shstr), 0, 0, 1, 0),
    ]
    for sh in shdrs:
        payload.extend(struct.pack("<IIQQQQIIQQ", *sh))

    e_ident = (
        b"\x7fELF"
        + bytes([elf_class, elf_data, 1, 0])
        + b"\x00" * 8
    )
    struct.pack_into(
        "<16sHHIQQQIHHHHHH",
        payload,
        0,
        e_ident,
        3,  # ET_DYN
        e_machine,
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
        5,
    )
    return bytes(payload)


def _sha256(path: Path) -> str:
    return hashlib.sha256(path.read_bytes()).hexdigest()


class TestPatchChromeUach(unittest.TestCase):
    def _write_temp(self, td: str, name: str, data: bytes, mode: int = 0o755
                    ) -> Path:
        p = Path(td) / name
        p.write_bytes(data)
        os.chmod(p, mode)
        return p

    def test_round_trip_rela_check_dry_run_idempotent(self) -> None:
        raw = build_synthetic_elf(use_relr=False)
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
                raw = build_synthetic_elf(use_relr=True, relr_bitmap=bitmap)
                with tempfile.TemporaryDirectory() as td:
                    p = self._write_temp(td, "chrome", raw)
                    with contextlib.redirect_stdout(io.StringIO()):
                        self.assertEqual(patcher.main([str(p)]), 0)
                        self.assertEqual(patcher.main(["--check", str(p)]), 0)

    def test_non_default_registers(self) -> None:
        # Use out_reg=r12, src_reg=r13, zero_reg=r8, zero_xmm=1, disp=-0x200
        raw = build_synthetic_elf(
            uam_kwargs={
                "base_disp": -0x200,
                "out_reg": 12,
                "src_reg": 13,
                "zero_reg": 8,
                "zero_xmm": 1,
            }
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
            ("empty", b""),
            ("non_elf", b"not-an-elf" * 10),
            ("truncated", b"\x7fELF" + b"\x00" * 10),
            ("elf32", build_synthetic_elf(elf_class=1)),
            ("big_endian", build_synthetic_elf(elf_data=2)),
            ("arm64", build_synthetic_elf(e_machine=183)),
            ("shdr_past_eof", build_synthetic_elf()[:-4]),
            ("addr_overflow", bytes(overflow_shdr)),
        ]
        for label, data in cases:
            with self.subTest(label=label):
                with tempfile.TemporaryDirectory() as td:
                    p = self._write_temp(td, "chrome", data)
                    err = io.StringIO()
                    with contextlib.redirect_stderr(err):
                        rc = patcher.main(["--check", str(p)])
                    self.assertEqual(rc, 2)
                    self.assertIn("Error:", err.getvalue())

    def test_fail_closed_anchor_and_reloc_errors(self) -> None:
        cases = [
            ("missing_anchor", build_synthetic_elf(rodata=b"nope\x00")),
            (
                "duplicate_anchor",
                build_synthetic_elf(
                    rodata=b"kUACHOverrideBlank\x00kUACHOverrideBlank\x00"
                ),
            ),
            ("missing_reloc", build_synthetic_elf(include_reloc=False)),
            (
                "bad_rela_entsize",
                build_synthetic_elf(use_relr=False, rela_entsize=16),
            ),
            (
                "bad_rela_size",
                build_synthetic_elf(use_relr=False, rela_bad_size=True),
            ),
            (
                "bad_relr_entsize",
                build_synthetic_elf(use_relr=True, relr_entsize=16),
            ),
            (
                "bad_relr_order",
                build_synthetic_elf(use_relr=True, relr_bad_order=True),
            ),
        ]
        for label, data in cases:
            with self.subTest(label=label):
                with tempfile.TemporaryDirectory() as td:
                    p = self._write_temp(td, "chrome", data)
                    err = io.StringIO()
                    with contextlib.redirect_stderr(err):
                        rc = patcher.main([str(p)])
                    self.assertEqual(rc, 1)
                    self.assertIn("Error:", err.getvalue())

    def test_fail_closed_cfg_and_liveness_errors(self) -> None:
        cases = [
            (
                "no_linux",
                build_synthetic_elf(uam_kwargs={"include_linux": False}),
            ),
            ("duplicate_uam", build_synthetic_elf(duplicate_uam=True)),
            (
                "small_dead",
                build_synthetic_elf(uam_kwargs={"dead_small": True}),
            ),
            (
                "ext_dead_jmp",
                build_synthetic_elf(
                    uam_kwargs={"dead_extra_branch_target": True}
                ),
            ),
            (
                "jmp_p1a",
                build_synthetic_elf(uam_kwargs={"jump_into_p1a": True}),
            ),
            (
                "jmp_p1b",
                build_synthetic_elf(uam_kwargs={"jump_into_p1b": True}),
            ),
            (
                "jmp_p3",
                build_synthetic_elf(uam_kwargs={"jump_into_p3": True}),
            ),
            (
                "rax_live",
                build_synthetic_elf(uam_kwargs={"rax_read_after_p1": True}),
            ),
            (
                "no_safe_scratch",
                build_synthetic_elf(uam_kwargs={"resume_loads_scratch": False}),
            ),
            (
                "resume_has_66",
                build_synthetic_elf(uam_kwargs={"resume_has_66": True}),
            ),
            (
                "resume_sib_indexed",
                build_synthetic_elf(uam_kwargs={"resume_sib_indexed": True}),
            ),
            (
                "p3_movups_f3",
                build_synthetic_elf(uam_kwargs={"p3_movups_f3": True}),
            ),
            (
                "linux_rex_w",
                build_synthetic_elf(uam_kwargs={"linux_rex_w": True}),
            ),
            (
                "ja_bad_target",
                build_synthetic_elf(uam_kwargs={"ja_bad_target": True}),
            ),
        ]
        for label, data in cases:
            with self.subTest(label=label):
                with tempfile.TemporaryDirectory() as td:
                    p = self._write_temp(td, "chrome", data)
                    err = io.StringIO()
                    with contextlib.redirect_stderr(err):
                        rc = patcher.main([str(p)])
                    self.assertEqual(rc, 1)
                    self.assertIn("Error:", err.getvalue())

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
        raw = build_synthetic_elf(uam_kwargs={"include_linux": False})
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
        with tempfile.TemporaryDirectory() as td:
            p = self._write_temp(td, "chrome", bytes(data))
            err = io.StringIO()
            with contextlib.redirect_stderr(err):
                rc = patcher.main(["--check", str(p)])
            self.assertEqual(rc, 2)
            self.assertIn("Error:", err.getvalue())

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


if __name__ == "__main__":
    unittest.main()
