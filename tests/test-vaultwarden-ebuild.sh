#!/usr/bin/env bash
# Offline unit tests for app-admin/vaultwarden ebuild and metadata.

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

test_rust_min_ver_before_inherit() {
    local out rust_min_ver rc=0

    out="$(
        set +euo pipefail
        export PN="vaultwarden" PV="${EBUILD_PV}" P="${EBUILD_P}"
        inherit() {
            printf 'INHERIT_ARGS:%s\n' "$*"
            printf 'RUST_MIN_VER_AT_INHERIT:%s\n' "${RUST_MIN_VER-}"
        }
        # shellcheck disable=SC1090
        source "${EBUILD}"
    )" || rc="${?}"

    assert_eq "0" "${rc}" "sourcing vaultwarden ebuild succeeds"
    assert_contains "${out}" "INHERIT_ARGS:" "inherit is called"
    assert_contains "${out}" "cargo" "ebuild inherits cargo"

    rust_min_ver="$(
        sed --quiet 's/^RUST_MIN_VER_AT_INHERIT://p' <<< "${out}"
    )"
    if [[ ! "${rust_min_ver}" =~ ^[0-9]+(\.[0-9]+)+$ ]]; then
        fail "RUST_MIN_VER must be set before inherit (got: ${rust_min_ver})"
    fi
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

test_rust_min_ver_before_inherit
test_filesdir_entries_exist
test_metadata_maintainer
echo "All vaultwarden ebuild tests passed."
