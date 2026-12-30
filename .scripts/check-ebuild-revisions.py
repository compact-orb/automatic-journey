#!/usr/bin/env python3
"""Verify ebuild revisions are bumped when package files/ assets change."""

import argparse
from functools import cmp_to_key
import importlib.util
from pathlib import Path
import subprocess
import sys
from typing import Any

sys.dont_write_bytecode = True

ParsedVer = tuple[list[str], str, list[tuple[int, int]], int]
Entry = tuple[ParsedVer, str]

NON_CATEGORY_DIRS = frozenset({"metadata", "profiles", "tests"})


class RevisionCheckError(Exception):
    """Raised when git inspection fails during revision validation."""


def _load_pms_module() -> Any:
    script_path = Path(__file__).resolve().parent / "select-latest-ebuild.py"
    spec = importlib.util.spec_from_file_location(
        "select_latest_ebuild", script_path
    )
    if spec is None or spec.loader is None:
        raise RevisionCheckError(
            f"ERROR: Unable to load PMS version helper: {script_path}"
        )
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


_PMS = _load_pms_module()


def parse_ver(ver: str) -> ParsedVer | None:
    parsed: ParsedVer | None = _PMS.parse_ver(ver)
    return parsed


def cmp_pms(a: ParsedVer, b: ParsedVer) -> int:
    result: int = _PMS.cmp_pms(a, b)
    return result


def cmp_entry(a: Entry, b: Entry) -> int:
    result: int = _PMS.cmp_entry(a, b)
    return result


def run_git(repo_root: Path, args: list[str]) -> str:
    proc = subprocess.run(
        ["git", "-C", str(repo_root), *args],
        capture_output=True,
        text=True,
        check=False,
    )
    if proc.returncode != 0:
        detail = proc.stderr.strip() or proc.stdout.strip()
        raise RevisionCheckError(
            f"ERROR: git {' '.join(args)} failed: {detail}"
        )
    return proc.stdout


def resolve_compare_ref(
    repo_root: Path, base_ref: str, head_ref: str | None
) -> str:
    verified_base = run_git(
        repo_root, ["rev-parse", "--verify", f"{base_ref}^{{commit}}"]
    ).strip()
    target = head_ref if head_ref is not None else "HEAD"
    # Diff from the merge-base so changes already on base_ref do not look like
    # branch edits; fall back to verified_base on shallow/unrelated histories.
    proc = subprocess.run(
        ["git", "-C", str(repo_root), "merge-base", verified_base, target],
        capture_output=True,
        text=True,
        check=False,
    )
    if proc.returncode == 0 and proc.stdout.strip():
        return proc.stdout.strip()
    return verified_base


def _record_files_path(
    affected: dict[str, set[str]], path: str
) -> None:
    parts = path.split("/")
    if (
        len(parts) >= 4
        and parts[2] == "files"
        and not parts[0].startswith(".")
        and parts[0] not in NON_CATEGORY_DIRS
    ):
        pkg_key = f"{parts[0]}/{parts[1]}"
        affected.setdefault(pkg_key, set()).add(path)


def changed_files_packages(
    repo_root: Path, compare_ref: str, head_ref: str | None
) -> dict[str, list[str]]:
    diff_args = ["diff", "--name-status", "--no-renames", "-z", compare_ref]
    if head_ref is not None:
        diff_args.append(head_ref)
    raw = run_git(repo_root, diff_args)

    affected_sets: dict[str, set[str]] = {}
    if raw:
        tokens = raw.split("\0")
        if tokens and tokens[-1] == "":
            tokens.pop()
        idx = 0
        while idx + 1 < len(tokens):
            _record_files_path(affected_sets, tokens[idx + 1])
            idx += 2

    if head_ref is None:
        untracked = run_git(
            repo_root,
            ["ls-files", "--others", "--exclude-standard", "-z"],
        )
        if untracked:
            for path in untracked.split("\0"):
                if path:
                    _record_files_path(affected_sets, path)

    return {
        pkg_key: sorted(paths)
        for pkg_key, paths in affected_sets.items()
    }


def parse_ebuild_entries(
    ebuild_names: list[str], pkg_name: str
) -> list[Entry]:
    prefix = f"{pkg_name}-"
    suffix = ".ebuild"
    entries: list[Entry] = []
    for name in ebuild_names:
        if not (name.startswith(prefix) and name.endswith(suffix)):
            continue
        ver = name[len(prefix):-len(suffix)]
        parsed = parse_ver(ver)
        if parsed is not None:
            entries.append((parsed, name))
    return entries


def is_live_ebuild(entry: Entry) -> bool:
    # entry[0][0][-1] is the final numeric component from parse_ver() in
    # select-latest-ebuild.py; *9999 identifies live ebuilds.
    return entry[0][0][-1] == "9999"


