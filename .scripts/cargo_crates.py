#!/usr/bin/env python3
"""Plan and apply Cargo crate and Manifest updates for Rust ebuilds."""

import argparse
from dataclasses import dataclass
import json
from pathlib import Path
import re
import sys
import tarfile
import tomllib

REGISTRY = "registry+https://github.com/rust-lang/crates.io-index"
CRATE_NAME_RE = re.compile(r"^[A-Za-z][A-Za-z0-9_-]*$")
_SEMVER_SEG = r"[0-9A-Za-z][0-9A-Za-z-]*(?:\.[0-9A-Za-z][0-9A-Za-z-]*)*"
CRATE_VER_RE = re.compile(
    rf"^\d+\.\d+\.\d+(?:-{_SEMVER_SEG})?(?:\+{_SEMVER_SEG})?$"
)
CRATES_ENTRY_RE = re.compile(
    rf"^[A-Za-z][A-Za-z0-9_-]*@\d+\.\d+\.\d+"
    rf"(?:-{_SEMVER_SEG})?(?:\+{_SEMVER_SEG})?$"
)
SHA256_RE = re.compile(r"^[0-9a-f]{64}$")
CRATES_START_RE = re.compile(r"^\s*CRATES=([\"'])(.*)$")


class CargoCratesError(ValueError):
    """Error raised when planning or applying Cargo crate updates."""


class CargoCratesParseError(CargoCratesError):
    """Error raised when an ebuild CRATES declaration is malformed."""

    def __init__(self, message: str, *, lineno: int) -> None:
        super().__init__(message)
        self.lineno = lineno


@dataclass(frozen=True)
class CratePlan:
    """Planned crate metadata, reused Manifest lines, and missing crates."""

    rust_ver: str
    crates: tuple[str, ...]
    reused_lines: tuple[str, ...]
    missing: tuple[tuple[str, str, str], ...]


def load_existing_manifest(path: Path) -> dict[str, str]:
    """Load DIST lines keyed by distfile name from an existing Manifest."""
    entries: dict[str, str] = {}
    if not path.is_file():
        return entries
    for line in path.read_text(encoding="utf-8").splitlines():
        parts = line.split()
        if len(parts) >= 2 and parts[0] == "DIST":
            entries[parts[1]] = line
    return entries


def normalize_rust_ver(raw: object) -> str:
    """Validate and normalize Cargo rust-version to X.Y.Z format."""
    if not isinstance(raw, str) or not re.fullmatch(r"\d+\.\d+(?:\.\d+)?", raw):
        raise CargoCratesError(f"invalid rust-version: {raw!r}")
    return f"{raw}.0" if raw.count(".") == 1 else raw


def extract_rust_version(cargo_toml: dict[str, object]) -> str:
    """Extract and normalize rust-version from parsed Cargo.toml data."""
    pkg_table = cargo_toml.get("package")
    if pkg_table is not None:
        if not isinstance(pkg_table, dict):
            raise CargoCratesError("invalid [package] table in Cargo.toml")
        if "rust-version" in pkg_table:
            pkg_rv = pkg_table["rust-version"]
            if isinstance(pkg_rv, str):
                return normalize_rust_ver(pkg_rv)
            if (
                isinstance(pkg_rv, dict)
                and len(pkg_rv) == 1
                and pkg_rv.get("workspace") is True
            ):
                pass
            else:
                raise CargoCratesError(f"invalid rust-version: {pkg_rv!r}")

    workspace = cargo_toml.get("workspace")
    if workspace is None:
        raise CargoCratesError("missing rust-version in Cargo.toml")
    if not isinstance(workspace, dict):
        raise CargoCratesError("invalid [workspace] table in Cargo.toml")
    ws_pkg = workspace.get("package")
    if ws_pkg is None:
        raise CargoCratesError("missing rust-version in Cargo.toml")
    if not isinstance(ws_pkg, dict):
        raise CargoCratesError(
            "invalid [workspace.package] table in Cargo.toml"
        )
    if "rust-version" not in ws_pkg:
        raise CargoCratesError("missing rust-version in Cargo.toml")
    return normalize_rust_ver(ws_pkg["rust-version"])


