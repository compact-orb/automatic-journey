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
    cargo_toml: str | bytes | None = None,
    cargo_lock: str | bytes | None = None,
) -> Path:
    with tarfile.open(path, "w:gz") as tf:
        for name, content in (
            ("Cargo.toml", cargo_toml),
            ("Cargo.lock", cargo_lock),
        ):
            if content is None:
                continue
            data = (
                content.encode("utf-8")
                if isinstance(content, str)
                else content
            )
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


class TestCratesBlockParsing(unittest.TestCase):
    def setUp(self) -> None:
        self._tmp = tempfile.TemporaryDirectory()
        self.tmp_dir = Path(self._tmp.name)

    def tearDown(self) -> None:
        self._tmp.cleanup()

    def _write_ebuild(self, content: str) -> Path:
        ebuild = self.tmp_dir / "demo-1.0.0.ebuild"
        ebuild.write_text(content, encoding="utf-8")
        return ebuild

    def test_multiline_double_and_single_quotes_and_semver_metadata(
        self,
    ) -> None:
        ebuild = self._write_ebuild(
            'EAPI=8\n'
            '# CRATES="ignored@bad"\n'
            'CRATES="\n'
            '\tadler2@2.0.1\n'
            '\n'
            '\tserde@1.0.219 serde_json@1.0.140\n'
            '\ttoml_datetime@1.1.3+spec-1.1.0\n'
            '\twasi@0.11.1+wasi-snapshot-preview1\n'
            '\tfoo-bar@0.2.0-rc.1+build.7\n'
            '"\n'
            "CRATES='\n"
            "\tsingle-crate@3.4.5\n"
            "'\n"
        )
        self.assertEqual(
            cargo_crates.extract_ebuild_cargo_crate_dists(ebuild),
            [
                ("adler2@2.0.1", "adler2-2.0.1.crate"),
                ("serde@1.0.219", "serde-1.0.219.crate"),
                ("serde_json@1.0.140", "serde_json-1.0.140.crate"),
                (
                    "toml_datetime@1.1.3+spec-1.1.0",
                    "toml_datetime-1.1.3+spec-1.1.0.crate",
                ),
                (
                    "wasi@0.11.1+wasi-snapshot-preview1",
                    "wasi-0.11.1+wasi-snapshot-preview1.crate",
                ),
                (
                    "foo-bar@0.2.0-rc.1+build.7",
                    "foo-bar-0.2.0-rc.1+build.7.crate",
                ),
                ("single-crate@3.4.5", "single-crate-3.4.5.crate"),
            ],
        )

    def test_single_line_and_empty_crates_blocks(self) -> None:
        ebuild = self._write_ebuild(
            'EAPI=8\n'
            'CRATES=""\n'
            "CRATES='' # empty\n"
            'CRATES="\n\n"\n'
            'CRATES="alpha@1.0.0 beta@2.0.0" # inline\n'
            "CRATES='gamma@3.0.0-alpha.1'\n"
        )
        self.assertEqual(
            cargo_crates.extract_ebuild_cargo_crate_dists(ebuild),
            [
                ("alpha@1.0.0", "alpha-1.0.0.crate"),
                ("beta@2.0.0", "beta-2.0.0.crate"),
                ("gamma@3.0.0-alpha.1", "gamma-3.0.0-alpha.1.crate"),
            ],
        )

    def test_no_crates_block_returns_empty(self) -> None:
        ebuild = self._write_ebuild('EAPI=8\nDESCRIPTION="no crates"\n')
        self.assertEqual(
            cargo_crates.extract_ebuild_cargo_crate_dists(ebuild), []
        )

    def test_malformed_entry_raises_with_exact_lineno(self) -> None:
        ebuild = self._write_ebuild(
            'EAPI=8\n'
            'CRATES="\n'
            '\tadler2@2.0.1\n'
            '\tbad-entry-without-version\n'
            '"\n'
        )
        with self.assertRaises(cargo_crates.CargoCratesParseError) as ctx:
            cargo_crates.extract_ebuild_cargo_crate_dists(ebuild)
        self.assertEqual(ctx.exception.lineno, 4)
        self.assertIn("malformed CRATES entry", str(ctx.exception))

    def test_path_traversal_raises_with_exact_lineno(self) -> None:
        for bad in ("../evil@1.0.0", "adler2@1.0.0-alpha..1"):
            ebuild = self._write_ebuild(
                'EAPI=8\n'
                'CRATES="\n'
                f'\t{bad}\n'
                '"\n'
            )
            with self.assertRaises(cargo_crates.CargoCratesParseError) as ctx:
                cargo_crates.extract_ebuild_cargo_crate_dists(ebuild)
            self.assertEqual(ctx.exception.lineno, 3)
            self.assertIn("malformed CRATES entry", str(ctx.exception))

    def test_unterminated_crates_block_raises_with_start_lineno(self) -> None:
        for quote in ('"', "'"):
            ebuild = self._write_ebuild(
                'EAPI=8\n'
                f'CRATES={quote}\n'
                '\tadler2@2.0.1\n'
            )
            with self.assertRaises(cargo_crates.CargoCratesParseError) as ctx:
                cargo_crates.extract_ebuild_cargo_crate_dists(ebuild)
            self.assertEqual(ctx.exception.lineno, 2)
            self.assertIn("unterminated CRATES declaration", str(ctx.exception))

    def test_trailing_junk_after_closing_quote_raises(self) -> None:
        ebuild = self._write_ebuild('EAPI=8\nCRATES="adler2@2.0.1" extra\n')
        with self.assertRaises(cargo_crates.CargoCratesParseError) as ctx:
            cargo_crates.extract_ebuild_cargo_crate_dists(ebuild)
        self.assertEqual(ctx.exception.lineno, 2)
        self.assertIn("malformed CRATES declaration", str(ctx.exception))

        ebuild = self._write_ebuild(
            'EAPI=8\n'
            'CRATES="\n'
            '\tadler2@2.0.1\n'
            '" trailing\n'
        )
        with self.assertRaises(cargo_crates.CargoCratesParseError) as ctx:
            cargo_crates.extract_ebuild_cargo_crate_dists(ebuild)
        self.assertEqual(ctx.exception.lineno, 4)
        self.assertIn("malformed CRATES declaration", str(ctx.exception))


