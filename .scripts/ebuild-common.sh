# shellcheck shell=bash
# Shared ebuild update helpers for overlay updater scripts.

if ! declare -F net_curl >/dev/null 2>&1 ||
    ! declare -F net_git_ls_remote >/dev/null 2>&1; then
    # shellcheck source=.scripts/lib-net.sh
    source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib-net.sh"
fi

ebuild_is_up_to_date() {
    local overlay_dir="${1}"
    local pkg_name="${2}"
    local target_ver="${3}"
    local target_prefix="${overlay_dir}/${pkg_name}-${target_ver}"
    local ebuild

    for ebuild in "${target_prefix}.ebuild" "${target_prefix}"-r[0-9]*.ebuild
    do
        if [[ -f "${ebuild}" ]]; then
            return 0
        fi
    done

    return 1
}

resolve_tag_commit() {
    local upstream_repo="${1}"
    local tag="${2}"
    local sha

    sha="$(net_git_ls_remote --tags "${upstream_repo}.git" \
        "refs/tags/${tag}" "refs/tags/${tag}^{}" |
        awk -v ref="refs/tags/${tag}" '
            $2 == ref "^{}" { peeled = $1 }
            $2 == ref { direct = $1 }
            END { print (peeled != "" ? peeled : direct) }
        ')"

    if [[ ! "${sha}" =~ ^[0-9a-f]{40}$ ]]; then
        echo "Error: Could not resolve ${tag} to a commit SHA." >&2
        return 1
    fi

    printf '%s\n' "${sha}"
}

pin_egit_commit() {
    local ebuild_path="${1}"
    local commit_sha="${2}"

    sed --expression="s/^EGIT_COMMIT=\".*\"/EGIT_COMMIT=\"${commit_sha}\"/" \
        --in-place "${ebuild_path}"
    if ! grep --fixed-strings --quiet "EGIT_COMMIT=\"${commit_sha}\"" \
        "${ebuild_path}"; then
        echo "Error: Failed to pin EGIT_COMMIT in ${ebuild_path}." >&2
        rm --force "${ebuild_path}"
        return 1
    fi
}

dist_manifest_entry() {
    local url="${1}"
    local output_path="${2}"
    local dist_name="${3:-$(basename "${output_path}")}"
    local size
    local b2
    local sha512

    net_curl \
        --location \
        --output "${output_path}" \
        "${url}" || return

    size="$(stat --format=%s "${output_path}")" || return
    b2="$(b2sum "${output_path}" | awk '{print $1}')" || return
    sha512="$(sha512sum "${output_path}" | awk '{print $1}')" || return

    printf 'DIST %s %s BLAKE2B %s SHA512 %s\n' \
        "${dist_name}" "${size}" "${b2}" "${sha512}"
}

extract_version() {
    local target="${1%/}"
    local ebuild_path="${2}"
    local pkg="${target##*/}"
    local ebuild_name
    local version

    ebuild_name="$(basename "${ebuild_path}")"
    version="${ebuild_name#"${pkg}-"}"
    version="${version%.ebuild}"
    printf '%s\n' "${version}"
}
