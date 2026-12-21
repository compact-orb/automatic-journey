#!/usr/bin/env bash
# Offline unit tests for .scripts/sync-chrome.sh.

set -euo pipefail

TESTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${TESTS_DIR}/.." && pwd)"
SCRIPT_DIR="${REPO_ROOT}/.scripts"
REAL_GIT="$(command -v git)"

# shellcheck source=tests/lib/assert.sh
source "${TESTS_DIR}/lib/assert.sh"
# shellcheck source=tests/lib/mock-git.sh
source "${TESTS_DIR}/lib/mock-git.sh"

TMP_DIR="$(mktemp --directory)"
trap 'rm --force --recursive "${TMP_DIR}"' EXIT

test_sync_chrome_help() {
    local flag
    local rc
    local sync_help

    for flag in --help -h; do
        rc=0
        sync_help="$("${SCRIPT_DIR}/sync-chrome.sh" "${flag}" 2>&1)" ||
            rc="${?}"
        assert_eq "0" "${rc}" "sync-chrome.sh ${flag} exits 0"
        assert_contains "${sync_help}" "CHROME_MIRROR_DIR" \
            "sync-chrome.sh ${flag} documents CHROME_MIRROR_DIR"
        assert_contains "${sync_help}" "GENTOO_MIRROR_URL" \
            "sync-chrome.sh ${flag} documents GENTOO_MIRROR_URL"
        assert_contains "${sync_help}" "GH_TOKEN" \
            "sync-chrome.sh ${flag} documents GH_TOKEN"
        assert_contains "${sync_help}" "fetch-chrome-tree.sh" \
            "sync-chrome.sh ${flag} documents GH_TOKEN forwarding"
        assert_contains "${sync_help}" "GITHUB_EVENT_NAME" \
            "sync-chrome.sh ${flag} documents GITHUB_EVENT_NAME"
        assert_contains "${sync_help}" "GITHUB_REPOSITORY" \
            "sync-chrome.sh ${flag} documents GITHUB_REPOSITORY"
        assert_contains "${sync_help}" "GITHUB_SERVER_URL" \
            "sync-chrome.sh ${flag} documents GITHUB_SERVER_URL"
        assert_contains "${sync_help}" "GNUPGHOME" \
            "sync-chrome.sh ${flag} documents GNUPGHOME"
        assert_contains "${sync_help}" "PR_BRANCH" \
            "sync-chrome.sh ${flag} documents PR_BRANCH"
        assert_contains "${sync_help}" "WIDEVINE_URL" \
            "sync-chrome.sh ${flag} documents WIDEVINE_URL"
        assert_contains "${sync_help}" "check-chrome-upstream.sh and" \
            "sync-chrome.sh ${flag} documents WIDEVINE_URL forwarding"
    done
}

