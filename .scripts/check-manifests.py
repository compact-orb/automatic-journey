#!/usr/bin/env python3
"""Validate Gentoo Manifest files under a repository root."""

import argparse
import fnmatch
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
REV_RE = re.compile(r"-r([0-9]+)$")
VAR_NAME_RE = re.compile(r"^([A-Za-z_][A-Za-z0-9_]*)(.*)$", re.DOTALL)
FUNC_START_RE = re.compile(
    r"^\s*(?:function\s+)?[A-Za-z_][A-Za-z0-9_]*\s*\(\)\s*\{"
)
ASSIGN_RE = re.compile(r"^\s*([A-Za-z_][A-Za-z0-9_]*)(\+?=)(.*)$")
COND_RE = re.compile(
    r"^\s*(if|elif)\s+\[\[\s*(.+?)\s*(==|!=|=)\s*(.+?)\s*\]\]"
    r"(?:\s*;\s*then)?\s*(?:#.*)?$"
)
ELSE_RE = re.compile(r"^\s*else\s*(?:#.*)?$")
FI_RE = re.compile(r"^\s*fi\s*(?:#.*)?$")


class SrcUriParseError(ValueError):
    """Error raised when parsing ebuild SRC_URI declarations."""


def derive_ebuild_vars(ebuild: Path) -> dict[str, str]:
    """Derive standard PMS variables from an ebuild path."""
    pn = ebuild.parent.name
    category = ebuild.parent.parent.name
    stem = ebuild.stem
    prefix = f"{pn}-"
    pvr = stem[len(prefix):] if stem.startswith(prefix) else ""
    rev_match = REV_RE.search(pvr)
    if rev_match:
        pv = pvr[:rev_match.start()]
        pr = f"r{rev_match.group(1)}"
    else:
        pv = pvr
        pr = "r0"
    return {
        "CATEGORY": category,
        "PN": pn,
        "PV": pv,
        "PR": pr,
        "PVR": pvr,
        "P": f"{pn}-{pv}" if pv else pn,
        "PF": f"{pn}-{pvr}" if pvr else pn,
    }


def _glob_to_regex(pat: str, *, greedy: bool) -> str:
    out: list[str] = []
    for ch in pat:
        if ch == "*":
            out.append(".*" if greedy else ".*?")
        elif ch == "?":
            out.append(".")
        else:
            out.append(re.escape(ch))
    return "".join(out)


def _strip_affix(
    val: str, pat: str, *, prefix: bool, greedy: bool
) -> str:
    regex = _glob_to_regex(pat, greedy=greedy)
    if prefix:
        match = re.match(rf"^{regex}", val, re.DOTALL)
        return val[match.end():] if match else val
    if not greedy:
        for pos in range(len(val), -1, -1):
            if re.fullmatch(regex, val[pos:], re.DOTALL):
                return val[:pos]
        return val
    for pos in range(len(val) + 1):
        if re.fullmatch(regex, val[pos:], re.DOTALL):
            return val[:pos]
    return val


def _expand_braced(expr: str, env: dict[str, str]) -> str:
    match = VAR_NAME_RE.match(expr)
    if not match:
        return ""
    name, rest = match.group(1), match.group(2)
    val = env.get(name, "")
    if not rest:
        return val
    if rest.startswith("//"):
        pat, _, rep = rest[2:].partition("/")
        pat = expand_vars(pat, env)
        rep = expand_vars(rep, env)
        return val.replace(pat, rep) if pat else val
    if rest.startswith("/"):
        pat, _, rep = rest[1:].partition("/")
        pat = expand_vars(pat, env)
        rep = expand_vars(rep, env)
        return val.replace(pat, rep, 1) if pat else val
    if rest.startswith(":-"):
        return val if val else expand_vars(rest[2:], env)
    if rest.startswith("-"):
        return val if name in env else expand_vars(rest[1:], env)
    if rest.startswith("##"):
        return _strip_affix(
            val, expand_vars(rest[2:], env), prefix=True, greedy=True
        )
    if rest.startswith("#"):
        return _strip_affix(
            val, expand_vars(rest[1:], env), prefix=True, greedy=False
        )
    if rest.startswith("%%"):
        return _strip_affix(
            val, expand_vars(rest[2:], env), prefix=False, greedy=True
        )
    if rest.startswith("%"):
        return _strip_affix(
            val, expand_vars(rest[1:], env), prefix=False, greedy=False
        )
    return val