def highest_ebuild(ebuild_names: list[str], pkg_name: str) -> Entry | None:
    candidates = parse_ebuild_entries(ebuild_names, pkg_name)
    if not candidates:
        return None
    non_live = [c for c in candidates if not is_live_ebuild(c)]
    pool = non_live if non_live else candidates
    return max(pool, key=cmp_to_key(cmp_entry))


def ebuilds_at_ref(repo_root: Path, ref: str, pkg_key: str) -> list[str]:
    raw = run_git(
        repo_root, ["ls-tree", "--name-only", "-z", ref, "--", f"{pkg_key}/"]
    )
    if not raw:
        return []
    names: list[str] = []
    for item in raw.split("\0"):
        if item.endswith(".ebuild"):
            names.append(Path(item).name)
    return sorted(names)


def ebuilds_in_worktree(repo_root: Path, pkg_key: str) -> list[str]:
    pkg_dir = repo_root / pkg_key
    if not pkg_dir.is_dir():
        return []
    return sorted(
        p.name for p in pkg_dir.iterdir()
        if p.is_file() and p.name.endswith(".ebuild")
    )


def check_revisions(
    repo_root: Path, base_ref: str, head_ref: str | None = None
) -> tuple[int, list[str]]:
    compare_ref = resolve_compare_ref(repo_root, base_ref, head_ref)
    affected = changed_files_packages(repo_root, compare_ref, head_ref)
    errors: list[str] = []
    checked = 0

    for pkg_key in sorted(affected):
        pkg_name = pkg_key.split("/", 1)[1]
        base_ebuilds = ebuilds_at_ref(repo_root, compare_ref, pkg_key)
        if head_ref is not None:
            head_ebuilds = ebuilds_at_ref(repo_root, head_ref, pkg_key)
        else:
            head_ebuilds = ebuilds_in_worktree(repo_root, pkg_key)

        base_non_live = [
            e for e in parse_ebuild_entries(base_ebuilds, pkg_name)
            if not is_live_ebuild(e)
        ]
        head_non_live = [
            e for e in parse_ebuild_entries(head_ebuilds, pkg_name)
            if not is_live_ebuild(e)
        ]
        if not base_non_live or not head_non_live:
            continue

        checked += 1
        changed_list = ", ".join(affected[pkg_key])
        base_best = max(base_non_live, key=cmp_to_key(cmp_entry))
        head_best = max(head_non_live, key=cmp_to_key(cmp_entry))
        highest_regressed = cmp_pms(head_best[0], base_best[0]) <= 0
        if highest_regressed:
            errors.append(
                f"ERROR: {pkg_key}: files/ changed ({changed_list}) without "
                f"bumping highest ebuild version/revision "
                f"(base: {base_best[1]}, current: {head_best[1]})"
            )

        base_names = {name for _, name in base_non_live}
        head_names = {name for _, name in head_non_live}
        surviving = sorted(base_names & head_names)
        # Avoid a duplicate error when a single-ebuild package already failed
        # highest_regressed above.
        if surviving and (
            not highest_regressed
            or len(surviving) > 1
            or surviving != [base_best[1]]
        ):
            surviving_list = ", ".join(surviving)
            errors.append(
                f"ERROR: {pkg_key}: files/ changed ({changed_list}) with "
                f"unbumped surviving ebuild(s): {surviving_list}"
            )

    return (checked, errors)


def parse_args(argv: list[str]) -> argparse.Namespace:
    parser = argparse.ArgumentParser(
        prog="check-ebuild-revisions.py",
        description=(
            "Verify that packages with files/ edits relative to a base ref "
            "bump every surviving non-live ebuild."
        ),
    )
    parser.add_argument(
        "--base-ref",
        required=True,
        help="Git ref to compare changes against (e.g. origin/main or SHA)",
    )
    parser.add_argument(
        "--head-ref",
        default=None,
        help="Optional target git ref (default: current working tree)",
    )
    parser.add_argument(
        "repo_dir",
        nargs="?",
        default=".",
        help="Git repository root directory (default: .)",
    )
    return parser.parse_args(argv[1:])


def main(argv: list[str]) -> int:
    args = parse_args(argv)
    repo_root = Path(args.repo_dir)
    if not repo_root.is_dir():
        sys.exit(f"ERROR: Repository directory does not exist: {repo_root}")

    try:
        checked, errors = check_revisions(
            repo_root, args.base_ref, args.head_ref
        )
    except RevisionCheckError as exc:
        sys.exit(str(exc))

    if errors:
        for err in errors:
            print(err, file=sys.stderr)
        return 1

    print(f"Checked ebuild revisions for {checked} package(s) with files/ "
          "changes.")
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv))
