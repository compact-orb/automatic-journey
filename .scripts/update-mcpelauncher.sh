#!/usr/bin/env bash
# Update Minecraft Bedrock Launcher ebuilds from upstream qt6 tags.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

# shellcheck source=.scripts/lib-net.sh
source "${SCRIPT_DIR}/lib-net.sh"

TARGET_PKG="${1:-all}"
TARGET_TAG="${2:-}"

resolve_tag_commit() {
    local upstream_repo="${1}"
    local tag="${2}"
    local sha

    sha="$(net_git_ls_remote --tags "${upstream_repo}.git" \
        "refs/tags/${tag}" "refs/tags/${tag}^{}" |
        awk -v ref="refs/tags/${tag}" '
            $2 == ref "^{}" { peeled = $1 }
            $2 == ref { direct = $1 }
            END { print (peeled != "" ? peeled : direct) }
        ')"

    if [[ ! "${sha}" =~ ^[0-9a-f]{40}$ ]]; then
        echo "Error: Could not resolve ${tag} to a commit SHA." >&2
        exit 1
    fi

    printf '%s\n' "${sha}"
}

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

    local existing_ebuilds=("${overlay_dir}/${pkg_name}"-*.ebuild)
    if [[ ! -e "${existing_ebuilds[0]}" ]]; then
        echo "Error: No template ebuild found in ${overlay_dir}" >&2
        exit 1
    fi

    local target_prefix="${overlay_dir}/${pkg_name}-${ver}"
    local target_ebuild="${target_prefix}.ebuild"
    local ebuild
    for ebuild in "${existing_ebuilds[@]}"; do
        if [[ "${ebuild}" == "${target_ebuild}" ||
            "${ebuild}" == "${target_prefix}"-r*.ebuild ]]; then
            echo "${pkg_name} is up to date (${ver})."
            return 0
        fi
    done

    local commit_sha
    commit_sha="$(resolve_tag_commit "${upstream_repo}" "${full_tag}")"
    echo "${pkg_name}: resolved ${full_tag} -> ${commit_sha}"

    local template_ebuild="${existing_ebuilds[0]}"
    echo "Creating ${target_ebuild} from ${template_ebuild}..."
    cp "${template_ebuild}" "${target_ebuild}"

    sed --expression="s/^EGIT_COMMIT=\".*\"/EGIT_COMMIT=\"${commit_sha}\"/" \
        --in-place "${target_ebuild}"
    if ! grep --fixed-strings --quiet "EGIT_COMMIT=\"${commit_sha}\"" \
        "${target_ebuild}"; then
        echo "Error: Failed to pin EGIT_COMMIT in ${target_ebuild}." >&2
        rm --force "${target_ebuild}"
        exit 1
    fi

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
