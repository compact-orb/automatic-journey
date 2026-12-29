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

MOCK_SYNC_FPR="AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA"
MOCK_SYNC_VALIDSIG="[GNUPG:] VALIDSIG ${MOCK_SYNC_FPR} 2026-01-01"
MOCK_SYNC_VALIDSIG+=" 1767225600 0 4 0 1 8 00 ${MOCK_SYNC_FPR}\n"

setup_sync_chrome_entry_work() {
    local work="${1}"
    local repo_dir="${work}/repo"
    local bin_dir="${work}/bin"
    local log_file="${work}/sync.log"
    local tmp_out_dir="${work}/tmp"

    mkdir --parents \
        "${repo_dir}/.github/keys" \
        "${repo_dir}/.scripts" \
        "${repo_dir}/www-client/google-chrome" \
        "${bin_dir}" \
        "${tmp_out_dir}"
    cp "${SCRIPT_DIR}/lib-gpg.sh" \
        "${SCRIPT_DIR}/lib-net.sh" \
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
for arg in "\${@}"; do
    if [[ "\${arg}" == "--show-keys" ]]; then
        printf 'pub:-:4096:1:AAA:::-:::scESC::::::23::0:\n'
        printf 'fpr:::::::::%s:\n' "${MOCK_SYNC_FPR}"
        break
    fi
done
EOF
    cat << EOF > "${bin_dir}/gpgconf"
#!/usr/bin/env bash
set -euo pipefail
printf 'gpgconf:%s\n' "\${*}" >> "${log_file}"
EOF
    chmod +x \
        "${repo_dir}/.scripts/check-chrome-upstream.sh" \
        "${repo_dir}/.scripts/fetch-chrome-tree.sh" \
        "${repo_dir}/.scripts/update-chrome.sh" \
        "${bin_dir}/gpg" \
        "${bin_dir}/gpgconf"
    install_mock_git "${bin_dir}" "${REAL_GIT}"
}

setup_sync_chrome_gpg_work() {
    local work="${1}"
    local repo_dir="${work}/repo"
    local upstream_dir="${work}/upstream"
    local user_gnupg="${work}/user-gnupg"
    local pinned_gnupg="${work}/pinned-gnupg"
    local target_dir="${repo_dir}/www-client/google-chrome"

    mkdir --parents \
        "${repo_dir}/.github/keys" \
        "${repo_dir}/.scripts" \
        "${target_dir}" \
        "${upstream_dir}/www-client/google-chrome" \
        "${user_gnupg}" \
        "${pinned_gnupg}" \
        "${work}/tmp"
    chmod 0700 "${user_gnupg}" "${pinned_gnupg}"

    cp "${SCRIPT_DIR}/lib-gpg.sh" \
        "${SCRIPT_DIR}/lib-net.sh" \
        "${SCRIPT_DIR}/sync-chrome.sh" \
        "${repo_dir}/.scripts/"
    printf 'original-ebuild\n' > "${target_dir}/sentinel.txt"

    cat << 'EOF' > "${repo_dir}/.scripts/check-chrome-upstream.sh"
#!/usr/bin/env bash
set -euo pipefail
printf 'should_update=true\n' >> "${GITHUB_OUTPUT}"
EOF
    cat << 'EOF' > "${repo_dir}/.scripts/fetch-chrome-tree.sh"
#!/usr/bin/env bash
set -euo pipefail
mkdir --parents "${1}/www-client/google-chrome"
printf 'fetched\n' > "${1}/www-client/google-chrome/fetched.txt"
EOF
    cat << 'EOF' > "${repo_dir}/.scripts/update-chrome.sh"
#!/usr/bin/env bash
set -euo pipefail
printf 'updated\n' > "${2}/sentinel.txt"
EOF
    chmod +x \
        "${repo_dir}/.scripts/check-chrome-upstream.sh" \
        "${repo_dir}/.scripts/fetch-chrome-tree.sh" \
        "${repo_dir}/.scripts/update-chrome.sh"

    gpg --batch --homedir "${pinned_gnupg}" --passphrase "" \
        --quick-generate-key \
        "Pinned Gentoo Test <pinned@example.invalid>" default default never \
        >/dev/null 2>&1
    gpg --armor --batch --export --homedir "${pinned_gnupg}" \
        > "${repo_dir}/.github/keys/gentoo-release.asc"

    gpg --batch --homedir "${user_gnupg}" --passphrase "" \
        --quick-generate-key \
        "Unpinned Caller Key <unpinned@example.invalid>" default default never \
        >/dev/null 2>&1

    git init --initial-branch=main --quiet "${upstream_dir}"
    git -C "${upstream_dir}" config user.name "Test User"
    git -C "${upstream_dir}" config user.email "test@example.invalid"
    git -C "${upstream_dir}" config uploadpack.allowFilter true
}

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
        assert_contains "${sync_help}" "private 0700 temp directory" \
            "sync-chrome.sh ${flag} documents private 0700 temp dir default"
        assert_not_contains "${sync_help}" "/tmp/gentoo-mirror" \
            "sync-chrome.sh ${flag} omits /tmp/gentoo-mirror default"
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
        assert_not_contains "${sync_help}" "GNUPGHOME" \
            "sync-chrome.sh ${flag} does not expose shared GNUPGHOME"
        assert_contains "${sync_help}" "isolated GnuPG keyring" \
            "sync-chrome.sh ${flag} documents isolated GnuPG keyring"
        assert_contains "${sync_help}" "PR_BRANCH" \
            "sync-chrome.sh ${flag} documents PR_BRANCH"
        assert_contains "${sync_help}" "WIDEVINE_URL" \
            "sync-chrome.sh ${flag} documents WIDEVINE_URL"
        assert_contains "${sync_help}" "check-chrome-upstream.sh and" \
            "sync-chrome.sh ${flag} documents WIDEVINE_URL forwarding"
    done
}

