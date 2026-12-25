#!/usr/bin/env python3
"""Check a GitHub Release API JSON payload for a target asset's SHA-256."""

import argparse
import json
import sys


class ReleaseAssetDigestError(ValueError):
    """Error raised when a GitHub Release API payload is invalid."""


def check_release_asset_digest(
    asset_name: str, local_sha: str, raw_json: str
) -> str:
    """Return release asset status for asset_name against local_sha.

    Possible return values:
    - "exists": asset exists with a matching sha256 digest
    - "mismatch <remote_sha>": asset exists with a different sha256 digest
    - "missing-digest": asset exists without a valid sha256 digest
    - "starter <id>": asset is in "starter" state with a valid positive int id
    - "missing": asset is not present in the release assets list
    """
    if not raw_json.strip():
        raise ReleaseAssetDigestError("empty release API response")
    try:
        data = json.loads(raw_json)
    except json.JSONDecodeError as exc:
        raise ReleaseAssetDigestError("invalid release API JSON") from exc
    if not isinstance(data, dict):
        raise ReleaseAssetDigestError("release API JSON root must be an object")
    assets = data.get("assets")
    if not isinstance(assets, list):
        raise ReleaseAssetDigestError("release API JSON missing assets list")

    for entry in assets:
        if not isinstance(entry, dict):
            continue
        if entry.get("name") != asset_name:
            continue
        if entry.get("state") == "starter":
            asset_id = entry.get("id")
            if (
                isinstance(asset_id, bool)
                or not isinstance(asset_id, int)
                or asset_id <= 0
            ):
                raise ReleaseAssetDigestError("invalid starter asset id")
            return f"starter {asset_id}"
        digest = entry.get("digest")
        if not isinstance(digest, str) or not digest.startswith("sha256:"):
            return "missing-digest"
        remote_sha = digest[7:]
        if not remote_sha:
            return "missing-digest"
        if remote_sha.lower() != local_sha.lower():
            return f"mismatch {remote_sha}"
        return "exists"
    return "missing"


def build_parser() -> argparse.ArgumentParser:
    """Construct the CLI argument parser."""
    parser = argparse.ArgumentParser(
        prog="release_asset_digest.py",
        description=(
            "Inspect GitHub Release JSON and verify a release asset SHA-256."
        ),
    )
    parser.add_argument("asset", help="Expected release asset filename")
    parser.add_argument("local_sha", help="Expected local SHA-256 hex digest")
    parser.add_argument("release_json", help="Raw GitHub Release API JSON")
    return parser


def main(argv: list[str] | None = None) -> int:
    """CLI entrypoint."""
    parser = build_parser()
    args = parser.parse_args(argv)
    try:
        result = check_release_asset_digest(
            args.asset, args.local_sha, args.release_json
        )
    except ReleaseAssetDigestError as exc:
        print(f"Error: {exc}", file=sys.stderr)
        return 1
    print(result)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
