#!/usr/bin/env bash
# Offline unit tests for .scripts/update-windscribe.sh.

set -euo pipefail

TESTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${TESTS_DIR}/.." && pwd)"
SCRIPT_DIR="${REPO_ROOT}/.scripts"

# shellcheck source=tests/lib/assert.sh
source "${TESTS_DIR}/lib/assert.sh"
# shellcheck source=tests/lib/git-helpers.sh
source "${TESTS_DIR}/lib/git-helpers.sh"
# shellcheck source=tests/lib/mock-curl.sh
source "${TESTS_DIR}/lib/mock-curl.sh"

TMP_DIR="$(mktemp --directory)"
trap 'rm --force --recursive "${TMP_DIR}"' EXIT

setup_windscribe_work() {
    local work="${1}"
    local repo_dir="${work}/repo"
    local pkg_dir="${repo_dir}/net-vpn/windscribe-bin"
    local fixtures_dir="${work}/fixtures"

    setup_mock_updater_repo "${SCRIPT_DIR}" "${repo_dir}" \
        "update-windscribe.sh"
    mkdir --parents "${pkg_dir}" "${fixtures_dir}"
    install_mock_curl "${work}/bin"

    printf 'EAPI=8\n# windscribe template\n' \
        > "${pkg_dir}/windscribe-bin-1.0.0.ebuild"
    printf 'DIST windscribe_1.0.0_amd64.deb 10 BLAKE2B aa SHA512 bb\n' \
        > "${pkg_dir}/Manifest"
    printf 'windscribe-amd64-payload\n' \
        > "${fixtures_dir}/windscribe_2.0.0_amd64.deb"
    printf 'windscribe-arm64-payload\n' \
        > "${fixtures_dir}/windscribe_2.0.0_arm64.deb"
}

test_windscribe_preserves_revision_ebuild() {
    local repo_dir="${TMP_DIR}/ws-rev"
    local rev_ebuild="${repo_dir}/net-vpn/windscribe-bin/"
    rev_ebuild+="windscribe-bin-2.25.8-r1.ebuild"

    setup_mock_updater_repo "${SCRIPT_DIR}" "${repo_dir}" \
        "update-windscribe.sh"
    mkdir --parents "${repo_dir}/net-vpn/windscribe-bin"
    : > "${rev_ebuild}"

    "${repo_dir}/.scripts/update-windscribe.sh" "2.25.8" >/dev/null
    if [[ ! -f "${rev_ebuild}" ]]; then
        fail "update-windscribe.sh removed existing -r1 ebuild"
    fi
}

test_windscribe_download_failure_atomic() {
    local work="${TMP_DIR}/ws-fail"
    local pkg_dir="${work}/repo/net-vpn/windscribe-bin"
    local rc=0

    setup_windscribe_work "${work}"
    cp "${pkg_dir}/Manifest" "${work}/Manifest.orig"

    CURL_FAIL_ON="windscribe_2.0.0_arm64.deb" \
    CURL_FIXTURES_DIR="${work}/fixtures" \
    NET_CURL_RETRIES=0 \
    NET_RETRY_DELAY=0 \
    PATH="${work}/bin:${PATH}" \
        "${work}/repo/.scripts/update-windscribe.sh" "2.0.0" \
        >/dev/null 2>&1 || rc="${?}"

    if (( rc == 0 )); then
        fail "update-windscribe.sh should exit non-zero on download failure"
    fi
    if [[ ! -f "${pkg_dir}/windscribe-bin-1.0.0.ebuild" ]]; then
        fail "update-windscribe.sh removed old ebuild on failure"
    fi
    if [[ -e "${pkg_dir}/windscribe-bin-2.0.0.ebuild" ]]; then
        fail "update-windscribe.sh created new ebuild on failure"
    fi
    if ! cmp --quiet "${work}/Manifest.orig" "${pkg_dir}/Manifest"; then
        fail "update-windscribe.sh modified Manifest on failure"
    fi
}

test_windscribe_happy_path() {
    local work="${TMP_DIR}/ws-ok"
    local pkg_dir="${work}/repo/net-vpn/windscribe-bin"
    local expected_manifest="${work}/Manifest.expected"
    local sort_lc_log="${work}/sort-lc-all.log"
    local real_sort=""
    local utf8_locale=""
    local test_locale=""

    setup_windscribe_work "${work}"

    real_sort="$(command -v sort)"
    cat << EOF > "${work}/bin/sort"
#!/usr/bin/env bash
for arg in "\${@}"; do
    if [[ "\${arg}" == --output=*/Manifest ]]; then
        printf '%s\n' "\${LC_ALL:-}" >> "${sort_lc_log}"
    fi
done
exec "${real_sort}" "\${@}"
EOF
    chmod +x "${work}/bin/sort"

    utf8_locale="$(
        locale --all-locales 2>/dev/null \
            | grep --extended-regexp --max-count=1 '^en_US\.(utf8|UTF-8)$' \
            || true
    )"
    test_locale="${utf8_locale:-POSIX}"

    CURL_FIXTURES_DIR="${work}/fixtures" \
    LC_ALL="${test_locale}" \
    NET_CURL_RETRIES=0 \
    NET_RETRY_DELAY=0 \
    PATH="${work}/bin:${PATH}" \
        "${work}/repo/.scripts/update-windscribe.sh" "2.0.0" >/dev/null

    if [[ -e "${pkg_dir}/windscribe-bin-1.0.0.ebuild" ]]; then
        fail "update-windscribe.sh did not remove old ebuild on success"
    fi
    if [[ ! -f "${pkg_dir}/windscribe-bin-2.0.0.ebuild" ]]; then
        fail "update-windscribe.sh did not create new ebuild on success"
    fi
    assert_eq "C" "$(cat "${sort_lc_log}")" \
        "update-windscribe.sh invokes sort with LC_ALL=C"
    {
        expected_dist_line "${work}/fixtures/windscribe_2.0.0_amd64.deb" \
            "windscribe_2.0.0_amd64.deb"
        expected_dist_line "${work}/fixtures/windscribe_2.0.0_arm64.deb" \
            "windscribe_2.0.0_arm64.deb"
    } | LC_ALL=C sort --unique > "${expected_manifest}"
    if ! cmp --quiet "${expected_manifest}" "${pkg_dir}/Manifest"; then
        fail "update-windscribe.sh produced unexpected Manifest contents"
    fi
}

test_windscribe_preserves_revision_ebuild
test_windscribe_download_failure_atomic
test_windscribe_happy_path
echo "All update-windscribe tests passed."