test_sync_chrome_skips_when_up_to_date() {
    local work="${TMP_DIR}/sync-skip"
    local repo_dir="${work}/repo"
    local bin_dir="${work}/bin"
    local mirror_dir="${work}/mirror"
    local log_file="${work}/sync.log"
    local gpg_home="${work}/gnupg"
    local tmp_out_dir="${work}/tmp"

    setup_sync_chrome_entry_work "${work}"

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
}

test_sync_chrome_runs_full_pipeline() {
    local work="${TMP_DIR}/sync-full"
    local repo_dir="${work}/repo"
    local bin_dir="${work}/bin"
    local mirror_dir="${work}/mirror"
    local log_file="${work}/sync.log"
    local gpg_home="${work}/gnupg"
    local tmp_out_dir="${work}/tmp"
    local log_text=""

    setup_sync_chrome_entry_work "${work}"

    : > "${log_file}"
    CHROME_MIRROR_DIR="${mirror_dir}" \
    GNUPGHOME="${gpg_home}" \
    MOCK_GIT_LOG="${log_file}" \
    MOCK_GIT_NO_EXEC=1 \
    MOCK_GIT_VERIFY_COMMIT_OK=1 \
    MOCK_GIT_VERIFY_COMMIT_OUT="${MOCK_SYNC_VALIDSIG}" \
    MOCK_SHOULD_UPDATE="true" \
    PATH="${bin_dir}:${PATH}" \
    TMPDIR="${tmp_out_dir}" \
        "${repo_dir}/.scripts/sync-chrome.sh"
    log_text="$(cat "${log_file}")"
    assert_contains "${log_text}" "gpg:--batch --homedir " \
        "sync-chrome.sh imports Gentoo PGP key into isolated homedir"
    assert_contains "${log_text}" "--import --quiet -- " \
        "sync-chrome.sh imports Gentoo PGP key in batch mode"
    assert_contains "${log_text}" "clone --depth=1 --filter=tree:0" \
        "sync-chrome.sh clones gentoo-mirror/gentoo"
    assert_contains "${log_text}" "-C ${mirror_dir} verify-commit --raw HEAD" \
        "sync-chrome.sh verifies commit PGP signature with --raw"
    assert_contains "${log_text}" "gpgconf:--homedir " \
        "sync-chrome.sh kills gpg-agent in isolated homedir"
    assert_contains "${log_text}" "fetch:${mirror_dir}" \
        "sync-chrome.sh invokes fetch-chrome-tree.sh"
    assert_contains "${log_text}" \
        "update:${mirror_dir}/www-client/google-chrome|" \
        "sync-chrome.sh invokes update-chrome.sh"
    if [[ -e "${gpg_home}" ]]; then
        fail "sync-chrome.sh must not create or mutate caller GNUPGHOME"
    fi
    assert_eq "" "$(ls -A "${tmp_out_dir}")" \
        "sync-chrome.sh cleans temp file on should_update=true"
}

