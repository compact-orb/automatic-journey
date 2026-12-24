#!/usr/bin/env bash
# Offline regression tests for games-util/mcpelauncher* ebuild dependencies.

set -euo pipefail

TESTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${TESTS_DIR}/.." && pwd)"
UI_DIR="${REPO_ROOT}/games-util/mcpelauncher-ui-qt"
LAUNCHER_DIR="${REPO_ROOT}/games-util/mcpelauncher"

# shellcheck source=tests/lib/assert.sh
source "${TESTS_DIR}/lib/assert.sh"
# shellcheck source=.scripts/ebuild-common.sh
source "${REPO_ROOT}/.scripts/ebuild-common.sh"

if ! UI_EBUILD="$(
    select_latest_ebuild "${UI_DIR}" "mcpelauncher-ui-qt"
)" || [[ -z "${UI_EBUILD}" ]]; then
    fail "could not resolve mcpelauncher-ui-qt ebuild in ${UI_DIR}"
fi

if ! LAUNCHER_EBUILD="$(
    select_latest_ebuild "${LAUNCHER_DIR}" "mcpelauncher"
)" || [[ -z "${LAUNCHER_EBUILD}" ]]; then
    fail "could not resolve mcpelauncher ebuild in ${LAUNCHER_DIR}"
fi

read_ebuild_var() {
    local ebuild="${1}"
    local var_name="${2}"

    (
        set +euo pipefail
        inherit() { :; }
        # shellcheck disable=SC1090
        source "${ebuild}"
        printf '%s\n' "${!var_name-}"
    )
}

normalize_atoms() {
    tr -s '[:space:]' '\n' <<< "${1}" | sed '/^$/d'
}

assert_dep_atom() {
    local dep_str="${1}"
    local atom="${2}"
    local label="${3}"
    local atoms

    atoms="$(normalize_atoms "${dep_str}")"
    if ! grep --fixed-strings --line-regexp --quiet -- "${atom}" \
        <<< "${atoms}"; then
        printf 'FAIL (%s): expected exact atom %q\n' "${label}" "${atom}" >&2
        printf 'Atoms were:\n%s\n' "${atoms}" >&2
        exit 1
    fi
}

assert_deps_sorted() {
    local dep_str="${1}"
    local label="${2}"
    local atoms sorted

    atoms="$(normalize_atoms "${dep_str}")"
    sorted="$(LC_ALL=C sort <<< "${atoms}")"
    assert_eq "${sorted}" "${atoms}" "${label}"
}

test_mcpelauncher_ui_qt_deps() {
    local bdepend depend idepend rdepend atom
    local -a required_depend=(
        "dev-cpp/abseil-cpp:="
        "dev-libs/libzip:="
        "dev-libs/openssl:="
        "dev-libs/protobuf:="
        "dev-qt/qtbase:6[concurrent,gui,widgets]"
        "dev-qt/qtdeclarative:6"
        "dev-qt/qtsvg:6"
        "dev-qt/qtwebengine:6[widgets]"
        "net-misc/curl"
        "virtual/zlib:="
    )

    bdepend="$(read_ebuild_var "${UI_EBUILD}" "BDEPEND")"
    depend="$(read_ebuild_var "${UI_EBUILD}" "DEPEND")"
    idepend="$(read_ebuild_var "${UI_EBUILD}" "IDEPEND")"
    rdepend="$(read_ebuild_var "${UI_EBUILD}" "RDEPEND")"

    assert_dep_atom "${bdepend}" "virtual/pkgconfig" \
        "mcpelauncher-ui-qt BDEPEND includes virtual/pkgconfig"
    assert_dep_atom "${idepend}" "dev-util/desktop-file-utils" \
        "mcpelauncher-ui-qt IDEPEND includes dev-util/desktop-file-utils"

    for atom in "${required_depend[@]}"; do
        assert_dep_atom "${depend}" "${atom}" \
            "mcpelauncher-ui-qt DEPEND includes ${atom}"
        assert_dep_atom "${rdepend}" "${atom}" \
            "mcpelauncher-ui-qt RDEPEND inherits ${atom}"
    done

    assert_deps_sorted "${depend}" \
        "mcpelauncher-ui-qt DEPEND atoms are sorted"
}

test_mcpelauncher_deps() {
    local bdepend depend rdepend atom
    local -a required_depend=(
        "dev-libs/libuv:="
        "dev-qt/qtbase:6[gui,widgets]"
        "dev-qt/qtdeclarative:6"
        "dev-qt/qtwebengine:6[widgets]"
        "media-libs/libpng:="
        "sys-libs/zlib:="
    )

    bdepend="$(read_ebuild_var "${LAUNCHER_EBUILD}" "BDEPEND")"
    depend="$(read_ebuild_var "${LAUNCHER_EBUILD}" "DEPEND")"
    rdepend="$(read_ebuild_var "${LAUNCHER_EBUILD}" "RDEPEND")"

    assert_dep_atom "${bdepend}" "virtual/pkgconfig" \
        "mcpelauncher BDEPEND includes virtual/pkgconfig"

    for atom in "${required_depend[@]}"; do
        assert_dep_atom "${depend}" "${atom}" \
            "mcpelauncher DEPEND includes ${atom}"
        assert_dep_atom "${rdepend}" "${atom}" \
            "mcpelauncher RDEPEND inherits ${atom}"
    done

    assert_dep_atom "${rdepend}" "games-util/mcpelauncher-ui-qt" \
        "mcpelauncher RDEPEND includes games-util/mcpelauncher-ui-qt"

    assert_deps_sorted "${bdepend}" \
        "mcpelauncher BDEPEND atoms are sorted"
    assert_deps_sorted "${depend}" \
        "mcpelauncher DEPEND atoms are sorted"
}

test_mcpelauncher_git_branch() {
    local ui_branch launcher_branch

    ui_branch="$(read_ebuild_var "${UI_EBUILD}" "EGIT_BRANCH")"
    launcher_branch="$(read_ebuild_var "${LAUNCHER_EBUILD}" "EGIT_BRANCH")"

    assert_eq "qt6" "${ui_branch}" \
        "mcpelauncher-ui-qt sets EGIT_BRANCH=qt6"
    assert_eq "qt6" "${launcher_branch}" \
        "mcpelauncher sets EGIT_BRANCH=qt6"
}

test_mcpelauncher_ui_qt_deps
test_mcpelauncher_deps
test_mcpelauncher_git_branch
echo "All mcpelauncher ebuild tests passed."
