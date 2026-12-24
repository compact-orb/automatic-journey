#!/usr/bin/env python3
"""Validate Gentoo Manifest files under a repository root."""

import argparse
import re
import sys
from pathlib import Path

LINE_RE = re.compile(
    r"^(AUX|DIST|EBUILD|MISC)\s+(\S+)\s+\d+"
    r"(?:\s+[A-Z0-9]+\s+[0-9a-f]+)+$"
)
SHA_RE = re.compile(r"^[0-9a-f]{40}$")
GH_RE = re.compile(r"^https://github\.com/([^/]+)/([^/]+)$")
GIT_CRATES_START_RE = re.compile(
    r"^\s*(?:declare\s+-A\s+)?GIT_CRATES=\((.*)$"
)
GIT_CRATES_END_RE = re.compile(r"^\s*\)\s*(?:#.*)?$")
GIT_CRATES_ENTRY_RE = re.compile(
    r'^\s*\[([^\]]+)\]=("([^"]*)"|\'([^\']*)\'|(\S+))\s*(?:#.*)?$'
)


def parse_github_repo(uri: str) -> str | None:
    clean = uri.rstrip("/")
    if clean.endswith(".git"):
        clean = clean[:-4]
    match = GH_RE.match(clean)
    if not match:
        return None
    return match.group(2)


def check_ebuild_git_crates(
    manifest: Path, seen: set[tuple[str, str]]
) -> None:
    for ebuild in sorted(manifest.parent.glob("*.ebuild")):
        lines = ebuild.read_text(encoding="utf-8").splitlines()
        idx = 0
        while idx < len(lines):
            line = lines[idx]
            if line.lstrip().startswith("#"):
                idx += 1
                continue
            start_match = GIT_CRATES_START_RE.match(line)
            if not start_match:
                idx += 1
                continue
            start_lineno = idx + 1
            rest = start_match.group(1).strip()
            if rest.startswith(")"):
                idx += 1
                continue
            if rest and not rest.startswith("#"):
                sys.exit(
                    f"ERROR: {ebuild}:{start_lineno}: "
                    f"malformed GIT_CRATES declaration: {line!r}"
                )
            idx += 1
            closed = False
            expected_dists: list[tuple[str, str]] = []
            while idx < len(lines):
                entry_line = lines[idx]
                lineno = idx + 1
                idx += 1
                if GIT_CRATES_END_RE.match(entry_line):
                    closed = True
                    break
                if re.match(r"^\s*(?:#.*)?$", entry_line):
                    continue
                entry_match = GIT_CRATES_ENTRY_RE.match(entry_line)
                if not entry_match:
                    sys.exit(
                        f"ERROR: {ebuild}:{lineno}: "
                        f"malformed GIT_CRATES entry: {entry_line!r}"
                    )
                crate = entry_match.group(1)
                if entry_match.group(3) is not None:
                    val = entry_match.group(3)
                elif entry_match.group(4) is not None:
                    val = entry_match.group(4)
                else:
                    val = entry_match.group(5)
                parts = val.split(";")
                if len(parts) not in (2, 3):
                    sys.exit(
                        f"ERROR: {ebuild}:{lineno}: "
                        f"malformed GIT_CRATES value for {crate}: {val!r}"
                    )
                uri, commit = parts[0], parts[1]
                if not SHA_RE.match(commit):
                    sys.exit(
                        f"ERROR: {ebuild}:{lineno}: "
                        f"invalid GIT_CRATES commit for {crate}: {commit!r}"
                    )
                repo = parse_github_repo(uri)
                if not repo:
                    sys.exit(
                        f"ERROR: {ebuild}:{lineno}: "
                        f"unsupported GIT_CRATES URL for {crate}: {uri!r}"
                    )
                expected_dists.append((crate, f"{repo}-{commit}.gh.tar.gz"))
            if not closed:
                sys.exit(
                    f"ERROR: {ebuild}:{start_lineno}: "
                    f"unterminated GIT_CRATES declaration"
                )
            for crate, dist_name in expected_dists:
                if ("DIST", dist_name) not in seen:
                    sys.exit(
                        f"ERROR: {manifest}: missing DIST entry "
                        f"{dist_name} required by {ebuild.name} "
                        f"GIT_CRATES[{crate}]"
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

    print(f"Validated {len(manifests)} Manifest files.")
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv))
