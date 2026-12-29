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
EBUILD_REV_RE = re.compile(r"-r\d+$")
PN_IF_RE = re.compile(
    r'^\s*if\s+\[\[\s+\$\{?PN\}?\s+==\s+([^\s\]]+)\s+\]\];\s*then\s*$'
)
VAR_ASSIGN_RE = re.compile(r'^\s*(MY_PN|MY_P)=(["\']?)(.*?)\2\s*$')
SRC_URI_START_RE = re.compile(r'^\s*SRC_URI\+?=([\'"])(.*)$')
VAR_SUB_RE = re.compile(r"\$\{([A-Za-z_][A-Za-z0-9_]*)(/[^}]+)?\}")
URI_SCHEMES = ("http://", "https://", "ftp://", "mirror://")


def _expand_ebuild_vars(value: str, env: dict[str, str]) -> str:
    def _replace(match: re.Match[str]) -> str:
        name = match.group(1)
        modifier = match.group(2)
        resolved = env.get(name)
        if resolved is None:
            return match.group(0)
        if modifier is None:
            return resolved
        parts = modifier.split("/", 2)
        if len(parts) == 3 and parts[0] == "":
            return resolved.replace(parts[1], parts[2], 1)
        return match.group(0)

    return VAR_SUB_RE.sub(_replace, value)


def _parse_ebuild_env(ebuild: Path, lines: list[str]) -> dict[str, str]:
    pn = ebuild.parent.name
    stem = ebuild.stem
    prefix = f"{pn}-"
    ver = stem[len(prefix):] if stem.startswith(prefix) else stem
    pv = EBUILD_REV_RE.sub("", ver)
    env: dict[str, str] = {"PN": pn, "PV": pv, "P": f"{pn}-{pv}"}

    in_pn_if = False
    branch_active = True
    for line in lines:
        stripped = line.strip()
        if not stripped or stripped.startswith("#"):
            continue
        if_match = PN_IF_RE.match(line)
        if if_match:
            in_pn_if = True
            branch_active = pn == if_match.group(1).strip("\"'")
            continue
        if in_pn_if and stripped == "else":
            branch_active = not branch_active
            continue
        if in_pn_if and stripped == "fi":
            in_pn_if = False
            branch_active = True
            continue
        if not branch_active:
            continue
        assign = VAR_ASSIGN_RE.match(line)
        if assign:
            key = assign.group(1)
            env[key] = _expand_ebuild_vars(assign.group(3), env)
    return env


def extract_ebuild_src_uri_dists(ebuild: Path) -> list[str]:
    lines = ebuild.read_text(encoding="utf-8").splitlines()
    env = _parse_ebuild_env(ebuild, lines)
    blocks: list[str] = []
    idx = 0
    while idx < len(lines):
        match = SRC_URI_START_RE.match(lines[idx])
        if not match:
            idx += 1
            continue
        quote = match.group(1)
        rest = match.group(2)
        if quote in rest:
            blocks.append(rest.split(quote, 1)[0])
            idx += 1
            continue
        chunks = [rest]
        idx += 1
        while idx < len(lines):
            line = lines[idx]
            if quote in line:
                chunks.append(line.split(quote, 1)[0])
                idx += 1
                break
            chunks.append(line)
            idx += 1
        blocks.append("\n".join(chunks))

    dists: list[str] = []
    for block in blocks:
        tokens = block.split()
        pos = 0
        while pos < len(tokens):
            tok = tokens[pos]
            if (
                tok in ("(", ")")
                or tok.endswith("?")
                or tok in ("${CARGO_CRATE_URIS}", "${GIT_CRATE_URIS}")
            ):
                pos += 1
                continue
            if tok.startswith(URI_SCHEMES):
                if pos + 2 < len(tokens) and tokens[pos + 1] == "->":
                    dist_name = _expand_ebuild_vars(tokens[pos + 2], env)
                    pos += 3
                else:
                    expanded = _expand_ebuild_vars(tok, env)
                    dist_name = expanded.rsplit("/", 1)[-1]
                    pos += 1
                if dist_name:
                    dists.append(dist_name)
                continue
            pos += 1
    return dists


def check_ebuild_src_uri(
    manifest: Path, seen: set[tuple[str, str]]
) -> None:
    for ebuild in sorted(manifest.parent.glob("*.ebuild")):
        for dist_name in extract_ebuild_src_uri_dists(ebuild):
            if ("DIST", dist_name) not in seen:
                sys.exit(
                    f"ERROR: {manifest}: missing DIST entry "
                    f"{dist_name} required by {ebuild.name} SRC_URI"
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
        check_ebuild_src_uri(manifest, seen)
        check_ebuild_git_crates(manifest, seen)
        check_ebuild_cargo_crates(manifest, seen)

    print(f"Validated {len(manifests)} Manifest files.")
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv))
