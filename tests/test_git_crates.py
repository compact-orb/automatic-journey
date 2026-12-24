#!/usr/bin/env python3
"""Unit tests for .scripts/git_crates.py."""

import contextlib
import io
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

REPO_ROOT = Path(__file__).resolve().parent.parent
SCRIPTS_DIR = REPO_ROOT / ".scripts"
if str(SCRIPTS_DIR) not in sys.path:
    sys.path.insert(0, str(SCRIPTS_DIR))

sys.dont_write_bytecode = True
import git_crates  # noqa: E402

SHA_A = "a" * 40
SHA_B = "b" * 40
SHA_NEW_A = "1" * 40
SHA_NEW_B = "2" * 40
GH = "https://github.com"


class TestGitHubUrls(unittest.TestCase):
    def test_normalization_variants(self) -> None:
        self.assertEqual(
            git_crates.norm_github(f"{GH}/microsoft/mimalloc"),
            "microsoft/mimalloc",
        )
        self.assertEqual(
            git_crates.norm_github(f"{GH}/microsoft/mimalloc.git"),
            "microsoft/mimalloc",
        )
        self.assertEqual(
            git_crates.norm_github(f"{GH}/microsoft/mimalloc.git/"),
            "microsoft/mimalloc",
        )
        self.assertEqual(
            git_crates.parse_github_repo(f"{GH}/ramosbugs/openidconnect-rs/"),
            "openidconnect-rs",
        )

    def test_non_github_returns_none(self) -> None:
        self.assertIsNone(
            git_crates.norm_github("https://gitlab.com/microsoft/mimalloc")
        )
        self.assertIsNone(
            git_crates.parse_github_repo(f"{GH}/only-owner")
        )


class TestCargoLockParsing(unittest.TestCase):
    def setUp(self) -> None:
        self._tmp = tempfile.TemporaryDirectory()
        self.tmp_dir = Path(self._tmp.name)

    def tearDown(self) -> None:
        self._tmp.cleanup()

    def _write_lock(self, content: str) -> Path:
        lock = self.tmp_dir / "Cargo.lock"
        lock.write_text(content, encoding="utf-8")
        return lock

    def test_parses_git_crates_and_ignores_registry_and_path(self) -> None:
        lock = self._write_lock(
            f'version = 3\n\n'
            f'[[package]]\n'
            f'name = "vaultwarden"\n'
            f'version = "2.0.0"\n\n'
            f'[[package]]\n'
            f'name = "mimalloc"\n'
            f'version = "0.1.48"\n'
            f'source = "git+{GH}/microsoft/mimalloc?rev={SHA_A}#{SHA_A}"\n\n'
            f'[[package]]\n'
            f'name = "mimalloc-sys"\n'
            f'version = "0.1.48"\n'
            f'source = "git+{GH}/microsoft/mimalloc.git?branch=main'
            f'#{SHA_A}"\n\n'
            f'[[package]]\n'
            f'name = "openidconnect"\n'
            f'version = "4.0.0"\n'
            f'source = "git+{GH}/ramosbugs/openidconnect-rs#{SHA_B}"\n\n'
            f'[[package]]\n'
            f'name = "serde"\n'
            f'version = "1.0.0"\n'
            f'source = "registry+{GH}/rust-lang/crates.io-index"\n'
        )
        self.assertEqual(
            git_crates.parse_cargo_lock(lock),
            {
                "mimalloc": ("microsoft/mimalloc", SHA_A),
                "mimalloc-sys": ("microsoft/mimalloc", SHA_A),
                "openidconnect": ("ramosbugs/openidconnect-rs", SHA_B),
            },
        )

    def test_invalid_toml_raises_clean_error(self) -> None:
        lock = self._write_lock("[[package]\nname = 'broken\n")
        with self.assertRaises(git_crates.GitCratesError) as ctx:
            git_crates.parse_cargo_lock(lock)
        self.assertIn("Invalid TOML in Cargo.lock", str(ctx.exception))

    def test_non_string_source_raises_clean_error(self) -> None:
        lock = self._write_lock(
            '[[package]]\n'
            'name = "mimalloc"\n'
            'source = 12345\n'
        )
        with self.assertRaises(git_crates.GitCratesError) as ctx:
            git_crates.parse_cargo_lock(lock)
        self.assertIn("Invalid non-string source", str(ctx.exception))

    def test_non_string_name_for_git_source_raises_clean_error(self) -> None:
        lock = self._write_lock(
            f'[[package]]\n'
            f'name = 99\n'
            f'source = "git+{GH}/microsoft/mimalloc#{SHA_A}"\n'
        )
        with self.assertRaises(git_crates.GitCratesError) as ctx:
            git_crates.parse_cargo_lock(lock)
        self.assertIn("Missing or invalid package name", str(ctx.exception))

    def test_invalid_git_sha_raises(self) -> None:
        lock = self._write_lock(
            f'[[package]]\n'
            f'name = "mimalloc"\n'
            f'source = "git+{GH}/microsoft/mimalloc#notasha"\n'
        )
        with self.assertRaises(git_crates.GitCratesError) as ctx:
            git_crates.parse_cargo_lock(lock)
        self.assertIn("Invalid git source in Cargo.lock", str(ctx.exception))

    def test_non_github_git_url_raises(self) -> None:
        lock = self._write_lock(
            f'[[package]]\n'
            f'name = "mimalloc"\n'
            f'source = "git+https://gitlab.com/microsoft/mimalloc#{SHA_A}"\n'
        )
        with self.assertRaises(git_crates.GitCratesError) as ctx:
            git_crates.parse_cargo_lock(lock)
        self.assertIn(
            "Unsupported non-GitHub git crate URL for mimalloc",
            str(ctx.exception),
        )

    def test_conflicting_git_sources_raises(self) -> None:
        lock = self._write_lock(
            f'[[package]]\n'
            f'name = "mimalloc"\n'
            f'source = "git+{GH}/microsoft/mimalloc#{SHA_A}"\n\n'
            f'[[package]]\n'
            f'name = "mimalloc"\n'
            f'source = "git+{GH}/microsoft/mimalloc#{SHA_B}"\n'
        )
        with self.assertRaises(git_crates.GitCratesError) as ctx:
            git_crates.parse_cargo_lock(lock)
        self.assertIn("Conflicting git sources", str(ctx.exception))


