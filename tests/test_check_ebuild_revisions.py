#!/usr/bin/env python3
"""Offline unit tests for .scripts/check-ebuild-revisions.py."""

import contextlib
import importlib.util
import io
from pathlib import Path
import subprocess
import sys
import tempfile
from typing import Any
import unittest

sys.dont_write_bytecode = True

REPO_ROOT = Path(__file__).resolve().parent.parent
SCRIPT_PATH = REPO_ROOT / ".scripts" / "check-ebuild-revisions.py"


def _load_validator_module() -> Any:
    spec = importlib.util.spec_from_file_location(
        "check_ebuild_revisions", SCRIPT_PATH
    )
    if spec is None or spec.loader is None:
        raise RuntimeError(f"Unable to load module spec for {SCRIPT_PATH}")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


validator = _load_validator_module()


class TestCheckEbuildRevisions(unittest.TestCase):
    def setUp(self) -> None:
        self._tmp = tempfile.TemporaryDirectory()
        self.repo = Path(self._tmp.name)
        self._git("init", "--initial-branch=main")
        self._write(
            "net-misc/demo/demo-1.0.0.ebuild",
            "EAPI=8\n",
        )
        self._write(
            "net-misc/demo/files/demo.service",
            "[Unit]\nDescription=Demo\n",
        )
        self._write(
            "app-admin/untouched/untouched-2.0.0.ebuild",
            "EAPI=8\n",
        )
        self._write(
            "app-admin/untouched/files/untouched.service",
            "[Unit]\nDescription=Untouched\n",
        )
        self._commit("initial commit")
        self._git("checkout", "-b", "feature")

    def tearDown(self) -> None:
        self._tmp.cleanup()

    def _git(self, *args: str) -> str:
        proc = subprocess.run(
            ["git", "-C", str(self.repo), *args],
            capture_output=True,
            text=True,
            check=True,
        )
        return proc.stdout

    def _write(self, rel_path: str, content: str) -> Path:
        path = self.repo / rel_path
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(content, encoding="utf-8")
        return path

    def _commit(self, message: str) -> None:
        self._git("add", "--all")
        self._git(
            "-c",
            "user.name=Test",
            "-c",
            "user.email=test@example.invalid",
            "-c",
            "commit.gpgsign=false",
            "commit",
            "-m",
            message,
        )

    def _run_main(
        self, base_ref: str = "main", head_ref: str | None = None
    ) -> tuple[int, str, str]:
        argv = ["check-ebuild-revisions.py", "--base-ref", base_ref]
        if head_ref is not None:
            argv.extend(["--head-ref", head_ref])
        argv.append(str(self.repo))
        out = io.StringIO()
        err = io.StringIO()
        with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
            rc = validator.main(argv)
        return (rc, out.getvalue(), err.getvalue())

    def test_modified_files_without_revision_bump_fails(self) -> None:
        self._write(
            "net-misc/demo/files/demo.service",
            "[Unit]\nDescription=Updated\n",
        )
        self._commit("edit unit without bump")

        rc, _, err = self._run_main()
        self.assertEqual(rc, 1)
        self.assertIn("net-misc/demo", err)
        self.assertIn("net-misc/demo/files/demo.service", err)
        self.assertIn("base: demo-1.0.0.ebuild", err)
        self.assertIn("current: demo-1.0.0.ebuild", err)

    def test_added_and_deleted_files_without_bump_fail(self) -> None:
        self._write(
            "net-misc/demo/files/extra.conf",
            "key=val\n",
        )
        self._commit("add file without bump")

        rc, _, err = self._run_main()
        self.assertEqual(rc, 1)
        self.assertIn("net-misc/demo/files/extra.conf", err)

        (self.repo / "net-misc/demo/files/extra.conf").unlink()
        (self.repo / "net-misc/demo/files/demo.service").unlink()
        self._commit("delete file without bump")

        rc, _, err = self._run_main()
        self.assertEqual(rc, 1)
        self.assertIn("net-misc/demo/files/demo.service", err)

    def test_modified_files_with_revision_bump_passes(self) -> None:
        self._write(
            "net-misc/demo/files/demo.service",
            "[Unit]\nDescription=Updated\n",
        )
        self._git(
            "mv",
            "net-misc/demo/demo-1.0.0.ebuild",
            "net-misc/demo/demo-1.0.0-r1.ebuild",
        )
        self._commit("edit unit and bump revision")

        rc, out, err = self._run_main()
        self.assertEqual(rc, 0)
        self.assertEqual(err, "")
        self.assertIn("1 package(s)", out)

    def test_modified_files_with_upstream_version_bump_passes(self) -> None:
        self._write(
            "net-misc/demo/files/demo.service",
            "[Unit]\nDescription=Updated\n",
        )
        self._git(
            "mv",
            "net-misc/demo/demo-1.0.0.ebuild",
            "net-misc/demo/demo-1.1.0.ebuild",
        )
        self._commit("edit unit and bump upstream version")

        rc, out, err = self._run_main()
        self.assertEqual(rc, 0)
        self.assertEqual(err, "")
        self.assertIn("1 package(s)", out)

    def test_newly_added_package_does_not_require_bump(self) -> None:
        self._write("net-proxy/newpkg/newpkg-0.1.0.ebuild", "EAPI=8\n")
        self._write(
            "net-proxy/newpkg/files/newpkg.service",
            "[Unit]\nDescription=New\n",
        )
        self._commit("add new package")

        rc, out, err = self._run_main()
        self.assertEqual(rc, 0)
        self.assertEqual(err, "")
        self.assertIn("0 package(s)", out)

    def test_completely_removed_package_does_not_require_bump(self) -> None:
        self._git("rm", "-r", "net-misc/demo")
        self._commit("remove package")

        rc, out, err = self._run_main()
        self.assertEqual(rc, 0)
        self.assertEqual(err, "")
        self.assertIn("0 package(s)", out)

    def test_untouched_package_and_non_files_edits_pass(self) -> None:
        self._write("net-misc/demo/metadata.xml", "<pkgmetadata/>\n")
        self._commit("update metadata only")

        rc, out, err = self._run_main()
        self.assertEqual(rc, 0)
        self.assertEqual(err, "")
        self.assertIn("0 package(s)", out)

    def test_multi_ebuild_bumping_only_highest_fails(self) -> None:
        self._git("checkout", "main")
        self._write(
            "www-client/browser/browser-158.0.1.ebuild",
            "EAPI=8\n",
        )
        self._write(
            "www-client/browser/browser-159.0.1.ebuild",
            "EAPI=8\n",
        )
        self._write(
            "www-client/browser/browser-159.0.2.ebuild",
            "EAPI=8\n",
        )
        self._write(
            "www-client/browser/files/patch.py",
            "print('v1')\n",
        )
        self._commit("add multi-ebuild package")
        self._git("checkout", "-B", "feature")

        self._write(
            "www-client/browser/files/patch.py",
            "print('v2')\n",
        )
        self._git(
            "mv",
            "www-client/browser/browser-159.0.2.ebuild",
            "www-client/browser/browser-159.0.2-r1.ebuild",
        )
        self._commit("bump only highest ebuild")

        rc, _, err = self._run_main()
        self.assertEqual(rc, 1)
        self.assertIn("www-client/browser", err)
        self.assertIn("unbumped surviving ebuild(s)", err)
        self.assertIn("browser-158.0.1.ebuild", err)
        self.assertIn("browser-159.0.1.ebuild", err)
        self.assertNotIn("browser-159.0.2-r1.ebuild", err)

        self._git(
            "mv",
            "www-client/browser/browser-158.0.1.ebuild",
            "www-client/browser/browser-158.0.1-r1.ebuild",
        )
        self._git(
            "mv",
            "www-client/browser/browser-159.0.1.ebuild",
            "www-client/browser/browser-159.0.1-r1.ebuild",
        )
        self._commit("bump remaining surviving ebuilds")

        rc, out, err = self._run_main()
        self.assertEqual(rc, 0)
        self.assertEqual(err, "")
        self.assertIn("1 package(s)", out)

    def test_highest_version_regression_fails_even_without_survivors(
        self,
    ) -> None:
        self._write(
            "net-misc/demo/files/demo.service",
            "[Unit]\nDescription=Updated\n",
        )
        self._git(
            "mv",
            "net-misc/demo/demo-1.0.0.ebuild",
            "net-misc/demo/demo-0.9.0.ebuild",
        )
        self._commit("downgrade ebuild while editing files/")

        rc, _, err = self._run_main()
        self.assertEqual(rc, 1)
        self.assertIn("base: demo-1.0.0.ebuild", err)
        self.assertIn("current: demo-0.9.0.ebuild", err)

    def test_live_9999_ebuilds_remain_exempt(self) -> None:
        self._git("checkout", "main")
        self._write("net-misc/demo/demo-9999.ebuild", "EAPI=8\n")
        self._write("net-misc/liveonly/liveonly-9999.ebuild", "EAPI=8\n")
        self._write("net-misc/liveonly/files/live.conf", "v=1\n")
        self._commit("add live 9999 ebuilds")
        self._git("checkout", "-B", "feature")

        self._write("net-misc/demo/files/demo.service", "v2\n")
        self._git(
            "mv",
            "net-misc/demo/demo-1.0.0.ebuild",
            "net-misc/demo/demo-1.0.0-r1.ebuild",
        )
        self._write("net-misc/liveonly/files/live.conf", "v=2\n")
        self._commit("edit files with live ebuilds")

        rc, out, err = self._run_main()
        self.assertEqual(rc, 0)
        self.assertEqual(err, "")
        self.assertIn("1 package(s)", out)

    def test_untracked_files_addition_detected_locally(self) -> None:
        self._write(".gitignore", "*.ignored\n")
        self._commit("add gitignore")

        self._write(
            "net-misc/demo/files/ignored.ignored",
            "ignored\n",
        )
        rc, out, err = self._run_main()
        self.assertEqual(rc, 0)
        self.assertEqual(err, "")
        self.assertIn("0 package(s)", out)

        self._write(
            "net-misc/demo/files/untracked.conf",
            "key=val\n",
        )
        rc, _, err = self._run_main()
        self.assertEqual(rc, 1)
        self.assertIn("net-misc/demo/files/untracked.conf", err)

        rc, out, err = self._run_main(head_ref="HEAD")
        self.assertEqual(rc, 0)
        self.assertEqual(err, "")
        self.assertIn("0 package(s)", out)

        (self.repo / "net-misc/demo/demo-1.0.0.ebuild").rename(
            self.repo / "net-misc/demo/demo-1.0.0-r1.ebuild"
        )
        rc, out, err = self._run_main()
        self.assertEqual(rc, 0)
        self.assertEqual(err, "")
        self.assertIn("1 package(s)", out)

    def test_invalid_base_ref_exits_with_error(self) -> None:
        with self.assertRaises(SystemExit) as ctx:
            self._run_main(base_ref="refs/heads/does-not-exist")
        self.assertIn("ERROR:", str(ctx.exception))


if __name__ == "__main__":
    unittest.main()
