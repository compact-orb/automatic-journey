#!/usr/bin/env bash
# Update Minecraft Bedrock Launcher ebuilds from upstream qt6 tags.

_UPDATE_MCPELAUNCHER_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
_UPDATE_MCPELAUNCHER_REPO_ROOT="$(
    cd "${_UPDATE_MCPELAUNCHER_DIR}/.." && pwd
)"
_UPDATE_MCPELAUNCHER_TMP_DIR=""

if ! declare -F net_curl >/dev/null 2>&1 ||
    ! declare -F net_git_ls_remote >/dev/null 2>&1; then
    # shellcheck source=.scripts/lib-net.sh
    source "${_UPDATE_MCPELAUNCHER_DIR}/lib-net.sh"
fi
if ! declare -F parse_updater_args >/dev/null 2>&1 ||
    ! declare -F validate_updater_version >/dev/null 2>&1 ||
    ! declare -F commit_staged_ebuild >/dev/null 2>&1; then
    # shellcheck source=.scripts/ebuild-common.sh
    source "${_UPDATE_MCPELAUNCHER_DIR}/ebuild-common.sh"
fi
if ! declare -F pr_branch_has_ebuild_version >/dev/null 2>&1; then
    # shellcheck source=.scripts/lib-pr-branch.sh
    source "${_UPDATE_MCPELAUNCHER_DIR}/lib-pr-branch.sh"
fi

_cleanup_update_mcpelauncher_tmp() {
    if [[ -n "${_UPDATE_MCPELAUNCHER_TMP_DIR:-}" ]]; then
        rm --force --recursive "${_UPDATE_MCPELAUNCHER_TMP_DIR}"
    fi
}