class TestGitCratesBlockParsing(unittest.TestCase):
    def setUp(self) -> None:
        self._tmp = tempfile.TemporaryDirectory()
        self.tmp_dir = Path(self._tmp.name)

    def tearDown(self) -> None:
        self._tmp.cleanup()

    def test_malformed_start_line_with_trailing_tokens_fails(self) -> None:
        lines = [
            "EAPI=8",
            f'declare -A GIT_CRATES=( [mimalloc]="{GH}/o/r;{SHA_A}" )',
        ]
        with self.assertRaises(git_crates.GitCratesParseError) as ctx:
            git_crates.parse_git_crates_blocks(lines)
        self.assertEqual(ctx.exception.lineno, 2)
        self.assertIn("malformed GIT_CRATES declaration", str(ctx.exception))

    def test_single_line_empty_with_trailing_junk_fails(self) -> None:
        lines = ["declare -A GIT_CRATES=() extra"]
        with self.assertRaises(git_crates.GitCratesParseError) as ctx:
            git_crates.parse_git_crates_blocks(lines)
        self.assertEqual(ctx.exception.lineno, 1)
        self.assertIn("malformed GIT_CRATES declaration", str(ctx.exception))

    def test_single_line_empty_with_comment_succeeds(self) -> None:
        lines = ["declare -A GIT_CRATES=() # empty"]
        blocks = git_crates.parse_git_crates_blocks(lines)
        self.assertEqual(len(blocks), 1)
        self.assertTrue(blocks[0].single_line)
        self.assertEqual(blocks[0].entries, [])

    def test_unterminated_block_fails(self) -> None:
        lines = [
            "declare -A GIT_CRATES=(",
            f'\t[mimalloc]="{GH}/microsoft/mimalloc;{SHA_A};dir"',
        ]
        with self.assertRaises(git_crates.GitCratesParseError) as ctx:
            git_crates.parse_git_crates_blocks(lines)
        self.assertEqual(ctx.exception.lineno, 1)
        self.assertIn("unterminated GIT_CRATES declaration", str(ctx.exception))

    def test_extract_manifest_dists(self) -> None:
        ebuild = self.tmp_dir / "demo-1.0.ebuild"
        ebuild.write_text(
            "EAPI=8\n"
            "declare -A GIT_CRATES=( # git deps\n"
            "    # pinned crates\n"
            f'    [mimalloc]="{GH}/microsoft/mimalloc.git;{SHA_A};dir"\n'
            f"    [openidconnect]='{GH}/ramosbugs/openidconnect-rs;{SHA_B}'\n"
            ")\n",
            encoding="utf-8",
        )
        self.assertEqual(
            git_crates.extract_ebuild_git_crate_dists(ebuild),
            [
                ("mimalloc", f"mimalloc-{SHA_A}.gh.tar.gz"),
                ("openidconnect", f"openidconnect-rs-{SHA_B}.gh.tar.gz"),
            ],
        )


