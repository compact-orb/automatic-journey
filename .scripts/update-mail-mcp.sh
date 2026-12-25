#!/usr/bin/env bash
# Update mail-mcp ebuild and Manifest in Gentoo overlay.

set -euo pipefail

shopt -s nullglob

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
OVERLAY_DIR="${REPO_ROOT}/net-mail/mail-mcp"
UPSTREAM_REPO="https://github.com/tecnologicachile/mail-mcp"

# shellcheck source=.scripts/lib-net.sh
source "${SCRIPT_DIR}/lib-net.sh"
# shellcheck source=.scripts/ebuild-common.sh
source "${SCRIPT_DIR}/ebuild-common.sh"
# shellcheck source=.scripts/lib-pr-branch.sh
source "${SCRIPT_DIR}/lib-pr-branch.sh"

usage() {
    cat << 'EOF'
Usage: update-mail-mcp.sh [options] [tag_or_version]

Update the mail-mcp ebuild and Manifest in the overlay.

Options:
  --help, -h  Show this help message

Arguments:
  tag_or_version  Upstream tag or version (leading 'v' stripped; default:
                  latest v* tag)

Environment:
  GH_TOKEN           GitHub token for HTTPS Git fetch and gh CLI auth
  GITHUB_REPOSITORY  Target owner/repo for PR checks (fallback: gh repo view)
  GITHUB_SERVER_URL  GitHub server base URL (default: https://github.com)
  PR_BRANCH          Open PR branch to check for already-updated ebuilds
EOF
}

sync_crates_and_manifest() {
    local tarball="${1}"
    local ver="${2}"
    local src_entry="${3}"
    local old_manifest="${4}"
    local staged_ebuild="${5}"
    local staged_manifest="${6}"
    local work_dir="${7}"

    python3 - "${tarball}" "${ver}" "${src_entry}" "${old_manifest}" \
        "${staged_ebuild}" "${staged_manifest}" "${work_dir}" << 'PYEOF'
from concurrent.futures import ThreadPoolExecutor, as_completed
import hashlib
import os
from pathlib import Path
import re
import subprocess
import sys
import tarfile
import tomllib

REGISTRY = "registry+https://github.com/rust-lang/crates.io-index"
CRATE_URL = "https://static.crates.io/crates/{name}/{name}-{ver}.crate"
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


def load_existing_manifest(path: Path) -> dict[str, str]:
    entries: dict[str, str] = {}
    if not path.is_file():
        return entries
    for line in path.read_text(encoding="utf-8").splitlines():
        parts = line.split()
        if len(parts) >= 2 and parts[0] == "DIST":
            entries[parts[1]] = line
    return entries


def normalize_rust_ver(raw: str) -> str:
    if not re.fullmatch(r"\d+\.\d+(?:\.\d+)?", raw):
        raise SystemExit(f"Error: invalid rust-version: {raw!r}")
    return f"{raw}.0" if raw.count(".") == 1 else raw


def validate_crate_name(raw: object) -> str:
    if not isinstance(raw, str) or not CRATE_NAME_RE.fullmatch(raw):
        raise SystemExit(f"Error: invalid Cargo.lock crate name: {raw!r}")
    return raw


def validate_crate_ver(raw: object) -> str:
    if (
        not isinstance(raw, str)
        or ".." in raw
        or not CRATE_VER_RE.fullmatch(raw)
    ):
        raise SystemExit(f"Error: invalid Cargo.lock crate version: {raw!r}")
    return raw


def validate_checksum(raw: object, name: str, ver: str) -> str:
    if not isinstance(raw, str) or not SHA256_RE.fullmatch(raw):
        raise SystemExit(
            f"Error: invalid or missing SHA-256 checksum for "
            f"{name}@{ver}: {raw!r}"
        )
    return raw


def fetch_crate(
    item: tuple[str, str, str], work_dir: Path
) -> tuple[str, str]:
    name, ver, expected_sha256 = item
    dist = f"{name}-{ver}.crate"
    root = work_dir.resolve()
    dest = (root / dist).resolve()
    if dest.parent != root:
        raise SystemExit(f"Error: crate path escapes work dir: {dist!r}")
    url = CRATE_URL.format(name=name, ver=ver)
    cmd = [
        "curl",
        "--connect-timeout", os.environ.get("NET_CONNECT_TIMEOUT", "15"),
        "--fail",
        "--location",
        "--max-time", os.environ.get("NET_MAX_TIME", "120"),
        "--output", str(dest),
        "--proto", "=https",
        "--proto-redir", "=https",
        "--retry", os.environ.get("NET_CURL_RETRIES", "4"),
        "--retry-all-errors",
        "--retry-delay", os.environ.get("NET_RETRY_DELAY", "2"),
        "--show-error",
        "--silent",
        "--tlsv1.2",
        "--",
        url,
    ]
    try:
        subprocess.run(cmd, check=True)
        data = dest.read_bytes()
    finally:
        dest.unlink(missing_ok=True)
    actual_sha256 = hashlib.sha256(data).hexdigest()
    if actual_sha256 != expected_sha256:
        raise SystemExit(
            f"Error: SHA-256 mismatch for {dist}: "
            f"expected {expected_sha256}, got {actual_sha256}"
        )
    b2 = hashlib.blake2b(data).hexdigest()
    sha512 = hashlib.sha512(data).hexdigest()
    return dist, f"DIST {dist} {len(data)} BLAKE2B {b2} SHA512 {sha512}"


def main() -> None:
    tarball, ver, src_entry, old_manifest, ebuild_p, man_p, work_p = (
        sys.argv[1:]
    )
    prefix = f"mail-mcp-{ver}"
    with tarfile.open(tarball, "r:gz") as tf:
        toml_f = tf.extractfile(f"{prefix}/Cargo.toml")
        lock_f = tf.extractfile(f"{prefix}/Cargo.lock")
        if toml_f is None or lock_f is None:
            raise SystemExit(
                f"Error: missing Cargo.toml or Cargo.lock in {prefix}"
            )
        cargo_toml = tomllib.loads(toml_f.read().decode("utf-8"))
        cargo_lock = tomllib.loads(lock_f.read().decode("utf-8"))

    raw_rv = cargo_toml.get("package", {}).get("rust-version", "")
    rust_ver = normalize_rust_ver(str(raw_rv))

    packages = cargo_lock.get("package", [])
    if not isinstance(packages, list):
        raise SystemExit("Error: invalid Cargo.lock package list")

    crates: dict[str, tuple[str, str, str]] = {}
    for pkg in packages:
        if not isinstance(pkg, dict):
            raise SystemExit(
                f"Error: invalid Cargo.lock package entry: {pkg!r}"
            )
        name = validate_crate_name(pkg.get("name"))
        pver = validate_crate_ver(pkg.get("version"))
        src = pkg.get("source")
        if src == REGISTRY:
            checksum = validate_checksum(pkg.get("checksum"), name, pver)
            crates[f"{name}@{pver}"] = (name, pver, checksum)
        elif src is not None or name != "mail-mcp":
            raise SystemExit(
                f"Error: unsupported non-crates.io dep: {name}@{pver} ({src})"
            )

    existing = load_existing_manifest(Path(old_manifest))
    manifest_lines = [src_entry]
    missing: list[tuple[str, str, str]] = []
    reused = 0
    for key in sorted(crates, key=lambda s: s.encode("utf-8")):
        name, pver, checksum = crates[key]
        dist = f"{name}-{pver}.crate"
        if dist in existing:
            manifest_lines.append(existing[dist])
            reused += 1
        else:
            missing.append((name, pver, checksum))

    print(f"Crates: {len(crates)} total ({reused} reused, {len(missing)} new)")
    work_dir = Path(work_p)
    if missing:
        with ThreadPoolExecutor(max_workers=8) as pool:
            futs = [
                pool.submit(fetch_crate, item, work_dir)
                for item in missing
            ]
            for fut in as_completed(futs):
                _, line = fut.result()
                manifest_lines.append(line)

    sorted_keys = sorted(crates, key=lambda s: s.encode("utf-8"))
    for key in sorted_keys:
        if not CRATES_ENTRY_RE.fullmatch(key):
            raise SystemExit(f"Error: invalid CRATES entry: {key!r}")
    crates_block = (
        'CRATES="\n' + "".join(f"\t{k}\n" for k in sorted_keys) + '"'
    )

    ebuild_path = Path(ebuild_p)
    text = ebuild_path.read_text(encoding="utf-8")
    text, n_crates = re.subn(
        r'^CRATES="[^"]*"', lambda _: crates_block, text, flags=re.MULTILINE
    )
    if n_crates != 1:
        raise SystemExit(f"Error: expected 1 CRATES block, found {n_crates}")
    text, n_rv = re.subn(
        r'^RUST_MIN_VER="[^"]*"',
        lambda _: f'RUST_MIN_VER="{rust_ver}"',
        text,
        flags=re.MULTILINE,
    )
    if n_rv != 1:
        raise SystemExit(f"Error: expected 1 RUST_MIN_VER line, found {n_rv}")
    ebuild_path.write_text(text, encoding="utf-8")

    manifest_lines.sort(key=lambda s: s.encode("utf-8"))
    Path(man_p).write_text("\n".join(manifest_lines) + "\n", encoding="utf-8")
    print(f"Set RUST_MIN_VER=\"{rust_ver}\"")


main()
PYEOF
}

parse_updater_args usage "${@}"

TARGET_TAG="${UPDATER_ARGS[0]:-}"

if [[ -z "${TARGET_TAG}" ]]; then
    echo "Checking upstream for latest mail-mcp tag..."
    TARGET_TAG="$(latest_git_tag "${UPSTREAM_REPO}" '^v[0-9]+(\.[0-9]+)+$')"
fi

TARGET_VER="${TARGET_TAG#v}"

if [[ -z "${TARGET_VER}" ]]; then
    printf 'Error: Could not determine version. ' >&2
    printf 'Pass an explicit tag or version (e.g. v0.7.5).\n' >&2
    exit 1
fi

if [[ ! "${TARGET_VER}" =~ ^[0-9]+(\.[0-9]+)+$ ]]; then
    printf 'Error: Invalid version format: %s ' "${TARGET_VER}" >&2
    printf '(expected N.N[.N...] or vN.N[.N...]; ' >&2
    printf 'pass an explicit tag or version).\n' >&2
    exit 1
fi

echo "Target version: ${TARGET_VER}"

template_ebuild="$(find_template_ebuild "${OVERLAY_DIR}" "mail-mcp")" || exit 1

TARGET_EBUILD="${OVERLAY_DIR}/mail-mcp-${TARGET_VER}.ebuild"
if package_is_up_to_date "${REPO_ROOT}" "net-mail/mail-mcp" \
    "mail-mcp" "${TARGET_VER}" "mail-mcp"; then
    exit 0
fi

tmp_dir="$(mktemp --directory)"
trap 'rm --force --recursive "${tmp_dir}"' EXIT

staged_ebuild="${tmp_dir}/mail-mcp-${TARGET_VER}.ebuild"
staged_manifest="${tmp_dir}/Manifest"
cp "${template_ebuild}" "${staged_ebuild}"

src_dist="mail-mcp-${TARGET_VER}.tar.gz"
src_url="${UPSTREAM_REPO}/archive/refs/tags/v${TARGET_VER}.tar.gz"
src_path="${tmp_dir}/${src_dist}"

echo "Downloading ${src_dist} to compute checksums..."
src_entry="$(dist_manifest_entry "${src_url}" "${src_path}" "${src_dist}")"

sync_crates_and_manifest "${src_path}" "${TARGET_VER}" "${src_entry}" \
    "${OVERLAY_DIR}/Manifest" "${staged_ebuild}" "${staged_manifest}" \
    "${tmp_dir}"

commit_staged_ebuild "${OVERLAY_DIR}" "mail-mcp" \
    "${staged_ebuild}" "${TARGET_EBUILD}" "${template_ebuild}" \
    "${staged_manifest}"

echo "Updated mail-mcp ebuild and Manifest to ${TARGET_VER}."
