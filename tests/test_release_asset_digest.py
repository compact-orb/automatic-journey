#!/usr/bin/env python3
"""Unit tests for .scripts/release_asset_digest.py."""

import contextlib
import io
import json
from pathlib import Path
import subprocess
import sys
import unittest

REPO_ROOT = Path(__file__).resolve().parent.parent
SCRIPTS_DIR = REPO_ROOT / ".scripts"
if str(SCRIPTS_DIR) not in sys.path:
    sys.path.insert(0, str(SCRIPTS_DIR))

sys.dont_write_bytecode = True
import release_asset_digest  # noqa: E402

ASSET = "demo-1.0-deps.tar.xz"
SHA_A = "a" * 64
SHA_B = "b" * 64


class TestCheckReleaseAssetDigest(unittest.TestCase):
    def test_matching_digest_case_insensitive(self) -> None:
        raw_lower = json.dumps(
            {"assets": [{"name": ASSET, "digest": f"sha256:{SHA_A}"}]}
        )
        self.assertEqual(
            release_asset_digest.check_release_asset_digest(
                ASSET, SHA_A, raw_lower
            ),
            "exists",
        )
        raw_upper = json.dumps(
            {"assets": [{"name": ASSET, "digest": f"sha256:{SHA_A.upper()}"}]}
        )
        self.assertEqual(
            release_asset_digest.check_release_asset_digest(
                ASSET, SHA_A, raw_upper
            ),
            "exists",
        )

    def test_mismatched_digest(self) -> None:
        raw = json.dumps(
            {"assets": [{"name": ASSET, "digest": f"sha256:{SHA_B}"}]}
        )
        self.assertEqual(
            release_asset_digest.check_release_asset_digest(ASSET, SHA_A, raw),
            f"mismatch {SHA_B}",
        )

    def test_missing_or_malformed_digest(self) -> None:
        cases = [
            {"name": ASSET},
            {"name": ASSET, "digest": None},
            {"name": ASSET, "digest": 12345},
            {"name": ASSET, "digest": ""},
            {"name": ASSET, "digest": f"md5:{SHA_A}"},
            {"name": ASSET, "digest": "sha256:"},
        ]
        for entry in cases:
            raw = json.dumps({"assets": [entry]})
            self.assertEqual(
                release_asset_digest.check_release_asset_digest(
                    ASSET, SHA_A, raw
                ),
                "missing-digest",
            )

    def test_starter_asset_valid_id(self) -> None:
        raw = json.dumps(
            {
                "assets": [
                    {
                        "id": 42,
                        "name": ASSET,
                        "state": "starter",
                        "digest": None,
                    }
                ]
            }
        )
        self.assertEqual(
            release_asset_digest.check_release_asset_digest(ASSET, SHA_A, raw),
            "starter 42",
        )

    def test_starter_asset_invalid_ids(self) -> None:
        bad_entries = [
            {"name": ASSET, "state": "starter"},
            {"id": None, "name": ASSET, "state": "starter"},
            {"id": True, "name": ASSET, "state": "starter"},
            {"id": False, "name": ASSET, "state": "starter"},
            {"id": 0, "name": ASSET, "state": "starter"},
            {"id": -5, "name": ASSET, "state": "starter"},
            {"id": "42", "name": ASSET, "state": "starter"},
            {"id": 1.5, "name": ASSET, "state": "starter"},
        ]
        for entry in bad_entries:
            raw = json.dumps({"assets": [entry]})
            with self.assertRaises(
                release_asset_digest.ReleaseAssetDigestError
            ):
                release_asset_digest.check_release_asset_digest(
                    ASSET, SHA_A, raw
                )

    def test_missing_asset_and_skips_non_dict_entries(self) -> None:
        self.assertEqual(
            release_asset_digest.check_release_asset_digest(
                ASSET, SHA_A, json.dumps({"assets": []})
            ),
            "missing",
        )
        raw = json.dumps(
            {
                "assets": [
                    "not-a-dict",
                    123,
                    None,
                    {"name": "other.tar.xz", "digest": f"sha256:{SHA_A}"},
                ]
            }
        )
        self.assertEqual(
            release_asset_digest.check_release_asset_digest(ASSET, SHA_A, raw),
            "missing",
        )

    def test_malformed_json_and_schema_errors(self) -> None:
        bad_payloads = [
            "",
            "   \n\t ",
            "not-json",
            "[]",
            "123",
            "null",
            "{}",
            json.dumps({"assets": None}),
            json.dumps({"assets": {}}),
            json.dumps({"assets": "none"}),
        ]
        for payload in bad_payloads:
            with self.assertRaises(
                release_asset_digest.ReleaseAssetDigestError
            ):
                release_asset_digest.check_release_asset_digest(
                    ASSET, SHA_A, payload
                )


class TestCli(unittest.TestCase):
    def test_main_success_and_error(self) -> None:
        raw = json.dumps(
            {"assets": [{"name": ASSET, "digest": f"sha256:{SHA_A}"}]}
        )
        stdout = io.StringIO()
        with contextlib.redirect_stdout(stdout):
            rc = release_asset_digest.main([ASSET, SHA_A, raw])
        self.assertEqual(rc, 0)
        self.assertEqual(stdout.getvalue().strip(), "exists")

        stderr = io.StringIO()
        with contextlib.redirect_stderr(stderr):
            rc = release_asset_digest.main([ASSET, SHA_A, "not-json"])
        self.assertEqual(rc, 1)
        self.assertIn("Error:", stderr.getvalue())

    def test_subprocess_help_and_dash_json(self) -> None:
        script = str(SCRIPTS_DIR / "release_asset_digest.py")
        help_proc = subprocess.run(
            [sys.executable, "-B", script, "--help"],
            capture_output=True,
            check=False,
            text=True,
        )
        self.assertEqual(help_proc.returncode, 0)
        self.assertIn("usage: release_asset_digest.py", help_proc.stdout)

        err_proc = subprocess.run(
            [sys.executable, "-B", script, "--", ASSET, SHA_A, "-bad"],
            capture_output=True,
            check=False,
            text=True,
        )
        self.assertEqual(err_proc.returncode, 1)
        self.assertIn("Error:", err_proc.stderr)
        self.assertNotIn("Traceback", err_proc.stderr)


if __name__ == "__main__":
    unittest.main()
