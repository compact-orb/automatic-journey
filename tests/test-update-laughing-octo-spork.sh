#!/usr/bin/env bash
# Offline unit tests for .scripts/update-laughing-octo-spork.sh.

set -euo pipefail

TESTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${TESTS_DIR}/.." && pwd)"
SCRIPT_DIR="${REPO_ROOT}/.scripts"
REAL_GIT="$(command -v git)"
PKG="laughing-octo-spork"
UPDATER="update-${PKG}.sh"

# shellcheck source=tests/lib/assert.sh
source "${TESTS_DIR}/lib/assert.sh"
# shellcheck source=tests/lib/git-helpers.sh
source "${TESTS_DIR}/lib/git-helpers.sh"
# shellcheck source=tests/lib/mock-curl.sh
source "${TESTS_DIR}/lib/mock-curl.sh"
# shellcheck source=tests/lib/mock-gh.sh
source "${TESTS_DIR}/lib/mock-gh.sh"
# shellcheck source=tests/lib/mock-git.sh
source "${TESTS_DIR}/lib/mock-git.sh"

TMP_DIR="$(mktemp --directory)"
trap 'rm --force --recursive "${TMP_DIR}"' EXIT

setup_los_work() {
    local work="${1}"
    local repo_dir="${work}/repo"
    local pkg_dir="${repo_dir}/net-misc/${PKG}"
    local fixtures_dir="${work}/fixtures"

    setup_mock_updater_repo "${SCRIPT_DIR}" "${repo_dir}" "${UPDATER}"
    mkdir --parents "${pkg_dir}" "${fixtures_dir}"
    install_mock_curl "${work}/bin"

    printf 'EAPI=8\n# %s template\n' "${PKG}" \
        > "${pkg_dir}/${PKG}-0.2.0.ebuild"
    printf 'DIST %s-0.2.0.tar.gz 10 BLAKE2B aa SHA512 bb\n' "${PKG}" \
        > "${pkg_dir}/Manifest"
    printf '%s-tarball-payload\n' "${PKG}" > "${fixtures_dir}/v0.3.0.tar.gz"
    install_mock_git "${work}/bin" "${REAL_GIT}"
}

test_los_download_failure_atomic() {
    local work="${TMP_DIR}/los-fail"
    local pkg_dir="${work}/repo/net-misc/${PKG}"
    local rc=0

    setup_los_work "${work}"
    cp "${pkg_dir}/Manifest" "${work}/Manifest.orig"

    CURL_FIXTURES_DIR="${work}/fixtures" \
    CURL_SHOULD_FAIL=1 \
    NET_CURL_RETRIES=0 \
    NET_RETRY_DELAY=0 \
    PATH="${work}/bin:${PATH}" \
        "${work}/repo/.scripts/${UPDATER}" "v0.3.0" \
        >/dev/null 2>&1 || rc="${?}"

    if (( rc == 0 )); then
        fail "${UPDATER} should fail when curl fails"
    fi
    if [[ ! -f "${pkg_dir}/${PKG}-0.2.0.ebuild" ]]; then
        fail "${UPDATER} removed old ebuild on failure"
    fi
    if [[ -e "${pkg_dir}/${PKG}-0.3.0.ebuild" ]]; then
        fail "${UPDATER} created new ebuild on failure"
    fi
    if ! cmp --quiet "${work}/Manifest.orig" "${pkg_dir}/Manifest"; then
        fail "${UPDATER} modified Manifest on failure"
    fi
}

test_los_happy_path_and_tag_resolution() {
    local work="${TMP_DIR}/los-ok"
    local pkg_dir="${work}/repo/net-misc/${PKG}"
    local expected_manifest="${work}/Manifest.expected"

    local sha="bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
    local ls_out="${sha}\trefs/tags/v0.2.0\n"
    ls_out+="${sha}\trefs/tags/v0.3.0\n"
    ls_out+="${sha}\trefs/tags/notes-2026\n"

    setup_los_work "${work}"

    CURL_FIXTURES_DIR="${work}/fixtures" \
    MOCK_GIT_LS_REMOTE_OUT="${ls_out}" \
    NET_CURL_RETRIES=0 \
    NET_GIT_RETRIES=1 \
    NET_RETRY_DELAY=0 \
    PATH="${work}/bin:${PATH}" \
        "${work}/repo/.scripts/${UPDATER}" >/dev/null

    if [[ -e "${pkg_dir}/${PKG}-0.2.0.ebuild" ]]; then
        fail "${UPDATER} did not remove old ebuild"
    fi
    if [[ ! -f "${pkg_dir}/${PKG}-0.3.0.ebuild" ]]; then
        fail "${UPDATER} did not create new ebuild"
    fi
    assert_contains "$(cat "${pkg_dir}/${PKG}-0.3.0.ebuild")" \
        "# ${PKG} template" \
        "${UPDATER} copied template ebuild contents"

    expected_dist_line "${work}/fixtures/v0.3.0.tar.gz" \
        "${PKG}-0.3.0.tar.gz" > "${expected_manifest}"
    if ! cmp --quiet "${expected_manifest}" "${pkg_dir}/Manifest"; then
        fail "${UPDATER} produced unexpected Manifest"
    fi
}

