#!/usr/bin/env python3
"""Parse and synchronize Gentoo GIT_CRATES declarations with Cargo.lock."""

import argparse
from dataclasses import dataclass
from pathlib import Path
import re
import sys
import tomllib

SHA_RE = re.compile(r"^[0-9a-f]{40}$")
GH_RE = re.compile(r"^https://github\.com/([^/]+)/([^/]+)$")
GIT_CRATES_START_RE = re.compile(
    r"^\s*(?:declare\s+-A\s+)?GIT_CRATES=\((.*)$"
)
GIT_CRATES_END_RE = re.compile(r"^\s*\)\s*(?:#.*)?$")
GIT_CRATES_SINGLE_END_RE = re.compile(r"^\)\s*(?:#.*)?$")
GIT_CRATES_ENTRY_RE = re.compile(
    r'^(\s*)\[([^\]]+)\]=("([^"]*)"|\'([^\']*)\'|(\S+))(\s*(?:#.*)?)$'
)
BLANK_OR_COMMENT_RE = re.compile(r"^\s*(?:#.*)?$")


class GitCratesError(ValueError):
    """Error raised when parsing Cargo.lock or syncing GIT_CRATES."""


class GitCratesParseError(GitCratesError):
    """Error raised when an ebuild GIT_CRATES declaration is malformed."""

    def __init__(self, message: str, *, lineno: int) -> None:
        super().__init__(message)
        self.lineno = lineno


@dataclass(frozen=True)
class GitCrateEntry:
    """Single parsed entry inside an ebuild GIT_CRATES block."""

    lineno: int
    indent: str
    crate: str
    raw_val: str
    quote: str
    val: str
    uri: str
    owner: str
    repo: str
    commit: str
    parts: tuple[str, ...]
    trailing: str

    @property
    def owner_repo(self) -> str:
        return f"{self.owner}/{self.repo}"

    @property
    def dist_name(self) -> str:
        return f"{self.repo}-{self.commit}.gh.tar.gz"


@dataclass(frozen=True)
class GitCratesBlock:
    """Parsed GIT_CRATES declaration spanning start_idx..end_idx."""

    start_idx: int
    end_idx: int
    single_line: bool
    items: tuple[str | GitCrateEntry, ...]

    @property
    def entries(self) -> list[GitCrateEntry]:
        return [item for item in self.items if isinstance(item, GitCrateEntry)]


def parse_github_url(url: str) -> tuple[str, str] | None:
    """Normalize a GitHub repository URL into (owner, repo)."""
    clean = url.rstrip("/")
    if clean.endswith(".git"):
        clean = clean[:-4]
    match = GH_RE.match(clean)
    if not match:
        return None
    return (match.group(1), match.group(2))


def norm_github(url: str) -> str | None:
    """Normalize a GitHub repository URL into 'owner/repo'."""
    parsed = parse_github_url(url)
    if not parsed:
        return None
    return f"{parsed[0]}/{parsed[1]}"


def parse_github_repo(url: str) -> str | None:
    """Extract the repository name from a GitHub URL."""
    parsed = parse_github_url(url)
    if not parsed:
        return None
    return parsed[1]


