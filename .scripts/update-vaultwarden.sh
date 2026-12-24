#!/usr/bin/env bash
# Update Vaultwarden ebuild and Manifest in Gentoo overlay.

set -euo pipefail

shopt -s nullglob

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
OVERLAY_DIR="${REPO_ROOT}/app-admin/vaultwarden"
UPSTREAM_REPO="https://github.com/dani-garcia/vaultwarden"
CRATES_REPO="https://github.com/gentoo-crate-dist/vaultwarden"

# shellcheck source=.scripts/lib-net.sh
source "${SCRIPT_DIR}/lib-net.sh"
# shellcheck source=.scripts/ebuild-common.sh
source "${SCRIPT_DIR}/ebuild-common.sh"
# shellcheck source=.scripts/lib-pr-branch.sh
source "${SCRIPT_DIR}/lib-pr-branch.sh"

usage() {
    cat << 'EOF'
Usage: update-vaultwarden.sh [options] [tag_or_version]

Update the Vaultwarden ebuild and Manifest in the overlay.

Options:
  --help, -h  Show this help message

Arguments:
  tag_or_version  Upstream tag or version (leading 'v' stripped; default:
                  latest tag with crates)

Environment:
  GH_TOKEN           GitHub token for HTTPS Git fetch and gh CLI auth
  GITHUB_REPOSITORY  Target owner/repo for PR checks (fallback: gh repo view)
  GITHUB_SERVER_URL  GitHub server base URL (default: https://github.com)
  PR_BRANCH          Open PR branch to check for already-updated ebuilds
EOF
}

list_release_tags() {
    local repo="${1}"
    local refs_output

    refs_output="$(net_git_ls_remote --refs --tags "${repo}.git")" || return
    printf '%s\n' "${refs_output}" |
        awk -F'refs/tags/' '
            $2 ~ /^[0-9]+(\.[0-9]+)+$/ { print $2 }
        ' |
        LC_ALL=C sort --unique
}

latest_common_tag() {
    local upstream_tags
    local crates_tags

    upstream_tags="$(list_release_tags "${UPSTREAM_REPO}")" || return
    crates_tags="$(list_release_tags "${CRATES_REPO}")" || return

    LC_ALL=C comm -12 <(printf '%s\n' "${upstream_tags}") \
        <(printf '%s\n' "${crates_tags}") |
        sort --version-sort |
        tail --lines=1
}

extract_rust_min_ver() {
    local tarball="${1}"
    local ver="${2}"
    local cargo_toml

    cargo_toml="$(
        tar --extract --file="${tarball}" --gzip --to-stdout \
            "vaultwarden-${ver}/Cargo.toml"
    )" || return

    awk '
        /^[[:space:]]*rust-version[[:space:]]*=/ {
            line = $0
            sub(/^[[:space:]]*rust-version[[:space:]]*=[[:space:]]*/, "", line)
            quote = substr(line, 1, 1)
            if (quote == "\"" || quote == "\047") {
                rest = substr(line, 2)
                idx = index(rest, quote)
                if (idx > 0) {
                    print substr(rest, 1, idx - 1)
                }
            }
            exit
        }
    ' <<< "${cargo_toml}"
}

