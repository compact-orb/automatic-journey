#!/usr/bin/env bash
# Update Windscribe ebuild in Gentoo overlay.

set -euo pipefail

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

# 1. Determine target version
TARGET_VER="${1:-}"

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

# Strip leading 'v'
TARGET_VER="${TARGET_VER#v}"

if [[ -z "${TARGET_VER}" ]]; then
    echo "Error: Could not determine version." >&2
    exit 1
fi

if [[ ! "${TARGET_VER}" =~ ^[0-9]+(\.[0-9]+)+$ ]]; then
    echo "Error: Invalid version format: ${TARGET_VER}" >&2
    exit 1
fi

echo "Target version: ${TARGET_VER}"

# 2. Check existing ebuilds and find template
if ! template_ebuild="$(select_latest_ebuild "${OVERLAY_DIR}" \
    "windscribe-bin")"; then
    echo "Error: No template ebuild found in ${OVERLAY_DIR}" >&2
    exit 1
fi
existing_ebuilds=("${OVERLAY_DIR}"/windscribe-bin-*.ebuild)

TARGET_EBUILD="${OVERLAY_DIR}/windscribe-bin-${TARGET_VER}.ebuild"
if ebuild_is_up_to_date "${OVERLAY_DIR}" "windscribe-bin" "${TARGET_VER}"; then
    echo "Windscribe is already up to date (${TARGET_VER})."
    exit 0
fi
if [[ -n "${PR_BRANCH:-}" ]] && pr_branch_has_ebuild_version \
    "${REPO_ROOT}" "${PR_BRANCH}" "net-vpn/windscribe-bin" \
    "windscribe-bin" "${TARGET_VER}"; then
    printf 'Windscribe is already up to date on origin/%s (%s).\n' \
        "${PR_BRANCH#origin/}" "${TARGET_VER}"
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
MANIFEST_FILE="${OVERLAY_DIR}/Manifest"
echo "Creating ${TARGET_EBUILD} from ${template_ebuild}..."
cp "${staged_ebuild}" "${TARGET_EBUILD}"
cp "${staged_manifest}" "${MANIFEST_FILE}"

for old_ebuild in "${existing_ebuilds[@]}"; do
    [[ "${old_ebuild}" == "${TARGET_EBUILD}" ]] && continue
    echo "Removing old ebuild: $(basename "${old_ebuild}")"
    rm --force "${old_ebuild}"
done

echo "Updated Windscribe ebuild and Manifest to ${TARGET_VER}."