def parse_cargo_lock(path: Path) -> dict[str, tuple[str, str]]:
    """Extract GitHub git crate (owner/repo, commit) pins from Cargo.lock."""
    try:
        raw_text = path.read_text(encoding="utf-8")
    except (OSError, UnicodeDecodeError) as exc:
        raise GitCratesError(f"Failed to read Cargo.lock: {exc}") from exc

    try:
        data = tomllib.loads(raw_text)
    except tomllib.TOMLDecodeError as exc:
        raise GitCratesError(f"Invalid TOML in Cargo.lock: {exc}") from exc

    packages = data.get("package", [])
    if not isinstance(packages, list):
        raise GitCratesError("Invalid [[package]] table in Cargo.lock")

    crates: dict[str, tuple[str, str]] = {}
    for pkg in packages:
        if not isinstance(pkg, dict):
            raise GitCratesError("Invalid [[package]] entry in Cargo.lock")
        name = pkg.get("name")
        source = pkg.get("source")
        if source is None:
            continue
        if not isinstance(source, str):
            label = name if isinstance(name, str) and name else "<unknown>"
            raise GitCratesError(
                f"Invalid non-string source in Cargo.lock for "
                f"{label}: {source!r}"
            )
        if not source.startswith("git+"):
            continue
        if not isinstance(name, str) or not name:
            raise GitCratesError(
                f"Missing or invalid package name in Cargo.lock "
                f"for source: {source}"
            )
        body, sep, commit = source[4:].partition("#")
        if not sep or not SHA_RE.match(commit):
            raise GitCratesError(
                f"Invalid git source in Cargo.lock for {name}: {source}"
            )
        repo_url = body.split("?", 1)[0]
        owner_repo = norm_github(repo_url)
        if not owner_repo:
            raise GitCratesError(
                f"Unsupported non-GitHub git crate URL for "
                f"{name}: {repo_url}"
            )
        pair = (owner_repo, commit)
        if name in crates and crates[name] != pair:
            raise GitCratesError(
                f"Conflicting git sources in Cargo.lock for {name}"
            )
        crates[name] = pair
    return crates


def _parse_entry_line(line: str, lineno: int) -> GitCrateEntry:
    match = GIT_CRATES_ENTRY_RE.match(line)
    if not match:
        raise GitCratesParseError(
            f"malformed GIT_CRATES entry: {line!r}",
            lineno=lineno,
        )
    indent, crate, raw_val = match.group(1), match.group(2), match.group(3)
    trailing = match.group(7)
    if match.group(4) is not None:
        quote, val = '"', match.group(4)
    elif match.group(5) is not None:
        quote, val = "'", match.group(5)
    else:
        quote, val = "", match.group(6)

    parts = val.split(";")
    if len(parts) not in (2, 3):
        raise GitCratesParseError(
            f"malformed GIT_CRATES value for {crate}: {val!r}",
            lineno=lineno,
        )
    uri, commit = parts[0], parts[1]
    if not SHA_RE.match(commit):
        raise GitCratesParseError(
            f"invalid GIT_CRATES commit for {crate}: {commit!r}",
            lineno=lineno,
        )
    parsed_gh = parse_github_url(uri)
    if not parsed_gh:
        raise GitCratesParseError(
            f"unsupported GIT_CRATES URL for {crate}: {uri!r}",
            lineno=lineno,
        )
    return GitCrateEntry(
        lineno=lineno,
        indent=indent,
        crate=crate,
        raw_val=raw_val,
        quote=quote,
        val=val,
        uri=uri,
        owner=parsed_gh[0],
        repo=parsed_gh[1],
        commit=commit,
        parts=tuple(parts),
        trailing=trailing,
    )


def parse_git_crates_blocks(lines: list[str]) -> list[GitCratesBlock]:
    """Parse all GIT_CRATES declarations in ebuild lines."""
    blocks: list[GitCratesBlock] = []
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
        start_idx = idx
        start_lineno = idx + 1
        rest = start_match.group(1).strip()
        if GIT_CRATES_SINGLE_END_RE.match(rest):
            blocks.append(
                GitCratesBlock(
                    start_idx=start_idx,
                    end_idx=start_idx,
                    single_line=True,
                    items=(),
                )
            )
            idx += 1
            continue
        if rest and not rest.startswith("#"):
            raise GitCratesParseError(
                f"malformed GIT_CRATES declaration: {line!r}",
                lineno=start_lineno,
            )
        idx += 1
        end_idx: int | None = None
        items: list[str | GitCrateEntry] = []
        while idx < len(lines):
            entry_line = lines[idx]
            lineno = idx + 1
            idx += 1
            if GIT_CRATES_END_RE.match(entry_line):
                end_idx = lineno - 1
                break
            if BLANK_OR_COMMENT_RE.match(entry_line):
                items.append(entry_line)
                continue
            items.append(_parse_entry_line(entry_line, lineno))
        if end_idx is None:
            raise GitCratesParseError(
                "unterminated GIT_CRATES declaration",
                lineno=start_lineno,
            )
        blocks.append(
            GitCratesBlock(
                start_idx=start_idx,
                end_idx=end_idx,
                single_line=False,
                items=tuple(items),
            )
        )
    return blocks


