#!/usr/bin/env bash
# Update Vaultwarden Web ebuild and Manifest in Gentoo overlay.

set -euo pipefail

shopt -s nullglob

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
OVERLAY_DIR="${REPO_ROOT}/www-apps/vaultwarden-web"
UPSTREAM_REPO="https://github.com/dani-garcia/bw_web_builds"

# shellcheck source=.scripts/lib-net.sh
source "${SCRIPT_DIR}/lib-net.sh"
# shellcheck source=.scripts/ebuild-common.sh
source "${SCRIPT_DIR}/ebuild-common.sh"
# shellcheck source=.scripts/lib-pr-branch.sh
source "${SCRIPT_DIR}/lib-pr-branch.sh"

usage() {
    cat << 'EOF'
Usage: update-vaultwarden-web.sh [options] [tag_or_version]

Update the Vaultwarden Web ebuild and Manifest in the overlay.

Options:
  --help, -h  Show this help message

Arguments:
  tag_or_version  Upstream tag or version (leading 'v' stripped; default:
                  latest v* tag)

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
    echo "Checking upstream for latest Vaultwarden Web tag..."
    TARGET_TAG="$(latest_git_tag "${UPSTREAM_REPO}" '^v[0-9]+(\.[0-9]+)+$')"
fi

TARGET_VER="${TARGET_TAG#v}"

if [[ -z "${TARGET_VER}" ]]; then
    printf 'Error: Could not determine version. ' >&2
    printf 'Pass an explicit tag or version (e.g. v2026.11.5).\n' >&2
    exit 1
fi

if [[ ! "${TARGET_VER}" =~ ^[0-9]+(\.[0-9]+)+$ ]]; then
    printf 'Error: Invalid version format: %s ' "${TARGET_VER}" >&2
    printf '(expected N.N[.N...] or vN.N[.N...]; ' >&2
    printf 'pass an explicit tag or version).\n' >&2
    exit 1
fi

echo "Target tag: v${TARGET_VER} (version ${TARGET_VER})"

template_ebuild="$(find_template_ebuild "${OVERLAY_DIR}" \
    "vaultwarden-web")" || exit 1

TARGET_EBUILD="${OVERLAY_DIR}/vaultwarden-web-${TARGET_VER}.ebuild"
if package_is_up_to_date "${REPO_ROOT}" "www-apps/vaultwarden-web" \
    "vaultwarden-web" "${TARGET_VER}" "Vaultwarden Web"; then
    exit 0
fi

tmp_dir="$(mktemp --directory)"
trap 'rm --force --recursive "${tmp_dir}"' EXIT

staged_ebuild="${tmp_dir}/vaultwarden-web-${TARGET_VER}.ebuild"
staged_manifest="${tmp_dir}/Manifest"
cp "${template_ebuild}" "${staged_ebuild}"

tar_name="vaultwarden-web-${TARGET_VER}.tar.gz"
tar_url="${UPSTREAM_REPO}/releases/download/v${TARGET_VER}"
tar_url+="/bw_web_v${TARGET_VER}.tar.gz"
tar_path="${tmp_dir}/${tar_name}"

echo "Downloading ${tar_name} to compute checksums..."
dist_manifest_entry "${tar_url}" "${tar_path}" "${tar_name}" \
    > "${staged_manifest}"

commit_staged_ebuild "${OVERLAY_DIR}" "vaultwarden-web" \
    "${staged_ebuild}" "${TARGET_EBUILD}" "${template_ebuild}" \
    "${staged_manifest}"

echo "Updated Vaultwarden Web ebuild and Manifest to ${TARGET_VER}."
