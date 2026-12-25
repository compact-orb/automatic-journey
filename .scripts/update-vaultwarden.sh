#!/usr/bin/env bash
# Update Vaultwarden ebuild and Manifest in Gentoo overlay.

_UPDATE_VAULTWARDEN_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
_UPDATE_VAULTWARDEN_REPO_ROOT="$(
    cd "${_UPDATE_VAULTWARDEN_DIR}/.." && pwd
)"
_UPDATE_VAULTWARDEN_UPSTREAM_REPO="https://github.com/dani-garcia/vaultwarden"
_UPDATE_VAULTWARDEN_CRATES_REPO="https://github.com/gentoo-crate-dist"
_UPDATE_VAULTWARDEN_CRATES_REPO+="/vaultwarden"

# shellcheck source=.scripts/ebuild-common.sh
source "${_UPDATE_VAULTWARDEN_DIR}/ebuild-common.sh"

usage() {
    cat << 'EOF'
Usage: update-vaultwarden.sh [options] [tag_or_version]

Update the Vaultwarden ebuild and Manifest in the overlay.

Options:
  --help, -h  Show this help message

Arguments:
  tag_or_version  Upstream tag or version (leading 'v' stripped; default:
                  latest tag with crates)

Environment:
  GH_TOKEN           GitHub token for HTTPS Git fetch and gh CLI auth
  GITHUB_REPOSITORY  Target owner/repo for PR checks (fallback: gh repo view)
  GITHUB_SERVER_URL  GitHub server base URL (default: https://github.com)
  PR_BRANCH          Open PR branch to check for already-updated ebuilds
EOF
}

list_release_tags() {
    local repo="${1}"
    local refs_output

    refs_output="$(net_git_ls_remote --refs --tags "${repo}.git")" || return
    printf '%s\n' "${refs_output}" |
        awk -F'refs/tags/' '
            $2 ~ /^[0-9]+(\.[0-9]+)+$/ { print $2 }
        ' |
        LC_ALL=C sort --unique
}

latest_common_tag() {
    local upstream_repo="${1:-${_UPDATE_VAULTWARDEN_UPSTREAM_REPO}}"
    local crates_repo="${2:-${_UPDATE_VAULTWARDEN_CRATES_REPO}}"
    local upstream_tags
    local crates_tags

    upstream_tags="$(list_release_tags "${upstream_repo}")" || return
    crates_tags="$(list_release_tags "${crates_repo}")" || return

    LC_ALL=C comm -12 <(printf '%s\n' "${upstream_tags}") \
        <(printf '%s\n' "${crates_tags}") |
        sort --version-sort |
        tail --lines=1
}

extract_rust_min_ver() {
    local tarball="${1}"
    local ver="${2}"

    python3 -B "${_UPDATE_VAULTWARDEN_DIR}/cargo_crates.py" rust-version \
        --pkg-name vaultwarden "${tarball}" "${ver}"
}

sync_git_crates() {
    local tarball="${1}"
    local ver="${2}"
    local ebuild_path="${3}"
    local cargo_lock="${4}"

    if ! tar --extract --file="${tarball}" --gzip --to-stdout \
        "vaultwarden-${ver}/Cargo.lock" > "${cargo_lock}"; then
        printf 'Error: Failed to extract Cargo.lock from %s.\n' \
            "$(basename "${tarball}")" >&2
        return 1
    fi

    python3 -B "${_UPDATE_VAULTWARDEN_DIR}/git_crates.py" \
        "${cargo_lock}" "${ebuild_path}"
}

update_rust_min_ver() {
    local src_path="${1}"
    local target_ver="${2}"
    local staged_ebuild="${3}"
    local src_dist="${4:-$(basename "${src_path}")}"
    local rust_ver

    if ! rust_ver="$(extract_rust_min_ver "${src_path}" "${target_ver}")"
    then
        printf 'Error: Failed to extract rust-version from %s.\n' \
            "${src_dist}" >&2
        return 1
    fi
    if [[ -z "${rust_ver}" || ! "${rust_ver}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]
    then
        printf 'Error: Invalid or missing rust-version in %s: %q\n' \
            "${src_dist}" "${rust_ver}" >&2
        return 1
    fi

    echo "Setting RUST_MIN_VER=\"${rust_ver}\""
    if ! rewrite_ebuild_var "${staged_ebuild}" \
        '^RUST_MIN_VER=".*"' "RUST_MIN_VER=\"${rust_ver}\""; then
        echo "Error: Failed to update RUST_MIN_VER in" \
            "$(basename "${staged_ebuild}")." >&2
        return 1
    fi
}

collect_git_crate_manifest_entries() {
    local src_path="${1}"
    local target_ver="${2}"
    local staged_ebuild="${3}"
    local work_dir="${4}"
    local out_file="${5}"
    local git_crate_specs
    local owner_repo commit crate_repo crate_dist crate_url crate_path
    local crate_entry

    git_crate_specs="$(
        sync_git_crates "${src_path}" "${target_ver}" \
            "${staged_ebuild}" "${work_dir}/Cargo.lock"
    )" || return 1

    : > "${out_file}"
    while IFS=' ' read -r owner_repo commit; do
        [[ -z "${owner_repo}" ]] && continue
        crate_repo="${owner_repo#*/}"
        crate_dist="${crate_repo}-${commit}.gh.tar.gz"
        crate_url="https://github.com/${owner_repo}/archive/${commit}.tar.gz"
        crate_path="${work_dir}/${crate_dist}"
        echo "Downloading ${crate_dist} to compute checksums..."
        crate_entry="$(
            dist_manifest_entry "${crate_url}" "${crate_path}" "${crate_dist}"
        )" || {
            rm --force -- "${crate_path}"
            return 1
        }
        rm --force -- "${crate_path}"
        printf '%s\n' "${crate_entry}" >> "${out_file}"
    done <<< "${git_crate_specs}"
}

