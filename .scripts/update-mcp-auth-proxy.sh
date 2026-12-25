#!/usr/bin/env bash
# Update mcp-auth-proxy ebuild, Manifest, and staged Go deps tarball.

_UPDATE_MCP_AUTH_PROXY_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
_UPDATE_MCP_AUTH_PROXY_REPO_ROOT="$(
    cd "${_UPDATE_MCP_AUTH_PROXY_DIR}/.." && pwd
)"
_UPDATE_MCP_AUTH_PROXY_TMP_DIR=""

if ! declare -F net_curl >/dev/null 2>&1 ||
    ! declare -F net_git_ls_remote >/dev/null 2>&1 ||
    ! declare -F net_go_once >/dev/null 2>&1 ||
    ! declare -F net_retry >/dev/null 2>&1; then
    # shellcheck source=.scripts/lib-net.sh
    source "${_UPDATE_MCP_AUTH_PROXY_DIR}/lib-net.sh"
fi
if ! declare -F parse_updater_args >/dev/null 2>&1 ||
    ! declare -F validate_updater_version >/dev/null 2>&1 ||
    ! declare -F local_dist_manifest_entry >/dev/null 2>&1 ||
    ! declare -F commit_staged_ebuild >/dev/null 2>&1; then
    # shellcheck source=.scripts/ebuild-common.sh
    source "${_UPDATE_MCP_AUTH_PROXY_DIR}/ebuild-common.sh"
fi
if ! declare -F pr_branch_has_ebuild_version >/dev/null 2>&1; then
    # shellcheck source=.scripts/lib-pr-branch.sh
    source "${_UPDATE_MCP_AUTH_PROXY_DIR}/lib-pr-branch.sh"
fi

_cleanup_update_mcp_auth_proxy_tmp() {
    if [[ -n "${_UPDATE_MCP_AUTH_PROXY_TMP_DIR:-}" ]]; then
        rm --force --recursive "${_UPDATE_MCP_AUTH_PROXY_TMP_DIR}"
    fi
}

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

extract_go_min_ver() {
    local go_mod="${1}"

    awk '/^go[[:space:]]+[0-9]+(\.[0-9]+)+$/ { print $2; exit }' "${go_mod}"
}

_download_go_mods_attempt() {
    local src_dir="${1}"
    local cache_root="${2}"

    rm --force --recursive "${cache_root}/go-mod" || return
    (
        cd "${src_dir}" || exit
        GOMODCACHE="${cache_root}/go-mod" GOTOOLCHAIN=local \
            net_go_once mod download -modcacherw
    )
}