sync_git_crates() {
    local tarball="${1}"
    local ver="${2}"
    local ebuild_path="${3}"
    local cargo_lock="${4}"

    if ! tar --extract --file="${tarball}" --gzip --to-stdout \
        "vaultwarden-${ver}/Cargo.lock" > "${cargo_lock}"; then
        printf 'Error: Failed to extract Cargo.lock from %s.\n' \
            "$(basename "${tarball}")" >&2
        return 1
    fi

    python3 - "${cargo_lock}" "${ebuild_path}" << 'PYEOF'
import re
import sys
from pathlib import Path

SHA_RE = re.compile(r"^[0-9a-f]{40}$")
GH_RE = re.compile(r"^https://github\.com/([^/]+)/([^/]+)$")
KV_RE = re.compile(
    r'^\s*(name|source)\s*=\s*(?:"([^"]*)"|\'([^\']*)\')\s*(?:#.*)?$'
)
HEADER_RE = re.compile(r"^\s*\[(.+)\]\s*(?:#.*)?$")
DECL_RE = re.compile(r"^\s*(?:declare\s+-A\s+)?GIT_CRATES=\((.*)$")
ENTRY_RE = re.compile(
    r'^(\s*)\[([^\]]+)\]=("([^"]*)"|\'([^\']*)\'|(\S+))(\s*(?:#.*)?)$'
)


def norm_github(url: str) -> str | None:
    clean = url.rstrip("/")
    if clean.endswith(".git"):
        clean = clean[:-4]
    match = GH_RE.match(clean)
    if not match:
        return None
    return f"{match.group(1)}/{match.group(2)}"


def parse_cargo_lock(path: Path) -> dict[str, tuple[str, str]]:
    crates: dict[str, tuple[str, str]] = {}
    in_pkg = False
    name = ""
    source = ""

    def flush() -> None:
        nonlocal name, source
        if not (in_pkg and name and source.startswith("git+")):
            name = ""
            source = ""
            return
        body, sep, commit = source[4:].partition("#")
        if not sep or not SHA_RE.match(commit):
            sys.exit(
                f"Error: Invalid git source in Cargo.lock for "
                f"{name}: {source}"
            )
        repo_url = body.split("?", 1)[0]
        owner_repo = norm_github(repo_url)
        if not owner_repo:
            sys.exit(
                f"Error: Unsupported non-GitHub git crate URL for "
                f"{name}: {repo_url}"
            )
        pair = (owner_repo, commit)
        if name in crates and crates[name] != pair:
            sys.exit(
                f"Error: Conflicting git sources in Cargo.lock for {name}"
            )
        crates[name] = pair
        name = ""
        source = ""

    for line in path.read_text(encoding="utf-8").splitlines():
        header = HEADER_RE.match(line)
        if header:
            flush()
            in_pkg = header.group(1).strip() == "[package]"
            continue
        if not in_pkg:
            continue
        kv = KV_RE.match(line)
        if kv:
            val = kv.group(2) if kv.group(2) is not None else kv.group(3)
            if kv.group(1) == "name":
                name = val
            else:
                source = val
    flush()
    return crates


def main() -> int:
    lock_crates = parse_cargo_lock(Path(sys.argv[1]))
    ebuild_path = Path(sys.argv[2])
    lines = ebuild_path.read_text(encoding="utf-8").splitlines()

    start_idx = None
    end_idx = None
    single_line_body = None
    for idx, line in enumerate(lines):
        if line.lstrip().startswith("#"):
            continue
        match = DECL_RE.match(line)
        if match:
            start_idx = idx
            rest = match.group(1).strip()
            if rest.startswith(")"):
                end_idx = idx
                single_line_body = ""
                break
            for j in range(idx + 1, len(lines)):
                if re.match(r"^\s*\)\s*(?:#.*)?$", lines[j]):
                    end_idx = j
                    break
            if end_idx is None:
                sys.exit("Error: Unterminated GIT_CRATES in template ebuild.")
            break

    if start_idx is None:
        if lock_crates:
            first = sorted(lock_crates)[0]
            owner_repo, commit = lock_crates[first]
            sys.exit(
                f"Error: Unmapped git crate in Cargo.lock: "
                f"{first} (https://github.com/{owner_repo}#{commit})"
            )
        return 0

    body_lines = (
        [] if single_line_body is not None else lines[start_idx + 1:end_idx]
    )
    mapped: set[str] = set()
    updated_body: list[str] = []
    archives: set[tuple[str, str]] = set()

    for line in body_lines:
        if re.match(r"^\s*(?:#.*)?$", line):
            continue
        m = ENTRY_RE.match(line)
        if not m:
            sys.exit(f"Error: Malformed GIT_CRATES entry: {line!r}")
        indent, crate, raw_val = m.group(1), m.group(2), m.group(3)
        trailing = m.group(7)
        if m.group(4) is not None:
            quote, val = '"', m.group(4)
        elif m.group(5) is not None:
            quote, val = "'", m.group(5)
        else:
            quote, val = "", m.group(6)
        parts = val.split(";")
        if len(parts) not in (2, 3) or not SHA_RE.match(parts[1]):
            sys.exit(
                f"Error: Malformed GIT_CRATES entry for {crate}: {raw_val}"
            )
        tpl_repo = norm_github(parts[0])
        if not tpl_repo:
            sys.exit(
                f"Error: Unsupported non-GitHub GIT_CRATES URL for "
                f"{crate}: {parts[0]}"
            )
        mapped.add(crate)
        if crate not in lock_crates:
            continue
        lock_repo, lock_commit = lock_crates[crate]
        if lock_repo != tpl_repo:
            sys.exit(
                f"Error: GIT_CRATES repo URL changed for {crate}: "
                f"template has https://github.com/{tpl_repo}, "
                f"Cargo.lock has https://github.com/{lock_repo}"
            )
        parts[1] = lock_commit
        new_val = ";".join(parts)
        updated_body.append(
            f"{indent}[{crate}]={quote}{new_val}{quote}{trailing}"
        )
        archives.add((lock_repo, lock_commit))

    unmapped = sorted(set(lock_crates) - mapped)
    if unmapped:
        crate = unmapped[0]
        owner_repo, commit = lock_crates[crate]
        sys.exit(
            f"Error: Unmapped git crate in Cargo.lock: "
            f"{crate} (https://github.com/{owner_repo}#{commit})"
        )

    if updated_body:
        new_block = [lines[start_idx], *updated_body, lines[end_idx]]
        new_lines = lines[:start_idx] + new_block + lines[end_idx + 1:]
    else:
        before = lines[:start_idx]
        after = lines[end_idx + 1:]
        if before and after and before[-1] == "" and after[0] == "":
            after = after[1:]
        new_lines = before + after

    ebuild_path.write_text("\n".join(new_lines) + "\n", encoding="utf-8")
    for owner_repo, commit in sorted(archives):
        print(f"{owner_repo} {commit}")
    return 0


raise SystemExit(main())
PYEOF
}

