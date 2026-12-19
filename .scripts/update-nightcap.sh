#!/usr/bin/env bash
# Update Nightcap ebuild from upstream GitHub release tags.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

# shellcheck source=.scripts/lib-net.sh
source "${SCRIPT_DIR}/lib-net.sh"

OVERLAY_DIR="${REPO_ROOT}/games-util/nightcap"
UPSTREAM_REPO="https://github.com/CoderDayton/nightcap"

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

TARGET_TAG="${1:-}"

if [[ -z "${TARGET_TAG}" ]]; then
    echo "Checking upstream for latest Nightcap tag..."
    TARGET_TAG="$(net_git_ls_remote --refs --tags "${UPSTREAM_REPO}.git" |
        awk -F'refs/tags/' '
            $2 ~ /^v[0-9]+(\.[0-9]+)+$/ { print $2 }
        ' |
        sort --version-sort |
        tail --lines=1)"
fi

TARGET_VER="${TARGET_TAG#v}"

if [[ -z "${TARGET_VER}" ]]; then
    echo "Error: Could not determine version." >&2
    exit 1
fi

if [[ ! "${TARGET_VER}" =~ ^[0-9]+(\.[0-9]+)+$ ]]; then
    echo "Error: Invalid version format: ${TARGET_VER}" >&2
    exit 1
fi

FULL_TAG="v${TARGET_VER}"
echo "Target tag: ${FULL_TAG} (version ${TARGET_VER})"

existing_ebuilds=("${OVERLAY_DIR}"/nightcap-*.ebuild)
if [[ ! -e "${existing_ebuilds[0]}" ]]; then
    echo "Error: No template ebuild found in ${OVERLAY_DIR}" >&2
    exit 1
fi

target_prefix="${OVERLAY_DIR}/nightcap-${TARGET_VER}"
TARGET_EBUILD="${target_prefix}.ebuild"
for ebuild in "${existing_ebuilds[@]}"; do
    if [[ "${ebuild}" == "${TARGET_EBUILD}" ||
        "${ebuild}" == "${target_prefix}"-r*.ebuild ]]; then
        echo "Nightcap is up to date (${TARGET_VER})."
        exit 0
    fi
done

COMMIT_SHA="$(resolve_tag_commit "${UPSTREAM_REPO}" "${FULL_TAG}")"
echo "Resolved ${FULL_TAG} -> ${COMMIT_SHA}"

template_ebuild="${existing_ebuilds[0]}"
echo "Creating ${TARGET_EBUILD} from ${template_ebuild}..."
cp "${template_ebuild}" "${TARGET_EBUILD}"

sed --expression="s/^EGIT_COMMIT=\".*\"/EGIT_COMMIT=\"${COMMIT_SHA}\"/" \
    --in-place "${TARGET_EBUILD}"
if ! grep --fixed-strings --quiet "EGIT_COMMIT=\"${COMMIT_SHA}\"" \
    "${TARGET_EBUILD}"; then
    echo "Error: Failed to pin EGIT_COMMIT in ${TARGET_EBUILD}." >&2
    rm --force "${TARGET_EBUILD}"
    exit 1
fi

for old_ebuild in "${existing_ebuilds[@]}"; do
    echo "Removing old ebuild: $(basename "${old_ebuild}")"
    rm --force "${old_ebuild}"
done

echo "Updated Nightcap ebuild to ${TARGET_VER} (${COMMIT_SHA})."