test_los_up_to_date_skip() {
    local work="${TMP_DIR}/los-skip"
    local curl_log="${work}/curl.log"
    local output

    setup_los_work "${work}"
    : > "${curl_log}"

    output="$(
        CURL_FIXTURES_DIR="${work}/fixtures" \
        CURL_LOG="${curl_log}" \
        NET_CURL_RETRIES=0 \
        NET_RETRY_DELAY=0 \
        PATH="${work}/bin:${PATH}" \
            "${work}/repo/.scripts/${UPDATER}" "v0.2.0"
    )"

    assert_contains "${output}" "${PKG} is already up to date (0.2.0)." \
        "${UPDATER} reports up-to-date status"
    assert_eq "" "$(cat "${curl_log}")" \
        "${UPDATER} skips curl when already up to date"
}

test_los_revisioned_upgrade_and_skip() {
    local work="${TMP_DIR}/los-rev"
    local pkg_dir="${work}/repo/net-misc/${PKG}"
    local curl_log="${work}/curl.log"
    local output

    setup_los_work "${work}"
    rm --force "${pkg_dir}/${PKG}-0.2.0.ebuild"
    cat << 'EOF' > "${pkg_dir}/${PKG}-0.1.0-r3.ebuild"
EAPI=8
pkg_postinst() {
    # migration guard marker
    ver_test "${v}" -lt 0.1.0-r3
}
EOF
    printf '%s-v0.2.0-payload\n' "${PKG}" > "${work}/fixtures/v0.2.0.tar.gz"
    : > "${curl_log}"

    output="$(
        CURL_FIXTURES_DIR="${work}/fixtures" \
        CURL_LOG="${curl_log}" \
        NET_CURL_RETRIES=0 \
        NET_RETRY_DELAY=0 \
        PATH="${work}/bin:${PATH}" \
            "${work}/repo/.scripts/${UPDATER}" "v0.1.0"
    )"
    assert_contains "${output}" "${PKG} is already up to date (0.1.0)." \
        "${UPDATER} skips revisioned ebuild matching target version"
    assert_eq "" "$(cat "${curl_log}")" \
        "${UPDATER} skips curl on revisioned up-to-date ebuild"

    CURL_FIXTURES_DIR="${work}/fixtures" \
    NET_CURL_RETRIES=0 \
    NET_RETRY_DELAY=0 \
    PATH="${work}/bin:${PATH}" \
        "${work}/repo/.scripts/${UPDATER}" "v0.2.0" >/dev/null

    if [[ -e "${pkg_dir}/${PKG}-0.1.0-r3.ebuild" ]]; then
        fail "${UPDATER} did not remove old revisioned ebuild"
    fi
    if [[ ! -f "${pkg_dir}/${PKG}-0.2.0.ebuild" ]]; then
        fail "${UPDATER} did not create unrevisioned 0.2.0 ebuild"
    fi
    assert_contains "$(cat "${pkg_dir}/${PKG}-0.2.0.ebuild")" \
        'ver_test "${v}" -lt 0.1.0-r3' \
        "${UPDATER} preserved pkg_postinst across revision reset"
}

test_los_pr_branch_skip() {
    local work="${TMP_DIR}/los-pr"
    local repo_dir="${work}/repo"
    local origin_dir="${work}/origin.git"
    local pkg_dir="${repo_dir}/net-misc/${PKG}"
    local curl_log="${work}/curl.log"
    local branch="auto-update/${PKG}"
    local output

    init_test_repo_with_origin "${repo_dir}" "${origin_dir}"
    setup_mock_updater_repo "${SCRIPT_DIR}" "${repo_dir}" "${UPDATER}"
    mkdir --parents "${pkg_dir}" "${work}/fixtures"
    install_mock_curl "${work}/bin"
    printf 'EAPI=8\n' > "${pkg_dir}/${PKG}-0.1.0-r3.ebuild"
    printf 'DIST %s-0.1.0.tar.gz 10 BLAKE2B aa SHA512 bb\n' "${PKG}" \
        > "${pkg_dir}/Manifest"
    git -C "${repo_dir}" add --all
    git -C "${repo_dir}" commit --message="initial" --quiet
    git -C "${repo_dir}" push --quiet origin main

    push_pr_branch_ebuild "${repo_dir}" "${branch}" \
        "net-misc/${PKG}" "${PKG}-0.1.0-r3.ebuild" "${PKG}-0.2.0.ebuild"
    install_mock_gh "${work}/bin"
    : > "${curl_log}"

    output="$(
        CURL_FIXTURES_DIR="${work}/fixtures" \
        CURL_LOG="${curl_log}" \
        GITHUB_REPOSITORY="owner/repo" \
        MOCK_GH_PR_OUT="44" \
        NET_CURL_RETRIES=0 \
        NET_GIT_RETRIES=1 \
        NET_RETRY_DELAY=0 \
        PATH="${work}/bin:${PATH}" \
        PR_BRANCH="${branch}" \
            "${repo_dir}/.scripts/${UPDATER}" "v0.2.0"
    )"
    assert_contains "${output}" \
        "already up to date on origin/${branch} (0.2.0)" \
        "${UPDATER} reports PR_BRANCH skip"
    assert_eq "" "$(cat "${curl_log}")" \
        "${UPDATER} skips curl when PR_BRANCH already has target version"
}

test_los_download_failure_atomic
test_los_happy_path_and_tag_resolution
test_los_up_to_date_skip
test_los_revisioned_upgrade_and_skip
test_los_pr_branch_skip
echo "All update-${PKG} tests passed."
