#!/usr/bin/env bash
# Offline unit tests for net-vpn/windscribe-bin ebuild metadata.

set -euo pipefail

TESTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${TESTS_DIR}/.." && pwd)"
EBUILD_DIR="${REPO_ROOT}/net-vpn/windscribe-bin"

# shellcheck source=tests/lib/assert.sh
source "${TESTS_DIR}/lib/assert.sh"
# shellcheck source=tests/lib/ebuild-helpers.sh
source "${TESTS_DIR}/lib/ebuild-helpers.sh"

resolve_package_ebuild "${EBUILD_DIR}" "windscribe-bin"

test_windscribe_dependencies() {
    local bdepend rdepend rc=0

    bdepend="$(read_ebuild_var "${EBUILD}" "BDEPEND")" || rc="${?}"
    assert_eq "0" "${rc}" "sourcing ebuild for BDEPEND succeeds"

    rdepend="$(read_ebuild_var "${EBUILD}" "RDEPEND")" || rc="${?}"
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
