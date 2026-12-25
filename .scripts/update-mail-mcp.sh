#!/usr/bin/env bash
# Update mail-mcp ebuild and Manifest in Gentoo overlay.

set -euo pipefail

shopt -s nullglob

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
OVERLAY_DIR="${REPO_ROOT}/net-mail/mail-mcp"
UPSTREAM_REPO="https://github.com/tecnologicachile/mail-mcp"

# shellcheck source=.scripts/lib-net.sh
source "${SCRIPT_DIR}/lib-net.sh"
# shellcheck source=.scripts/ebuild-common.sh
source "${SCRIPT_DIR}/ebuild-common.sh"
# shellcheck source=.scripts/lib-pr-branch.sh
source "${SCRIPT_DIR}/lib-pr-branch.sh"

usage() {
    cat << 'EOF'
Usage: update-mail-mcp.sh [options] [tag_or_version]

Update the mail-mcp ebuild and Manifest in the overlay.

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

fetch_crate_dist() {
    local name="${1}" cver="${2}" expected_sha="${3}"
    local out_dir="${4}" out_file="${5}"
    local dist="${name}-${cver}.crate"
    local url="https://static.crates.io/crates/${name}/${dist}"
    local dest="${out_dir}/${dist}"
    local entry actual_sha

    if [[ "${dist}" == */* || "${dist}" == *..* ]]; then
        printf 'Error: crate path escapes work dir: %s\n' "${dist}" >&2
        return 1
    fi
    entry="$(dist_manifest_entry "${url}" "${dest}" "${dist}")" || {
        rm --force "${dest}"
        return 1
    }
    actual_sha="$(sha256sum "${dest}" | awk '{print $1}')"
    rm --force "${dest}"
    if [[ "${actual_sha}" != "${expected_sha}" ]]; then
        printf 'Error: SHA-256 mismatch for %s: expected %s, got %s\n' \
            "${dist}" "${expected_sha}" "${actual_sha}" >&2
        return 1
    fi
    printf '%s\n' "${entry}" > "${out_file}"
}

sync_crates_and_manifest() {
    local tarball="${1}" ver="${2}" src_entry="${3}"
    local old_manifest="${4}" staged_ebuild="${5}"
    local staged_manifest="${6}" work_dir="${7}"
    local plan_json="${work_dir}/crates-plan.json"
    local missing_tsv="${work_dir}/crates-missing.tsv"
    local fetched="${work_dir}/crates-fetched.Manifest"
    local fetch_dir="${work_dir}/crates"
    local max_jobs=8 active=0 idx=0 failed=0 name cver sha i job_rc

    mkdir --parents "${fetch_dir}"
    python3 -B "${SCRIPT_DIR}/cargo_crates.py" plan \
        "${tarball}" "${ver}" "${old_manifest}" \
        "${plan_json}" "${missing_tsv}"

    while IFS=$'\t' read -r name cver sha; do
        [[ -n "${name}" ]] || continue
        idx=$(( idx + 1 ))
        (
            rc=0
            fetch_crate_dist "${name}" "${cver}" "${sha}" \
                "${fetch_dir}" "${fetch_dir}/${idx}.dist" || rc="${?}"
            printf '%d\n' "${rc}" > "${fetch_dir}/${idx}.rc"
        ) &
        active=$(( active + 1 ))
        if (( active >= max_jobs )); then
            wait -n || true
            active=$(( active - 1 ))
        fi
    done < "${missing_tsv}"

    wait || true
    for (( i = 1; i <= idx; i++ )); do
        job_rc=1
        if [[ -f "${fetch_dir}/${i}.rc" ]]; then
            job_rc="$(cat "${fetch_dir}/${i}.rc")"
        fi
        if [[ "${job_rc}" != "0" ]]; then
            failed=1
        fi
    done
    if (( failed != 0 )); then
        return 1
    fi

    : > "${fetched}"
    if (( idx > 0 )); then
        cat "${fetch_dir}"/*.dist > "${fetched}"
    fi
    python3 -B "${SCRIPT_DIR}/cargo_crates.py" apply \
        "${plan_json}" "${src_entry}" "${fetched}" \
        "${staged_ebuild}" "${staged_manifest}"
}

parse_updater_args usage "${@}"

TARGET_TAG="${UPDATER_ARGS[0]:-}"

if [[ -z "${TARGET_TAG}" ]]; then
    echo "Checking upstream for latest mail-mcp tag..."
    TARGET_TAG="$(latest_git_tag "${UPSTREAM_REPO}" '^v[0-9]+(\.[0-9]+)+$')"
fi

TARGET_VER="${TARGET_TAG#v}"

if [[ -z "${TARGET_VER}" ]]; then
    printf 'Error: Could not determine version. ' >&2
    printf 'Pass an explicit tag or version (e.g. v0.7.5).\n' >&2
    exit 1
fi

if [[ ! "${TARGET_VER}" =~ ^[0-9]+(\.[0-9]+)+$ ]]; then
    printf 'Error: Invalid version format: %s ' "${TARGET_VER}" >&2
    printf '(expected N.N[.N...] or vN.N[.N...]; ' >&2
    printf 'pass an explicit tag or version).\n' >&2
    exit 1
fi

echo "Target version: ${TARGET_VER}"

template_ebuild="$(find_template_ebuild "${OVERLAY_DIR}" "mail-mcp")" || exit 1

TARGET_EBUILD="${OVERLAY_DIR}/mail-mcp-${TARGET_VER}.ebuild"
if package_is_up_to_date "${REPO_ROOT}" "net-mail/mail-mcp" \
    "mail-mcp" "${TARGET_VER}" "mail-mcp"; then
    exit 0
fi

tmp_dir="$(mktemp --directory)"
trap 'rm --force --recursive "${tmp_dir}"' EXIT

staged_ebuild="${tmp_dir}/mail-mcp-${TARGET_VER}.ebuild"
staged_manifest="${tmp_dir}/Manifest"
cp "${template_ebuild}" "${staged_ebuild}"

src_dist="mail-mcp-${TARGET_VER}.tar.gz"
src_url="${UPSTREAM_REPO}/archive/refs/tags/v${TARGET_VER}.tar.gz"
src_path="${tmp_dir}/${src_dist}"

echo "Downloading ${src_dist} to compute checksums..."
src_entry="$(dist_manifest_entry "${src_url}" "${src_path}" "${src_dist}")"

sync_crates_and_manifest "${src_path}" "${TARGET_VER}" "${src_entry}" \
    "${OVERLAY_DIR}/Manifest" "${staged_ebuild}" "${staged_manifest}" \
    "${tmp_dir}"

commit_staged_ebuild "${OVERLAY_DIR}" "mail-mcp" \
    "${staged_ebuild}" "${TARGET_EBUILD}" "${template_ebuild}" \
    "${staged_manifest}"

echo "Updated mail-mcp ebuild and Manifest to ${TARGET_VER}."