main() {
    set -euo pipefail
    shopt -s nullglob

    local repo_root="${_UPDATE_VAULTWARDEN_REPO_ROOT}"
    local overlay_dir="${repo_root}/app-admin/vaultwarden"
    local upstream_repo="${_UPDATE_VAULTWARDEN_UPSTREAM_REPO}"
    local crates_repo="${_UPDATE_VAULTWARDEN_CRATES_REPO}"

    parse_updater_args usage "${@}"
    local target_tag="${UPDATER_ARGS[0]:-}"
    if [[ -z "${target_tag}" ]]; then
        echo "Checking upstream and gentoo-crate-dist for latest tag..."
        target_tag="$(latest_common_tag "${upstream_repo}" "${crates_repo}")"
    fi

    local target_ver="${target_tag#v}"
    validate_updater_version "${target_ver}" "1.38.0" || return 1
    echo "Target version: ${target_ver}"

    local template_ebuild
    template_ebuild="$(find_template_ebuild "${overlay_dir}" \
        "vaultwarden")" || return 1
    local target_ebuild="${overlay_dir}/vaultwarden-${target_ver}.ebuild"
    if package_is_up_to_date "${repo_root}" "app-admin/vaultwarden" \
        "vaultwarden" "${target_ver}" "Vaultwarden"; then
        return 0
    fi

    create_updater_tmp_dir
    local tmp_dir="${UPDATER_TMP_DIR}"
    local staged_ebuild="${tmp_dir}/vaultwarden-${target_ver}.ebuild"
    local staged_manifest="${tmp_dir}/Manifest"
    local src_dist="vaultwarden-${target_ver}.tar.gz"
    local src_url="${upstream_repo}/archive/refs/tags/${target_ver}.tar.gz"
    local src_path="${tmp_dir}/${src_dist}"
    local deps_dist="vaultwarden-${target_ver}-deps.tar.xz"
    local deps_url="${crates_repo}/releases/download/${target_ver}"
    deps_url+="/vaultwarden-${target_ver}-crates.tar.xz"
    local deps_path="${tmp_dir}/${deps_dist}"
    cp "${template_ebuild}" "${staged_ebuild}"

    echo "Downloading ${src_dist} to compute checksums..."
    local src_entry
    src_entry="$(dist_manifest_entry "${src_url}" "${src_path}" "${src_dist}")"

    echo "Downloading ${deps_dist} to compute checksums..."
    local deps_entry
    deps_entry="$(
        dist_manifest_entry "${deps_url}" "${deps_path}" "${deps_dist}"
    )"
    rm --force -- "${deps_path}"

    update_rust_min_ver "${src_path}" "${target_ver}" \
        "${staged_ebuild}" "${src_dist}"

    local git_crates_manifest="${tmp_dir}/git-crates.Manifest"
    collect_git_crate_manifest_entries "${src_path}" "${target_ver}" \
        "${staged_ebuild}" "${tmp_dir}" "${git_crates_manifest}"

    {
        printf '%s\n%s\n' "${src_entry}" "${deps_entry}"
        cat "${git_crates_manifest}"
    } | LC_ALL=C sort > "${staged_manifest}"

    commit_staged_ebuild "${overlay_dir}" "vaultwarden" \
        "${staged_ebuild}" "${target_ebuild}" "${template_ebuild}" \
        "${staged_manifest}"

    echo "Updated Vaultwarden ebuild and Manifest to ${target_ver}."
}

if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    main "${@}"
fi