test_sync_chrome_check_script_and_output_errors() {
    local work="${TMP_DIR}/sync-check-errors"
    local repo_dir="${work}/repo"
    local bin_dir="${work}/bin"
    local mirror_dir="${work}/mirror"
    local log_file="${work}/sync.log"
    local gpg_home="${work}/gnupg"
    local tmp_out_dir="${work}/tmp"
    local err_file="${work}/stderr.log"
    local rc=0

    setup_sync_chrome_entry_work "${work}"

    : > "${log_file}"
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
}

test_sync_chrome_forwards_widevine_url() {
    local work="${TMP_DIR}/sync-widevine-url"
    local repo_dir="${work}/repo"
    local bin_dir="${work}/bin"
    local mirror_dir="${work}/mirror"
    local log_file="${work}/sync.log"
    local gpg_home="${work}/gnupg"
    local tmp_out_dir="${work}/tmp"
    local custom_wv="https://mirror.invalid/custom/libwidevinecdm.so"
    local expected_update_prefix
    local log_text=""

    setup_sync_chrome_entry_work "${work}"
    expected_update_prefix="update:${mirror_dir}/www-client/google-chrome"
    expected_update_prefix+="|${repo_dir}/www-client/google-chrome"

    : > "${log_file}"
    CHROME_MIRROR_DIR="${mirror_dir}" \
    GNUPGHOME="${gpg_home}" \
    MOCK_GIT_LOG="${log_file}" \
    MOCK_GIT_NO_EXEC=1 \
    MOCK_GIT_VERIFY_COMMIT_OK=1 \
    MOCK_GIT_VERIFY_COMMIT_OUT="${MOCK_SYNC_VALIDSIG}" \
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

    : > "${log_file}"
    CHROME_MIRROR_DIR="${mirror_dir}" \
    GNUPGHOME="${gpg_home}" \
    MOCK_GIT_LOG="${log_file}" \
    MOCK_GIT_NO_EXEC=1 \
    MOCK_GIT_VERIFY_COMMIT_OK=1 \
    MOCK_GIT_VERIFY_COMMIT_OUT="${MOCK_SYNC_VALIDSIG}" \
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

test_sync_chrome_gpg_fingerprint_and_key_errors() {
    local work="${TMP_DIR}/sync-gpg-errors"
    local repo_dir="${work}/repo"
    local bin_dir="${work}/bin"
    local mirror_dir="${work}/mirror"
    local log_file="${work}/sync.log"
    local gpg_home="${work}/gnupg"
    local tmp_out_dir="${work}/tmp"
    local err_file="${work}/stderr.log"
    local key_path="${repo_dir}/.github/keys/gentoo-release.asc"
    local unpinned_fpr="BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB"
    local unpinned_validsig
    local err_text=""
    local rc=0

    setup_sync_chrome_entry_work "${work}"
    unpinned_validsig="[GNUPG:] VALIDSIG ${unpinned_fpr} 2026-01-01"
    unpinned_validsig+=" 1767225600 0 4 0 1 8 00 ${unpinned_fpr}\n"

    : > "${log_file}"
    CHROME_MIRROR_DIR="${mirror_dir}" \
    GNUPGHOME="${gpg_home}" \
    MOCK_GIT_LOG="${log_file}" \
    MOCK_GIT_NO_EXEC=1 \
    MOCK_GIT_VERIFY_COMMIT_OK=1 \
    MOCK_GIT_VERIFY_COMMIT_OUT="${unpinned_validsig}" \
    MOCK_SHOULD_UPDATE="true" \
    PATH="${bin_dir}:${PATH}" \
    TMPDIR="${tmp_out_dir}" \
        "${repo_dir}/.scripts/sync-chrome.sh" 2>"${err_file}" || rc="${?}"
    if (( rc == 0 )); then
        fail "sync-chrome.sh accepted unpinned VALIDSIG fingerprint"
    fi
    err_text="$(cat "${err_file}")"
    assert_contains "${err_text}" \
        "signing fingerprint is not in ${key_path}." \
        "unpinned VALIDSIG reports fingerprint not in key file"
    assert_contains "${err_text}" \
        "Verify the upstream signing key or update ${key_path}." \
        "unpinned VALIDSIG prints remediation hint"
    assert_contains "${err_text}" "${unpinned_fpr}" \
        "unpinned VALIDSIG preserves raw git verify-commit output"
    assert_eq "" "$(ls -A "${tmp_out_dir}")" \
        "sync-chrome.sh cleans temp file on fingerprint mismatch"

    rm --force "${key_path}"
    : > "${log_file}"
    rc=0
    CHROME_MIRROR_DIR="${mirror_dir}" \
    GNUPGHOME="${gpg_home}" \
    MOCK_GIT_LOG="${log_file}" \
    MOCK_GIT_NO_EXEC=1 \
    MOCK_SHOULD_UPDATE="true" \
    PATH="${bin_dir}:${PATH}" \
    TMPDIR="${tmp_out_dir}" \
        "${repo_dir}/.scripts/sync-chrome.sh" 2>"${err_file}" || rc="${?}"
    if (( rc == 0 )); then
        fail "sync-chrome.sh succeeded with missing pinned key file"
    fi
    err_text="$(cat "${err_file}")"
    assert_contains "${err_text}" \
        "pinned PGP key file not found: ${key_path}" \
        "missing key file reports the missing path directly"
    assert_not_contains "${err_text}" \
        "gpg_verify_pinned_commit requires" \
        "missing key file does not print internal usage text"
    assert_eq "" "$(ls -A "${tmp_out_dir}")" \
        "sync-chrome.sh cleans temp file when key file is missing"

    rc=0
    (
        # shellcheck source=.scripts/lib-gpg.sh
        source "${SCRIPT_DIR}/lib-gpg.sh"
        gpg_verify_pinned_commit "" "HEAD" ""
    ) 2>"${err_file}" || rc="${?}"
    if (( rc == 0 )); then
        fail "gpg_verify_pinned_commit succeeded with empty arguments"
    fi
    assert_contains "$(cat "${err_file}")" \
        "gpg_verify_pinned_commit requires <repo_dir> <commit> <key_file>." \
        "empty arguments print gpg_verify_pinned_commit usage text"
}

test_sync_chrome_gpg_rejects_unpinned_caller_key() {
    local work="${TMP_DIR}/sync-chrome-gpg-reject"
    local repo_dir="${work}/repo"
    local upstream_dir="${work}/upstream"
    local mirror_dir="${work}/mirror"
    local user_gnupg="${work}/user-gnupg"
    local pinned_gnupg="${work}/pinned-gnupg"
    local tmp_out_dir="${work}/tmp"
    local err_file="${work}/stderr.log"
    local target_dir="${repo_dir}/www-client/google-chrome"
    local user_keys_before user_keys_after
    local rc=0

    setup_sync_chrome_gpg_work "${work}"
    printf 'EAPI=8\n' \
        > "${upstream_dir}/www-client/google-chrome/google-chrome-1.ebuild"
    git -C "${upstream_dir}" add --all
    GNUPGHOME="${user_gnupg}" \
        git -C "${upstream_dir}" commit \
            --gpg-sign="unpinned@example.invalid" \
            --message="unpinned commit" --quiet
    user_keys_before="$(
        gpg --batch --homedir "${user_gnupg}" --list-keys \
            --no-auto-check-trustdb --with-colons
    )"

    CHROME_MIRROR_DIR="${mirror_dir}" \
    GENTOO_MIRROR_URL="file://${upstream_dir}" \
    GNUPGHOME="${user_gnupg}" \
    TMPDIR="${tmp_out_dir}" \
        "${repo_dir}/.scripts/sync-chrome.sh" 2>"${err_file}" || rc="${?}"
    if (( rc == 0 )); then
        fail "sync-chrome.sh accepted commit signed by unpinned caller key"
    fi
    assert_contains "$(cat "${err_file}")" \
        "git commit verification failed for ${mirror_dir} (HEAD)." \
        "unpinned caller key reports commit verification failure"
    assert_eq "original-ebuild" "$(cat "${target_dir}/sentinel.txt")" \
        "unpinned commit must leave www-client/google-chrome unchanged"
    user_keys_after="$(
        gpg --batch --homedir "${user_gnupg}" --list-keys \
            --no-auto-check-trustdb --with-colons
    )"
    assert_eq "${user_keys_before}" "${user_keys_after}" \
        "sync-chrome.sh must not mutate caller GNUPGHOME on failure"
    assert_eq "" "$(ls -A "${tmp_out_dir}")" \
        "sync-chrome.sh cleans temp files on verification failure"

    gpgconf --homedir "${user_gnupg}" --kill all 2>/dev/null || true
    gpgconf --homedir "${pinned_gnupg}" --kill all 2>/dev/null || true
}