def expand_vars(text: str, env: dict[str, str]) -> str:
    """Expand bash variable expressions in text without shell execution."""
    if "$" not in text:
        return text
    out: list[str] = []
    idx = 0
    length = len(text)
    while idx < length:
        ch = text[idx]
        if ch == "\\" and idx + 1 < length and text[idx + 1] in ("$", '"'):
            out.append(text[idx + 1])
            idx += 2
            continue
        if ch != "$":
            out.append(ch)
            idx += 1
            continue
        if idx + 1 >= length:
            out.append("$")
            break
        nxt = text[idx + 1]
        if nxt == "{":
            depth = 1
            pos = idx + 2
            while pos < length and depth > 0:
                if text[pos] == "{":
                    depth += 1
                elif text[pos] == "}":
                    depth -= 1
                pos += 1
            if depth == 0:
                expr = text[idx + 2:pos - 1]
                out.append(_expand_braced(expr, env))
                idx = pos
                continue
        if nxt.isalpha() or nxt == "_":
            pos = idx + 2
            while pos < length and (text[pos].isalnum() or text[pos] == "_"):
                pos += 1
            out.append(env.get(text[idx + 1:pos], ""))
            idx = pos
            continue
        out.append("$")
        idx += 1
    return "".join(out)


def _unquote_cond_operand(raw: str, env: dict[str, str]) -> tuple[str, bool]:
    text = raw.strip()
    if len(text) >= 2 and text[0] == "'" and text[-1] == "'":
        return (text[1:-1], True)
    if len(text) >= 2 and text[0] == '"' and text[-1] == '"':
        return (expand_vars(text[1:-1], env), True)
    return (expand_vars(text, env), False)


def _eval_cond(
    lhs_raw: str, op: str, rhs_raw: str, env: dict[str, str]
) -> bool:
    lhs, _ = _unquote_cond_operand(lhs_raw, env)
    rhs, rhs_quoted = _unquote_cond_operand(rhs_raw, env)
    matched = lhs == rhs if rhs_quoted else fnmatch.fnmatchcase(lhs, rhs)
    return not matched if op == "!=" else matched


def _strip_unquoted_comment(text: str) -> str:
    for idx, ch in enumerate(text):
        if ch == "#" and (idx == 0 or text[idx - 1].isspace()):
            return text[:idx].rstrip()
    return text.rstrip()


def _find_closing_quote(text: str, quote: str) -> int:
    idx = 0
    while idx < len(text):
        if quote == '"' and text[idx] == "\\" and idx + 1 < len(text):
            idx += 2
            continue
        if text[idx] == quote:
            return idx
        idx += 1
    return -1


def _read_assigned_value(
    lines: list[str], idx: int, rhs: str
) -> tuple[str, bool, int]:
    """Read a possibly multi-line assignment RHS.

    Returns (raw_value, should_expand, next_line_index).
    """
    if rhs.startswith(('"', "'")):
        quote = rhs[0]
        rest = rhs[1:]
        end = _find_closing_quote(rest, quote)
        if end != -1:
            return (rest[:end], quote == '"', idx + 1)
        chunks = [rest]
        idx += 1
        while idx < len(lines):
            line = lines[idx]
            end = _find_closing_quote(line, quote)
            if end != -1:
                chunks.append(line[:end])
                return ("\n".join(chunks), quote == '"', idx + 1)
            chunks.append(line)
            idx += 1
        return ("\n".join(chunks), quote == '"', idx)
    return (_strip_unquoted_comment(rhs), True, idx + 1)


def _brace_delta(line: str) -> int:
    stripped = _strip_unquoted_comment(line)
    return stripped.count("{") - stripped.count("}")


def extract_ebuild_src_uri(ebuild: Path) -> str:
    """Extract and expand SRC_URI from top-level ebuild assignments."""
    env = derive_ebuild_vars(ebuild)
    lines = ebuild.read_text(encoding="utf-8").splitlines()
    cond_stack: list[tuple[bool, bool]] = []
    func_depth = 0
    idx = 0

    while idx < len(lines):
        line = lines[idx]
        if func_depth > 0:
            func_depth = max(0, func_depth + _brace_delta(line))
            idx += 1
            continue
        if FUNC_START_RE.match(line):
            func_depth = max(0, _brace_delta(line))
            idx += 1
            continue

        stripped = line.lstrip()
        if not stripped or stripped.startswith("#"):
            idx += 1
            continue

        cond_match = COND_RE.match(line)
        if cond_match:
            kw, lhs, op, rhs = cond_match.groups()
            if kw == "if":
                outer = all(active for active, _ in cond_stack)
                res = _eval_cond(lhs, op, rhs, env) if outer else False
                cond_stack.append((outer and res, res))
            elif cond_stack:
                _, taken = cond_stack.pop()
                outer = all(active for active, _ in cond_stack)
                res = (
                    _eval_cond(lhs, op, rhs, env)
                    if (outer and not taken)
                    else False
                )
                cond_stack.append((outer and res, taken or res))
            idx += 1
            continue

        if ELSE_RE.match(line):
            if cond_stack:
                _, taken = cond_stack.pop()
                outer = all(active for active, _ in cond_stack)
                cond_stack.append((outer and not taken, True))
            idx += 1
            continue

        if FI_RE.match(line):
            if cond_stack:
                cond_stack.pop()
            idx += 1
            continue

        assign_match = ASSIGN_RE.match(line)
        if not assign_match:
            idx += 1
            continue

        var_name, assign_op, rhs = assign_match.groups()
        if rhs.startswith("("):
            idx += 1
            continue

        raw_val, should_expand, idx = _read_assigned_value(lines, idx, rhs)
        if not all(active for active, _ in cond_stack):
            continue
        val = expand_vars(raw_val, env) if should_expand else raw_val
        if assign_op == "+=":
            env[var_name] = env.get(var_name, "") + val
        else:
            env[var_name] = val

    return env.get("SRC_URI", "")


