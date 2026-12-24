#!/usr/bin/env bash
# Offline unit tests for app-admin/vaultwarden ebuild metadata.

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

inspect_vaultwarden_ebuild() {
    (
        set +euo pipefail
        export PN="vaultwarden" PV="${EBUILD_PV}" P="${EBUILD_P}"
        export FILESDIR="${EBUILD_DIR}/files" WORKDIR="/tmp"
        cargo_inherited=0
        rust_min_at_inherit=""
        inherit() {
            local eclass
            for eclass in "${@}"; do
                if [[ "${eclass}" == "cargo" ]]; then
                    cargo_inherited=1
                    rust_min_at_inherit="${RUST_MIN_VER-}"
                fi
            done
        }
        # shellcheck disable=SC1090
        source "${EBUILD}"
        printf 'CARGO_INHERITED=%s\n' "${cargo_inherited}"
        printf 'RUST_MIN_AT_INHERIT=%s\n' "${rust_min_at_inherit}"
        printf 'RUST_MIN_FINAL=%s\n' "${RUST_MIN_VER-}"
        printf 'BDEPEND=%s\n' "${BDEPEND-}"
    )
}

test_vaultwarden_rust_min_ver_pre_inherit() {
    local meta rc=0
    local cargo_inherited rust_at_inherit rust_final bdepend

    meta="$(inspect_vaultwarden_ebuild)" || rc="${?}"
    assert_eq "0" "${rc}" "sourcing vaultwarden ebuild succeeds"

    cargo_inherited="$(
        awk -F'=' '$1 == "CARGO_INHERITED" { print $2 }' <<< "${meta}"
    )"
    rust_at_inherit="$(
        awk -F'=' '$1 == "RUST_MIN_AT_INHERIT" { print $2 }' <<< "${meta}"
    )"
    rust_final="$(
        awk -F'=' '$1 == "RUST_MIN_FINAL" { print $2 }' <<< "${meta}"
    )"
    bdepend="$(
        awk -F'=' '$1 == "BDEPEND" { print $2 }' <<< "${meta}"
    )"

    assert_eq "1" "${cargo_inherited}" "vaultwarden ebuild inherits cargo"
    if [[ ! "${rust_at_inherit}" =~ ^[0-9]+(\.[0-9]+)+$ ]]; then
        fail "RUST_MIN_VER unset before inherit cargo (${rust_at_inherit})"
    fi
    assert_eq "${rust_final}" "${rust_at_inherit}" \
        "RUST_MIN_VER at inherit cargo matches final RUST_MIN_VER"
    assert_contains "${bdepend}" "virtual/pkgconfig" \
        "BDEPEND retains virtual/pkgconfig"
}

test_vaultwarden_rust_min_ver_pre_inherit
echo "All vaultwarden ebuild tests passed."
