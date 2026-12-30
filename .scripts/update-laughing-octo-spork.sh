#!/usr/bin/env bash
# Update net-misc/laughing-octo-spork ebuild and Manifest in Gentoo overlay.

_UPDATE_LOS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
_UPDATE_LOS_REPO_ROOT="$(cd "${_UPDATE_LOS_DIR}/.." && pwd)"

# shellcheck source=.scripts/ebuild-common.sh
source "${_UPDATE_LOS_DIR}/ebuild-common.sh"

usage() {
    cat << 'EOF'
Usage: update-laughing-octo-spork.sh [options] [tag_or_version]

Update the net-misc/laughing-octo-spork ebuild and Manifest in the overlay.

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

    local repo_root="${_UPDATE_LOS_REPO_ROOT}"
    local pkg="laughing-octo-spork"
    local overlay_dir="${repo_root}/net-misc/${pkg}"
    local upstream_repo="https://github.com/compact-orb/${pkg}"

    parse_updater_args usage "${@}"

    local target_tag="${UPDATER_ARGS[0]:-}"
    if [[ -z "${target_tag}" ]]; then
        echo "Checking upstream for latest laughing-octo-spork tag..."
        target_tag="$(latest_git_tag "${upstream_repo}" \
            '^v[0-9]+(\.[0-9]+)+$')"
    fi

    local target_ver="${target_tag#v}"
    validate_updater_version "${target_ver}" "v0.2.0" || return 1

    echo "Target tag: v${target_ver} (version ${target_ver})"

    local template_ebuild
    template_ebuild="$(find_template_ebuild "${overlay_dir}" \
        "laughing-octo-spork")" || return 1

    local target_ebuild="${overlay_dir}/${pkg}-${target_ver}.ebuild"
    if package_is_up_to_date "${repo_root}" "net-misc/laughing-octo-spork" \
        "laughing-octo-spork" "${target_ver}" "laughing-octo-spork"; then
        return 0
    fi

    create_updater_tmp_dir
    local tmp_dir="${UPDATER_TMP_DIR}"

    local staged_ebuild="${tmp_dir}/laughing-octo-spork-${target_ver}.ebuild"
    local staged_manifest="${tmp_dir}/Manifest"
    cp "${template_ebuild}" "${staged_ebuild}"

    local tar_name="laughing-octo-spork-${target_ver}.tar.gz"
    local tar_url="${upstream_repo}/archive/refs/tags/v${target_ver}.tar.gz"
    local tar_path="${tmp_dir}/${tar_name}"

    echo "Downloading ${tar_name} to compute checksums..."
    dist_manifest_entry "${tar_url}" "${tar_path}" "${tar_name}" \
        > "${staged_manifest}"

    commit_staged_ebuild "${overlay_dir}" "laughing-octo-spork" \
        "${staged_ebuild}" "${target_ebuild}" "${template_ebuild}" \
        "${staged_manifest}"

    echo "Updated laughing-octo-spork ebuild and Manifest to ${target_ver}."
}

if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    main "${@}"
fi