def parse_src_uri_dists(src_uri: str, ebuild_name: str) -> list[str]:
    """Parse expanded SRC_URI text into expected distfile filenames."""
    tokens = src_uri.split()
    dists: list[str] = []
    idx = 0
    while idx < len(tokens):
        tok = tokens[idx]
        if tok in ("(", ")") or tok.endswith("?"):
            idx += 1
            continue
        if tok == "->":
            raise SrcUriParseError(
                f"unexpected '->' without preceding URI in {ebuild_name}"
            )
        if idx + 1 < len(tokens) and tokens[idx + 1] == "->":
            if idx + 2 >= len(tokens):
                raise SrcUriParseError(
                    f"missing rename target after '->' in {ebuild_name}"
                )
            target = tokens[idx + 2]
            if target in ("(", ")", "->") or target.endswith("?"):
                raise SrcUriParseError(
                    f"invalid rename target {target!r} in {ebuild_name}"
                )
            dists.append(target)
            idx += 3
            continue
        name = tok.rsplit("/", 1)[-1]
        if not name:
            raise SrcUriParseError(
                f"cannot determine distfile name from {tok!r} in {ebuild_name}"
            )
        dists.append(name)
        idx += 1
    return dists


def collect_expected_dists(
    pkg_dir: Path,
) -> list[tuple[str, str, str]]:
    """Collect (ebuild_name, source_label, dist_name) for a package dir."""
    required: list[tuple[str, str, str]] = []
    for ebuild in sorted(pkg_dir.glob("*.ebuild")):
        try:
            src_uri = extract_ebuild_src_uri(ebuild)
            for dist_name in parse_src_uri_dists(src_uri, ebuild.name):
                required.append((ebuild.name, "SRC_URI", dist_name))
        except SrcUriParseError as exc:
            sys.exit(f"ERROR: {ebuild}: {exc}")

        try:
            git_dists = git_crates.extract_ebuild_git_crate_dists(ebuild)
        except git_crates.GitCratesParseError as exc:
            sys.exit(f"ERROR: {ebuild}:{exc.lineno}: {exc}")
        for crate, dist_name in git_dists:
            required.append((ebuild.name, f"GIT_CRATES[{crate}]", dist_name))

        try:
            cargo_dists = cargo_crates.extract_ebuild_cargo_crate_dists(ebuild)
        except cargo_crates.CargoCratesParseError as exc:
            sys.exit(f"ERROR: {ebuild}:{exc.lineno}: {exc}")
        for crate, dist_name in cargo_dists:
            required.append((ebuild.name, f"CRATES ({crate})", dist_name))

    return required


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

    ebuild_dirs = sorted(
        {
            p.parent
            for p in root.rglob("*.ebuild")
            if ".git" not in p.parts
        }
    )
    expected_by_dir: dict[Path, list[tuple[str, str, str]]] = {}
    for pkg_dir in ebuild_dirs:
        required = collect_expected_dists(pkg_dir)
        expected_by_dir[pkg_dir] = required
        manifest = pkg_dir / "Manifest"
        if required and not manifest.is_file():
            sys.exit(
                f"ERROR: {manifest}: missing Manifest file "
                f"required by {required[0][0]}"
            )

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
        seen: set[tuple[str, str]] = set()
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

        required = expected_by_dir.get(manifest.parent, [])
        for ebuild_name, source_label, dist_name in required:
            if ("DIST", dist_name) not in seen:
                sys.exit(
                    f"ERROR: {manifest}: missing DIST entry "
                    f"{dist_name} required by {ebuild_name} {source_label}"
                )

        expected_names = {dist_name for _, _, dist_name in required}
        for entry_type, entry_name in sorted(seen):
            if entry_type == "DIST" and entry_name not in expected_names:
                sys.exit(
                    f"ERROR: {manifest}: orphaned DIST entry {entry_name}"
                )

    print(f"Validated {len(manifests)} Manifest files.")
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv))