test_sync_chrome_entry_script() {
    local work="${TMP_DIR}/sync-chrome-entry"
    local repo_dir="${work}/repo"
    local bin_dir="${work}/bin"
    local mirror_dir="${work}/mirror"
    local log_file="${work}/sync.log"
    local gpg_home="${work}/gnupg"
    local tmp_out_dir="${work}/tmp"
    local err_file="${work}/stderr.log"
    local rc

    mkdir --parents \
        "${repo_dir}/.github/keys" \
        "${repo_dir}/.scripts" \
        "${repo_dir}/www-client/google-chrome" \
        "${bin_dir}" \
        "${tmp_out_dir}"
    cp "${SCRIPT_DIR}/lib-net.sh" \
        "${SCRIPT_DIR}/sync-chrome.sh" \
        "${repo_dir}/.scripts/"
    printf 'fake-key\n' > "${repo_dir}/.github/keys/gentoo-release.asc"

    cat << EOF > "${repo_dir}/.scripts/check-chrome-upstream.sh"
#!/usr/bin/env bash
set -euo pipefail
if [[ -n "\${WIDEVINE_URL:-}" ]]; then
    printf 'check:%s\n' "\${WIDEVINE_URL}" >> "${log_file}"
else
    printf 'check\n' >> "${log_file}"
fi
if [[ -n "\${MOCK_CHECK_EXIT:-}" ]]; then
    exit "\${MOCK_CHECK_EXIT}"
fi
if [[ "\${MOCK_SKIP_OUTPUT:-0}" == "1" ]]; then
    exit 0
fi
printf 'should_update=%s\n' "\${MOCK_SHOULD_UPDATE:-false}" \
    >> "\${GITHUB_OUTPUT}"
EOF
    cat << EOF > "${repo_dir}/.scripts/fetch-chrome-tree.sh"
#!/usr/bin/env bash
set -euo pipefail
printf 'fetch:%s\n' "\${1}" >> "${log_file}"
EOF
    cat << EOF > "${repo_dir}/.scripts/update-chrome.sh"
#!/usr/bin/env bash
set -euo pipefail
printf 'update:%s|%s|%s|%s\n' \
    "\${1}" "\${2}" "\${3:-}" "\${WIDEVINE_URL:-}" >> "${log_file}"
EOF
    cat << EOF > "${bin_dir}/gpg"
#!/usr/bin/env bash
set -euo pipefail
printf 'gpg:%s\n' "\${*}" >> "${log_file}"
EOF
    chmod +x \
        "${repo_dir}/.scripts/check-chrome-upstream.sh" \
        "${repo_dir}/.scripts/fetch-chrome-tree.sh" \
        "${repo_dir}/.scripts/update-chrome.sh" \
        "${bin_dir}/gpg"
    install_mock_git "${bin_dir}" "${REAL_GIT}"

    # 1. Skips clone/verify/fetch/update when check-chrome-upstream emits false
    : > "${log_file}"
    CHROME_MIRROR_DIR="${mirror_dir}" \
    GNUPGHOME="${gpg_home}" \
    MOCK_GIT_LOG="${log_file}" \
    MOCK_GIT_NO_EXEC=1 \
    MOCK_SHOULD_UPDATE="false" \
    PATH="${bin_dir}:${PATH}" \
    TMPDIR="${tmp_out_dir}" \
        "${repo_dir}/.scripts/sync-chrome.sh"
    assert_eq "check" "$(cat "${log_file}")" \
        "sync-chrome.sh exits early when should_update=false"
    assert_eq "" "$(ls -A "${tmp_out_dir}")" \
        "sync-chrome.sh cleans temp file on should_update=false"

    # 2. Runs full pipeline when check-chrome-upstream emits true
    : > "${log_file}"
    CHROME_MIRROR_DIR="${mirror_dir}" \
    GNUPGHOME="${gpg_home}" \
    MOCK_GIT_LOG="${log_file}" \
    MOCK_GIT_NO_EXEC=1 \
    MOCK_SHOULD_UPDATE="true" \
    PATH="${bin_dir}:${PATH}" \
    TMPDIR="${tmp_out_dir}" \
        "${repo_dir}/.scripts/sync-chrome.sh"
    local log_text
    log_text="$(cat "${log_file}")"
    assert_contains "${log_text}" "gpg:--import " \
        "sync-chrome.sh imports Gentoo PGP key"
    assert_contains "${log_text}" "clone --depth=1 --filter=tree:0" \
        "sync-chrome.sh clones gentoo-mirror/gentoo"
    assert_contains "${log_text}" "-C ${mirror_dir} verify-commit HEAD" \
        "sync-chrome.sh verifies commit PGP signature"
    assert_contains "${log_text}" "fetch:${mirror_dir}" \
        "sync-chrome.sh invokes fetch-chrome-tree.sh"
    assert_contains "${log_text}" \
        "update:${mirror_dir}/www-client/google-chrome|" \
        "sync-chrome.sh invokes update-chrome.sh"
    assert_eq "" "$(ls -A "${tmp_out_dir}")" \
        "sync-chrome.sh cleans temp file on should_update=true"

    # 3. Fails when check-chrome-upstream exits non-zero
    : > "${log_file}"
    rc=0
    CHROME_MIRROR_DIR="${mirror_dir}" \
    GNUPGHOME="${gpg_home}" \
    MOCK_CHECK_EXIT="42" \
    MOCK_GIT_LOG="${log_file}" \
    MOCK_GIT_NO_EXEC=1 \
    PATH="${bin_dir}:${PATH}" \
    TMPDIR="${tmp_out_dir}" \
        "${repo_dir}/.scripts/sync-chrome.sh" 2>"${err_file}" || rc="${?}"
    assert_eq "2" "${rc}" \
        "sync-chrome.sh exits non-zero when check script fails"
    assert_contains "$(cat "${err_file}")" \
        "check-chrome-upstream.sh failed (exit 42)" \
        "sync-chrome.sh logs error when check script fails"
    assert_eq "check" "$(cat "${log_file}")" \
        "sync-chrome.sh skips downstream calls on check script failure"
    assert_eq "" "$(ls -A "${tmp_out_dir}")" \
        "sync-chrome.sh cleans temp file on check script failure"

    # 4. Fails when check-chrome-upstream leaves GITHUB_OUTPUT empty
    : > "${log_file}"
    rc=0
    CHROME_MIRROR_DIR="${mirror_dir}" \
    GNUPGHOME="${gpg_home}" \
    MOCK_GIT_LOG="${log_file}" \
    MOCK_GIT_NO_EXEC=1 \
    MOCK_SKIP_OUTPUT="1" \
    PATH="${bin_dir}:${PATH}" \
    TMPDIR="${tmp_out_dir}" \
        "${repo_dir}/.scripts/sync-chrome.sh" 2>"${err_file}" || rc="${?}"
    assert_eq "2" "${rc}" \
        "sync-chrome.sh exits non-zero when GITHUB_OUTPUT is empty"
    assert_contains "$(cat "${err_file}")" \
        "invalid should_update value" \
        "sync-chrome.sh logs error when GITHUB_OUTPUT is empty"
    assert_eq "check" "$(cat "${log_file}")" \
        "sync-chrome.sh skips downstream calls on empty GITHUB_OUTPUT"
    assert_eq "" "$(ls -A "${tmp_out_dir}")" \
        "sync-chrome.sh cleans temp file on empty GITHUB_OUTPUT"

    # 5. Fails when check-chrome-upstream emits an invalid should_update value
    : > "${log_file}"
    rc=0
    CHROME_MIRROR_DIR="${mirror_dir}" \
    GNUPGHOME="${gpg_home}" \
    MOCK_GIT_LOG="${log_file}" \
    MOCK_GIT_NO_EXEC=1 \
    MOCK_SHOULD_UPDATE="maybe" \
    PATH="${bin_dir}:${PATH}" \
    TMPDIR="${tmp_out_dir}" \
        "${repo_dir}/.scripts/sync-chrome.sh" 2>"${err_file}" || rc="${?}"
    assert_eq "2" "${rc}" \
        "sync-chrome.sh exits non-zero on invalid should_update value"
    assert_contains "$(cat "${err_file}")" \
        "invalid should_update value from check-chrome-upstream.sh: maybe" \
        "sync-chrome.sh logs invalid should_update value"
    assert_eq "check" "$(cat "${log_file}")" \
        "sync-chrome.sh skips downstream calls on invalid should_update value"
    assert_eq "" "$(ls -A "${tmp_out_dir}")" \
        "sync-chrome.sh cleans temp file on invalid should_update value"

    # 6. Forwards non-empty WIDEVINE_URL to check and update scripts
    local custom_wv="https://mirror.invalid/custom/libwidevinecdm.so"
    local expected_update_prefix
    expected_update_prefix="update:${mirror_dir}/www-client/google-chrome"
    expected_update_prefix+="|${repo_dir}/www-client/google-chrome"
    : > "${log_file}"
    CHROME_MIRROR_DIR="${mirror_dir}" \
    GNUPGHOME="${gpg_home}" \
    MOCK_GIT_LOG="${log_file}" \
    MOCK_GIT_NO_EXEC=1 \
    MOCK_SHOULD_UPDATE="true" \
    PATH="${bin_dir}:${PATH}" \
    TMPDIR="${tmp_out_dir}" \
    WIDEVINE_URL="${custom_wv}" \
        "${repo_dir}/.scripts/sync-chrome.sh"
    log_text="$(cat "${log_file}")"
    assert_contains "${log_text}" "check:${custom_wv}" \
        "sync-chrome.sh forwards WIDEVINE_URL to check-chrome-upstream.sh"
    assert_contains "${log_text}" \
        "${expected_update_prefix}|${custom_wv}|${custom_wv}" \
        "sync-chrome.sh forwards WIDEVINE_URL to update-chrome.sh"
    assert_eq "" "$(ls -A "${tmp_out_dir}")" \
        "sync-chrome.sh cleans temp file with custom WIDEVINE_URL"

    # 7. Empty WIDEVINE_URL omits third argument to update-chrome.sh
    : > "${log_file}"
    CHROME_MIRROR_DIR="${mirror_dir}" \
    GNUPGHOME="${gpg_home}" \
    MOCK_GIT_LOG="${log_file}" \
    MOCK_GIT_NO_EXEC=1 \
    MOCK_SHOULD_UPDATE="true" \
    PATH="${bin_dir}:${PATH}" \
    TMPDIR="${tmp_out_dir}" \
    WIDEVINE_URL="" \
        "${repo_dir}/.scripts/sync-chrome.sh"
    log_text="$(cat "${log_file}")"
    assert_contains "${log_text}" "${expected_update_prefix}||" \
        "sync-chrome.sh omits third arg when WIDEVINE_URL is empty"
    assert_eq "" "$(ls -A "${tmp_out_dir}")" \
        "sync-chrome.sh cleans temp file with empty WIDEVINE_URL"
}

test_sync_chrome_help
test_sync_chrome_entry_script
echo "All sync-chrome tests passed."
