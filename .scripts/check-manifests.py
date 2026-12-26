#!/usr/bin/env python3
"""Validate Gentoo Manifest files under a repository root."""

import argparse
from pathlib import Path
import re
import sys

sys.dont_write_bytecode = True
import cargo_crates  # noqa: E402
import git_crates  # noqa: E402

LINE_RE = re.compile(
    r"^(AUX|DIST|EBUILD|MISC)\s+(\S+)\s+\d+"
    r"(?:\s+[A-Z0-9]+\s+[0-9a-f]+)+$"
)


def check_ebuild_git_crates(
    manifest: Path, seen: set[tuple[str, str]]
) -> None:
    for ebuild in sorted(manifest.parent.glob("*.ebuild")):
        try:
            expected_dists = git_crates.extract_ebuild_git_crate_dists(ebuild)
        except git_crates.GitCratesParseError as exc:
            sys.exit(f"ERROR: {ebuild}:{exc.lineno}: {exc}")
        for crate, dist_name in expected_dists:
            if ("DIST", dist_name) not in seen:
                sys.exit(
                    f"ERROR: {manifest}: missing DIST entry "
                    f"{dist_name} required by {ebuild.name} "
                    f"GIT_CRATES[{crate}]"
                )


def check_ebuild_cargo_crates(
    manifest: Path, seen: set[tuple[str, str]]
) -> None:
    for ebuild in sorted(manifest.parent.glob("*.ebuild")):
        try:
            expected_dists = cargo_crates.extract_ebuild_cargo_crate_dists(
                ebuild
            )
        except cargo_crates.CargoCratesParseError as exc:
            sys.exit(f"ERROR: {ebuild}:{exc.lineno}: {exc}")
        for crate, dist_name in expected_dists:
            if ("DIST", dist_name) not in seen:
                sys.exit(
                    f"ERROR: {manifest}: missing DIST entry "
                    f"{dist_name} required by {ebuild.name} "
                    f"CRATES ({crate})"
                )


def main(argv: list[str]) -> int:
    parser = argparse.ArgumentParser(
        prog="check-manifests.py",
        description="Validate Gentoo Manifest files under a repository root.",
    )
    parser.add_argument(
        "root_dir",
        nargs="?",
        default=".",
        help="Repository root directory to scan (default: .)",
    )
    args = parser.parse_args(argv[1:])

    root = Path(args.root_dir)
    if not root.exists():
        sys.exit(f"ERROR: Root directory does not exist: {root}")
    if not root.is_dir():
        sys.exit(f"ERROR: Root path is not a directory: {root}")

    manifests = sorted(
        p for p in root.rglob("Manifest")
        if ".git" not in p.parts
    )
    if not manifests:
        sys.exit("ERROR: No Manifest files found")

    for manifest in manifests:
        lines = manifest.read_text(encoding="utf-8").splitlines()
        if not lines:
            sys.exit(f"ERROR: {manifest} is empty")
        seen = set()
        for lineno, line in enumerate(lines, start=1):
            match = LINE_RE.match(line)
            if not match:
                sys.exit(
                    f"ERROR: {manifest}:{lineno}: "
                    f"invalid Manifest entry: {line!r}"
                )
            key = (match.group(1), match.group(2))
            if key in seen:
                sys.exit(
                    f"ERROR: {manifest}:{lineno}: "
                    f"duplicate Manifest entry: {key[0]} {key[1]}"
                )
            seen.add(key)
        check_ebuild_git_crates(manifest, seen)
        check_ebuild_cargo_crates(manifest, seen)

    print(f"Validated {len(manifests)} Manifest files.")
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv))
