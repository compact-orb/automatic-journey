#!/usr/bin/env bash
# Update AmneziaWG kernel module ebuild in Gentoo overlay.

set -euo pipefail

shopt -s nullglob

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
OVERLAY_DIR="${REPO_ROOT}/net-vpn/amneziawg-modules"
UPSTREAM_REPO="https://github.com/amnezia-vpn/amneziawg-linux-kernel-module"

# shellcheck source=.scripts/lib-net.sh
source "${SCRIPT_DIR}/lib-net.sh"
# shellcheck source=.scripts/ebuild-common.sh
source "${SCRIPT_DIR}/ebuild-common.sh"
# shellcheck source=.scripts/lib-pr-branch.sh
source "${SCRIPT_DIR}/lib-pr-branch.sh"

usage() {
    cat << 'EOF'
Usage: update-amneziawg-modules.sh [options] [tag_or_version]

Update the AmneziaWG kernel module ebuild and Manifest in the overlay.

Options:
  --help, -h  Show this help message

Arguments:
  tag_or_version  Upstream tag or Gentoo version (default: latest v* tag)

Environment:
  GH_TOKEN           GitHub token for HTTPS Git fetch and gh CLI auth
  GITHUB_REPOSITORY  Target owner/repo for PR checks (fallback: gh repo view)
  GITHUB_SERVER_URL  GitHub server base URL (default: https://github.com)
  PR_BRANCH          Open PR branch to check for already-updated ebuilds
EOF
}

parse_updater_args usage "${@}"

# 1. Determine target tag and Gentoo version
TARGET_TAG="${UPDATER_ARGS[0]:-}"

if [[ -z "${TARGET_TAG}" ]]; then
    echo "Checking upstream for latest AmneziaWG tag..."
    TARGET_TAG="$(latest_git_tag "${UPSTREAM_REPO}" \
        '^v[0-9]+(\.[0-9]+)+(-[0-9]+)?$')"
fi

TARGET_TAG="${TARGET_TAG#v}"
TARGET_TAG="${TARGET_TAG//_p/-}"
TARGET_VER="${TARGET_TAG//-/_p}"

if [[ -z "${TARGET_VER}" ]]; then
    printf 'Error: Could not determine version. ' >&2
    printf 'Pass an explicit tag or version ' >&2
    printf '(e.g. v1.0.0 or v1.0.0-1).\n' >&2
    exit 1
fi

if [[ ! "${TARGET_VER}" =~ ^[0-9]+(\.[0-9]+)+(_p[0-9]+)?$ ]]; then
    printf 'Error: Invalid version format: %s ' "${TARGET_VER}" >&2
    printf '(expected N.N, N.N_pN, or vN.N-N; ' >&2
    printf 'pass an explicit tag or version).\n' >&2
    exit 1
fi

echo "Target tag: v${TARGET_TAG} (version ${TARGET_VER})"

# 2. Check existing ebuilds and find template
template_ebuild="$(find_template_ebuild "${OVERLAY_DIR}" \
    "amneziawg-modules")" || exit 1

TARGET_EBUILD="${OVERLAY_DIR}/amneziawg-modules-${TARGET_VER}.ebuild"
if package_is_up_to_date "${REPO_ROOT}" "net-vpn/amneziawg-modules" \
    "amneziawg-modules" "${TARGET_VER}" "AmneziaWG modules"; then
    exit 0
fi

# 3. Stage ebuild, download source tarball, and build Manifest in tmp_dir
tmp_dir="$(mktemp --directory)"
trap 'rm --force --recursive "${tmp_dir}"' EXIT

staged_ebuild="${tmp_dir}/amneziawg-modules-${TARGET_VER}.ebuild"
staged_manifest="${tmp_dir}/Manifest"
cp "${template_ebuild}" "${staged_ebuild}"

tar_name="amneziawg-modules-${TARGET_VER}.tar.gz"
tar_url="${UPSTREAM_REPO}/archive/refs/tags/v${TARGET_TAG}.tar.gz"
tar_path="${tmp_dir}/${tar_name}"

echo "Downloading ${tar_name} to compute checksums..."
dist_manifest_entry "${tar_url}" "${tar_path}" "${tar_name}" \
    > "${staged_manifest}"

# 4. Commit staged ebuild and Manifest into overlay directory
commit_staged_ebuild "${OVERLAY_DIR}" "amneziawg-modules" \
    "${staged_ebuild}" "${TARGET_EBUILD}" "${template_ebuild}" \
    "${staged_manifest}"

echo "Updated AmneziaWG modules ebuild and Manifest to ${TARGET_VER}."
