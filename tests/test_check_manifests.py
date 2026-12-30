#!/usr/bin/env python3
"""Direct unit tests for .scripts/check-manifests.py."""

import contextlib
import importlib.util
import io
from pathlib import Path
import sys
import tempfile
from typing import Any
import unittest

sys.dont_write_bytecode = True

REPO_ROOT = Path(__file__).resolve().parent.parent
SCRIPTS_DIR = REPO_ROOT / ".scripts"
SCRIPT_PATH = SCRIPTS_DIR / "check-manifests.py"

if str(SCRIPTS_DIR) not in sys.path:
    sys.path.insert(0, str(SCRIPTS_DIR))


def _load_manifest_module() -> Any:
    spec = importlib.util.spec_from_file_location(
        "check_manifests", SCRIPT_PATH
    )
    if spec is None or spec.loader is None:
        raise RuntimeError(f"Unable to load module spec for {SCRIPT_PATH}")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


manifests = _load_manifest_module()


class TestSrcUriParsing(unittest.TestCase):
    def setUp(self) -> None:
        self._tmp = tempfile.TemporaryDirectory()
        self.tmp_dir = Path(self._tmp.name)

    def tearDown(self) -> None:
        self._tmp.cleanup()

    def test_derive_ebuild_vars_with_and_without_revision(self) -> None:
        eb_plain = self.tmp_dir / "net-misc" / "laughing-octo-spork" / (
            "laughing-octo-spork-0.1.0.ebuild"
        )
        self.assertEqual(
            manifests.derive_ebuild_vars(eb_plain),
            {
                "CATEGORY": "net-misc",
                "PN": "laughing-octo-spork",
                "PV": "0.1.0",
                "PR": "r0",
                "PVR": "0.1.0",
                "P": "laughing-octo-spork-0.1.0",
                "PF": "laughing-octo-spork-0.1.0",
            },
        )

        eb_rev = self.tmp_dir / "net-proxy" / "mcp-auth-proxy" / (
            "mcp-auth-proxy-2.11.5-r1.ebuild"
        )
        self.assertEqual(
            manifests.derive_ebuild_vars(eb_rev),
            {
                "CATEGORY": "net-proxy",
                "PN": "mcp-auth-proxy",
                "PV": "2.11.5",
                "PR": "r1",
                "PVR": "2.11.5-r1",
                "P": "mcp-auth-proxy-2.11.5",
                "PF": "mcp-auth-proxy-2.11.5-r1",
            },
        )

    def test_expand_vars_operators(self) -> None:
        env = {"PN": "demo", "PV": "1.2.3_p02", "EMPTY": ""}
        self.assertEqual(
            manifests.expand_vars("${PN}-${PV/_p/-}.tar.gz", env),
            "demo-1.2.3-02.tar.gz",
        )
        self.assertEqual(
            manifests.expand_vars("${PV//./_}", env),
            "1_2_3_p02",
        )
        self.assertEqual(
            manifests.expand_vars("${PV%%.*}-${PV#*.}", env),
            "1-2.3_p02",
        )
        self.assertEqual(
            manifests.expand_vars("${EMPTY:-fallback}-${UNSET:-ok}", env),
            "fallback-ok",
        )
        self.assertEqual(
            manifests.expand_vars("${CARGO_CRATE_URIS}", env),
            "",
        )

    def test_extract_src_uri_conditionals_and_ignores_phases(self) -> None:
        pkg_dir = self.tmp_dir / "www-client" / "google-chrome"
        pkg_dir.mkdir(parents=True)
        eb = pkg_dir / "google-chrome-159.0.1.ebuild"
        eb.write_text(
            'EAPI=8\n'
            'if [[ ${PN} == google-chrome ]]; then\n'
            '\tMY_PN=${PN}-stable\n'
            'else\n'
            '\tMY_PN=${PN}\n'
            'fi\n'
            'MY_P="${MY_PN}_${PV}-1"\n'
            'SRC_URI="\n'
            '\thttps://example.invalid/${MY_PN}/${MY_P}_amd64.deb\n'
            '\t!minimal? (\n'
            '\t\thttps://example.invalid/raw.bin\n'
            '\t\t\t-> renamed-${PV}.bin\n'
            '\t)\n'
            '"\n'
            'SRC_URI+=" https://example.invalid/extra.tar.xz"\n'
            'src_unpack() {\n'
            '\tSRC_URI="https://example.invalid/ignored-in-phase.tar.gz"\n'
            '}\n',
            encoding="utf-8",
        )
        src_uri = manifests.extract_ebuild_src_uri(eb)
        dists = manifests.parse_src_uri_dists(src_uri, eb.name)
        self.assertEqual(
            dists,
            [
                "google-chrome-stable_159.0.1-1_amd64.deb",
                "renamed-159.0.1.bin",
                "extra.tar.xz",
            ],
        )

    def test_parse_src_uri_rejects_malformed_arrow(self) -> None:
        with self.assertRaises(manifests.SrcUriParseError) as ctx:
            manifests.parse_src_uri_dists("-> orphan.tar.gz", "demo-1.ebuild")
        self.assertNotIn("demo-1.ebuild", str(ctx.exception))
        with self.assertRaises(manifests.SrcUriParseError):
            manifests.parse_src_uri_dists(
                "https://example.invalid/a.tar.gz ->", "demo-1.ebuild"
            )
        with self.assertRaises(manifests.SrcUriParseError):
            manifests.parse_src_uri_dists(
                "https://example.invalid/a.tar.gz -> )", "demo-1.ebuild"
            )

        pkg_dir = self.tmp_dir / "net-misc" / "broken-uri"
        pkg_dir.mkdir(parents=True)
        eb = pkg_dir / "broken-uri-1.0.ebuild"
        eb.write_text('EAPI=8\nSRC_URI="-> orphan.tar.gz"\n', encoding="utf-8")
        with self.assertRaises(SystemExit) as sys_ctx:
            manifests.collect_expected_dists(pkg_dir)
        err_msg = str(sys_ctx.exception)
        self.assertIn(str(eb), err_msg)
        self.assertEqual(err_msg.count(eb.name), 1)

    def test_main_missing_manifest_dist_and_orphan(self) -> None:
        pkg = "laughing-octo-spork"
        pkg_dir = self.tmp_dir / "net-misc" / pkg
        pkg_dir.mkdir(parents=True)
        eb = pkg_dir / f"{pkg}-0.1.0.ebuild"
        eb.write_text(
            'EAPI=8\n'
            'SRC_URI="https://example.invalid/v${PV}.tar.gz -> ${P}.tar.gz"\n',
            encoding="utf-8",
        )

        # Missing Manifest fails.
        with self.assertRaises(SystemExit) as ctx:
            manifests.main(["check-manifests.py", str(self.tmp_dir)])
        self.assertIn("missing Manifest file", str(ctx.exception))

        # Matching Manifest passes.
        mf = pkg_dir / "Manifest"
        mf.write_text(
            f"DIST {pkg}-0.1.0.tar.gz 100 BLAKE2B abcd SHA512 ef01\n",
            encoding="utf-8",
        )
        out = io.StringIO()
        with contextlib.redirect_stdout(out):
            rc = manifests.main(["check-manifests.py", str(self.tmp_dir)])
        self.assertEqual(rc, 0)
        self.assertEqual(out.getvalue().strip(), "Validated 1 Manifest files.")

        # Extra orphaned DIST fails.
        mf.write_text(
            f"DIST {pkg}-0.1.0.tar.gz 100 BLAKE2B abcd SHA512 ef01\n"
            f"DIST {pkg}-0.0.9.tar.gz 100 BLAKE2B abcd SHA512 ef01\n",
            encoding="utf-8",
        )
        with self.assertRaises(SystemExit) as ctx:
            manifests.main(["check-manifests.py", str(self.tmp_dir)])
        self.assertIn(
            f"orphaned DIST entry {pkg}-0.0.9.tar.gz", str(ctx.exception)
        )


if __name__ == "__main__":
    unittest.main()
