#!/usr/bin/env python3
"""Unit tests for .scripts/cargo_crates.py."""

import contextlib
import io
from pathlib import Path
import subprocess
import sys
import tarfile
import tempfile
import unittest

REPO_ROOT = Path(__file__).resolve().parent.parent
SCRIPTS_DIR = REPO_ROOT / ".scripts"
if str(SCRIPTS_DIR) not in sys.path:
    sys.path.insert(0, str(SCRIPTS_DIR))

sys.dont_write_bytecode = True
import cargo_crates  # noqa: E402

REGISTRY = cargo_crates.REGISTRY
SHA_A = "a" * 64
SHA_B = "b" * 64


def _make_tarball(
    path: Path,
    prefix: str,
    cargo_toml: str | None = None,
    cargo_lock: str | None = None,
) -> Path:
    with tarfile.open(path, "w:gz") as tf:
        for name, content in (
            ("Cargo.toml", cargo_toml),
            ("Cargo.lock", cargo_lock),
        ):
            if content is None:
                continue
            data = content.encode("utf-8")
            info = tarfile.TarInfo(f"{prefix}/{name}")
            info.size = len(data)
            tf.addfile(info, io.BytesIO(data))
    return path


class TestValidators(unittest.TestCase):
    def test_normalize_rust_ver(self) -> None:
        self.assertEqual(cargo_crates.normalize_rust_ver("1.89"), "1.89.0")
        self.assertEqual(cargo_crates.normalize_rust_ver("1.89.2"), "1.89.2")
        for bad in ("", "1", "nightly", "1.89.0.1", "v1.89"):
            with self.assertRaises(cargo_crates.CargoCratesError):
                cargo_crates.normalize_rust_ver(bad)

    def test_validate_crate_name(self) -> None:
        self.assertEqual(cargo_crates.validate_crate_name("serde_json"),
                         "serde_json")
        self.assertEqual(cargo_crates.validate_crate_name("a-1"), "a-1")
        for bad in ("../../canary", "/abs/path", "1bad", "", 123, None):
            with self.assertRaises(cargo_crates.CargoCratesError):
                cargo_crates.validate_crate_name(bad)

    def test_validate_crate_ver(self) -> None:
        self.assertEqual(
            cargo_crates.validate_crate_ver("1.0.0-rc.1+build.2"),
            "1.0.0-rc.1+build.2",
        )
        for bad in ("1.0.0-alpha..1", "1.0.0?$(cmd)", "1.0", 42, None):
            with self.assertRaises(cargo_crates.CargoCratesError):
                cargo_crates.validate_crate_ver(bad)

    def test_validate_checksum(self) -> None:
        self.assertEqual(
            cargo_crates.validate_checksum(SHA_A, "demo", "1.0.0"), SHA_A
        )
        for bad in (None, "", "not-a-sha", "A" * 64, "a" * 63):
            with self.assertRaises(cargo_crates.CargoCratesError):
                cargo_crates.validate_checksum(bad, "demo", "1.0.0")