build_deps_tarball() {
    local src_dir="${1}"
    local deps_path="${2}"
    local cache_root="${3}"

    NET_RETRY_ATTEMPTS="${NET_GO_RETRIES:-4}" \
    NET_RETRY_LABEL="go mod download" \
        net_retry _download_go_mods_attempt "${src_dir}" "${cache_root}"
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

main() {
    set -euo pipefail
    shopt -s nullglob

    local repo_root="${_UPDATE_MCP_AUTH_PROXY_REPO_ROOT}"
    local pn="mcp-auth-proxy"
    local overlay_dir="${repo_root}/net-proxy/${pn}"
    local upstream_repo="https://github.com/sigbit/mcp-auth-proxy"

    parse_updater_args usage "${@}"

    local target_tag="${UPDATER_ARGS[0]:-}"
    if [[ -z "${target_tag}" ]]; then
        echo "Checking upstream for latest mcp-auth-proxy tag..."
        target_tag="$(latest_git_tag "${upstream_repo}" '^v[0-9]+(\.[0-9]+)+$')"
    fi

    local target_ver="${target_tag#v}"
    validate_updater_version "${target_ver}" "v2.11.5" || return 1

    echo "Target tag: v${target_ver} (version ${target_ver})"

    local template_ebuild
    template_ebuild="$(find_template_ebuild "${overlay_dir}" "${pn}")" ||
        return 1

    local target_ebuild="${overlay_dir}/${pn}-${target_ver}.ebuild"
    if package_is_up_to_date "${repo_root}" "net-proxy/${pn}" \
        "${pn}" "${target_ver}" "${pn}"; then
        return 0
    fi

    if ! command -v go >/dev/null 2>&1; then
        echo "Error: go toolchain is required to build deps tarball." >&2
        return 1
    fi

    _UPDATE_MCP_AUTH_PROXY_TMP_DIR="$(mktemp --directory)"
    trap _cleanup_update_mcp_auth_proxy_tmp EXIT
    local tmp_dir="${_UPDATE_MCP_AUTH_PROXY_TMP_DIR}"

    local staged_ebuild="${tmp_dir}/${pn}-${target_ver}.ebuild"
    local staged_manifest="${tmp_dir}/Manifest"
    cp "${template_ebuild}" "${staged_ebuild}"

    local src_dist="${pn}-${target_ver}.tar.gz"
    local src_url="${upstream_repo}/archive/refs/tags/v${target_ver}.tar.gz"
    local src_path="${tmp_dir}/${src_dist}"

    local deps_dist="${pn}-${target_ver}-deps.tar.xz"
    local deps_path="${tmp_dir}/${deps_dist}"

    echo "Downloading ${src_dist} to compute checksums..."
    local src_entry
    src_entry="$(dist_manifest_entry "${src_url}" "${src_path}" "${src_dist}")"

    local unpack_dir="${tmp_dir}/src"
    mkdir --parents "${unpack_dir}"
    tar --extract --file="${src_path}" --gzip --directory="${unpack_dir}"
    local src_dir="${unpack_dir}/${pn}-${target_ver}"
    if [[ ! -f "${src_dir}/go.mod" ]]; then
        printf 'Error: Missing go.mod in %s.\n' "${src_dir}" >&2
        return 1
    fi

    local go_ver
    if ! go_ver="$(extract_go_min_ver "${src_dir}/go.mod")"; then
        echo "Error: Failed to parse go version from go.mod." >&2
        return 1
    fi
    if [[ -z "${go_ver}" || ! "${go_ver}" =~ ^[0-9]+(\.[0-9]+)+$ ]]; then
        printf 'Error: Invalid or missing go directive in go.mod: %q\n' \
            "${go_ver}" >&2
        return 1
    fi

    echo "Setting BDEPEND=\">=dev-lang/go-${go_ver}\""
    local bdep_re='^BDEPEND=">=dev-lang/go-[^"]*"'
    local bdep_val="BDEPEND=\">=dev-lang/go-${go_ver}\""
    sed \
        --expression="s|${bdep_re}|${bdep_val}|" \
        --in-place "${staged_ebuild}"
    if ! grep --fixed-strings --quiet "BDEPEND=\">=dev-lang/go-${go_ver}\"" \
        "${staged_ebuild}"; then
        printf 'Error: Failed to update BDEPEND in %s.\n' \
            "$(basename "${staged_ebuild}")" >&2
        return 1
    fi

    echo "Downloading Go modules and creating ${deps_dist}..."
    local cache_root="${tmp_dir}/cache"
    mkdir --parents "${cache_root}"
    build_deps_tarball "${src_dir}" "${deps_path}" "${cache_root}"
    local deps_entry
    deps_entry="$(local_dist_manifest_entry "${deps_path}" "${deps_dist}")"

    printf '%s\n%s\n' "${src_entry}" "${deps_entry}" |
        LC_ALL=C sort > "${staged_manifest}"

    if [[ -n "${RELEASE_ASSETS_DIR:-}" ]]; then
        mkdir --parents "${RELEASE_ASSETS_DIR}"
        cp "${deps_path}" "${RELEASE_ASSETS_DIR}/${deps_dist}"
        printf 'tag=deps/%s-%s\nasset=%s\n' \
            "${pn}" "${target_ver}" "${deps_dist}" \
            > "${RELEASE_ASSETS_DIR}/release.env"
        echo "Staged release asset ${deps_dist} in ${RELEASE_ASSETS_DIR}."
    else
        printf 'Note: RELEASE_ASSETS_DIR unset; %s was not saved.\n' \
            "${deps_dist}"
        printf 'Set RELEASE_ASSETS_DIR to stage it for tag deps/%s-%s.\n' \
            "${pn}" "${target_ver}"
    fi

    commit_staged_ebuild "${overlay_dir}" "${pn}" \
        "${staged_ebuild}" "${target_ebuild}" "${template_ebuild}" \
        "${staged_manifest}"

    echo "Updated ${pn} ebuild and Manifest to ${target_ver}."
}

if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    main "${@}"
fi
