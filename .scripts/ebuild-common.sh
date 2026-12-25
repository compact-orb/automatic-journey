# shellcheck shell=bash
# Shared ebuild update helpers for overlay updater scripts.

if [[ -n "${_EBUILD_COMMON_LOADED:-}" ]]; then
    return 0
fi
_EBUILD_COMMON_LOADED=1

_EBUILD_COMMON_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# shellcheck disable=SC2034
DEFAULT_WV_URL="https://lively-flower-f91a.compact-orb.workers.dev"
DEFAULT_WV_URL+="/local/libwidevinecdm.so"

# shellcheck source=.scripts/lib-net.sh
source "${_EBUILD_COMMON_DIR}/lib-net.sh"
# shellcheck source=.scripts/lib-pr-branch.sh
source "${_EBUILD_COMMON_DIR}/lib-pr-branch.sh"

UPDATER_TMP_DIR=""

cleanup_updater_tmp_dir() {
    if [[ -n "${UPDATER_TMP_DIR:-}" ]]; then
        rm --force --recursive -- "${UPDATER_TMP_DIR}"
        UPDATER_TMP_DIR=""
    fi
}

create_updater_tmp_dir() {
    cleanup_updater_tmp_dir
    UPDATER_TMP_DIR="$(mktemp --directory)" || return 1
    trap cleanup_updater_tmp_dir EXIT
}

parse_updater_args() {
    local usage_fn="${1}"
    shift

    # shellcheck disable=SC2034
    UPDATER_ARGS=()
    while (( ${#} > 0 )); do
        case "${1}" in
            -h|--help)
                "${usage_fn}"
                exit 0
                ;;
            --)
                shift
                break
                ;;
            -*)
                echo "Error: Unknown option: ${1}" >&2
                "${usage_fn}" >&2
                exit 1
                ;;
            *)
                break
                ;;
        esac
    done

    # shellcheck disable=SC2034
    UPDATER_ARGS=("${@}")
}

validate_updater_version() {
    local version="${1}"
    local example_hint="${2:-v1.2.3}"
    local format_hint="${3:-N.N[.N...] or vN.N[.N...]}"
    local version_regex="${4:-^[0-9]+(\.[0-9]+)+$}"
    local pkg_label="${5:-}"
    local for_pkg=""

    if [[ -n "${pkg_label}" ]]; then
        for_pkg=" for ${pkg_label}"
    fi

    if [[ -z "${version}" ]]; then
        printf 'Error: Could not determine version%s. ' "${for_pkg}" >&2
        printf 'Pass an explicit tag or version (e.g. %s).\n' \
            "${example_hint}" >&2
        return 1
    fi

    if [[ ! "${version}" =~ ${version_regex} ]]; then
        printf 'Error: Invalid version format%s: %s ' \
            "${for_pkg}" "${version}" >&2
        printf '(expected %s; pass an explicit tag or version).\n' \
            "${format_hint}" >&2
        return 1
    fi
}

latest_git_tag() {
    local upstream_repo="${1}"
    local tag_regex="${2}"
    local refs_output

    refs_output="$(net_git_ls_remote --refs --tags "${upstream_repo}.git")" ||
        return

    printf '%s\n' "${refs_output}" |
        TAG_REGEX="${tag_regex}" awk -F'refs/tags/' '
            $2 ~ ENVIRON["TAG_REGEX"] { print $2 }
        ' |
        sort --version-sort |
        tail --lines=1
}

find_template_ebuild() {
    local overlay_dir="${1}"
    local pkg_name="${2}"
    local template

    if ! template="$(
        select_latest_ebuild "${overlay_dir}" "${pkg_name}"
    )"; then
        echo "Error: No template ebuild found in ${overlay_dir}" >&2
        return 1
    fi

    printf '%s\n' "${template}"
}

package_is_up_to_date() {
    local repo_root="${1}"
    local target_rel="${2%/}"
    local pkg_name="${3}"
    local target_ver="${4}"
    local display_name="${5:-${pkg_name}}"
    local overlay_dir="${repo_root}/${target_rel}"
    local normalized_branch

    if ebuild_is_up_to_date "${overlay_dir}" "${pkg_name}" "${target_ver}"
    then
        printf '%s is already up to date (%s).\n' \
            "${display_name}" "${target_ver}"
        return 0
    fi

    if [[ -n "${PR_BRANCH:-}" ]] && pr_branch_has_ebuild_version \
        "${repo_root}" "${PR_BRANCH}" "${target_rel}" \
        "${pkg_name}" "${target_ver}"; then
        normalized_branch="$(_pr_branch_normalize "${PR_BRANCH}")"
        printf '%s is already up to date on origin/%s (%s).\n' \
            "${display_name}" "${normalized_branch}" "${target_ver}"
        return 0
    fi

    return 1
}

