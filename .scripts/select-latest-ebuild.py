#!/usr/bin/env python3
"""Select the highest PMS-versioned ebuild in a package directory."""

import argparse
from functools import cmp_to_key
import os
import re
import sys
from typing import TypeVar

ParsedVer = tuple[list[str], str, list[tuple[int, int]], int]
Entry = tuple[ParsedVer, str]
T = TypeVar("T", int, str)

VER_RE = re.compile(
    r"^([0-9]+(?:\.[0-9]+)*)([a-z]?)"
    r"((?:_(?:alpha|beta|pre|rc|p)[0-9]*)*)"
    r"(?:-r([0-9]+))?$"
)
SUF_RE = re.compile(r"_(alpha|beta|pre|rc|p)([0-9]*)")
SUF_RANK = {"alpha": 0, "beta": 1, "pre": 2, "rc": 3, "p": 4}


def parse_ver(ver: str) -> ParsedVer | None:
    match = VER_RE.match(ver)
    if not match:
        return None
    nums = match.group(1).split(".")
    letter = match.group(2)
    sufs = [
        (SUF_RANK[kind], int(num) if num else 0)
        for kind, num in SUF_RE.findall(match.group(3))
    ]
    rev = int(match.group(4)) if match.group(4) else 0
    return (nums, letter, sufs, rev)


def cmp_val(a: T, b: T) -> int:
    return (a > b) - (a < b)


def cmp_pms(a: ParsedVer, b: ParsedVer) -> int:
    a_nums, a_let, a_sufs, a_rev = a
    b_nums, b_let, b_sufs, b_rev = b

    res = cmp_val(int(a_nums[0]), int(b_nums[0]))
    if res:
        return res
    for na, nb in zip(a_nums[1:], b_nums[1:]):
        # PMS version comparison: components with a leading zero compare as
        # fractional strings with trailing zeros stripped (e.g. 1.02 < 1.1).
        if na.startswith("0") or nb.startswith("0"):
            res = cmp_val(na.rstrip("0"), nb.rstrip("0"))
        else:
            res = cmp_val(int(na), int(nb))
        if res:
            return res
    res = cmp_val(len(a_nums), len(b_nums))
    if res:
        return res

    res = cmp_val(a_let, b_let)
    if res:
        return res

    for (ka, va), (kb, vb) in zip(a_sufs, b_sufs):
        res = cmp_val(ka, kb)
        if res:
            return res
        res = cmp_val(va, vb)
        if res:
            return res
    if len(a_sufs) != len(b_sufs):
        # Rank 4 is "_p": patch suffixes sort after a bare version, while
        # _alpha/_beta/_pre/_rc suffixes sort before it.
        if len(a_sufs) > len(b_sufs):
            return 1 if a_sufs[len(b_sufs)][0] == 4 else -1
        return -1 if b_sufs[len(a_sufs)][0] == 4 else 1

    return cmp_val(a_rev, b_rev)


def cmp_entry(a: Entry, b: Entry) -> int:
    res = cmp_pms(a[0], b[0])
    return res if res else cmp_val(a[1], b[1])


def main(argv: list[str]) -> int:
    parser = argparse.ArgumentParser(
        prog="select-latest-ebuild.py",
        description=(
            "Select the highest PMS-versioned ebuild in a package directory."
        ),
    )
    parser.add_argument(
        "target_dir",
        help="Package directory containing ebuild files",
    )
    parser.add_argument(
        "pkg_name",
        help="Package name prefix for matching ebuild filenames",
    )
    args = parser.parse_args(argv[1:])

    target_dir = args.target_dir
    pkg_name = args.pkg_name
    prefix = f"{pkg_name}-"
    suffix = ".ebuild"

    if not target_dir or not pkg_name or not os.path.isdir(target_dir):
        return 1

    candidates: list[Entry] = []
    for name in os.listdir(target_dir):
        if not (name.startswith(prefix) and name.endswith(suffix)):
            continue
        path = os.path.join(target_dir, name)
        if not os.path.isfile(path):
            continue
        ver = name[len(prefix):-len(suffix)]
        parsed = parse_ver(ver)
        if parsed is not None:
            candidates.append((parsed, path))

    if not candidates:
        return 1

    # Prefer release ebuilds over *9999 live ebuilds unless only live
    # ebuilds exist.
    non_live = [c for c in candidates if c[0][0][-1] != "9999"]
    pool = non_live if non_live else candidates
    best = max(pool, key=cmp_to_key(cmp_entry))
    print(best[1])
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv))