def extract_tarball_rust_version(
    tarball: Path,
    ver: str,
    pkg_name: str = "mail-mcp",
) -> str:
    """Extract and normalize rust-version from a source tarball Cargo.toml."""
    prefix = f"{pkg_name}-{ver}"
    try:
        with tarfile.open(tarball, "r:gz") as tf:
            toml_bytes = _read_tar_member(tf, f"{prefix}/Cargo.toml")
    except (OSError, tarfile.TarError) as exc:
        raise CargoCratesError(
            f"failed to read tarball {tarball}: {exc}"
        ) from exc

    if toml_bytes is None:
        raise CargoCratesError(f"missing Cargo.toml in {prefix}")

    try:
        cargo_toml = tomllib.loads(toml_bytes.decode("utf-8"))
    except (UnicodeDecodeError, tomllib.TOMLDecodeError) as exc:
        raise CargoCratesError(f"invalid TOML in Cargo.toml: {exc}") from exc

    return extract_rust_version(cargo_toml)


def validate_crate_name(raw: object) -> str:
    """Validate a Cargo.lock crate name."""
    if not isinstance(raw, str) or not CRATE_NAME_RE.fullmatch(raw):
        raise CargoCratesError(f"invalid Cargo.lock crate name: {raw!r}")
    return raw


def validate_crate_ver(raw: object) -> str:
    """Validate a Cargo.lock crate SemVer string."""
    if (
        not isinstance(raw, str)
        or ".." in raw
        or not CRATE_VER_RE.fullmatch(raw)
    ):
        raise CargoCratesError(f"invalid Cargo.lock crate version: {raw!r}")
    return raw


def validate_checksum(raw: object, name: str, ver: str) -> str:
    """Validate a Cargo.lock SHA-256 checksum string."""
    if not isinstance(raw, str) or not SHA256_RE.fullmatch(raw):
        raise CargoCratesError(
            f"invalid or missing SHA-256 checksum for {name}@{ver}: {raw!r}"
        )
    return raw


def _parse_crate_entry(token: str, lineno: int) -> tuple[str, str]:
    if ".." in token or not CRATES_ENTRY_RE.fullmatch(token):
        raise CargoCratesParseError(
            f"malformed CRATES entry: {token!r}",
            lineno=lineno,
        )
    name, _, ver = token.partition("@")
    try:
        validate_crate_name(name)
        validate_crate_ver(ver)
    except CargoCratesError as exc:
        raise CargoCratesParseError(
            f"malformed CRATES entry: {token!r}",
            lineno=lineno,
        ) from exc
    return (token, f"{name}-{ver}.crate")


def _parse_crates_segment(
    segment: str, lineno: int, out: list[tuple[str, str]]
) -> None:
    for token in segment.split():
        out.append(_parse_crate_entry(token, lineno))


def parse_cargo_crates_lines(lines: list[str]) -> list[tuple[str, str]]:
    """Parse CRATES declarations in ebuild lines into (entry, dist) pairs."""
    expected: list[tuple[str, str]] = []
    idx = 0
    while idx < len(lines):
        line = lines[idx]
        if line.lstrip().startswith("#"):
            idx += 1
            continue
        start_match = CRATES_START_RE.match(line)
        if not start_match:
            idx += 1
            continue
        start_lineno = idx + 1
        quote = start_match.group(1)
        rest = start_match.group(2)
        if quote in rest:
            before, _, after = rest.partition(quote)
            trailing = after.strip()
            if trailing and not trailing.startswith("#"):
                raise CargoCratesParseError(
                    f"malformed CRATES declaration: {line!r}",
                    lineno=start_lineno,
                )
            _parse_crates_segment(before, start_lineno, expected)
            idx += 1
            continue
        _parse_crates_segment(rest, start_lineno, expected)
        idx += 1
        closed = False
        while idx < len(lines):
            entry_line = lines[idx]
            lineno = idx + 1
            idx += 1
            if quote in entry_line:
                before, _, after = entry_line.partition(quote)
                trailing = after.strip()
                if trailing and not trailing.startswith("#"):
                    raise CargoCratesParseError(
                        f"malformed CRATES declaration: {entry_line!r}",
                        lineno=lineno,
                    )
                _parse_crates_segment(before, lineno, expected)
                closed = True
                break
            _parse_crates_segment(entry_line, lineno, expected)
        if not closed:
            raise CargoCratesParseError(
                "unterminated CRATES declaration",
                lineno=start_lineno,
            )
    return expected


def extract_ebuild_cargo_crate_dists(
    ebuild_path: Path,
) -> list[tuple[str, str]]:
    """Return (crate_entry, dist_name) pairs from CRATES blocks in ebuild."""
    lines = ebuild_path.read_text(encoding="utf-8").splitlines()
    return parse_cargo_crates_lines(lines)


