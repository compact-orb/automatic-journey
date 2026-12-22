#!/usr/bin/env bash
# Offline unit tests for net-vpn/windscribe-bin ebuild metadata.

set -euo pipefail

TESTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${TESTS_DIR}/.." && pwd)"
EBUILD_DIR="${REPO_ROOT}/net-vpn/windscribe-bin"

# shellcheck source=tests/lib/assert.sh
source "${TESTS_DIR}/lib/assert.sh"
# shellcheck source=.scripts/ebuild-common.sh
source "${REPO_ROOT}/.scripts/ebuild-common.sh"

if ! EBUILD="$(select_latest_ebuild "${EBUILD_DIR}" "windscribe-bin")" ||
    [[ -z "${EBUILD}" ]]; then
    fail "could not resolve windscribe-bin ebuild in ${EBUILD_DIR}"
fi
EBUILD_VERSION="$(extract_version "${EBUILD_DIR}" "${EBUILD}")"
EBUILD_PV="${EBUILD_VERSION%-r[0-9]*}"
EBUILD_P="windscribe-bin-${EBUILD_PV}"

read_ebuild_var() {
    local var_name="${1}"

    (
        set +euo pipefail
        export PV="${EBUILD_PV}" P="${EBUILD_P}" WORKDIR="/tmp"
        inherit() { :; }
        # shellcheck disable=SC1090
        source "${EBUILD}"
        printf '%s\n' "${!var_name-}"
    )
}

test_windscribe_dependencies() {
    local bdepend rdepend rc=0

    bdepend="$(read_ebuild_var "BDEPEND")" || rc="${?}"
    assert_eq "0" "${rc}" "sourcing ebuild for BDEPEND succeeds"

    rdepend="$(read_ebuild_var "RDEPEND")" || rc="${?}"
    assert_eq "0" "${rc}" "sourcing ebuild for RDEPEND succeeds"

    assert_contains "${bdepend}" "acct-group/windscribe" \
        "BDEPEND includes acct-group/windscribe for src_install fowners"
    assert_contains "${rdepend}" "acct-group/windscribe" \
        "RDEPEND retains acct-group/windscribe"
    assert_contains "${rdepend}" "acct-user/windscribe" \
        "RDEPEND retains acct-user/windscribe"
}

test_windscribe_dependencies
echo "All windscribe-bin ebuild tests passed."
