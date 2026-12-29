#!/usr/bin/env bash
# Offline unit tests for .scripts/update-colab-mcp.sh.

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

setup_colab_mcp_work() {
    local work="${1}"
    local repo_dir="${work}/repo"
    local pkg_dir="${repo_dir}/net-misc/colab-mcp"
    local fixtures_dir="${work}/fixtures"

    setup_mock_updater_repo "${SCRIPT_DIR}" "${repo_dir}" \
        "update-colab-mcp.sh"
    mkdir --parents "${pkg_dir}" "${fixtures_dir}"
    install_mock_curl "${work}/bin"

    printf 'EAPI=8\n# colab-mcp template\n' \
        > "${pkg_dir}/colab-mcp-0.1.0-r1.ebuild"
    printf 'DIST colab-mcp-0.1.0.tar.gz 10 BLAKE2B aa SHA512 bb\n' \
        > "${pkg_dir}/Manifest"
    printf 'colab-mcp-tarball-payload\n' > "${fixtures_dir}/v0.2.0.tar.gz"
    install_mock_git "${work}/bin" "${REAL_GIT}"
}

test_colab_mcp_download_failure_atomic() {
    local work="${TMP_DIR}/colab-fail"
    local pkg_dir="${work}/repo/net-misc/colab-mcp"
    local rc=0

    setup_colab_mcp_work "${work}"
    cp "${pkg_dir}/Manifest" "${work}/Manifest.orig"

    CURL_FIXTURES_DIR="${work}/fixtures" \
    CURL_SHOULD_FAIL=1 \
    NET_CURL_RETRIES=0 \
    NET_RETRY_DELAY=0 \
    PATH="${work}/bin:${PATH}" \
        "${work}/repo/.scripts/update-colab-mcp.sh" "v0.2.0" \
        >/dev/null 2>&1 || rc="${?}"

    if (( rc == 0 )); then
        fail "update-colab-mcp.sh should fail when curl fails"
    fi
    if [[ ! -f "${pkg_dir}/colab-mcp-0.1.0-r1.ebuild" ]]; then
        fail "update-colab-mcp.sh removed old ebuild on failure"
    fi
    if [[ -e "${pkg_dir}/colab-mcp-0.2.0.ebuild" ]]; then
        fail "update-colab-mcp.sh created new ebuild on failure"
    fi
    if ! cmp --quiet "${work}/Manifest.orig" "${pkg_dir}/Manifest"; then
        fail "update-colab-mcp.sh modified Manifest on failure"
    fi
}

test_colab_mcp_happy_path_and_tag_resolution() {
    local work="${TMP_DIR}/colab-ok"
    local pkg_dir="${work}/repo/net-misc/colab-mcp"
    local expected_manifest="${work}/Manifest.expected"

    local sha="bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
    local ls_out="${sha}\trefs/tags/v0.1.0\n"
    ls_out+="${sha}\trefs/tags/v0.2.0\n"
    ls_out+="${sha}\trefs/tags/notes-2026\n"

    setup_colab_mcp_work "${work}"

    CURL_FIXTURES_DIR="${work}/fixtures" \
    MOCK_GIT_LS_REMOTE_OUT="${ls_out}" \
    NET_CURL_RETRIES=0 \
    NET_GIT_RETRIES=1 \
    NET_RETRY_DELAY=0 \
    PATH="${work}/bin:${PATH}" \
        "${work}/repo/.scripts/update-colab-mcp.sh" >/dev/null

    if [[ -e "${pkg_dir}/colab-mcp-0.1.0-r1.ebuild" ]]; then
        fail "update-colab-mcp.sh did not remove old ebuild"
    fi
    if [[ ! -f "${pkg_dir}/colab-mcp-0.2.0.ebuild" ]]; then
        fail "update-colab-mcp.sh did not create new ebuild"
    fi
    assert_contains "$(cat "${pkg_dir}/colab-mcp-0.2.0.ebuild")" \
        "# colab-mcp template" \
        "update-colab-mcp.sh copied template ebuild contents"

    expected_dist_line "${work}/fixtures/v0.2.0.tar.gz" \
        "colab-mcp-0.2.0.tar.gz" > "${expected_manifest}"
    if ! cmp --quiet "${expected_manifest}" "${pkg_dir}/Manifest"; then
        fail "update-colab-mcp.sh produced unexpected Manifest"
    fi
}

test_colab_mcp_up_to_date_skip() {
    local work="${TMP_DIR}/colab-skip"
    local curl_log="${work}/curl.log"
    local output

    setup_colab_mcp_work "${work}"
    : > "${curl_log}"

    output="$(
        CURL_FIXTURES_DIR="${work}/fixtures" \
        CURL_LOG="${curl_log}" \
        NET_CURL_RETRIES=0 \
        NET_RETRY_DELAY=0 \
        PATH="${work}/bin:${PATH}" \
            "${work}/repo/.scripts/update-colab-mcp.sh" "v0.1.0"
    )"

    assert_contains "${output}" "colab-mcp is already up to date (0.1.0)." \
        "update-colab-mcp.sh reports up-to-date status"
    assert_eq "" "$(cat "${curl_log}")" \
        "update-colab-mcp.sh skips curl when already up to date"
}

test_colab_mcp_download_failure_atomic
test_colab_mcp_happy_path_and_tag_resolution
test_colab_mcp_up_to_date_skip
echo "All update-colab-mcp tests passed."
