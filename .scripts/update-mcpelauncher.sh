#!/usr/bin/env bash
# Update Minecraft Bedrock Launcher ebuilds from upstream qt6 tags.

set -euo pipefail

shopt -s nullglob

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

# shellcheck source=.scripts/lib-net.sh
source "${SCRIPT_DIR}/lib-net.sh"
# shellcheck source=.scripts/ebuild-common.sh
source "${SCRIPT_DIR}/ebuild-common.sh"
# shellcheck source=.scripts/lib-pr-branch.sh
source "${SCRIPT_DIR}/lib-pr-branch.sh"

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

parse_updater_args usage "${@}"

TARGET_PKG="${UPDATER_ARGS[0]:-all}"
TARGET_TAG="${UPDATER_ARGS[1]:-}"

tmp_dir="$(mktemp --directory)"
trap 'rm --force --recursive "${tmp_dir}"' EXIT

STAGED_PKGS=()
STAGED_VERS=()
STAGED_SHAS=()
STAGED_TPLS=()
STAGED_FILES=()

stage_pkg() {
    local pkg_name="${1}"
    local upstream_repo="${2}"
    local overlay_dir="${REPO_ROOT}/games-util/${pkg_name}"
    local tag="${TARGET_TAG}"

    if [[ -z "${tag}" ]]; then
        echo "Checking upstream for latest ${pkg_name} qt6 tag..."
        tag="$(latest_git_tag "${upstream_repo}" '^v[0-9]+(\.[0-9]+)+-qt6$')"
    fi

    local ver="${tag#v}"
    ver="${ver%-qt6}"

    if [[ -z "${ver}" ]]; then
        printf 'Error: Could not determine version for %s. ' \
            "${pkg_name}" >&2
        printf 'Pass an explicit tag or version (e.g. v1.2.3-qt6).\n' >&2
        exit 1
    fi

    if [[ ! "${ver}" =~ ^[0-9]+(\.[0-9]+)+$ ]]; then
        printf 'Error: Invalid version format for %s: %s ' \
            "${pkg_name}" "${ver}" >&2
        printf '(expected N.N or vN.N-qt6; ' >&2
        printf 'pass an explicit tag or version).\n' >&2
        exit 1
    fi

    local full_tag="v${ver}-qt6"
    echo "${pkg_name}: target tag ${full_tag} (version ${ver})"

    local template_ebuild
    template_ebuild="$(find_template_ebuild "${overlay_dir}" "${pkg_name}")" ||
        exit 1

    if package_is_up_to_date "${REPO_ROOT}" "games-util/${pkg_name}" \
        "${pkg_name}" "${ver}" "${pkg_name}"; then
        return 0
    fi

    local commit_sha
    commit_sha="$(resolve_tag_commit "${upstream_repo}" "${full_tag}")"
    echo "${pkg_name}: resolved ${full_tag} -> ${commit_sha}"

    local pkg_stage_dir="${tmp_dir}/${pkg_name}"
    local staged_ebuild="${pkg_stage_dir}/${pkg_name}-${ver}.ebuild"
    mkdir --parents "${pkg_stage_dir}"
    cp "${template_ebuild}" "${staged_ebuild}"
    pin_egit_commit "${staged_ebuild}" "${commit_sha}"

    STAGED_PKGS+=("${pkg_name}")
    STAGED_VERS+=("${ver}")
    STAGED_SHAS+=("${commit_sha}")
    STAGED_TPLS+=("${template_ebuild}")
    STAGED_FILES+=("${staged_ebuild}")
}

commit_staged_pkgs() {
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
        overlay_dir="${REPO_ROOT}/games-util/${pkg_name}"
        target_ebuild="${overlay_dir}/${pkg_name}-${ver}.ebuild"

        commit_staged_ebuild "${overlay_dir}" "${pkg_name}" \
            "${staged_ebuild}" "${target_ebuild}" "${template_ebuild}"
        echo "Updated ${pkg_name} ebuild to ${ver} (${commit_sha})."
    done
}

case "${TARGET_PKG}" in
    all)
        stage_pkg "mcpelauncher" \
            "https://github.com/minecraft-linux/mcpelauncher-manifest"
        stage_pkg "mcpelauncher-ui-qt" \
            "https://github.com/minecraft-linux/mcpelauncher-ui-manifest"
        commit_staged_pkgs
        ;;
    mcpelauncher)
        stage_pkg "mcpelauncher" \
            "https://github.com/minecraft-linux/mcpelauncher-manifest"
        commit_staged_pkgs
        ;;
    mcpelauncher-ui-qt)
        stage_pkg "mcpelauncher-ui-qt" \
            "https://github.com/minecraft-linux/mcpelauncher-ui-manifest"
        commit_staged_pkgs
        ;;
    *)
        printf 'Error: Invalid target %s ' "${TARGET_PKG}" >&2
        printf '(expected all, mcpelauncher, or mcpelauncher-ui-qt).\n' >&2
        usage >&2
        exit 1
        ;;
esac
