#!/usr/bin/env bash
# Offline unit tests for .scripts/update-vaultwarden-web.sh.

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
# shellcheck source=tests/lib/mock-gh.sh
source "${TESTS_DIR}/lib/mock-gh.sh"
# shellcheck source=tests/lib/mock-git.sh
source "${TESTS_DIR}/lib/mock-git.sh"

TMP_DIR="$(mktemp --directory)"
trap 'rm --force --recursive "${TMP_DIR}"' EXIT

setup_vaultwarden_web_work() {
    local work="${1}"
    local repo_dir="${work}/repo"
    local pkg_dir="${repo_dir}/www-apps/vaultwarden-web"
    local fixtures_dir="${work}/fixtures"

    setup_mock_updater_repo "${SCRIPT_DIR}" "${repo_dir}" \
        "update-vaultwarden-web.sh"
    mkdir --parents "${pkg_dir}" "${fixtures_dir}"
    install_mock_curl "${work}/bin"
    install_mock_git "${work}/bin" "${REAL_GIT}"

    cat > "${pkg_dir}/vaultwarden-web-2026.10.1.ebuild" << 'EOF'
EAPI=8
# vaultwarden-web template
SRC_URI="https://example.invalid/bw_web_v${PV}.tar.gz -> ${P}.tar.gz"
EOF
    printf 'DIST vaultwarden-web-2026.10.1.tar.gz 10 BLAKE2B aa SHA512 bb\n' \
        > "${pkg_dir}/Manifest"
    printf 'bw-web-tarball-payload\n' \
        > "${fixtures_dir}/bw_web_v2026.11.5.tar.gz"
}

test_vaultwarden_web_happy_path() {
    local work="${TMP_DIR}/vww-ok"
    local pkg_dir="${work}/repo/www-apps/vaultwarden-web"
    local manifest_content
    local tags
    local rc=0

    setup_vaultwarden_web_work "${work}"
    tags='1111111111111111111111111111111111111111\trefs/tags/v2026.8.0\n'
    tags+='2222222222222222222222222222222222222222\trefs/tags/v2026.11.5\n'
    tags+='3333333333333333333333333333333333333333\trefs/tags/nightly\n'

    CURL_FIXTURES_DIR="${work}/fixtures" \
    MOCK_GIT_LS_REMOTE_OUT="${tags}" \
    NET_CURL_RETRIES=0 \
    NET_GIT_RETRIES=0 \
    NET_RETRY_DELAY=0 \
    PATH="${work}/bin:${PATH}" \
        "${work}/repo/.scripts/update-vaultwarden-web.sh" >/dev/null ||
        rc="${?}"

    assert_eq "0" "${rc}" "update-vaultwarden-web.sh updates from tags"
    if [[ -e "${pkg_dir}/vaultwarden-web-2026.10.1.ebuild" ]]; then
        fail "update-vaultwarden-web.sh did not remove old ebuild"
    fi
    if [[ ! -f "${pkg_dir}/vaultwarden-web-2026.11.5.ebuild" ]]; then
        fail "update-vaultwarden-web.sh did not create 2026.11.5 ebuild"
    fi
    manifest_content="$(cat "${pkg_dir}/Manifest")"
    assert_contains "${manifest_content}" \
        "DIST vaultwarden-web-2026.11.5.tar.gz " \
        "Manifest includes vaultwarden-web distfile entry"
    python3 "${SCRIPT_DIR}/check-manifests.py" "${work}/repo" >/dev/null
}

test_vaultwarden_web_download_failure_atomic() {
    local work="${TMP_DIR}/vww-fail"
    local pkg_dir="${work}/repo/www-apps/vaultwarden-web"
    local rc=0

    setup_vaultwarden_web_work "${work}"
    cp "${pkg_dir}/Manifest" "${work}/Manifest.orig"

    CURL_FAIL_ON="bw_web_v2026.11.5.tar.gz" \
    CURL_FIXTURES_DIR="${work}/fixtures" \
    NET_CURL_RETRIES=0 \
    NET_RETRY_DELAY=0 \
    PATH="${work}/bin:${PATH}" \
        "${work}/repo/.scripts/update-vaultwarden-web.sh" "v2026.11.5" \
        >/dev/null 2>&1 || rc="${?}"

    if (( rc == 0 )); then
        fail "update-vaultwarden-web.sh should fail when download fails"
    fi
    if [[ ! -f "${pkg_dir}/vaultwarden-web-2026.10.1.ebuild" ]]; then
        fail "update-vaultwarden-web.sh removed old ebuild on failure"
    fi
    if [[ -e "${pkg_dir}/vaultwarden-web-2026.11.5.ebuild" ]]; then
        fail "update-vaultwarden-web.sh created new ebuild on failure"
    fi
    if ! cmp --quiet "${work}/Manifest.orig" "${pkg_dir}/Manifest"; then
        fail "update-vaultwarden-web.sh modified Manifest on failure"
    fi
}

test_vaultwarden_web_pr_branch_and_local_skip() {
    local work="${TMP_DIR}/vww-skip"
    local repo_dir="${work}/repo"
    local pkg_dir="${repo_dir}/www-apps/vaultwarden-web"
    local out

    init_test_repo_with_origin "${repo_dir}" "${work}/origin.git"
    setup_mock_updater_repo "${SCRIPT_DIR}" "${repo_dir}" \
        "update-vaultwarden-web.sh"
    mkdir --parents "${pkg_dir}" "${work}/bin"
    printf 'EAPI=8\n# vaultwarden-web template\n' \
        > "${pkg_dir}/vaultwarden-web-2026.10.1.ebuild"
    printf 'DIST vaultwarden-web-2026.10.1.tar.gz 10 BLAKE2B aa SHA512 bb\n' \
        > "${pkg_dir}/Manifest"
    git -C "${repo_dir}" add --all
    git -C "${repo_dir}" commit --message="initial" --quiet
    git -C "${repo_dir}" push --quiet origin main

    out="$(
        "${repo_dir}/.scripts/update-vaultwarden-web.sh" "2026.10.1"
    )"
    assert_contains "${out}" "already up to date (2026.10.1)" \
        "update-vaultwarden-web.sh skips matching local version"

    push_pr_branch_ebuild "${repo_dir}" "auto-update/vaultwarden-web" \
        "www-apps/vaultwarden-web" "vaultwarden-web-2026.10.1.ebuild" \
        "vaultwarden-web-2026.11.5.ebuild"
    install_mock_gh "${work}/bin"
    out="$(
        GITHUB_REPOSITORY="owner/repo" \
        MOCK_GH_PR_OUT="45" \
        PATH="${work}/bin:${PATH}" \
        PR_BRANCH="auto-update/vaultwarden-web" \
            "${repo_dir}/.scripts/update-vaultwarden-web.sh" "v2026.11.5"
    )"
    assert_contains "${out}" \
        "already up to date on origin/auto-update/vaultwarden-web (2026.11.5)" \
        "update-vaultwarden-web.sh skips version on open PR branch"
    if [[ ! -f "${pkg_dir}/vaultwarden-web-2026.10.1.ebuild" ]]; then
        fail "update-vaultwarden-web.sh modified overlay on PR branch skip"
    fi
}

test_vaultwarden_web_happy_path
test_vaultwarden_web_download_failure_atomic
test_vaultwarden_web_pr_branch_and_local_skip
echo "All update-vaultwarden-web tests passed."
