#!/usr/bin/env bash
# Update mail-mcp ebuild and Manifest in Gentoo overlay.

_UPDATE_MAIL_MCP_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
_UPDATE_MAIL_MCP_REPO_ROOT="$(cd "${_UPDATE_MAIL_MCP_DIR}/.." && pwd)"
_UPDATE_MAIL_MCP_TMP_DIR=""

if ! declare -F net_curl >/dev/null 2>&1 ||
    ! declare -F net_git_ls_remote >/dev/null 2>&1; then
    # shellcheck source=.scripts/lib-net.sh
    source "${_UPDATE_MAIL_MCP_DIR}/lib-net.sh"
fi
if ! declare -F parse_updater_args >/dev/null 2>&1 ||
    ! declare -F validate_updater_version >/dev/null 2>&1 ||
    ! declare -F commit_staged_ebuild >/dev/null 2>&1; then
    # shellcheck source=.scripts/ebuild-common.sh
    source "${_UPDATE_MAIL_MCP_DIR}/ebuild-common.sh"
fi
if ! declare -F pr_branch_has_ebuild_version >/dev/null 2>&1; then
    # shellcheck source=.scripts/lib-pr-branch.sh
    source "${_UPDATE_MAIL_MCP_DIR}/lib-pr-branch.sh"
fi

_cleanup_update_mail_mcp_tmp() {
    if [[ -n "${_UPDATE_MAIL_MCP_TMP_DIR:-}" ]]; then
        rm --force --recursive "${_UPDATE_MAIL_MCP_TMP_DIR}"
    fi
}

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
    python3 -B "${_UPDATE_MAIL_MCP_DIR}/cargo_crates.py" plan \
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
    python3 -B "${_UPDATE_MAIL_MCP_DIR}/cargo_crates.py" apply \
        "${plan_json}" "${src_entry}" "${fetched}" \
        "${staged_ebuild}" "${staged_manifest}"
}

main() {
    set -euo pipefail
    shopt -s nullglob

    local repo_root="${_UPDATE_MAIL_MCP_REPO_ROOT}"
    local overlay_dir="${repo_root}/net-mail/mail-mcp"
    local upstream_repo="https://github.com/tecnologicachile/mail-mcp"

    parse_updater_args usage "${@}"

    local target_tag="${UPDATER_ARGS[0]:-}"
    if [[ -z "${target_tag}" ]]; then
        echo "Checking upstream for latest mail-mcp tag..."
        target_tag="$(latest_git_tag "${upstream_repo}" '^v[0-9]+(\.[0-9]+)+$')"
    fi

    local target_ver="${target_tag#v}"
    validate_updater_version "${target_ver}" "v0.7.5" || return 1

    echo "Target version: ${target_ver}"

    local template_ebuild
    template_ebuild="$(find_template_ebuild "${overlay_dir}" "mail-mcp")" ||
        return 1

    local target_ebuild="${overlay_dir}/mail-mcp-${target_ver}.ebuild"
    if package_is_up_to_date "${repo_root}" "net-mail/mail-mcp" \
        "mail-mcp" "${target_ver}" "mail-mcp"; then
        return 0
    fi

    _UPDATE_MAIL_MCP_TMP_DIR="$(mktemp --directory)"
    trap _cleanup_update_mail_mcp_tmp EXIT
    local tmp_dir="${_UPDATE_MAIL_MCP_TMP_DIR}"

    local staged_ebuild="${tmp_dir}/mail-mcp-${target_ver}.ebuild"
    local staged_manifest="${tmp_dir}/Manifest"
    cp "${template_ebuild}" "${staged_ebuild}"

    local src_dist="mail-mcp-${target_ver}.tar.gz"
    local src_url="${upstream_repo}/archive/refs/tags/v${target_ver}.tar.gz"
    local src_path="${tmp_dir}/${src_dist}"

    echo "Downloading ${src_dist} to compute checksums..."
    local src_entry
    src_entry="$(dist_manifest_entry "${src_url}" "${src_path}" "${src_dist}")"

    sync_crates_and_manifest "${src_path}" "${target_ver}" "${src_entry}" \
        "${overlay_dir}/Manifest" "${staged_ebuild}" "${staged_manifest}" \
        "${tmp_dir}"

    commit_staged_ebuild "${overlay_dir}" "mail-mcp" \
        "${staged_ebuild}" "${target_ebuild}" "${template_ebuild}" \
        "${staged_manifest}"

    echo "Updated mail-mcp ebuild and Manifest to ${target_ver}."
}

if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    main "${@}"
fi
