#!/usr/bin/env bash
# Update Vaultwarden Web ebuild and Manifest in Gentoo overlay.

_UPDATE_VAULTWARDEN_WEB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
_UPDATE_VAULTWARDEN_WEB_REPO_ROOT="$(
    cd "${_UPDATE_VAULTWARDEN_WEB_DIR}/.." && pwd
)"
_UPDATE_VAULTWARDEN_WEB_TMP_DIR=""

if ! declare -F net_curl >/dev/null 2>&1 ||
    ! declare -F net_git_ls_remote >/dev/null 2>&1; then
    # shellcheck source=.scripts/lib-net.sh
    source "${_UPDATE_VAULTWARDEN_WEB_DIR}/lib-net.sh"
fi
if ! declare -F parse_updater_args >/dev/null 2>&1 ||
    ! declare -F validate_updater_version >/dev/null 2>&1 ||
    ! declare -F commit_staged_ebuild >/dev/null 2>&1; then
    # shellcheck source=.scripts/ebuild-common.sh
    source "${_UPDATE_VAULTWARDEN_WEB_DIR}/ebuild-common.sh"
fi
if ! declare -F pr_branch_has_ebuild_version >/dev/null 2>&1; then
    # shellcheck source=.scripts/lib-pr-branch.sh
    source "${_UPDATE_VAULTWARDEN_WEB_DIR}/lib-pr-branch.sh"
fi

_cleanup_update_vaultwarden_web_tmp() {
    if [[ -n "${_UPDATE_VAULTWARDEN_WEB_TMP_DIR:-}" ]]; then
        rm --force --recursive "${_UPDATE_VAULTWARDEN_WEB_TMP_DIR}"
    fi
}

usage() {
    cat << 'EOF'
Usage: update-vaultwarden-web.sh [options] [tag_or_version]

Update the Vaultwarden Web ebuild and Manifest in the overlay.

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

main() {
    set -euo pipefail
    shopt -s nullglob

    local repo_root="${_UPDATE_VAULTWARDEN_WEB_REPO_ROOT}"
    local overlay_dir="${repo_root}/www-apps/vaultwarden-web"
    local upstream_repo="https://github.com/dani-garcia/bw_web_builds"

    parse_updater_args usage "${@}"

    local target_tag="${UPDATER_ARGS[0]:-}"
    if [[ -z "${target_tag}" ]]; then
        echo "Checking upstream for latest Vaultwarden Web tag..."
        target_tag="$(latest_git_tag "${upstream_repo}" '^v[0-9]+(\.[0-9]+)+$')"
    fi

    local target_ver="${target_tag#v}"
    validate_updater_version "${target_ver}" "v2026.11.5" || return 1

    echo "Target tag: v${target_ver} (version ${target_ver})"

    local template_ebuild
    template_ebuild="$(find_template_ebuild "${overlay_dir}" \
        "vaultwarden-web")" || return 1

    local target_ebuild="${overlay_dir}/vaultwarden-web-${target_ver}.ebuild"
    if package_is_up_to_date "${repo_root}" "www-apps/vaultwarden-web" \
        "vaultwarden-web" "${target_ver}" "Vaultwarden Web"; then
        return 0
    fi

    _UPDATE_VAULTWARDEN_WEB_TMP_DIR="$(mktemp --directory)"
    trap _cleanup_update_vaultwarden_web_tmp EXIT
    local tmp_dir="${_UPDATE_VAULTWARDEN_WEB_TMP_DIR}"

    local staged_ebuild="${tmp_dir}/vaultwarden-web-${target_ver}.ebuild"
    local staged_manifest="${tmp_dir}/Manifest"
    cp "${template_ebuild}" "${staged_ebuild}"

    local tar_name="vaultwarden-web-${target_ver}.tar.gz"
    local tar_url="${upstream_repo}/releases/download/v${target_ver}"
    tar_url+="/bw_web_v${target_ver}.tar.gz"
    local tar_path="${tmp_dir}/${tar_name}"

    echo "Downloading ${tar_name} to compute checksums..."
    dist_manifest_entry "${tar_url}" "${tar_path}" "${tar_name}" \
        > "${staged_manifest}"

    commit_staged_ebuild "${overlay_dir}" "vaultwarden-web" \
        "${staged_ebuild}" "${target_ebuild}" "${template_ebuild}" \
        "${staged_manifest}"

    echo "Updated Vaultwarden Web ebuild and Manifest to ${target_ver}."
}

if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    main "${@}"
fi
