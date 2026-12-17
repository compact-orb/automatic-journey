#!/usr/bin/env bash
# Update Nightcap ebuild from upstream GitHub release tags.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
OVERLAY_DIR="${REPO_ROOT}/games-util/nightcap"
UPSTREAM_REPO="https://github.com/CoderDayton/nightcap"

TARGET_TAG="${1:-}"

if [[ -z "${TARGET_TAG}" ]]; then
    echo "Checking upstream for latest Nightcap tag..."
    TARGET_TAG="$(git ls-remote --refs --tags "${UPSTREAM_REPO}.git" |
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

echo "Target tag: v${TARGET_VER} (version ${TARGET_VER})"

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

template_ebuild="${existing_ebuilds[0]}"
echo "Creating ${TARGET_EBUILD} from ${template_ebuild}..."
cp "${template_ebuild}" "${TARGET_EBUILD}"

for old_ebuild in "${existing_ebuilds[@]}"; do
    echo "Removing old ebuild: $(basename "${old_ebuild}")"
    rm --force "${old_ebuild}"
done

echo "Updated Nightcap ebuild to ${TARGET_VER}."
