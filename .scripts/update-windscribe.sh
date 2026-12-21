#!/usr/bin/env bash
# Update Windscribe ebuild in Gentoo overlay.

set -euo pipefail

shopt -s nullglob

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
OVERLAY_DIR="${REPO_ROOT}/net-vpn/windscribe-bin"

# shellcheck source=.scripts/lib-net.sh
source "${SCRIPT_DIR}/lib-net.sh"
# shellcheck source=.scripts/ebuild-common.sh
source "${SCRIPT_DIR}/ebuild-common.sh"
# shellcheck source=.scripts/lib-pr-branch.sh
source "${SCRIPT_DIR}/lib-pr-branch.sh"

usage() {
    cat << 'EOF'
Usage: update-windscribe.sh [options] [version]

Update the Windscribe ebuild and Manifest in the overlay.

Options:
  --help, -h  Show this help message

Arguments:
  version  Target release version or v-tag (default: latest GitHub release)

Environment:
  GH_TOKEN           GitHub token for Releases API, Git fetch, and gh CLI auth
  GITHUB_REPOSITORY  Target owner/repo for PR checks (fallback: gh repo view)
  GITHUB_SERVER_URL  GitHub server base URL (default: https://github.com)
  NET_MAX_TIME       Max curl timeout in seconds (default: 30 API, 120 dist)
  PR_BRANCH          Open PR branch to check for already-updated ebuilds
EOF
}

parse_updater_args usage "${@}"

# 1. Determine target version
TARGET_VER="${UPDATER_ARGS[0]:-}"

if [[ -z "${TARGET_VER}" ]]; then
    echo "Checking upstream for latest Windscribe release..."
    api_base="https://api.github.com/repos/Windscribe/Desktop-App"
    api_url="${api_base}/releases/latest"
    curl_args=(
        --header "Accept: application/vnd.github+json"
    )
    if [[ -n "${GH_TOKEN:-}" ]]; then
        curl_args+=(--header "Authorization: Bearer ${GH_TOKEN}")
    fi
    release_json="$(NET_MAX_TIME="${NET_MAX_TIME:-30}" \
        net_curl "${curl_args[@]}" "${api_url}")"
    TARGET_VER="$(python3 -c \
        'import json, sys; print(json.load(sys.stdin).get("tag_name", ""))' \
        <<< "${release_json}")"
fi

TARGET_VER="${TARGET_VER#v}"

if [[ -z "${TARGET_VER}" ]]; then
    printf 'Error: Could not determine version. ' >&2
    printf 'Pass an explicit tag or version (e.g. 2.25.8).\n' >&2
    exit 1
fi

if [[ ! "${TARGET_VER}" =~ ^[0-9]+(\.[0-9]+)+$ ]]; then
    printf 'Error: Invalid version format: %s ' "${TARGET_VER}" >&2
    printf '(expected N.N or vN.N; ' >&2
    printf 'pass an explicit tag or version).\n' >&2
    exit 1
fi

echo "Target version: ${TARGET_VER}"

# 2. Check existing ebuilds and find template
template_ebuild="$(find_template_ebuild "${OVERLAY_DIR}" \
    "windscribe-bin")" || exit 1

TARGET_EBUILD="${OVERLAY_DIR}/windscribe-bin-${TARGET_VER}.ebuild"
if package_is_up_to_date "${REPO_ROOT}" "net-vpn/windscribe-bin" \
    "windscribe-bin" "${TARGET_VER}" "Windscribe"; then
    exit 0
fi

# 3. Stage ebuild, download release packages, and build Manifest in tmp_dir
tmp_dir="$(mktemp --directory)"
trap 'rm --force --recursive "${tmp_dir}"' EXIT

staged_ebuild="${tmp_dir}/windscribe-bin-${TARGET_VER}.ebuild"
staged_manifest="${tmp_dir}/Manifest"
cp "${template_ebuild}" "${staged_ebuild}"
: > "${staged_manifest}"

base_url="https://github.com/Windscribe/Desktop-App/releases/download"
ARCHES=("amd64" "arm64")
for arch in "${ARCHES[@]}"; do
    deb_name="windscribe_${TARGET_VER}_${arch}.deb"
    deb_url="${base_url}/v${TARGET_VER}/${deb_name}"
    deb_path="${tmp_dir}/${deb_name}"

    echo "Downloading ${deb_name} to compute checksums..."
    dist_manifest_entry "${deb_url}" "${deb_path}" "${deb_name}" \
        >> "${staged_manifest}"
done

sort --output="${staged_manifest}" --unique "${staged_manifest}"

# 4. Commit staged ebuild and Manifest into overlay directory
commit_staged_ebuild "${OVERLAY_DIR}" "windscribe-bin" \
    "${staged_ebuild}" "${TARGET_EBUILD}" "${template_ebuild}" \
    "${staged_manifest}"

echo "Updated Windscribe ebuild and Manifest to ${TARGET_VER}."
