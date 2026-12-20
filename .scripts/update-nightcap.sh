#!/usr/bin/env bash
# Update Nightcap ebuild from upstream GitHub release tags.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

# shellcheck source=.scripts/lib-net.sh
source "${SCRIPT_DIR}/lib-net.sh"
# shellcheck source=.scripts/ebuild-common.sh
source "${SCRIPT_DIR}/ebuild-common.sh"
# shellcheck source=.scripts/lib-pr-branch.sh
source "${SCRIPT_DIR}/lib-pr-branch.sh"

OVERLAY_DIR="${REPO_ROOT}/games-util/nightcap"
UPSTREAM_REPO="https://github.com/CoderDayton/nightcap"

usage() {
    cat << 'EOF'
Usage: update-nightcap.sh [options] [tag_or_version]

Update the Nightcap ebuild from upstream GitHub release tags.

Options:
  --help, -h  Show this help message

Arguments:
  tag_or_version  Upstream tag or version (default: latest v* tag)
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

if ! template_ebuild="$(select_latest_ebuild "${OVERLAY_DIR}" \
    "nightcap")"; then
    echo "Error: No template ebuild found in ${OVERLAY_DIR}" >&2
    exit 1
fi
existing_ebuilds=("${OVERLAY_DIR}"/nightcap-*.ebuild)

TARGET_EBUILD="${OVERLAY_DIR}/nightcap-${TARGET_VER}.ebuild"
if ebuild_is_up_to_date "${OVERLAY_DIR}" "nightcap" "${TARGET_VER}"; then
    echo "Nightcap is up to date (${TARGET_VER})."
    exit 0
fi
if [[ -n "${PR_BRANCH:-}" ]] && pr_branch_has_ebuild_version \
    "${REPO_ROOT}" "${PR_BRANCH}" "games-util/nightcap" \
    "nightcap" "${TARGET_VER}"; then
    printf 'Nightcap is already up to date on origin/%s (%s).\n' \
        "${PR_BRANCH#origin/}" "${TARGET_VER}"
    exit 0
fi

COMMIT_SHA="$(resolve_tag_commit "${UPSTREAM_REPO}" "${FULL_TAG}")"
echo "Resolved ${FULL_TAG} -> ${COMMIT_SHA}"

echo "Creating ${TARGET_EBUILD} from ${template_ebuild}..."
cp "${template_ebuild}" "${TARGET_EBUILD}"
pin_egit_commit "${TARGET_EBUILD}" "${COMMIT_SHA}"

for old_ebuild in "${existing_ebuilds[@]}"; do
    echo "Removing old ebuild: $(basename "${old_ebuild}")"
    rm --force "${old_ebuild}"
done

echo "Updated Nightcap ebuild to ${TARGET_VER} (${COMMIT_SHA})."