parse_updater_args usage "${@}"

TARGET_TAG="${UPDATER_ARGS[0]:-}"

if [[ -z "${TARGET_TAG}" ]]; then
    echo "Checking upstream and gentoo-crate-dist for latest tag..."
    TARGET_TAG="$(latest_common_tag)"
fi

TARGET_VER="${TARGET_TAG#v}"

if [[ -z "${TARGET_VER}" ]]; then
    printf 'Error: Could not determine version. ' >&2
    printf 'Pass an explicit tag or version (e.g. 1.38.0).\n' >&2
    exit 1
fi

if [[ ! "${TARGET_VER}" =~ ^[0-9]+(\.[0-9]+)+$ ]]; then
    printf 'Error: Invalid version format: %s ' "${TARGET_VER}" >&2
    printf '(expected N.N[.N...] or vN.N[.N...]; ' >&2
    printf 'pass an explicit tag or version).\n' >&2
    exit 1
fi

echo "Target version: ${TARGET_VER}"

template_ebuild="$(find_template_ebuild "${OVERLAY_DIR}" \
    "vaultwarden")" || exit 1

TARGET_EBUILD="${OVERLAY_DIR}/vaultwarden-${TARGET_VER}.ebuild"
if package_is_up_to_date "${REPO_ROOT}" "app-admin/vaultwarden" \
    "vaultwarden" "${TARGET_VER}" "Vaultwarden"; then
    exit 0
fi

tmp_dir="$(mktemp --directory)"
trap 'rm --force --recursive "${tmp_dir}"' EXIT

staged_ebuild="${tmp_dir}/vaultwarden-${TARGET_VER}.ebuild"
staged_manifest="${tmp_dir}/Manifest"
cp "${template_ebuild}" "${staged_ebuild}"

src_dist="vaultwarden-${TARGET_VER}.tar.gz"
src_url="${UPSTREAM_REPO}/archive/refs/tags/${TARGET_VER}.tar.gz"
src_path="${tmp_dir}/${src_dist}"

deps_dist="vaultwarden-${TARGET_VER}-deps.tar.xz"
deps_url="${CRATES_REPO}/releases/download/${TARGET_VER}"
deps_url+="/vaultwarden-${TARGET_VER}-crates.tar.xz"
deps_path="${tmp_dir}/${deps_dist}"

echo "Downloading ${src_dist} to compute checksums..."
src_entry="$(dist_manifest_entry "${src_url}" "${src_path}" "${src_dist}")"

echo "Downloading ${deps_dist} to compute checksums..."
deps_entry="$(dist_manifest_entry "${deps_url}" "${deps_path}" "${deps_dist}")"
rm --force -- "${deps_path}"

if ! rust_ver="$(extract_rust_min_ver "${src_path}" "${TARGET_VER}")"; then
    printf 'Error: Failed to extract rust-version from %s.\n' \
        "${src_dist}" >&2
    exit 1
fi
if [[ -z "${rust_ver}" || ! "${rust_ver}" =~ ^[0-9]+(\.[0-9]+)+$ ]]; then
    printf 'Error: Invalid or missing rust-version in %s: %q\n' \
        "${src_dist}" "${rust_ver}" >&2
    exit 1
fi

echo "Setting RUST_MIN_VER=\"${rust_ver}\""
sed --expression="s/^RUST_MIN_VER=\".*\"/RUST_MIN_VER=\"${rust_ver}\"/" \
    --in-place "${staged_ebuild}"
if ! grep --fixed-strings --quiet "RUST_MIN_VER=\"${rust_ver}\"" \
    "${staged_ebuild}"; then
    echo "Error: Failed to update RUST_MIN_VER in" \
        "$(basename "${staged_ebuild}")." >&2
    exit 1
fi

git_crate_specs="$(
    sync_git_crates "${src_path}" "${TARGET_VER}" \
        "${staged_ebuild}" "${tmp_dir}/Cargo.lock"
)"

manifest_entries=("${src_entry}" "${deps_entry}")
while IFS=' ' read -r owner_repo commit; do
    [[ -z "${owner_repo}" ]] && continue
    crate_repo="${owner_repo#*/}"
    crate_dist="${crate_repo}-${commit}.gh.tar.gz"
    crate_url="https://github.com/${owner_repo}/archive/${commit}.tar.gz"
    crate_path="${tmp_dir}/${crate_dist}"
    echo "Downloading ${crate_dist} to compute checksums..."
    crate_entry="$(
        dist_manifest_entry "${crate_url}" "${crate_path}" "${crate_dist}"
    )"
    rm --force -- "${crate_path}"
    manifest_entries+=("${crate_entry}")
done <<< "${git_crate_specs}"

printf '%s\n' "${manifest_entries[@]}" |
    LC_ALL=C sort > "${staged_manifest}"

commit_staged_ebuild "${OVERLAY_DIR}" "vaultwarden" \
    "${staged_ebuild}" "${TARGET_EBUILD}" "${template_ebuild}" \
    "${staged_manifest}"

echo "Updated Vaultwarden ebuild and Manifest to ${TARGET_VER}."