def _read_tar_member(tf: tarfile.TarFile, member: str) -> bytes | None:
    try:
        fh = tf.extractfile(member)
    except KeyError:
        return None
    if fh is None:
        return None
    with fh:
        return fh.read()


def plan_crates(
    tarball: Path,
    ver: str,
    old_manifest: Path,
    pkg_name: str = "mail-mcp",
) -> CratePlan:
    """Parse Cargo.toml/Cargo.lock from tarball and diff against Manifest."""
    prefix = f"{pkg_name}-{ver}"
    try:
        with tarfile.open(tarball, "r:gz") as tf:
            toml_bytes = _read_tar_member(tf, f"{prefix}/Cargo.toml")
            lock_bytes = _read_tar_member(tf, f"{prefix}/Cargo.lock")
    except (OSError, tarfile.TarError) as exc:
        raise CargoCratesError(
            f"failed to read tarball {tarball}: {exc}"
        ) from exc

    if toml_bytes is None or lock_bytes is None:
        raise CargoCratesError(
            f"missing Cargo.toml or Cargo.lock in {prefix}"
        )

    try:
        cargo_toml = tomllib.loads(toml_bytes.decode("utf-8"))
        cargo_lock = tomllib.loads(lock_bytes.decode("utf-8"))
    except (UnicodeDecodeError, tomllib.TOMLDecodeError) as exc:
        raise CargoCratesError(
            f"invalid TOML in Cargo.toml or Cargo.lock: {exc}"
        ) from exc

    rust_ver = extract_rust_version(cargo_toml)

    packages = cargo_lock.get("package", [])
    if not isinstance(packages, list):
        raise CargoCratesError("invalid Cargo.lock package list")

    crates: dict[str, tuple[str, str, str]] = {}
    for pkg in packages:
        if not isinstance(pkg, dict):
            raise CargoCratesError(
                f"invalid Cargo.lock package entry: {pkg!r}"
            )
        name = validate_crate_name(pkg.get("name"))
        pver = validate_crate_ver(pkg.get("version"))
        src = pkg.get("source")
        if src == REGISTRY:
            checksum = validate_checksum(pkg.get("checksum"), name, pver)
            crates[f"{name}@{pver}"] = (name, pver, checksum)
        elif src is not None or name != pkg_name:
            raise CargoCratesError(
                f"unsupported non-crates.io dep: {name}@{pver} ({src})"
            )

    sorted_keys = sorted(crates, key=lambda s: s.encode("utf-8"))
    for key in sorted_keys:
        if not CRATES_ENTRY_RE.fullmatch(key):
            raise CargoCratesError(f"invalid CRATES entry: {key!r}")

    existing = load_existing_manifest(old_manifest)
    reused_lines: list[str] = []
    missing: list[tuple[str, str, str]] = []
    for key in sorted_keys:
        name, pver, checksum = crates[key]
        dist = f"{name}-{pver}.crate"
        if dist in existing:
            reused_lines.append(existing[dist])
        else:
            missing.append((name, pver, checksum))

    return CratePlan(
        rust_ver=rust_ver,
        crates=tuple(sorted_keys),
        reused_lines=tuple(reused_lines),
        missing=tuple(missing),
    )


def write_plan(plan: CratePlan, plan_json: Path, missing_tsv: Path) -> None:
    """Write planned crate metadata to JSON and missing crates to TSV."""
    payload = {
        "rust_ver": plan.rust_ver,
        "crates": list(plan.crates),
        "reused_lines": list(plan.reused_lines),
    }
    plan_json.write_text(json.dumps(payload, indent=2) + "\n", encoding="utf-8")
    tsv_lines = [f"{name}\t{ver}\t{sha}" for name, ver, sha in plan.missing]
    missing_tsv.write_text(
        ("\n".join(tsv_lines) + "\n") if tsv_lines else "",
        encoding="utf-8",
    )


