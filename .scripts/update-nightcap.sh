#!/usr/bin/env bash
# Update Nightcap ebuild from upstream GitHub release tags.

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

Environment:
  GH_TOKEN           GitHub token for HTTPS Git fetch and gh CLI auth
  GITHUB_REPOSITORY  Target owner/repo for PR checks (fallback: gh repo view)
  GITHUB_SERVER_URL  GitHub server base URL (default: https://github.com)
  PR_BRANCH          Open PR branch to check for already-updated ebuilds
EOF
}

parse_updater_args usage "${@}"

TARGET_TAG="${UPDATER_ARGS[0]:-}"

if [[ -z "${TARGET_TAG}" ]]; then
    echo "Checking upstream for latest Nightcap tag..."
    TARGET_TAG="$(latest_git_tag "${UPSTREAM_REPO}" '^v[0-9]+(\.[0-9]+)+$')"
fi

TARGET_VER="${TARGET_TAG#v}"

if [[ -z "${TARGET_VER}" ]]; then
    printf 'Error: Could not determine version. ' >&2
    printf 'Pass an explicit tag or version (e.g. v1.2.3).\n' >&2
    exit 1
fi

if [[ ! "${TARGET_VER}" =~ ^[0-9]+(\.[0-9]+)+$ ]]; then
    printf 'Error: Invalid version format: %s ' "${TARGET_VER}" >&2
    printf '(expected N.N or vN.N; ' >&2
    printf 'pass an explicit tag or version).\n' >&2
    exit 1
fi

FULL_TAG="v${TARGET_VER}"
echo "Target tag: ${FULL_TAG} (version ${TARGET_VER})"

template_ebuild="$(find_template_ebuild "${OVERLAY_DIR}" "nightcap")" || exit 1

TARGET_EBUILD="${OVERLAY_DIR}/nightcap-${TARGET_VER}.ebuild"
if package_is_up_to_date "${REPO_ROOT}" "games-util/nightcap" \
    "nightcap" "${TARGET_VER}" "Nightcap"; then
    exit 0
fi

COMMIT_SHA="$(resolve_tag_commit "${UPSTREAM_REPO}" "${FULL_TAG}")"
echo "Resolved ${FULL_TAG} -> ${COMMIT_SHA}"

tmp_dir="$(mktemp --directory)"
trap 'rm --force --recursive "${tmp_dir}"' EXIT

staged_ebuild="${tmp_dir}/nightcap-${TARGET_VER}.ebuild"
cp "${template_ebuild}" "${staged_ebuild}"
pin_egit_commit "${staged_ebuild}" "${COMMIT_SHA}"

commit_staged_ebuild "${OVERLAY_DIR}" "nightcap" \
    "${staged_ebuild}" "${TARGET_EBUILD}" "${template_ebuild}"

echo "Updated Nightcap ebuild to ${TARGET_VER} (${COMMIT_SHA})."
