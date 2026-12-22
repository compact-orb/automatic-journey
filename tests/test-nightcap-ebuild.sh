#!/usr/bin/env bash
# Offline unit tests for games-util/nightcap ebuild metadata and hooks.

set -euo pipefail

TESTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${TESTS_DIR}/.." && pwd)"
EBUILD_DIR="${REPO_ROOT}/games-util/nightcap"

# shellcheck source=tests/lib/assert.sh
source "${TESTS_DIR}/lib/assert.sh"
# shellcheck source=.scripts/ebuild-common.sh
source "${REPO_ROOT}/.scripts/ebuild-common.sh"

if ! EBUILD="$(select_latest_ebuild "${EBUILD_DIR}" "nightcap")" ||
    [[ -z "${EBUILD}" ]]; then
    fail "could not resolve nightcap ebuild in ${EBUILD_DIR}"
fi
EBUILD_VERSION="$(extract_version "${EBUILD_DIR}" "${EBUILD}")"
EBUILD_PV="${EBUILD_VERSION%-r[0-9]*}"
EBUILD_P="nightcap-${EBUILD_PV}"

test_bdepend_declarations() {
    local out rc=0

    out="$(
        set +euo pipefail
        export PV="${EBUILD_PV}" P="${EBUILD_P}"
        inherit() { :; }
        # shellcheck disable=SC1090
        source "${EBUILD}"
        printf '%s\n' "${BDEPEND-}"
    )" || rc="${?}"

    assert_eq "0" "${rc}" "sourcing ebuild for BDEPEND succeeds"
    assert_contains "${out}" "dev-libs/libxml2" \
        "BDEPEND includes dev-libs/libxml2 for xmllint"
    assert_contains "${out}" "virtual/pkgconfig" \
        "BDEPEND includes virtual/pkgconfig"
    assert_not_contains "${out}" "llvm-core/lld" \
        "BDEPEND omits llvm-core/lld"
}

test_common_depend_and_derived_deps() {
    local out rc=0

    out="$(
        set +euo pipefail
        export PV="${EBUILD_PV}" P="${EBUILD_P}"
        inherit() { :; }
        # shellcheck disable=SC1090
        source "${EBUILD}"
        printf 'COMMON_DEPEND:\n%s\n' "${COMMON_DEPEND-}"
        printf 'RDEPEND:\n%s\n' "${RDEPEND-}"
        printf 'DEPEND:\n%s\n' "${DEPEND-}"
    )" || rc="${?}"

    assert_eq "0" "${rc}" "sourcing ebuild for COMMON_DEPEND succeeds"

    local common_dep rdepend depend
    common_dep="$(
        sed -n '/^COMMON_DEPEND:$/,/^RDEPEND:$/p' <<< "${out}"
    )"
    rdepend="$(
        sed -n '/^RDEPEND:$/,/^DEPEND:$/p' <<< "${out}"
    )"
    depend="$(
        sed -n '/^DEPEND:$/,$p' <<< "${out}"
    )"

    assert_contains "${common_dep}" "media-libs/libpng:0=" \
        "COMMON_DEPEND includes media-libs/libpng:0="
    assert_contains "${common_dep}" ">=gui-libs/libadwaita-1.6:1" \
        "COMMON_DEPEND constrains >=gui-libs/libadwaita-1.6:1"
    assert_contains "${common_dep}" ">=media-libs/libsdl3-3.4" \
        "COMMON_DEPEND constrains >=media-libs/libsdl3-3.4"

    assert_contains "${rdepend}" "media-libs/libpng:0=" \
        "RDEPEND inherits media-libs/libpng:0="
    assert_contains "${rdepend}" ">=gui-libs/libadwaita-1.6:1" \
        "RDEPEND inherits >=gui-libs/libadwaita-1.6:1"
    assert_contains "${rdepend}" ">=media-libs/libsdl3-3.4" \
        "RDEPEND inherits >=media-libs/libsdl3-3.4"

    assert_contains "${depend}" "media-libs/libpng:0=" \
        "DEPEND inherits media-libs/libpng:0="
    assert_contains "${depend}" ">=gui-libs/libadwaita-1.6:1" \
        "DEPEND inherits >=gui-libs/libadwaita-1.6:1"
    assert_contains "${depend}" ">=media-libs/libsdl3-3.4" \
        "DEPEND inherits >=media-libs/libsdl3-3.4"
}

test_src_configure_flags() {
    local out rc=0

    out="$(
        set +euo pipefail
        export PV="${EBUILD_PV}" P="${EBUILD_P}"
        inherit() { :; }
        cmake_src_configure() {
            printf 'CMAKE_SRC_CONFIGURE_CALLED\n'
            local arg
            # shellcheck disable=SC2154
            for arg in "${mycmakeargs[@]}"; do
                printf 'CMAKE_ARG:%s\n' "${arg}"
            done
        }
        # shellcheck disable=SC1090
        source "${EBUILD}"
        src_configure
    )" || rc="${?}"

    assert_eq "0" "${rc}" "src_configure exits 0"
    assert_contains "${out}" "CMAKE_SRC_CONFIGURE_CALLED" \
        "src_configure delegates to cmake_src_configure"
    assert_contains "${out}" "CMAKE_ARG:-DBUILD_TESTING=OFF" \
        "src_configure passes -DBUILD_TESTING=OFF"
    assert_contains "${out}" \
        "CMAKE_ARG:-DMOCKTAIL_BUILD_FREEBSD_SOCKET_HELPER=OFF" \
        "src_configure disables FreeBSD socket helper"
}

test_bdepend_declarations
test_common_depend_and_derived_deps
test_src_configure_flags
echo "All nightcap ebuild tests passed."
