#!/usr/bin/env bash
# Update Nightcap ebuild from upstream GitHub release tags.

_UPDATE_NIGHTCAP_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
_UPDATE_NIGHTCAP_REPO_ROOT="$(cd "${_UPDATE_NIGHTCAP_DIR}/.." && pwd)"

# shellcheck source=.scripts/ebuild-common.sh
source "${_UPDATE_NIGHTCAP_DIR}/ebuild-common.sh"

usage() {
    cat << 'EOF'
Usage: update-nightcap.sh [options] [tag_or_version]

Update the Nightcap ebuild from upstream GitHub release tags.

Options:
  --help, -h  Show this help message

Arguments:
  tag_or_version  Upstream tag or version (default: latest v* tag)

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

    local repo_root="${_UPDATE_NIGHTCAP_REPO_ROOT}"
    local overlay_dir="${repo_root}/games-util/nightcap"
    local upstream_repo="https://github.com/CoderDayton/nightcap"

    parse_updater_args usage "${@}"

    local target_tag="${UPDATER_ARGS[0]:-}"
    if [[ -z "${target_tag}" ]]; then
        echo "Checking upstream for latest Nightcap tag..."
        target_tag="$(latest_git_tag "${upstream_repo}" '^v[0-9]+(\.[0-9]+)+$')"
    fi

    local target_ver="${target_tag#v}"
    validate_updater_version "${target_ver}" "v1.2.3" "N.N or vN.N" ||
        return 1

    local full_tag="v${target_ver}"
    echo "Target tag: ${full_tag} (version ${target_ver})"

    local template_ebuild
    template_ebuild="$(find_template_ebuild "${overlay_dir}" "nightcap")" ||
        return 1

    local target_ebuild="${overlay_dir}/nightcap-${target_ver}.ebuild"
    if package_is_up_to_date "${repo_root}" "games-util/nightcap" \
        "nightcap" "${target_ver}" "Nightcap"; then
        return 0
    fi

    local commit_sha
    commit_sha="$(resolve_tag_commit "${upstream_repo}" "${full_tag}")"
    echo "Resolved ${full_tag} -> ${commit_sha}"

    create_updater_tmp_dir
    local tmp_dir="${UPDATER_TMP_DIR}"

    local staged_ebuild="${tmp_dir}/nightcap-${target_ver}.ebuild"
    cp "${template_ebuild}" "${staged_ebuild}"
    pin_egit_commit "${staged_ebuild}" "${commit_sha}"

    commit_staged_ebuild "${overlay_dir}" "nightcap" \
        "${staged_ebuild}" "${target_ebuild}" "${template_ebuild}"

    echo "Updated Nightcap ebuild to ${target_ver} (${commit_sha})."
}

if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    main "${@}"
fi
