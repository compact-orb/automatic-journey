#!/usr/bin/env bash
# Offline unit tests for app-admin/vaultwarden ebuild metadata and hooks.

set -euo pipefail

TESTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${TESTS_DIR}/.." && pwd)"
EBUILD_DIR="${REPO_ROOT}/app-admin/vaultwarden"

# shellcheck source=tests/lib/assert.sh
source "${TESTS_DIR}/lib/assert.sh"
# shellcheck source=.scripts/ebuild-common.sh
source "${REPO_ROOT}/.scripts/ebuild-common.sh"

if ! EBUILD="$(select_latest_ebuild "${EBUILD_DIR}" "vaultwarden")" ||
    [[ -z "${EBUILD}" ]]; then
    fail "could not resolve vaultwarden ebuild in ${EBUILD_DIR}"
fi
EBUILD_VERSION="$(extract_version "${EBUILD_DIR}" "${EBUILD}")"
EBUILD_PV="${EBUILD_VERSION%-r[0-9]*}"
EBUILD_P="vaultwarden-${EBUILD_PV}"

test_rust_min_ver_before_inherit_cargo() {
    local out rc=0
    local at_inherit="" final_ver=""

    out="$(
        set +euo pipefail
        export PN="vaultwarden" PV="${EBUILD_PV}" P="${EBUILD_P}"
        export FILESDIR="${EBUILD_DIR}/files"
        at_inherit_cargo="NOT_CALLED"
        inherit() {
            local eclass
            for eclass in "$@"; do
                if [[ "${eclass}" == "cargo" ]]; then
                    at_inherit_cargo="${RUST_MIN_VER-UNSET}"
                fi
            done
        }
        # shellcheck disable=SC1090
        source "${EBUILD}"
        printf 'AT_INHERIT=%s\n' "${at_inherit_cargo}"
        printf 'FINAL=%s\n' "${RUST_MIN_VER-UNSET}"
    )" || rc="${?}"

    assert_eq "0" "${rc}" "sourcing vaultwarden ebuild succeeds"

    at_inherit="$(sed --quiet 's/^AT_INHERIT=//p' <<< "${out}")"
    final_ver="$(sed --quiet 's/^FINAL=//p' <<< "${out}")"

    if [[ ! "${at_inherit}" =~ ^[0-9]+(\.[0-9]+)+$ ]]; then
        fail "RUST_MIN_VER not set to valid version at inherit cargo" \
            "(got '${at_inherit}')"
    fi
    assert_eq "${final_ver}" "${at_inherit}" \
        "RUST_MIN_VER at inherit cargo matches final RUST_MIN_VER"
}

test_vaultwarden_dependencies_and_pkg_setup() {
    local out rc=0

    out="$(
        set +euo pipefail
        export PN="vaultwarden" PV="${EBUILD_PV}" P="${EBUILD_P}"
        export FILESDIR="${EBUILD_DIR}/files"
        inherit() { :; }
        check-reqs_pkg_setup() { printf 'CHECK_REQS_PKG_SETUP\n'; }
        rust_pkg_setup() { printf 'RUST_PKG_SETUP\n'; }
        # shellcheck disable=SC1090
        source "${EBUILD}"
        printf 'EAPI=%s\n' "${EAPI-}"
        printf 'BDEPEND=%s\n' "${BDEPEND-}"
        printf 'RDEPEND=%s\n' "${RDEPEND-}"
        pkg_setup
    )" || rc="${?}"

    assert_eq "0" "${rc}" "sourcing ebuild and running pkg_setup succeeds"
    assert_contains "${out}" "EAPI=8" "vaultwarden ebuild uses EAPI=8"
    assert_contains "${out}" "virtual/pkgconfig" \
        "BDEPEND includes virtual/pkgconfig"
    assert_contains "${out}" "acct-user/vaultwarden" \
        "RDEPEND includes acct-user/vaultwarden"
    assert_contains "${out}" "acct-group/vaultwarden" \
        "RDEPEND includes acct-group/vaultwarden"
    assert_contains "${out}" "CHECK_REQS_PKG_SETUP" \
        "pkg_setup calls check-reqs_pkg_setup"
    assert_contains "${out}" "RUST_PKG_SETUP" \
        "pkg_setup calls rust_pkg_setup"
}