def apply_plan(
    plan_json: Path,
    src_entry: str,
    fetched_manifest: Path,
    staged_ebuild: Path,
    staged_manifest: Path,
) -> str:
    """Rewrite staged ebuild CRATES/RUST_MIN_VER and write sorted Manifest."""
    data = json.loads(plan_json.read_text(encoding="utf-8"))
    rust_ver = normalize_rust_ver(str(data["rust_ver"]))
    sorted_keys = list(data["crates"])
    reused_lines = list(data["reused_lines"])

    for key in sorted_keys:
        if not isinstance(key, str) or not CRATES_ENTRY_RE.fullmatch(key):
            raise CargoCratesError(f"invalid CRATES entry: {key!r}")

    crates_block = (
        'CRATES="\n' + "".join(f"\t{k}\n" for k in sorted_keys) + '"'
    )

    text = staged_ebuild.read_text(encoding="utf-8")
    text, n_crates = re.subn(
        r'^CRATES="[^"]*"', lambda _: crates_block, text, flags=re.MULTILINE
    )
    if n_crates != 1:
        raise CargoCratesError(f"expected 1 CRATES block, found {n_crates}")
    text, n_rv = re.subn(
        r'^RUST_MIN_VER="[^"]*"',
        lambda _: f'RUST_MIN_VER="{rust_ver}"',
        text,
        flags=re.MULTILINE,
    )
    if n_rv != 1:
        raise CargoCratesError(f"expected 1 RUST_MIN_VER line, found {n_rv}")
    staged_ebuild.write_text(text, encoding="utf-8")

    fetched_lines = [
        line
        for line in fetched_manifest.read_text(encoding="utf-8").splitlines()
        if line.strip()
    ]
    manifest_lines = [src_entry, *reused_lines, *fetched_lines]
    manifest_lines.sort(key=lambda s: s.encode("utf-8"))
    staged_manifest.write_text(
        "\n".join(manifest_lines) + "\n", encoding="utf-8"
    )
    return rust_ver


def build_parser() -> argparse.ArgumentParser:
    """Build CLI argument parser for cargo_crates.py."""
    parser = argparse.ArgumentParser(
        prog="cargo_crates.py",
        description=(
            "Plan and apply Cargo CRATES, RUST_MIN_VER, and Manifest updates."
        ),
    )
    sub = parser.add_subparsers(dest="command", required=True)

    plan_p = sub.add_parser("plan", help="Parse tarball and plan crate diff")
    plan_p.add_argument("tarball", help="Path to upstream source tarball")
    plan_p.add_argument("ver", help="Upstream package version")
    plan_p.add_argument("old_manifest", help="Path to existing Manifest")
    plan_p.add_argument("plan_json", help="Output path for JSON plan")
    plan_p.add_argument("missing_tsv", help="Output path for missing crates")
    plan_p.add_argument(
        "--pkg-name",
        default="mail-mcp",
        help="Package directory prefix in tarball (default: mail-mcp)",
    )

    apply_p = sub.add_parser(
        "apply", help="Rewrite staged ebuild and Manifest from plan"
    )
    apply_p.add_argument("plan_json", help="Input JSON plan from plan step")
    apply_p.add_argument("src_entry", help="Source tarball DIST Manifest line")
    apply_p.add_argument(
        "fetched_manifest", help="File with fetched crate DIST Manifest lines"
    )
    apply_p.add_argument("staged_ebuild", help="Staged ebuild to rewrite")
    apply_p.add_argument("staged_manifest", help="Output staged Manifest path")

    rv_p = sub.add_parser(
        "rust-version",
        help="Extract normalized rust-version from tarball Cargo.toml",
    )
    rv_p.add_argument("tarball", help="Path to upstream source tarball")
    rv_p.add_argument("ver", help="Upstream package version")
    rv_p.add_argument(
        "--pkg-name",
        default="mail-mcp",
        help="Package directory prefix in tarball (default: mail-mcp)",
    )

    return parser


def main(argv: list[str]) -> int:
    """CLI entrypoint for cargo_crates.py."""
    args = build_parser().parse_args(argv[1:])
    try:
        if args.command == "plan":
            plan = plan_crates(
                Path(args.tarball),
                args.ver,
                Path(args.old_manifest),
                pkg_name=args.pkg_name,
            )
            write_plan(plan, Path(args.plan_json), Path(args.missing_tsv))
            print(
                f"Crates: {len(plan.crates)} total "
                f"({len(plan.reused_lines)} reused, {len(plan.missing)} new)"
            )
            return 0
        if args.command == "rust-version":
            rust_ver = extract_tarball_rust_version(
                Path(args.tarball),
                args.ver,
                pkg_name=args.pkg_name,
            )
            print(rust_ver)
            return 0
        rust_ver = apply_plan(
            Path(args.plan_json),
            args.src_entry,
            Path(args.fetched_manifest),
            Path(args.staged_ebuild),
            Path(args.staged_manifest),
        )
        print(f'Set RUST_MIN_VER="{rust_ver}"')
        return 0
    except CargoCratesError as exc:
        sys.exit(f"Error: {exc}")


if __name__ == "__main__":
    raise SystemExit(main(sys.argv))