class TestPlanAndApply(unittest.TestCase):
    def setUp(self) -> None:
        self._tmp = tempfile.TemporaryDirectory()
        self.tmp_dir = Path(self._tmp.name)

    def tearDown(self) -> None:
        self._tmp.cleanup()

    def test_missing_cargo_files_raises(self) -> None:
        tar_path = _make_tarball(
            self.tmp_dir / "missing.tar.gz",
            "mail-mcp-0.7.5",
            cargo_toml='[package]\nrust-version = "1.89"\n',
            cargo_lock=None,
        )
        with self.assertRaises(cargo_crates.CargoCratesError) as ctx:
            cargo_crates.plan_crates(
                tar_path, "0.7.5", self.tmp_dir / "Manifest"
            )
        self.assertIn("missing Cargo.toml or Cargo.lock", str(ctx.exception))

    def test_rejects_non_crates_io_dep(self) -> None:
        tar_path = _make_tarball(
            self.tmp_dir / "gitdep.tar.gz",
            "mail-mcp-0.7.5",
            cargo_toml='[package]\nrust-version = "1.89"\n',
            cargo_lock=(
                '[[package]]\nname = "mail-mcp"\nversion = "0.7.5"\n\n'
                '[[package]]\nname = "evil"\nversion = "0.1.0"\n'
                'source = "git+https://github.com/org/evil#1111"\n'
            ),
        )
        with self.assertRaises(cargo_crates.CargoCratesError) as ctx:
            cargo_crates.plan_crates(
                tar_path, "0.7.5", self.tmp_dir / "Manifest"
            )
        self.assertIn("unsupported non-crates.io dep", str(ctx.exception))

    def test_plan_reuses_manifest_and_apply_rewrites_files(self) -> None:
        tar_path = _make_tarball(
            self.tmp_dir / "src.tar.gz",
            "mail-mcp-0.7.5",
            cargo_toml='[package]\nname = "mail-mcp"\nrust-version = "1.89"\n',
            cargo_lock=(
                '[[package]]\nname = "mail-mcp"\nversion = "0.7.5"\n\n'
                '[[package]]\nname = "new-crate"\nversion = "2.0.0"\n'
                f'source = "{REGISTRY}"\nchecksum = "{SHA_B}"\n\n'
                '[[package]]\nname = "reused-crate"\nversion = "1.0.0"\n'
                f'source = "{REGISTRY}"\nchecksum = "{SHA_A}"\n'
            ),
        )
        old_manifest = self.tmp_dir / "Manifest.old"
        reused_line = "DIST reused-crate-1.0.0.crate 42 BLAKE2B aa SHA512 bb"
        old_manifest.write_text(reused_line + "\n", encoding="utf-8")

        plan_json = self.tmp_dir / "plan.json"
        missing_tsv = self.tmp_dir / "missing.tsv"
        stdout = io.StringIO()
        with contextlib.redirect_stdout(stdout):
            rc = cargo_crates.main([
                "cargo_crates.py", "plan",
                str(tar_path), "0.7.5", str(old_manifest),
                str(plan_json), str(missing_tsv),
            ])
        self.assertEqual(rc, 0)
        self.assertEqual(
            stdout.getvalue().strip(),
            "Crates: 2 total (1 reused, 1 new)",
        )
        self.assertEqual(
            missing_tsv.read_text(encoding="utf-8"),
            f"new-crate\t2.0.0\t{SHA_B}\n",
        )

        ebuild = self.tmp_dir / "mail-mcp-0.7.5.ebuild"
        ebuild.write_text(
            'EAPI=8\nRUST_MIN_VER="1.85.0"\n'
            'CRATES="\n\told@0.1.0\n"\ninherit cargo\n',
            encoding="utf-8",
        )
        fetched = self.tmp_dir / "fetched.Manifest"
        fetched_line = "DIST new-crate-2.0.0.crate 99 BLAKE2B cc SHA512 dd"
        fetched.write_text(fetched_line + "\n", encoding="utf-8")
        src_entry = "DIST mail-mcp-0.7.5.tar.gz 100 BLAKE2B ee SHA512 ff"
        out_manifest = self.tmp_dir / "Manifest.new"

        stdout = io.StringIO()
        with contextlib.redirect_stdout(stdout):
            rc = cargo_crates.main([
                "cargo_crates.py", "apply",
                str(plan_json), src_entry, str(fetched),
                str(ebuild), str(out_manifest),
            ])
        self.assertEqual(rc, 0)
        self.assertEqual(stdout.getvalue().strip(), 'Set RUST_MIN_VER="1.89.0"')
        ebuild_text = ebuild.read_text(encoding="utf-8")
        self.assertIn('RUST_MIN_VER="1.89.0"', ebuild_text)
        self.assertIn(
            'CRATES="\n\tnew-crate@2.0.0\n\treused-crate@1.0.0\n"',
            ebuild_text,
        )
        self.assertEqual(
            out_manifest.read_text(encoding="utf-8").splitlines(),
            [src_entry, fetched_line, reused_line],
        )

    def test_apply_missing_markers_raises(self) -> None:
        plan_json = self.tmp_dir / "plan.json"
        plan_json.write_text(
            '{"rust_ver": "1.89.0", "crates": ["a@1.0.0"], '
            '"reused_lines": []}\n',
            encoding="utf-8",
        )
        fetched = self.tmp_dir / "fetched.Manifest"
        fetched.write_text("", encoding="utf-8")
        ebuild = self.tmp_dir / "bad.ebuild"
        ebuild.write_text('EAPI=8\nRUST_MIN_VER="1.85.0"\n', encoding="utf-8")
        with self.assertRaises(cargo_crates.CargoCratesError) as ctx:
            cargo_crates.apply_plan(
                plan_json, "DIST a 1 BLAKE2B 1 SHA512 1",
                fetched, ebuild, self.tmp_dir / "Manifest",
            )
        self.assertIn("expected 1 CRATES block", str(ctx.exception))

        ebuild.write_text('EAPI=8\nCRATES=""\n', encoding="utf-8")
        with self.assertRaises(cargo_crates.CargoCratesError) as ctx:
            cargo_crates.apply_plan(
                plan_json, "DIST a 1 BLAKE2B 1 SHA512 1",
                fetched, ebuild, self.tmp_dir / "Manifest",
            )
        self.assertIn("expected 1 RUST_MIN_VER line", str(ctx.exception))

    def test_cli_help_and_clean_error(self) -> None:
        help_proc = subprocess.run(
            [sys.executable, "-B", str(SCRIPTS_DIR / "cargo_crates.py"),
             "--help"],
            capture_output=True,
            check=False,
            text=True,
        )
        self.assertEqual(help_proc.returncode, 0)
        self.assertIn("usage: cargo_crates.py", help_proc.stdout)

        err_proc = subprocess.run(
            [sys.executable, "-B", str(SCRIPTS_DIR / "cargo_crates.py"),
             "plan", str(self.tmp_dir / "nope.tar.gz"), "0.7.5",
             str(self.tmp_dir / "Manifest"), str(self.tmp_dir / "p.json"),
             str(self.tmp_dir / "m.tsv")],
            capture_output=True,
            check=False,
            text=True,
        )
        self.assertNotEqual(err_proc.returncode, 0)
        self.assertIn("Error:", err_proc.stderr)
        self.assertNotIn("Traceback", err_proc.stderr)


if __name__ == "__main__":
    unittest.main()