usage() {
    cat << 'EOF'
Usage: update-mcpelauncher.sh [options] [target] [tag]

Update Minecraft Bedrock Launcher ebuilds from upstream qt6 tags.

Options:
  --help, -h  Show this help message

Arguments:
  target  all, mcpelauncher, or mcpelauncher-ui-qt (default: all)
  tag     Specific upstream qt6 tag (default: latest v*-qt6 tag)

Environment:
  GH_TOKEN           GitHub token for HTTPS Git fetch and gh CLI auth
  GITHUB_REPOSITORY  Target owner/repo for PR checks (fallback: gh repo view)
  GITHUB_SERVER_URL  GitHub server base URL (default: https://github.com)
  PR_BRANCH          Open PR branch to check for already-updated ebuilds
EOF
}

STAGED_PKGS=()
STAGED_VERS=()
STAGED_SHAS=()
STAGED_TPLS=()
STAGED_FILES=()

stage_pkg() {
    local pkg_name="${1}"
    local upstream_repo="${2}"
    local target_tag="${3:-}"
    local stage_root="${4:-${_UPDATE_MCPELAUNCHER_TMP_DIR:-}}"
    local repo_root="${5:-${_UPDATE_MCPELAUNCHER_REPO_ROOT}}"
    local overlay_dir="${repo_root}/games-util/${pkg_name}"
    local tag="${target_tag}"

    if [[ -z "${tag}" ]]; then
        echo "Checking upstream for latest ${pkg_name} qt6 tag..."
        tag="$(latest_git_tag "${upstream_repo}" '^v[0-9]+(\.[0-9]+)+-qt6$')" ||
            return 1
    fi

    local ver="${tag#v}"
    ver="${ver%-qt6}"

    validate_updater_version "${ver}" \
        "v1.2.3-qt6" "N.N or vN.N-qt6" "" "${pkg_name}" || return 1

    local full_tag="v${ver}-qt6"
    echo "${pkg_name}: target tag ${full_tag} (version ${ver})"

    local template_ebuild
    template_ebuild="$(find_template_ebuild "${overlay_dir}" "${pkg_name}")" ||
        return 1

    if package_is_up_to_date "${repo_root}" "games-util/${pkg_name}" \
        "${pkg_name}" "${ver}" "${pkg_name}"; then
        return 0
    fi

    if [[ -z "${stage_root}" ]]; then
        echo "Error: Staging directory is not set." >&2
        return 1
    fi

    local commit_sha
    commit_sha="$(resolve_tag_commit "${upstream_repo}" "${full_tag}")" ||
        return 1
    echo "${pkg_name}: resolved ${full_tag} -> ${commit_sha}"

    local pkg_stage_dir="${stage_root}/${pkg_name}"
    local staged_ebuild="${pkg_stage_dir}/${pkg_name}-${ver}.ebuild"
    mkdir --parents "${pkg_stage_dir}"
    cp "${template_ebuild}" "${staged_ebuild}"
    pin_egit_commit "${staged_ebuild}" "${commit_sha}" || return 1

    STAGED_PKGS+=("${pkg_name}")
    STAGED_VERS+=("${ver}")
    STAGED_SHAS+=("${commit_sha}")
    STAGED_TPLS+=("${template_ebuild}")
    STAGED_FILES+=("${staged_ebuild}")
}

commit_staged_pkgs() {
    local repo_root="${1:-${_UPDATE_MCPELAUNCHER_REPO_ROOT}}"
    local i
    local pkg_name
    local ver
    local commit_sha
    local template_ebuild
    local staged_ebuild
    local overlay_dir
    local target_ebuild

    for i in "${!STAGED_PKGS[@]}"; do
        pkg_name="${STAGED_PKGS[${i}]}"
        ver="${STAGED_VERS[${i}]}"
        commit_sha="${STAGED_SHAS[${i}]}"
        template_ebuild="${STAGED_TPLS[${i}]}"
        staged_ebuild="${STAGED_FILES[${i}]}"
        overlay_dir="${repo_root}/games-util/${pkg_name}"
        target_ebuild="${overlay_dir}/${pkg_name}-${ver}.ebuild"

        commit_staged_ebuild "${overlay_dir}" "${pkg_name}" \
            "${staged_ebuild}" "${target_ebuild}" "${template_ebuild}"
        echo "Updated ${pkg_name} ebuild to ${ver} (${commit_sha})."
    done
}

main() {
    set -euo pipefail
    shopt -s nullglob

    parse_updater_args usage "${@}"

    local target_pkg="${UPDATER_ARGS[0]:-all}"
    local target_tag="${UPDATER_ARGS[1]:-}"
    local repo_root="${_UPDATE_MCPELAUNCHER_REPO_ROOT}"

    case "${target_pkg}" in
        all|mcpelauncher|mcpelauncher-ui-qt)
            ;;
        *)
            printf 'Error: Invalid target %s ' "${target_pkg}" >&2
            printf '(expected all, mcpelauncher, or mcpelauncher-ui-qt).\n' >&2
            usage >&2
            return 1
            ;;
    esac

    _UPDATE_MCPELAUNCHER_TMP_DIR="$(mktemp --directory)"
    trap _cleanup_update_mcpelauncher_tmp EXIT
    local tmp_dir="${_UPDATE_MCPELAUNCHER_TMP_DIR}"

    STAGED_PKGS=()
    STAGED_VERS=()
    STAGED_SHAS=()
    STAGED_TPLS=()
    STAGED_FILES=()

    local base_url="https://github.com/minecraft-linux"
    case "${target_pkg}" in
        all)
            stage_pkg "mcpelauncher" "${base_url}/mcpelauncher-manifest" \
                "${target_tag}" "${tmp_dir}" "${repo_root}"
            stage_pkg "mcpelauncher-ui-qt" \
                "${base_url}/mcpelauncher-ui-manifest" \
                "${target_tag}" "${tmp_dir}" "${repo_root}"
            commit_staged_pkgs "${repo_root}"
            ;;
        mcpelauncher)
            stage_pkg "mcpelauncher" "${base_url}/mcpelauncher-manifest" \
                "${target_tag}" "${tmp_dir}" "${repo_root}"
            commit_staged_pkgs "${repo_root}"
            ;;
        mcpelauncher-ui-qt)
            stage_pkg "mcpelauncher-ui-qt" \
                "${base_url}/mcpelauncher-ui-manifest" \
                "${target_tag}" "${tmp_dir}" "${repo_root}"
            commit_staged_pkgs "${repo_root}"
            ;;
    esac
}

if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    main "${@}"
fi
