#!/usr/bin/env bash
# Update AmneziaWG kernel module ebuild in Gentoo overlay.

set -euo pipefail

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

# 1. Determine target tag and Gentoo version
TARGET_TAG="${1:-}"

if [[ -z "${TARGET_TAG}" ]]; then
    echo "Checking upstream for latest AmneziaWG tag..."
    TARGET_TAG="$(net_git_ls_remote --refs --tags "${UPSTREAM_REPO}.git" |
        awk -F'refs/tags/' '
            $2 ~ /^v[0-9]+(\.[0-9]+)+(-[0-9]+)?$/ { print $2 }
        ' |
        sort --version-sort |
        tail --lines=1)"
fi

TARGET_TAG="${TARGET_TAG#v}"
TARGET_TAG="${TARGET_TAG//_p/-}"
TARGET_VER="${TARGET_TAG//-/_p}"

if [[ -z "${TARGET_VER}" ]]; then
    echo "Error: Could not determine version." >&2
    exit 1
fi

if [[ ! "${TARGET_VER}" =~ ^[0-9]+(\.[0-9]+)+(_p[0-9]+)?$ ]]; then
    echo "Error: Invalid version format: ${TARGET_VER}" >&2
    exit 1
fi

echo "Target tag: v${TARGET_TAG} (version ${TARGET_VER})"

# 2. Check existing ebuilds and find template
if ! template_ebuild="$(select_latest_ebuild "${OVERLAY_DIR}" \
    "amneziawg-modules")"; then
    echo "Error: No template ebuild found in ${OVERLAY_DIR}" >&2
    exit 1
fi
existing_ebuilds=("${OVERLAY_DIR}"/amneziawg-modules-*.ebuild)

TARGET_EBUILD="${OVERLAY_DIR}/amneziawg-modules-${TARGET_VER}.ebuild"
if ebuild_is_up_to_date "${OVERLAY_DIR}" "amneziawg-modules" \
    "${TARGET_VER}"; then
    echo "AmneziaWG modules is up to date (${TARGET_VER})."
    exit 0
fi
if [[ -n "${PR_BRANCH:-}" ]] && pr_branch_has_ebuild_version \
    "${REPO_ROOT}" "${PR_BRANCH}" "net-vpn/amneziawg-modules" \
    "amneziawg-modules" "${TARGET_VER}"; then
    printf 'AmneziaWG modules is already up to date on origin/%s (%s).\n' \
        "${PR_BRANCH#origin/}" "${TARGET_VER}"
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
MANIFEST_FILE="${OVERLAY_DIR}/Manifest"
echo "Creating ${TARGET_EBUILD} from ${template_ebuild}..."
cp "${staged_ebuild}" "${TARGET_EBUILD}"
cp "${staged_manifest}" "${MANIFEST_FILE}"

for old_ebuild in "${existing_ebuilds[@]}"; do
    echo "Removing old ebuild: $(basename "${old_ebuild}")"
    rm --force "${old_ebuild}"
done

echo "Updated AmneziaWG modules ebuild and Manifest to ${TARGET_VER}."
