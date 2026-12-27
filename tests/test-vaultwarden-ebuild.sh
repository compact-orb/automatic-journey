#!/usr/bin/env bash
# Offline unit tests for app-admin/vaultwarden ebuild metadata and hooks.

set -euo pipefail

TESTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${TESTS_DIR}/.." && pwd)"
EBUILD_DIR="${REPO_ROOT}/app-admin/vaultwarden"

# shellcheck source=tests/lib/assert.sh
source "${TESTS_DIR}/lib/assert.sh"
# shellcheck source=tests/lib/ebuild-helpers.sh
source "${TESTS_DIR}/lib/ebuild-helpers.sh"

resolve_package_ebuild "${EBUILD_DIR}" "vaultwarden"

_pkg_setup_probe_cb() {
    check-reqs_pkg_setup() { printf 'CHECK_REQS_PKG_SETUP\n'; }
    rust_pkg_setup() { printf 'RUST_PKG_SETUP\n'; }
    # shellcheck disable=SC1090
    source "${EBUILD}"
    printf 'EAPI=%s\n' "${EAPI-}"
    printf 'BEGIN_BDEPEND\n%s\nEND_BDEPEND\n' "${BDEPEND-}"
    printf 'BEGIN_RDEPEND\n%s\nEND_RDEPEND\n' "${RDEPEND-}"
    pkg_setup
}

test_vaultwarden_dependencies_and_pkg_setup() {
    local out bdepend rdepend rc=0

    out="$(
        run_ebuild_subshell "vaultwarden" "${EBUILD_PV}" \
            "${EBUILD_DIR}/files" _pkg_setup_probe_cb
    )" || rc="${?}"

    bdepend="$(
        sed --quiet '/^BEGIN_BDEPEND$/,/^END_BDEPEND$/p' <<< "${out}"
    )"
    rdepend="$(
        sed --quiet '/^BEGIN_RDEPEND$/,/^END_RDEPEND$/p' <<< "${out}"
    )"

    assert_eq "0" "${rc}" "sourcing ebuild and running pkg_setup succeeds"
    assert_contains "${out}" "EAPI=8" "vaultwarden ebuild uses EAPI=8"
    assert_contains "${bdepend}" "acct-group/vaultwarden" \
        "BDEPEND includes acct-group/vaultwarden"
    assert_contains "${bdepend}" "acct-user/vaultwarden" \
        "BDEPEND includes acct-user/vaultwarden"
    assert_contains "${bdepend}" "virtual/pkgconfig" \
        "BDEPEND includes virtual/pkgconfig"
    assert_contains "${rdepend}" "acct-user/vaultwarden" \
        "RDEPEND includes acct-user/vaultwarden"
    assert_contains "${rdepend}" "acct-group/vaultwarden" \
        "RDEPEND includes acct-group/vaultwarden"
    assert_contains "${out}" "CHECK_REQS_PKG_SETUP" \
        "pkg_setup calls check-reqs_pkg_setup"
    assert_contains "${out}" "RUST_PKG_SETUP" \
        "pkg_setup calls rust_pkg_setup"
}

_src_prepare_db_fail_cb() {
    local work="${1}"

    export T="${work}/missing"
    default() { :; }
    use() { [[ "${1}" == "mysql" ]]; }
    die() { printf 'DIE_CALLED\n'; exit 42; }
    # shellcheck disable=SC1090
    source "${EBUILD}"
    src_prepare 2>&1
}

test_src_prepare_dies_when_db_conf_write_fails() {
    local work out rc=0

    work="$(mktemp --directory)"
    out="$(
        run_ebuild_subshell "vaultwarden" "${EBUILD_PV}" \
            "${EBUILD_DIR}/files" _src_prepare_db_fail_cb "${work}"
    )" || rc="${?}"
    rm --force --recursive "${work}"

    assert_eq "42" "${rc}" \
        "src_prepare aborts via die when writing db.conf fails"
    assert_contains "${out}" "DIE_CALLED" \
        "src_prepare invokes die when cat cannot write db.conf"
}

test_metadata_upstream_exclusions() {
    local metadata_file="${EBUILD_DIR}/metadata.xml"
    local content

    assert_metadata_maintainer "${EBUILD_DIR}"
    content="$(cat "${metadata_file}")"

    assert_not_contains "${content}" "me@rahil.rocks" \
        "metadata.xml omits upstream Gentoo maintainer me@rahil.rocks"
    assert_not_contains "${content}" "grobian@gentoo.org" \
        "metadata.xml omits upstream Gentoo maintainer grobian@gentoo.org"
}

_git_crates_probe_cb() {
    local crate
    # shellcheck disable=SC1090
    source "${EBUILD}"
    for crate in "${!GIT_CRATES[@]}"; do
        printf '%s\t%s\n' "${crate}" "${GIT_CRATES[${crate}]}"
    done | LC_ALL=C sort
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
        run_ebuild_subshell "vaultwarden" "${EBUILD_PV}" \
            "${EBUILD_DIR}/files" _git_crates_probe_cb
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

test_systemd_unit_invariants() {
    local unit_file="${EBUILD_DIR}/files/vaultwarden-1.33.2.service"
    local content

    if [[ ! -f "${unit_file}" ]]; then
        fail "missing systemd unit at ${unit_file}"
    fi
    content="$(cat "${unit_file}")"

    assert_contains "${content}" "Restart=on-failure" \
        "vaultwarden service keeps Restart=on-failure invariant"
    assert_contains "${content}" "RestartSec=5s" \
        "vaultwarden service keeps RestartSec=5s invariant"
    assert_contains "${content}" "ProtectSystem=strict" \
        "vaultwarden service keeps ProtectSystem=strict invariant"
    assert_contains "${content}" "LogsDirectory=%N" \
        "vaultwarden service keeps LogsDirectory=%N invariant"
    assert_contains "${content}" "LogsDirectoryMode=0750" \
        "vaultwarden service keeps LogsDirectoryMode=0750 invariant"
    assert_contains "${content}" "ReadWritePaths=/var/lib/%N" \
        "vaultwarden service keeps ReadWritePaths=/var/lib/%N invariant"
    assert_not_contains "${content}" "-/var/log/%N/%N.log" \
        "vaultwarden service omits file-level ReadWritePaths log entry"
}

assert_rust_min_ver_before_inherit_cargo "${EBUILD}" "vaultwarden"
test_vaultwarden_dependencies_and_pkg_setup
test_src_prepare_dies_when_db_conf_write_fails
assert_filesdir_entries_exist "${EBUILD}" "${EBUILD_DIR}" "vaultwarden"
test_metadata_upstream_exclusions
test_git_crates_manifest_coverage
test_systemd_unit_invariants
echo "All vaultwarden ebuild tests passed."