def extract_ebuild_git_crate_dists(ebuild_path: Path) -> list[tuple[str, str]]:
    """Return (crate, dist_name) pairs from GIT_CRATES blocks in an ebuild."""
    lines = ebuild_path.read_text(encoding="utf-8").splitlines()
    blocks = parse_git_crates_blocks(lines)
    expected: list[tuple[str, str]] = []
    for block in blocks:
        for entry in block.entries:
            expected.append((entry.crate, entry.dist_name))
    return expected


def sync_ebuild_git_crates(
    cargo_lock: Path, ebuild_path: Path
) -> list[tuple[str, str]]:
    """Update ebuild GIT_CRATES commits from Cargo.lock and return archives."""
    lock_crates = parse_cargo_lock(cargo_lock)
    try:
        lines = ebuild_path.read_text(encoding="utf-8").splitlines()
    except (OSError, UnicodeDecodeError) as exc:
        raise GitCratesError(f"Failed to read ebuild: {exc}") from exc

    blocks = parse_git_crates_blocks(lines)
    if not blocks:
        if lock_crates:
            first = sorted(lock_crates)[0]
            owner_repo, commit = lock_crates[first]
            raise GitCratesError(
                f"Unmapped git crate in Cargo.lock: "
                f"{first} (https://github.com/{owner_repo}#{commit})"
            )
        return []

    block = blocks[0]
    mapped: set[str] = set()
    updated_body: list[str] = []
    archives: set[tuple[str, str]] = set()
    kept_entries = 0

    for item in block.items:
        if isinstance(item, str):
            updated_body.append(item)
            continue
        mapped.add(item.crate)
        if item.crate not in lock_crates:
            continue
        lock_repo, lock_commit = lock_crates[item.crate]
        if lock_repo != item.owner_repo:
            raise GitCratesError(
                f"GIT_CRATES repo URL changed for {item.crate}: "
                f"template has https://github.com/{item.owner_repo}, "
                f"Cargo.lock has https://github.com/{lock_repo}"
            )
        parts = list(item.parts)
        parts[1] = lock_commit
        new_val = ";".join(parts)
        updated_body.append(
            f"{item.indent}[{item.crate}]="
            f"{item.quote}{new_val}{item.quote}{item.trailing}"
        )
        archives.add((lock_repo, lock_commit))
        kept_entries += 1

    unmapped = sorted(set(lock_crates) - mapped)
    if unmapped:
        crate = unmapped[0]
        owner_repo, commit = lock_crates[crate]
        raise GitCratesError(
            f"Unmapped git crate in Cargo.lock: "
            f"{crate} (https://github.com/{owner_repo}#{commit})"
        )

    if kept_entries > 0:
        new_block = [
            lines[block.start_idx],
            *updated_body,
            lines[block.end_idx],
        ]
        new_lines = (
            lines[:block.start_idx] + new_block + lines[block.end_idx + 1:]
        )
    else:
        before = lines[:block.start_idx]
        after = lines[block.end_idx + 1:]
        if before and after and before[-1] == "" and after[0] == "":
            after = after[1:]
        new_lines = before + after

    ebuild_path.write_text("\n".join(new_lines) + "\n", encoding="utf-8")
    return sorted(archives)


def main(argv: list[str]) -> int:
    parser = argparse.ArgumentParser(
        prog="git_crates.py",
        description=(
            "Synchronize ebuild GIT_CRATES commit pins from Cargo.lock."
        ),
    )
    parser.add_argument(
        "cargo_lock",
        help="Path to extracted Cargo.lock file",
    )
    parser.add_argument(
        "ebuild_path",
        help="Path to staged ebuild file to update in place",
    )
    args = parser.parse_args(argv[1:])

    try:
        archives = sync_ebuild_git_crates(
            Path(args.cargo_lock), Path(args.ebuild_path)
        )
    except GitCratesError as exc:
        msg = str(exc)
        if msg and msg[0].islower():
            msg = msg[0].upper() + msg[1:]
        sys.exit(f"Error: {msg}")

    for owner_repo, commit in archives:
        print(f"{owner_repo} {commit}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv))