test_sync_chrome_gpg_accepts_pinned_key() {
    local work="${TMP_DIR}/sync-chrome-gpg-accept"
    local repo_dir="${work}/repo"
    local upstream_dir="${work}/upstream"
    local mirror_dir="${work}/mirror"
    local user_gnupg="${work}/user-gnupg"
    local pinned_gnupg="${work}/pinned-gnupg"
    local tmp_out_dir="${work}/tmp"
    local err_file="${work}/stderr.log"
    local target_dir="${repo_dir}/www-client/google-chrome"
    local user_keys_before user_keys_after
    local rc=0

    setup_sync_chrome_gpg_work "${work}"
    printf 'EAPI=8\n# pinned\n' \
        > "${upstream_dir}/www-client/google-chrome/google-chrome-1.ebuild"
    git -C "${upstream_dir}" add --all
    GNUPGHOME="${pinned_gnupg}" \
        git -C "${upstream_dir}" commit \
            --gpg-sign="pinned@example.invalid" \
            --message="pinned commit" --quiet
    user_keys_before="$(
        gpg --batch --homedir "${user_gnupg}" --list-keys \
            --no-auto-check-trustdb --with-colons
    )"

    CHROME_MIRROR_DIR="${mirror_dir}" \
    GENTOO_MIRROR_URL="file://${upstream_dir}" \
    GNUPGHOME="${user_gnupg}" \
    TMPDIR="${tmp_out_dir}" \
        "${repo_dir}/.scripts/sync-chrome.sh" 2>"${err_file}" || rc="${?}"
    assert_eq "0" "${rc}" \
        "sync-chrome.sh accepts commit signed by pinned key"
    assert_eq "updated" "$(cat "${target_dir}/sentinel.txt")" \
        "pinned commit updates www-client/google-chrome"
    user_keys_after="$(
        gpg --batch --homedir "${user_gnupg}" --list-keys \
            --no-auto-check-trustdb --with-colons
    )"
    assert_eq "${user_keys_before}" "${user_keys_after}" \
        "sync-chrome.sh must not mutate caller GNUPGHOME on success"
    assert_eq "" "$(ls -A "${tmp_out_dir}")" \
        "sync-chrome.sh cleans temp files on pinned verification success"

    gpgconf --homedir "${user_gnupg}" --kill all 2>/dev/null || true
    gpgconf --homedir "${pinned_gnupg}" --kill all 2>/dev/null || true
}