class TestRustVersionExtraction(unittest.TestCase):
    def setUp(self) -> None:
        self._tmp = tempfile.TemporaryDirectory()
        self.tmp_dir = Path(self._tmp.name)

    def tearDown(self) -> None:
        self._tmp.cleanup()

    def test_package_and_workspace_package(self) -> None:
        self.assertEqual(
            cargo_crates.extract_rust_version(
                {"package": {"rust-version": "1.98"}}
            ),
            "1.98.0",
        )
        self.assertEqual(
            cargo_crates.extract_rust_version(
                {"workspace": {"package": {"rust-version": "1.99.0"}}}
            ),
            "1.99.0",
        )
        self.assertEqual(
            cargo_crates.extract_rust_version(
                {"workspace": {"package": {"rust-version": "1.98"}}}
            ),
            "1.98.0",
        )

    def test_workspace_inheritance(self) -> None:
        doc = {
            "package": {"name": "demo", "rust-version": {"workspace": True}},
            "workspace": {"package": {"rust-version": "1.98"}},
        }
        self.assertEqual(cargo_crates.extract_rust_version(doc), "1.98.0")

    def test_decoy_tables_ignored(self) -> None:
        tar_path = _make_tarball(
            self.tmp_dir / "decoy.tar.gz",
            "vaultwarden-2.0.0",
            cargo_toml=(
                '[workspace.metadata.tooling]\nrust-version = "1.70.0"\n\n'
                '[workspace.package]\nrust-version = "1.99.0"\n'
            ),
        )
        self.assertEqual(
            cargo_crates.extract_tarball_rust_version(
                tar_path, "2.0.0", pkg_name="vaultwarden"
            ),
            "1.99.0",
        )

        decoy_only = _make_tarball(
            self.tmp_dir / "decoy-only.tar.gz",
            "vaultwarden-2.0.0",
            cargo_toml=(
                '[workspace.metadata.tooling]\nrust-version = "1.70.0"\n'
            ),
        )
        with self.assertRaises(cargo_crates.CargoCratesError) as ctx:
            cargo_crates.extract_tarball_rust_version(
                decoy_only, "2.0.0", pkg_name="vaultwarden"
            )
        self.assertIn("missing rust-version", str(ctx.exception))

    def test_invalid_versions_and_non_strings_rejected(self) -> None:
        bad_docs: list[dict[str, object]] = [
            {"package": {"rust-version": "1.98.0.1"}},
            {"workspace": {"package": {"rust-version": "1.98.0.1"}}},
            {"package": {"rust-version": True}},
            {"package": {"rust-version": False}},
            {"package": {"rust-version": 198}},
            {"package": {"rust-version": ["1.98"]}},
            {"package": {"rust-version": {"workspace": False}}},
            {"package": {"rust-version": {"workspace": "true"}}},
            {"package": {"rust-version": {"workspace": True, "extra": 1}}},
            {"package": {"rust-version": {"other": "1.98"}}},
            {"workspace": {"package": {"rust-version": True}}},
            {
                "workspace": {
                    "package": {"rust-version": {"workspace": True}}
                }
            },
            {"package": "not-a-table"},
            {"workspace": "not-a-table"},
            {"workspace": {"package": "not-a-table"}},
        ]
        for doc in bad_docs:
            with self.assertRaises(cargo_crates.CargoCratesError):
                cargo_crates.extract_rust_version(doc)

        with self.assertRaises(cargo_crates.CargoCratesError):
            cargo_crates.extract_rust_version(
                {"package": {"rust-version": {"workspace": True}}}
            )

    def test_tarball_errors(self) -> None:
        with self.assertRaises(cargo_crates.CargoCratesError) as ctx:
            cargo_crates.extract_tarball_rust_version(
                self.tmp_dir / "missing.tar.gz", "1.0.0"
            )
        self.assertIn("failed to read tarball", str(ctx.exception))

        no_toml = _make_tarball(
            self.tmp_dir / "no-toml.tar.gz",
            "vaultwarden-2.0.0",
            cargo_toml=None,
            cargo_lock='[[package]]\nname = "vaultwarden"\nversion = "2.0.0"\n',
        )
        with self.assertRaises(cargo_crates.CargoCratesError) as ctx:
            cargo_crates.extract_tarball_rust_version(
                no_toml, "2.0.0", pkg_name="vaultwarden"
            )
        self.assertIn("missing Cargo.toml", str(ctx.exception))

        bad_utf8 = _make_tarball(
            self.tmp_dir / "bad-utf8.tar.gz",
            "vaultwarden-2.0.0",
            cargo_toml=b"\xff\xfe",
        )
        with self.assertRaises(cargo_crates.CargoCratesError) as ctx:
            cargo_crates.extract_tarball_rust_version(
                bad_utf8, "2.0.0", pkg_name="vaultwarden"
            )
        self.assertIn("invalid TOML in Cargo.toml", str(ctx.exception))

        bad_toml = _make_tarball(
            self.tmp_dir / "bad-toml.tar.gz",
            "vaultwarden-2.0.0",
            cargo_toml="[workspace.package\nrust-version = 1.98\n",
        )
        with self.assertRaises(cargo_crates.CargoCratesError) as ctx:
            cargo_crates.extract_tarball_rust_version(
                bad_toml, "2.0.0", pkg_name="vaultwarden"
            )
        self.assertIn("invalid TOML in Cargo.toml", str(ctx.exception))

    def test_plan_crates_workspace_inheritance(self) -> None:
        tar_path = _make_tarball(
            self.tmp_dir / "ws.tar.gz",
            "mail-mcp-0.7.5",
            cargo_toml=(
                '[package]\nname = "mail-mcp"\n'
                "rust-version = { workspace = true }\n\n"
                '[workspace.package]\nrust-version = "1.98"\n'
            ),
            cargo_lock=(
                '[[package]]\nname = "mail-mcp"\nversion = "0.7.5"\n'
            ),
        )
        plan = cargo_crates.plan_crates(
            tar_path, "0.7.5", self.tmp_dir / "Manifest"
        )
        self.assertEqual(plan.rust_ver, "1.98.0")

    def test_rust_version_cli_subcommand(self) -> None:
        tar_path = _make_tarball(
            self.tmp_dir / "vw.tar.gz",
            "vaultwarden-2.0.0",
            cargo_toml=(
                '[workspace.metadata.tooling]\nrust-version = "1.70.0"\n\n'
                '[workspace.package]\nrust-version = "1.98"\n'
            ),
        )
        ok_proc = subprocess.run(
            [
                sys.executable, "-B", str(SCRIPTS_DIR / "cargo_crates.py"),
                "rust-version", "--pkg-name", "vaultwarden",
                str(tar_path), "2.0.0",
            ],
            capture_output=True,
            check=False,
            text=True,
        )
        self.assertEqual(ok_proc.returncode, 0)
        self.assertEqual(ok_proc.stdout.strip(), "1.98.0")

        bad_tar = _make_tarball(
            self.tmp_dir / "vw-bad.tar.gz",
            "vaultwarden-2.0.0",
            cargo_toml='[workspace.package]\nrust-version = "1.98.0.1"\n',
        )
        err_proc = subprocess.run(
            [
                sys.executable, "-B", str(SCRIPTS_DIR / "cargo_crates.py"),
                "rust-version", "--pkg-name", "vaultwarden",
                str(bad_tar), "2.0.0",
            ],
            capture_output=True,
            check=False,
            text=True,
        )
        self.assertNotEqual(err_proc.returncode, 0)
        self.assertIn("Error: invalid rust-version: '1.98.0.1'",
                      err_proc.stderr)
        self.assertNotIn("Traceback", err_proc.stderr)


if __name__ == "__main__":
    unittest.main()