test_filesdir_entries_exist() {
    local -a refs=()
    local ref file

    mapfile -t refs < <(
        grep --extended-regexp --only-matching \
            '\$\{FILESDIR\}(/"|"/|/)[^[:space:]"'"'"']+' "${EBUILD}"
    )

    if (( ${#refs[@]} == 0 )); then
        fail "expected at least one FILESDIR reference in ${EBUILD}"
    fi

    for ref in "${refs[@]}"; do
        file="${ref#\$\{FILESDIR\}}"
        file="${file#\"}"
        file="${file#/}"
        file="${file#\"}"
        if [[ ! -f "${EBUILD_DIR}/files/${file}" ]]; then
            fail "missing FILESDIR file: ${EBUILD_DIR}/files/${file}"
        fi
    done
}

test_metadata_maintainer() {
    local metadata_file="${EBUILD_DIR}/metadata.xml"
    local content

    if [[ ! -f "${metadata_file}" ]]; then
        fail "missing metadata.xml at ${metadata_file}"
    fi
    content="$(cat "${metadata_file}")"

    assert_contains "${content}" "<email>compact-orb@compact-orb.ovh</email>" \
        "metadata.xml lists overlay maintainer email"
    assert_contains "${content}" "<name>Compact Orb</name>" \
        "metadata.xml lists overlay maintainer name"
    assert_not_contains "${content}" "me@rahil.rocks" \
        "metadata.xml omits upstream Gentoo maintainer me@rahil.rocks"
    assert_not_contains "${content}" "grobian@gentoo.org" \
        "metadata.xml omits upstream Gentoo maintainer grobian@gentoo.org"
}

test_git_crates_manifest_coverage() {
    local manifest_file="${EBUILD_DIR}/Manifest"
    local manifest_content ebuild_raw out rc=0
    local crate spec uri commit repo dist_name

    if [[ ! -f "${manifest_file}" ]]; then
        fail "missing Manifest at ${manifest_file}"
    fi
    manifest_content="$(cat "${manifest_file}")"
    ebuild_raw="$(cat "${EBUILD}")"

    out="$(
        set +euo pipefail
        export PN="vaultwarden" PV="${EBUILD_PV}" P="${EBUILD_P}"
        export FILESDIR="${EBUILD_DIR}/files"
        inherit() { :; }
        # shellcheck disable=SC1090
        source "${EBUILD}"
        for crate in "${!GIT_CRATES[@]}"; do
            printf '%s\t%s\n' "${crate}" "${GIT_CRATES[${crate}]}"
        done | LC_ALL=C sort
    )" || rc="${?}"

    assert_eq "0" "${rc}" "sourcing ebuild to inspect GIT_CRATES succeeds"
    if [[ -z "${out}" ]]; then
        return 0
    fi

    assert_contains "${ebuild_raw}" '${CARGO_CRATE_URIS}' \
        "ebuild with GIT_CRATES includes CARGO_CRATE_URIS in SRC_URI"

    while IFS=$'\t' read -r crate spec; do
        [[ -z "${crate}" ]] && continue
        IFS=';' read -r uri commit _ <<< "${spec}"
        uri="${uri%/}"
        uri="${uri%.git}"
        repo="${uri##*/}"
        if [[ ! "${commit}" =~ ^[0-9a-f]{40}$ ]]; then
            fail "invalid GIT_CRATES commit for ${crate}: ${commit}"
        fi
        dist_name="${repo}-${commit}.gh.tar.gz"
        assert_contains "${manifest_content}" "DIST ${dist_name} " \
            "Manifest contains DIST entry ${dist_name} for ${crate}"
    done <<< "${out}"
}

test_rust_min_ver_before_inherit_cargo
test_vaultwarden_dependencies_and_pkg_setup
test_filesdir_entries_exist
test_metadata_maintainer
test_git_crates_manifest_coverage
echo "All vaultwarden ebuild tests passed."
