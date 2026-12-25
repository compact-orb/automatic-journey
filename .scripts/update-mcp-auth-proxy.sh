#!/usr/bin/env bash
# Update mcp-auth-proxy ebuild, Manifest, and staged Go deps tarball.

set -euo pipefail

shopt -s nullglob

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
OVERLAY_DIR="${REPO_ROOT}/net-proxy/mcp-auth-proxy"
UPSTREAM_REPO="https://github.com/sigbit/mcp-auth-proxy"
PN="mcp-auth-proxy"

# shellcheck source=.scripts/lib-net.sh
source "${SCRIPT_DIR}/lib-net.sh"
# shellcheck source=.scripts/ebuild-common.sh
source "${SCRIPT_DIR}/ebuild-common.sh"
# shellcheck source=.scripts/lib-pr-branch.sh
source "${SCRIPT_DIR}/lib-pr-branch.sh"

usage() {
    cat << 'EOF'
Usage: update-mcp-auth-proxy.sh [options] [tag_or_version]

Update the mcp-auth-proxy ebuild and Manifest in the overlay and stage a
Go module dependency tarball when RELEASE_ASSETS_DIR is set.

Options:
  --help, -h  Show this help message

Arguments:
  tag_or_version  Upstream tag or version (leading 'v' stripped; default:
                  latest v* tag)

Environment:
  GH_TOKEN            GitHub token for HTTPS Git fetch and gh CLI auth
  GITHUB_REPOSITORY   Target owner/repo for PR checks (fallback: gh repo view)
  GITHUB_SERVER_URL   GitHub server base URL (default: https://github.com)
  PR_BRANCH           Open PR branch to check for already-updated ebuilds
  RELEASE_ASSETS_DIR  Optional directory to stage <P>-deps.tar.xz and
                      release.env for GitHub Release upload
EOF
}

local_dist_entry() {
    local file_path="${1}"
    local dist_name="${2}"
    local size b2 sha512

    size="$(stat --format=%s "${file_path}")" || return
    b2="$(b2sum "${file_path}" | awk '{print $1}')" || return
    sha512="$(sha512sum "${file_path}" | awk '{print $1}')" || return

    printf 'DIST %s %s BLAKE2B %s SHA512 %s\n' \
        "${dist_name}" "${size}" "${b2}" "${sha512}"
}

extract_go_min_ver() {
    local go_mod="${1}"

    awk '/^go[[:space:]]+[0-9]+(\.[0-9]+)+$/ { print $2; exit }' "${go_mod}"
}

build_deps_tarball() {
    local src_dir="${1}"
    local deps_path="${2}"
    local cache_root="${3}"

    (
        cd "${src_dir}"
        GOMODCACHE="${cache_root}/go-mod" GOTOOLCHAIN=local \
            go mod download -modcacherw
    )
    XZ_OPT='-9 --threads=1' tar \
        --auto-compress \
        --create \
        --directory="${cache_root}" \
        --file="${deps_path}" \
        --group=0 \
        --mtime='UTC 1970-01-01' \
        --numeric-owner \
        --owner=0 \
        --sort=name \
        go-mod
}

parse_updater_args usage "${@}"

TARGET_TAG="${UPDATER_ARGS[0]:-}"

if [[ -z "${TARGET_TAG}" ]]; then
    echo "Checking upstream for latest mcp-auth-proxy tag..."
    TARGET_TAG="$(latest_git_tag "${UPSTREAM_REPO}" '^v[0-9]+(\.[0-9]+)+$')"
fi

TARGET_VER="${TARGET_TAG#v}"

if [[ -z "${TARGET_VER}" ]]; then
    printf 'Error: Could not determine version. ' >&2
    printf 'Pass an explicit tag or version (e.g. v2.11.5).\n' >&2
    exit 1
fi

if [[ ! "${TARGET_VER}" =~ ^[0-9]+(\.[0-9]+)+$ ]]; then
    printf 'Error: Invalid version format: %s ' "${TARGET_VER}" >&2
    printf '(expected N.N[.N...] or vN.N[.N...]; ' >&2
    printf 'pass an explicit tag or version).\n' >&2
    exit 1
fi

echo "Target tag: v${TARGET_VER} (version ${TARGET_VER})"

template_ebuild="$(find_template_ebuild "${OVERLAY_DIR}" "${PN}")" || exit 1

TARGET_EBUILD="${OVERLAY_DIR}/${PN}-${TARGET_VER}.ebuild"
if package_is_up_to_date "${REPO_ROOT}" "net-proxy/${PN}" \
    "${PN}" "${TARGET_VER}" "${PN}"; then
    exit 0
fi

if ! command -v go >/dev/null 2>&1; then
    echo "Error: go toolchain is required to build deps tarball." >&2
    exit 1
fi

tmp_dir="$(mktemp --directory)"
trap 'rm --force --recursive "${tmp_dir}"' EXIT

staged_ebuild="${tmp_dir}/${PN}-${TARGET_VER}.ebuild"
staged_manifest="${tmp_dir}/Manifest"
cp "${template_ebuild}" "${staged_ebuild}"

src_dist="${PN}-${TARGET_VER}.tar.gz"
src_url="${UPSTREAM_REPO}/archive/refs/tags/v${TARGET_VER}.tar.gz"
src_path="${tmp_dir}/${src_dist}"

deps_dist="${PN}-${TARGET_VER}-deps.tar.xz"
deps_path="${tmp_dir}/${deps_dist}"

echo "Downloading ${src_dist} to compute checksums..."
src_entry="$(dist_manifest_entry "${src_url}" "${src_path}" "${src_dist}")"

unpack_dir="${tmp_dir}/src"
mkdir --parents "${unpack_dir}"
tar --extract --file="${src_path}" --gzip --directory="${unpack_dir}"
src_dir="${unpack_dir}/${PN}-${TARGET_VER}"
if [[ ! -f "${src_dir}/go.mod" ]]; then
    printf 'Error: Missing go.mod in %s.\n' "${src_dir}" >&2
    exit 1
fi

if ! go_ver="$(extract_go_min_ver "${src_dir}/go.mod")"; then
    echo "Error: Failed to parse go version from go.mod." >&2
    exit 1
fi
if [[ -z "${go_ver}" || ! "${go_ver}" =~ ^[0-9]+(\.[0-9]+)+$ ]]; then
    printf 'Error: Invalid or missing go directive in go.mod: %q\n' \
        "${go_ver}" >&2
    exit 1
fi

echo "Setting BDEPEND=\">=dev-lang/go-${go_ver}\""
bdep_re='^BDEPEND=">=dev-lang/go-[^"]*"'
bdep_val="BDEPEND=\">=dev-lang/go-${go_ver}\""
sed \
    --expression="s|${bdep_re}|${bdep_val}|" \
    --in-place "${staged_ebuild}"
if ! grep --fixed-strings --quiet "BDEPEND=\">=dev-lang/go-${go_ver}\"" \
    "${staged_ebuild}"; then
    printf 'Error: Failed to update BDEPEND in %s.\n' \
        "$(basename "${staged_ebuild}")" >&2
    exit 1
fi

echo "Downloading Go modules and creating ${deps_dist}..."
cache_root="${tmp_dir}/cache"
mkdir --parents "${cache_root}"
build_deps_tarball "${src_dir}" "${deps_path}" "${cache_root}"
deps_entry="$(local_dist_entry "${deps_path}" "${deps_dist}")"

printf '%s\n%s\n' "${src_entry}" "${deps_entry}" |
    LC_ALL=C sort > "${staged_manifest}"

if [[ -n "${RELEASE_ASSETS_DIR:-}" ]]; then
    mkdir --parents "${RELEASE_ASSETS_DIR}"
    cp "${deps_path}" "${RELEASE_ASSETS_DIR}/${deps_dist}"
    printf 'tag=deps/%s-%s\nasset=%s\n' \
        "${PN}" "${TARGET_VER}" "${deps_dist}" \
        > "${RELEASE_ASSETS_DIR}/release.env"
    echo "Staged release asset ${deps_dist} in ${RELEASE_ASSETS_DIR}."
else
    printf 'Note: RELEASE_ASSETS_DIR unset; %s was not saved.\n' \
        "${deps_dist}"
    printf 'Set RELEASE_ASSETS_DIR to stage it for tag deps/%s-%s.\n' \
        "${PN}" "${TARGET_VER}"
fi

commit_staged_ebuild "${OVERLAY_DIR}" "${PN}" \
    "${staged_ebuild}" "${TARGET_EBUILD}" "${template_ebuild}" \
    "${staged_manifest}"

echo "Updated ${PN} ebuild and Manifest to ${TARGET_VER}."