test_sync_chrome_private_tmp_mirror_isolation() {
    local work="${TMP_DIR}/sync-chrome-private-tmp"
    local repo_dir="${work}/repo"
    local upstream_dir="${work}/upstream"
    local explicit_mirror="${work}/explicit-mirror"
    local user_gnupg="${work}/user-gnupg"
    local pinned_gnupg="${work}/pinned-gnupg"
    local private_tmp="${work}/private-tmp"
    local update_log="${work}/update-args.log"
    local err_file="${work}/stderr.log"
    local marker_dir="/tmp/gentoo-mirror"
    local marker_file="${marker_dir}/INERT_PREEXISTING_MARKER"
    local created_marker_dir=0
    local rc=0

    setup_sync_chrome_gpg_work "${work}"
    mkdir --parents "${private_tmp}"
    chmod 0700 "${private_tmp}"

    cat << EOF > "${repo_dir}/.scripts/update-chrome.sh"
#!/usr/bin/env bash
set -euo pipefail
mirror_root="\$(dirname "\$(dirname "\${1}")")"
parent_root="\$(dirname "\${mirror_root}")"
parent_mode="\$(stat --format='%a' "\${parent_root}")"
printf '%s|%s\n' "\${1}" "\${parent_mode}" > "${update_log}"
printf 'updated\n' > "\${2}/sentinel.txt"
EOF
    chmod +x "${repo_dir}/.scripts/update-chrome.sh"

    printf 'EAPI=8\n# pinned\n' \
        > "${upstream_dir}/www-client/google-chrome/google-chrome-1.ebuild"
    git -C "${upstream_dir}" add --all
    GNUPGHOME="${pinned_gnupg}" \
        git -C "${upstream_dir}" commit \
            --gpg-sign="pinned@example.invalid" \
            --message="pinned commit" --quiet

    if [[ ! -e "${marker_dir}" ]]; then
        mkdir --parents "${marker_dir}"
        created_marker_dir=1
    fi
    printf 'inert\n' > "${marker_file}"

    env -u CHROME_MIRROR_DIR \
        GENTOO_MIRROR_URL="file://${upstream_dir}" \
        GNUPGHOME="${user_gnupg}" \
        TMPDIR="${private_tmp}" \
        "${repo_dir}/.scripts/sync-chrome.sh" 2>"${err_file}" || rc="${?}"

    local marker_ok=0
    if [[ -f "${marker_file}" && "$(cat "${marker_file}")" == "inert" ]]; then
        marker_ok=1
    fi
    rm --force "${marker_file}"
    if (( created_marker_dir == 1 )); then
        rmdir "${marker_dir}" 2>/dev/null || true
    fi

    assert_eq "0" "${rc}" \
        "sync-chrome.sh succeeds with CHROME_MIRROR_DIR unset"
    assert_eq "1" "${marker_ok}" \
        "sync-chrome.sh leaves /tmp/gentoo-mirror marker untouched"
    local log_entry=""
    log_entry="$(cat "${update_log}")"
    assert_contains "${log_entry}" "${private_tmp}/" \
        "sync-chrome.sh stages mirror under TMPDIR"
    assert_contains "${log_entry}" "/www-client/google-chrome|700" \
        "sync-chrome.sh uses a 0700 parent temp directory"
    assert_eq "" "$(ls -A "${private_tmp}")" \
        "sync-chrome.sh cleans up private temp mirror directory on exit"

    # Explicit CHROME_MIRROR_DIR must be preserved on exit.
    rc=0
    CHROME_MIRROR_DIR="${explicit_mirror}" \
    GENTOO_MIRROR_URL="file://${upstream_dir}" \
    GNUPGHOME="${user_gnupg}" \
    TMPDIR="${private_tmp}" \
        "${repo_dir}/.scripts/sync-chrome.sh" 2>"${err_file}" || rc="${?}"
    assert_eq "0" "${rc}" \
        "sync-chrome.sh succeeds with explicit CHROME_MIRROR_DIR"
    if [[ ! -d "${explicit_mirror}" ]]; then
        fail "sync-chrome.sh must not delete caller-supplied CHROME_MIRROR_DIR"
    fi
    assert_eq "" "$(ls -A "${private_tmp}")" \
        "sync-chrome.sh cleans temp files with explicit CHROME_MIRROR_DIR"

    gpgconf --homedir "${user_gnupg}" --kill all 2>/dev/null || true
    gpgconf --homedir "${pinned_gnupg}" --kill all 2>/dev/null || true
}

test_sync_chrome_help
test_sync_chrome_skips_when_up_to_date
test_sync_chrome_runs_full_pipeline
test_sync_chrome_check_script_and_output_errors
test_sync_chrome_forwards_widevine_url
test_sync_chrome_gpg_fingerprint_and_key_errors
test_sync_chrome_gpg_rejects_unpinned_caller_key
test_sync_chrome_gpg_accepts_pinned_key
test_sync_chrome_private_tmp_mirror_isolation
echo "All sync-chrome tests passed."
