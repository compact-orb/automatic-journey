# shellcheck shell=bash
# Shared ebuild test helpers for offline shell test suites.

if [[ -n "${_EBUILD_HELPERS_LOADED:-}" ]]; then
    return 0
fi
_EBUILD_HELPERS_LOADED=1

_EBUILD_HELPERS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
_EBUILD_HELPERS_REPO_ROOT="$(cd "${_EBUILD_HELPERS_DIR}/../.." && pwd)"

# shellcheck source=tests/lib/assert.sh
source "${_EBUILD_HELPERS_DIR}/assert.sh"
# shellcheck source=.scripts/ebuild-common.sh
source "${_EBUILD_HELPERS_REPO_ROOT}/.scripts/ebuild-common.sh"

resolve_package_ebuild() {
    local ebuild_dir="${1}"
    local pkg_name="${2}"
    local ebuild version pv

    if ! ebuild="$(select_latest_ebuild "${ebuild_dir}" "${pkg_name}")" ||
        [[ -z "${ebuild}" ]]; then
        fail "could not resolve ${pkg_name} ebuild in ${ebuild_dir}"
    fi
    version="$(extract_version "${ebuild_dir}" "${ebuild}")"
    pv="${version%-r[0-9]*}"

    # shellcheck disable=SC2034
    EBUILD="${ebuild}"
    # shellcheck disable=SC2034
    EBUILD_VERSION="${version}"
    # shellcheck disable=SC2034
    EBUILD_PV="${pv}"
    # shellcheck disable=SC2034
    EBUILD_P="${pkg_name}-${pv}"
}

run_ebuild_subshell() {
    local pn="${1}"
    local pv="${2}"
    local filesdir="${3}"
    shift 3

    (
        set +euo pipefail
        export PN="${pn}"
        export PV="${pv}"
        export P="${pn}-${pv}"
        export FILESDIR="${filesdir}"
        inherit() { :; }
        "$@"
    )
}

_read_ebuild_var_cb() {
    local ebuild="${1}"
    local var_name="${2}"

    # shellcheck disable=SC1090
    source "${ebuild}"
    printf '%s\n' "${!var_name-}"
}

read_ebuild_var() {
    local ebuild="${1}"
    local var_name="${2}"
    local ebuild_dir pn version pv

    ebuild_dir="$(dirname "${ebuild}")"
    pn="$(basename "${ebuild_dir}")"
    version="$(extract_version "${ebuild_dir}" "${ebuild}")"
    pv="${version%-r[0-9]*}"

    run_ebuild_subshell "${pn}" "${pv}" "${ebuild_dir}/files" \
        _read_ebuild_var_cb "${ebuild}" "${var_name}"
}

assert_filesdir_entries_exist() {
    local ebuild="${1}"
    local ebuild_dir="${2}"
    local pkg_name="${3:-$(basename "${ebuild_dir%/}")}"
    local -a refs=()
    local ref file

    mapfile -t refs < <(
        grep --extended-regexp --only-matching \
            '\$\{FILESDIR\}(/"|"/|/)[^[:space:]"'"'"']+' "${ebuild}"
    )

    if (( ${#refs[@]} == 0 )); then
        fail "expected at least one FILESDIR reference in ${ebuild}"
    fi

    for ref in "${refs[@]}"; do
        file="${ref#\$\{FILESDIR\}}"
        file="${file#\"}"
        file="${file#/}"
        file="${file#\"}"
        file="${file//\$\{PN\}/${pkg_name}}"
        file="${file//\$PN/${pkg_name}}"
        if [[ ! -f "${ebuild_dir}/files/${file}" ]]; then
            fail "missing FILESDIR file: ${ebuild_dir}/files/${file}"
        fi
    done
}

assert_metadata_maintainer() {
    local ebuild_dir="${1}"
    local metadata_file="${ebuild_dir}/metadata.xml"
    local content

    if [[ ! -f "${metadata_file}" ]]; then
        fail "missing metadata.xml at ${metadata_file}"
    fi
    content="$(cat "${metadata_file}")"

    assert_contains "${content}" "<email>compact-orb@compact-orb.ovh</email>" \
        "metadata.xml lists overlay maintainer email"
    assert_contains "${content}" "<name>Compact Orb</name>" \
        "metadata.xml lists overlay maintainer name"
}

_rust_min_ver_probe_cb() {
    local ebuild="${1}"
    local at_inherit_cargo="NOT_CALLED"

    inherit() {
        local eclass
        for eclass in "$@"; do
            if [[ "${eclass}" == "cargo" ]]; then
                at_inherit_cargo="${RUST_MIN_VER-UNSET}"
            fi
        done
    }
    # shellcheck disable=SC1090
    source "${ebuild}"
    printf 'AT_INHERIT=%s\n' "${at_inherit_cargo}"
    printf 'FINAL=%s\n' "${RUST_MIN_VER-UNSET}"
}

assert_rust_min_ver_before_inherit_cargo() {
    local ebuild="${1}"
    local ebuild_dir pn version pv out rc=0
    local at_inherit="" final_ver=""

    ebuild_dir="$(dirname "${ebuild}")"
    pn="${2:-$(basename "${ebuild_dir}")}"
    version="$(extract_version "${ebuild_dir}" "${ebuild}")"
    pv="${version%-r[0-9]*}"

    out="$(
        run_ebuild_subshell "${pn}" "${pv}" "${ebuild_dir}/files" \
            _rust_min_ver_probe_cb "${ebuild}"
    )" || rc="${?}"

    assert_eq "0" "${rc}" "sourcing ${pn} ebuild succeeds"

    at_inherit="$(sed --quiet 's/^AT_INHERIT=//p' <<< "${out}")"
    final_ver="$(sed --quiet 's/^FINAL=//p' <<< "${out}")"

    if [[ ! "${at_inherit}" =~ ^[0-9]+(\.[0-9]+)+$ ]]; then
        fail "RUST_MIN_VER not valid at inherit cargo (got '${at_inherit}')"
    fi
    assert_eq "${final_ver}" "${at_inherit}" \
        "RUST_MIN_VER at inherit cargo matches final RUST_MIN_VER"
}

write_executable_stub() {
    local target_path="${1}"

    mkdir --parents "$(dirname "${target_path}")"
    {
        printf '#!%s\n' "${BASH}"
        cat
    } > "${target_path}"
    chmod +x "${target_path}"
}