class TestSyncEbuildGitCrates(unittest.TestCase):
    def setUp(self) -> None:
        self._tmp = tempfile.TemporaryDirectory()
        self.tmp_dir = Path(self._tmp.name)

    def tearDown(self) -> None:
        self._tmp.cleanup()

    def _write_files(
        self, lock_text: str, ebuild_text: str
    ) -> tuple[Path, Path]:
        lock = self.tmp_dir / "Cargo.lock"
        ebuild = self.tmp_dir / "vaultwarden-2.0.0.ebuild"
        lock.write_text(lock_text, encoding="utf-8")
        ebuild.write_text(ebuild_text, encoding="utf-8")
        return lock, ebuild

    def test_preserves_comments_and_blank_lines_on_rewrite(self) -> None:
        lock_text = (
            f'[[package]]\n'
            f'name = "mimalloc"\n'
            f'source = "git+{GH}/microsoft/mimalloc#{SHA_NEW_A}"\n\n'
            f'[[package]]\n'
            f'name = "openidconnect"\n'
            f'source = "git+{GH}/ramosbugs/openidconnect-rs#{SHA_NEW_B}"\n'
        )
        ebuild_text = (
            "EAPI=8\n\n"
            "declare -A GIT_CRATES=(\n"
            "\t# mimalloc fork\n"
            f'\t[mimalloc]="{GH}/microsoft/mimalloc;{SHA_A};dir" # keep\n'
            "\n"
            "\t# oidc crate\n"
            f"\t[openidconnect]='{GH}/ramosbugs/openidconnect-rs;{SHA_B}'\n"
            ")\n\n"
            "inherit cargo\n"
        )
        lock, ebuild = self._write_files(lock_text, ebuild_text)
        archives = git_crates.sync_ebuild_git_crates(lock, ebuild)
        self.assertEqual(
            archives,
            [
                ("microsoft/mimalloc", SHA_NEW_A),
                ("ramosbugs/openidconnect-rs", SHA_NEW_B),
            ],
        )
        expected = (
            "EAPI=8\n\n"
            "declare -A GIT_CRATES=(\n"
            "\t# mimalloc fork\n"
            f'\t[mimalloc]="{GH}/microsoft/mimalloc;{SHA_NEW_A};dir" # keep\n'
            "\n"
            "\t# oidc crate\n"
            f"\t[openidconnect]='{GH}/ramosbugs/openidconnect-rs;"
            f"{SHA_NEW_B}'\n"
            ")\n\n"
            "inherit cargo\n"
        )
        self.assertEqual(ebuild.read_text(encoding="utf-8"), expected)

    def test_drops_block_and_collapses_blank_lines_when_all_dropped(
        self,
    ) -> None:
        lock_text = '[[package]]\nname = "vaultwarden"\nversion = "2.0.0"\n'
        ebuild_text = (
            "EAPI=8\n\n"
            "declare -A GIT_CRATES=(\n"
            "\t# comment that should not keep empty block alive\n"
            f'\t[mimalloc]="{GH}/microsoft/mimalloc;{SHA_A};dir"\n'
            ")\n\n"
            "inherit cargo\n"
        )
        lock, ebuild = self._write_files(lock_text, ebuild_text)
        archives = git_crates.sync_ebuild_git_crates(lock, ebuild)
        self.assertEqual(archives, [])
        self.assertEqual(
            ebuild.read_text(encoding="utf-8"),
            "EAPI=8\n\ninherit cargo\n",
        )

    def test_drops_single_line_empty_block_and_collapses_blanks(self) -> None:
        lock_text = '[[package]]\nname = "vaultwarden"\nversion = "2.0.0"\n'
        ebuild_text = "EAPI=8\n\ndeclare -A GIT_CRATES=()\n\ninherit cargo\n"
        lock, ebuild = self._write_files(lock_text, ebuild_text)
        archives = git_crates.sync_ebuild_git_crates(lock, ebuild)
        self.assertEqual(archives, [])
        self.assertEqual(
            ebuild.read_text(encoding="utf-8"),
            "EAPI=8\n\ninherit cargo\n",
        )

    def test_unmapped_crate_fails(self) -> None:
        lock_text = (
            f'[[package]]\n'
            f'name = "new-crate"\n'
            f'source = "git+{GH}/org/new-crate#{SHA_NEW_A}"\n'
        )
        ebuild_text = (
            "EAPI=8\n"
            "declare -A GIT_CRATES=(\n"
            f'\t[mimalloc]="{GH}/microsoft/mimalloc;{SHA_A};dir"\n'
            ")\n"
        )
        lock, ebuild = self._write_files(lock_text, ebuild_text)
        with self.assertRaises(git_crates.GitCratesError) as ctx:
            git_crates.sync_ebuild_git_crates(lock, ebuild)
        self.assertIn(
            f"Unmapped git crate in Cargo.lock: new-crate "
            f"({GH}/org/new-crate#{SHA_NEW_A})",
            str(ctx.exception),
        )

    def test_repo_url_change_fails(self) -> None:
        lock_text = (
            f'[[package]]\n'
            f'name = "mimalloc"\n'
            f'source = "git+{GH}/other-org/mimalloc#{SHA_NEW_A}"\n'
        )
        ebuild_text = (
            "EAPI=8\n"
            "declare -A GIT_CRATES=(\n"
            f'\t[mimalloc]="{GH}/microsoft/mimalloc;{SHA_A};dir"\n'
            ")\n"
        )
        lock, ebuild = self._write_files(lock_text, ebuild_text)
        with self.assertRaises(git_crates.GitCratesError) as ctx:
            git_crates.sync_ebuild_git_crates(lock, ebuild)
        self.assertIn(
            "GIT_CRATES repo URL changed for mimalloc:",
            str(ctx.exception),
        )

    def test_malformed_start_line_fails_in_sync(self) -> None:
        lock_text = '[[package]]\nname = "vaultwarden"\n'
        ebuild_text = (
            "EAPI=8\n"
            "declare -A GIT_CRATES=( trailing_token\n"
            ")\n"
        )
        lock, ebuild = self._write_files(lock_text, ebuild_text)
        with self.assertRaises(git_crates.GitCratesParseError) as ctx:
            git_crates.sync_ebuild_git_crates(lock, ebuild)
        self.assertIn("malformed GIT_CRATES declaration", str(ctx.exception))

    def test_cli_outputs_deduped_archives_and_clean_errors(self) -> None:
        lock_text = (
            f'[[package]]\n'
            f'name = "mimalloc"\n'
            f'source = "git+{GH}/microsoft/mimalloc#{SHA_NEW_A}"\n\n'
            f'[[package]]\n'
            f'name = "mimalloc-sys"\n'
            f'source = "git+{GH}/microsoft/mimalloc#{SHA_NEW_A}"\n'
        )
        ebuild_text = (
            "EAPI=8\n"
            "declare -A GIT_CRATES=(\n"
            f'\t[mimalloc]="{GH}/microsoft/mimalloc;{SHA_A};dir"\n'
            f'\t[mimalloc-sys]="{GH}/microsoft/mimalloc;{SHA_A};dir/sys"\n'
            ")\n"
        )
        lock, ebuild = self._write_files(lock_text, ebuild_text)
        stdout = io.StringIO()
        with contextlib.redirect_stdout(stdout):
            rc = git_crates.main(["git_crates.py", str(lock), str(ebuild)])
        self.assertEqual(rc, 0)
        self.assertEqual(
            stdout.getvalue(),
            f"microsoft/mimalloc {SHA_NEW_A}\n",
        )

        bad_lock = self.tmp_dir / "bad.lock"
        bad_lock.write_text("[[package]\n", encoding="utf-8")
        proc = subprocess.run(
            [sys.executable, str(SCRIPTS_DIR / "git_crates.py"),
             str(bad_lock), str(ebuild)],
            capture_output=True,
            check=False,
            text=True,
        )
        self.assertNotEqual(proc.returncode, 0)
        self.assertIn("Error: Invalid TOML in Cargo.lock", proc.stderr)
        self.assertNotIn("Traceback", proc.stderr)

        help_proc = subprocess.run(
            [sys.executable, str(SCRIPTS_DIR / "git_crates.py"), "--help"],
            capture_output=True,
            check=False,
            text=True,
        )
        self.assertEqual(help_proc.returncode, 0)
        self.assertIn("usage: git_crates.py", help_proc.stdout)


if __name__ == "__main__":
    unittest.main()
