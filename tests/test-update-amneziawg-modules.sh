#!/usr/bin/env bash
# Offline unit tests for .scripts/update-amneziawg-modules.sh.

set -euo pipefail

TESTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${TESTS_DIR}/.." && pwd)"
SCRIPT_DIR="${REPO_ROOT}/.scripts"
REAL_GIT="$(command -v git)"

# shellcheck source=tests/lib/assert.sh
source "${TESTS_DIR}/lib/assert.sh"
# shellcheck source=tests/lib/git-helpers.sh
source "${TESTS_DIR}/lib/git-helpers.sh"
# shellcheck source=tests/lib/mock-curl.sh
source "${TESTS_DIR}/lib/mock-curl.sh"
# shellcheck source=tests/lib/mock-git.sh
source "${TESTS_DIR}/lib/mock-git.sh"

TMP_DIR="$(mktemp --directory)"
trap 'rm --force --recursive "${TMP_DIR}"' EXIT

setup_amneziawg_work() {
    local work="${1}"
    local repo_dir="${work}/repo"
    local pkg_dir="${repo_dir}/net-vpn/amneziawg-modules"
    local fixtures_dir="${work}/fixtures"

    setup_mock_updater_repo "${SCRIPT_DIR}" "${repo_dir}" \
        "update-amneziawg-modules.sh"
    mkdir --parents "${pkg_dir}" "${fixtures_dir}"
    install_mock_curl "${work}/bin"

    printf 'EAPI=8\n# amneziawg template\n' \
        > "${pkg_dir}/amneziawg-modules-1.0.0.ebuild"
    printf 'DIST amneziawg-modules-1.0.0.tar.gz 10 BLAKE2B aa SHA512 bb\n' \
        > "${pkg_dir}/Manifest"
    printf 'amneziawg-tarball-payload\n' > "${fixtures_dir}/v2.0.0-1.tar.gz"
    install_mock_git "${work}/bin" "${REAL_GIT}"
}

test_amneziawg_download_failure_atomic() {
    local work="${TMP_DIR}/awg-fail"
    local pkg_dir="${work}/repo/net-vpn/amneziawg-modules"
    local rc=0

    setup_amneziawg_work "${work}"
    cp "${pkg_dir}/Manifest" "${work}/Manifest.orig"

    CURL_FIXTURES_DIR="${work}/fixtures" \
    CURL_SHOULD_FAIL=1 \
    NET_CURL_RETRIES=0 \
    NET_RETRY_DELAY=0 \
    PATH="${work}/bin:${PATH}" \
        "${work}/repo/.scripts/update-amneziawg-modules.sh" "v2.0.0-1" \
        >/dev/null 2>&1 || rc="${?}"

    if (( rc == 0 )); then
        fail "update-amneziawg-modules.sh should fail when curl fails"
    fi
    if [[ ! -f "${pkg_dir}/amneziawg-modules-1.0.0.ebuild" ]]; then
        fail "update-amneziawg-modules.sh removed old ebuild on failure"
    fi
    if [[ -e "${pkg_dir}/amneziawg-modules-2.0.0_p1.ebuild" ]]; then
        fail "update-amneziawg-modules.sh created new ebuild on failure"
    fi
    if ! cmp --quiet "${work}/Manifest.orig" "${pkg_dir}/Manifest"; then
        fail "update-amneziawg-modules.sh modified Manifest on failure"
    fi
}

test_amneziawg_happy_path() {
    local work="${TMP_DIR}/awg-ok"
    local pkg_dir="${work}/repo/net-vpn/amneziawg-modules"
    local expected_manifest="${work}/Manifest.expected"

    local sha="aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
    local ls_out="${sha}\trefs/tags/v2.0.0-1\n"

    setup_amneziawg_work "${work}"

    CURL_FIXTURES_DIR="${work}/fixtures" \
    MOCK_GIT_LS_REMOTE_OUT="${ls_out}" \
    NET_CURL_RETRIES=0 \
    NET_GIT_RETRIES=1 \
    NET_RETRY_DELAY=0 \
    PATH="${work}/bin:${PATH}" \
        "${work}/repo/.scripts/update-amneziawg-modules.sh" >/dev/null

    if [[ -e "${pkg_dir}/amneziawg-modules-1.0.0.ebuild" ]]; then
        fail "update-amneziawg-modules.sh did not remove old ebuild"
    fi
    if [[ ! -f "${pkg_dir}/amneziawg-modules-2.0.0_p1.ebuild" ]]; then
        fail "update-amneziawg-modules.sh did not create new ebuild"
    fi
    expected_dist_line "${work}/fixtures/v2.0.0-1.tar.gz" \
        "amneziawg-modules-2.0.0_p1.tar.gz" > "${expected_manifest}"
    if ! cmp --quiet "${expected_manifest}" "${pkg_dir}/Manifest"; then
        fail "update-amneziawg-modules.sh produced unexpected Manifest"
    fi
}

test_amneziawg_download_failure_atomic
test_amneziawg_happy_path
echo "All update-amneziawg-modules tests passed."
