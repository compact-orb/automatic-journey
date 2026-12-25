#!/usr/bin/env bash
# Update Windscribe ebuild in Gentoo overlay.

_UPDATE_WINDSCRIBE_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
_UPDATE_WINDSCRIBE_REPO_ROOT="$(cd "${_UPDATE_WINDSCRIBE_DIR}/.." && pwd)"
_UPDATE_WINDSCRIBE_TMP_DIR=""

if ! declare -F net_curl >/dev/null 2>&1 ||
    ! declare -F net_git_ls_remote >/dev/null 2>&1; then
    # shellcheck source=.scripts/lib-net.sh
    source "${_UPDATE_WINDSCRIBE_DIR}/lib-net.sh"
fi
if ! declare -F parse_updater_args >/dev/null 2>&1 ||
    ! declare -F validate_updater_version >/dev/null 2>&1 ||
    ! declare -F commit_staged_ebuild >/dev/null 2>&1; then
    # shellcheck source=.scripts/ebuild-common.sh
    source "${_UPDATE_WINDSCRIBE_DIR}/ebuild-common.sh"
fi
if ! declare -F pr_branch_has_ebuild_version >/dev/null 2>&1; then
    # shellcheck source=.scripts/lib-pr-branch.sh
    source "${_UPDATE_WINDSCRIBE_DIR}/lib-pr-branch.sh"
fi

_cleanup_update_windscribe_tmp() {
    if [[ -n "${_UPDATE_WINDSCRIBE_TMP_DIR:-}" ]]; then
        rm --force --recursive "${_UPDATE_WINDSCRIBE_TMP_DIR}"
    fi
}

usage() {
    cat << 'EOF'
Usage: update-windscribe.sh [options] [version]

Update the Windscribe ebuild and Manifest in the overlay.

Options:
  --help, -h  Show this help message

Arguments:
  version  Target release version or v-tag (default: latest GitHub release)

Environment:
  GH_TOKEN           GitHub token for Releases API, Git fetch, and gh CLI auth
  GITHUB_REPOSITORY  Target owner/repo for PR checks (fallback: gh repo view)
  GITHUB_SERVER_URL  GitHub server base URL (default: https://github.com)
  NET_MAX_TIME       Max curl timeout in seconds (default: 30 API, 120 dist)
  PR_BRANCH          Open PR branch to check for already-updated ebuilds
EOF
}

main() {
    set -euo pipefail
    shopt -s nullglob

    local repo_root="${_UPDATE_WINDSCRIBE_REPO_ROOT}"
    local overlay_dir="${repo_root}/net-vpn/windscribe-bin"

    parse_updater_args usage "${@}"

    local target_ver="${UPDATER_ARGS[0]:-}"
    if [[ -z "${target_ver}" ]]; then
        echo "Checking upstream for latest Windscribe release..."
        local api_base="https://api.github.com/repos/Windscribe/Desktop-App"
        local api_url="${api_base}/releases/latest"
        local -a curl_args=(
            --header "Accept: application/vnd.github+json"
        )
        if [[ -n "${GH_TOKEN:-}" ]]; then
            curl_args+=(--header "Authorization: Bearer ${GH_TOKEN}")
        fi
        local release_json
        release_json="$(NET_MAX_TIME="${NET_MAX_TIME:-30}" \
            net_curl "${curl_args[@]}" "${api_url}")"
        local py_tag='import json, sys; '
        py_tag+='print(json.load(sys.stdin).get("tag_name", ""))'
        target_ver="$(python3 -c "${py_tag}" <<< "${release_json}")"
    fi

    target_ver="${target_ver#v}"
    validate_updater_version "${target_ver}" "2.25.8" "N.N or vN.N" ||
        return 1

    echo "Target version: ${target_ver}"

    local template_ebuild
    template_ebuild="$(find_template_ebuild "${overlay_dir}" \
        "windscribe-bin")" || return 1

    local target_ebuild="${overlay_dir}/windscribe-bin-${target_ver}.ebuild"
    if package_is_up_to_date "${repo_root}" "net-vpn/windscribe-bin" \
        "windscribe-bin" "${target_ver}" "Windscribe"; then
        return 0
    fi

    _UPDATE_WINDSCRIBE_TMP_DIR="$(mktemp --directory)"
    trap _cleanup_update_windscribe_tmp EXIT
    local tmp_dir="${_UPDATE_WINDSCRIBE_TMP_DIR}"

    local staged_ebuild="${tmp_dir}/windscribe-bin-${target_ver}.ebuild"
    local staged_manifest="${tmp_dir}/Manifest"
    cp "${template_ebuild}" "${staged_ebuild}"
    : > "${staged_manifest}"

    local base_url="https://github.com/Windscribe/Desktop-App"
    base_url+="/releases/download"
    local -a arches=("amd64" "arm64")
    local arch deb_name deb_url deb_path
    for arch in "${arches[@]}"; do
        deb_name="windscribe_${target_ver}_${arch}.deb"
        deb_url="${base_url}/v${target_ver}/${deb_name}"
        deb_path="${tmp_dir}/${deb_name}"

        echo "Downloading ${deb_name} to compute checksums..."
        dist_manifest_entry "${deb_url}" "${deb_path}" "${deb_name}" \
            >> "${staged_manifest}"
    done

    sort --output="${staged_manifest}" --unique "${staged_manifest}"

    commit_staged_ebuild "${overlay_dir}" "windscribe-bin" \
        "${staged_ebuild}" "${target_ebuild}" "${template_ebuild}" \
        "${staged_manifest}"

    echo "Updated Windscribe ebuild and Manifest to ${target_ver}."
}

if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    main "${@}"
fi