commit_staged_ebuild() {
    local overlay_dir="${1}"
    local pkg_name="${2}"
    local staged_ebuild="${3}"
    local target_ebuild="${4}"
    local template_ebuild="${5}"
    local staged_manifest="${6:-}"
    local -a existing_ebuilds=()
    local old_ebuild
    local had_nullglob=0

    if shopt -q nullglob; then
        had_nullglob=1
    else
        shopt -s nullglob
    fi
    existing_ebuilds=("${overlay_dir}/${pkg_name}"-*.ebuild)
    if (( had_nullglob == 0 )); then
        shopt -u nullglob
    fi

    echo "Creating ${target_ebuild} from ${template_ebuild}..."
    cp "${staged_ebuild}" "${target_ebuild}"
    if [[ -n "${staged_manifest}" ]]; then
        cp "${staged_manifest}" "${overlay_dir}/Manifest"
    fi

    for old_ebuild in "${existing_ebuilds[@]}"; do
        [[ "${old_ebuild}" == "${target_ebuild}" ]] && continue
        echo "Removing old ebuild: $(basename "${old_ebuild}")"
        rm --force "${old_ebuild}"
    done
}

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

rewrite_ebuild_var() {
    local ebuild_path="${1}"
    local pattern="${2}"
    local replacement="${3}"
    local expected="${4:-${replacement}}"

    sed --expression="s|${pattern}|${replacement}|" \
        --in-place "${ebuild_path}" || return 1
    grep --fixed-strings --quiet -- "${expected}" "${ebuild_path}"
}

pin_egit_commit() {
    local ebuild_path="${1}"
    local commit_sha="${2}"
    local display_name="${3:-$(basename "${ebuild_path}")}"

    if ! rewrite_ebuild_var "${ebuild_path}" \
        '^EGIT_COMMIT=".*"' "EGIT_COMMIT=\"${commit_sha}\""; then
        echo "Error: Failed to pin EGIT_COMMIT in ${display_name}." >&2
        rm --force "${ebuild_path}"
        return 1
    fi
}

local_dist_manifest_entry() {
    local file_path="${1}"
    local dist_name="${2:-$(basename "${file_path}")}"
    local size
    local b2
    local sha512

    size="$(stat --format=%s "${file_path}")" || return
    b2="$(b2sum "${file_path}" | awk '{print $1}')" || return
    sha512="$(sha512sum "${file_path}" | awk '{print $1}')" || return

    printf 'DIST %s %s BLAKE2B %s SHA512 %s\n' \
        "${dist_name}" "${size}" "${b2}" "${sha512}"
}

dist_manifest_entry() {
    local url="${1}"
    local output_path="${2}"
    local dist_name="${3:-$(basename "${output_path}")}"

    net_curl \
        --location \
        --output "${output_path}" \
        "${url}" || return

    local_dist_manifest_entry "${output_path}" "${dist_name}"
}

widevine_manifest_entry() {
    local url="${1}"
    local output_path="${2}"
    local raw_line tag _ size b2_label b2 sha512_label sha512 dist_name

    raw_line="$(
        dist_manifest_entry "${url}" "${output_path}" "libwidevinecdm.so"
    )" || return

    read -r tag _ size b2_label b2 sha512_label sha512 <<< "${raw_line}"
    if [[ "${tag}" != "DIST" || "${b2_label}" != "BLAKE2B" ||
        "${sha512_label}" != "SHA512" || ! "${b2}" =~ ^[0-9a-f]{16,}$ ]]; then
        echo "Error: Unexpected Widevine Manifest line: ${raw_line}" >&2
        return 1
    fi

    # Include a BLAKE2B prefix to prevent Portage DISTDIR cache collisions
    # when upstream replaces libwidevinecdm.so in place.
    dist_name="libwidevinecdm-${b2:0:16}.so"
    printf 'DIST %s %s %s %s %s %s\n' \
        "${dist_name}" "${size}" "${b2_label}" "${b2}" \
        "${sha512_label}" "${sha512}"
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

select_latest_ebuild() {
    local target_dir="${1%/}"
    local pkg_name="${2}"

    if [[ -z "${target_dir}" || -z "${pkg_name}" || ! -d "${target_dir}" ]]
    then
        return 1
    fi

    python3 "${_EBUILD_COMMON_DIR}/select-latest-ebuild.py" \
        "${target_dir}" "${pkg_name}"
}
