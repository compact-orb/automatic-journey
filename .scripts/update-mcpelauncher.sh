#!/usr/bin/env bash
# Update Minecraft Bedrock Launcher ebuilds from upstream qt6 tags.

set -euo pipefail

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
EOF
}

while (( ${#} > 0 )); do
    case "${1}" in
        -h|--help)
            usage
            exit 0
            ;;
        --)
            shift
            break
            ;;
        -*)
            echo "Error: Unknown option: ${1}" >&2
            usage >&2
            exit 1
            ;;
        *)
            break
            ;;
    esac
done

TARGET_PKG="${1:-all}"
TARGET_TAG="${2:-}"

update_pkg() {
    local pkg_name="$1"
    local upstream_repo="$2"
    local overlay_dir="${REPO_ROOT}/games-util/${pkg_name}"
    local tag="${TARGET_TAG}"

    if [[ -z "${tag}" ]]; then
        echo "Checking upstream for latest ${pkg_name} qt6 tag..."
        tag="$(net_git_ls_remote --refs --tags "${upstream_repo}.git" |
            awk -F'refs/tags/' '
                $2 ~ /^v[0-9]+(\.[0-9]+)+-qt6$/ { print $2 }
            ' |
            sort --version-sort |
            tail --lines=1)"
    fi

    local ver="${tag#v}"
    ver="${ver%-qt6}"

    if [[ -z "${ver}" ]]; then
        echo "Error: Could not determine version for ${pkg_name}." >&2
        exit 1
    fi

    if [[ ! "${ver}" =~ ^[0-9]+(\.[0-9]+)+$ ]]; then
        echo "Error: Invalid version format for ${pkg_name}: ${ver}" >&2
        exit 1
    fi

    local full_tag="v${ver}-qt6"
    echo "${pkg_name}: target tag ${full_tag} (version ${ver})"

    local template_ebuild
    if ! template_ebuild="$(select_latest_ebuild "${overlay_dir}" \
        "${pkg_name}")"; then
        echo "Error: No template ebuild found in ${overlay_dir}" >&2
        exit 1
    fi
    local existing_ebuilds=("${overlay_dir}/${pkg_name}"-*.ebuild)

    local target_ebuild="${overlay_dir}/${pkg_name}-${ver}.ebuild"
    if ebuild_is_up_to_date "${overlay_dir}" "${pkg_name}" "${ver}"; then
        echo "${pkg_name} is up to date (${ver})."
        return 0
    fi
    if [[ -n "${PR_BRANCH:-}" ]] && pr_branch_has_ebuild_version \
        "${REPO_ROOT}" "${PR_BRANCH}" "games-util/${pkg_name}" \
        "${pkg_name}" "${ver}"; then
        printf '%s is already up to date on origin/%s (%s).\n' \
            "${pkg_name}" "${PR_BRANCH#origin/}" "${ver}"
        return 0
    fi

    local commit_sha
    commit_sha="$(resolve_tag_commit "${upstream_repo}" "${full_tag}")"
    echo "${pkg_name}: resolved ${full_tag} -> ${commit_sha}"

    echo "Creating ${target_ebuild} from ${template_ebuild}..."
    cp "${template_ebuild}" "${target_ebuild}"
    pin_egit_commit "${target_ebuild}" "${commit_sha}"

    local old_ebuild
    for old_ebuild in "${existing_ebuilds[@]}"; do
        echo "Removing old ebuild: $(basename "${old_ebuild}")"
        rm --force "${old_ebuild}"
    done

    echo "Updated ${pkg_name} ebuild to ${ver} (${commit_sha})."
}

case "${TARGET_PKG}" in
    all)
        update_pkg "mcpelauncher" \
            "https://github.com/minecraft-linux/mcpelauncher-manifest"
        update_pkg "mcpelauncher-ui-qt" \
            "https://github.com/minecraft-linux/mcpelauncher-ui-manifest"
        ;;
    mcpelauncher)
        update_pkg "mcpelauncher" \
            "https://github.com/minecraft-linux/mcpelauncher-manifest"
        ;;
    mcpelauncher-ui-qt)
        update_pkg "mcpelauncher-ui-qt" \
            "https://github.com/minecraft-linux/mcpelauncher-ui-manifest"
        ;;
    *)
        echo "Usage: $0 [all|mcpelauncher|mcpelauncher-ui-qt] [tag]" >&2
        exit 1
        ;;
esac
