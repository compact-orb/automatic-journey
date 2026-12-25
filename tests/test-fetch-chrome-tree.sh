#!/usr/bin/env bash
# Offline unit tests for .scripts/fetch-chrome-tree.sh.

set -euo pipefail

TESTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${TESTS_DIR}/.." && pwd)"
SCRIPT_DIR="${REPO_ROOT}/.scripts"
REAL_GIT="$(command -v git)"

# shellcheck source=tests/lib/assert.sh
source "${TESTS_DIR}/lib/assert.sh"
# shellcheck source=tests/lib/chrome-tree-helpers.sh
source "${TESTS_DIR}/lib/chrome-tree-helpers.sh"

MOCK_GENTOO_FPR="EF9538C9E8E64311A52CDEDFA13D0EF1914E7A72"
MOCK_GENTOO_VALIDSIG="[GNUPG:] VALIDSIG ${MOCK_GENTOO_FPR} 2026-01-01"
MOCK_GENTOO_VALIDSIG+=" 1767225600 0 4 0 1 8 00 ${MOCK_GENTOO_FPR}\n"

TMP_DIR="$(mktemp --directory)"
trap 'rm --force --recursive "${TMP_DIR}"' EXIT

test_fetch_chrome_tree_help_and_missing_mirror_dir() {
    local fetch_help
    local missing_dir="${TMP_DIR}/nonexistent-gentoo-mirror"
    local output
    local rc=0

    fetch_help="$("${SCRIPT_DIR}/fetch-chrome-tree.sh" --help)"
    assert_contains "${fetch_help}" "GENTOO_MIRROR_URL" \
        "fetch-chrome-tree.sh --help documents GENTOO_MIRROR_URL"
    assert_contains "${fetch_help}" "GH_TOKEN" \
        "fetch-chrome-tree.sh --help documents GH_TOKEN"

    output="$("${SCRIPT_DIR}/fetch-chrome-tree.sh" "${missing_dir}" 2>&1)" ||
        rc="${?}"
    assert_eq "1" "${rc}" "fetch-chrome-tree.sh missing mirror_dir exits 1"
    assert_contains "${output}" "Error: Mirror directory does not exist:" \
        "fetch-chrome-tree.sh reports missing mirror_dir cleanly"
    assert_not_contains "${output}" "No such file or directory" \
        "fetch-chrome-tree.sh avoids raw shell cd error"
}

test_fetch_chrome_tree_verified_happy_and_retry() {
    local work="${TMP_DIR}/fetch-chrome-verify-ok"
    local origin_dir="${work}/origin.git"
    local mirror_dir="${work}/gentoo-mirror"
    local bin_dir="${work}/bin"
    local map_dir="${work}/gh-api-map"
    local git_log="${work}/git.log"
    local gh_count="${work}/gh-tree-count"
    local extracted="${mirror_dir}/www-client/google-chrome"

    setup_fetch_chrome_tree_work "${work}"

    clone_partial_chrome_mirror "${origin_dir}" "${mirror_dir}"
    : > "${git_log}"
    GENTOO_MIRROR_URL="file://${origin_dir}" \
    MOCK_GH_API_MAP_DIR="${map_dir}" \
    MOCK_GIT_SUB_LOG="${git_log}" \
    MOCK_GIT_VERIFY_COMMIT_OK=1 \
    PATH="${bin_dir}:${PATH}" \
        "${SCRIPT_DIR}/fetch-chrome-tree.sh" "${mirror_dir}" >/dev/null
    if [[ ! -f "${extracted}/google-chrome-130.0.0.1.ebuild" ]]; then
        fail "fetch-chrome-tree.sh did not extract chrome ebuild"
    fi
    assert_eq "" "$(cat "${git_log}")" \
        "happy path must not trigger fallback clone"

    rm --force "${gh_count}"
    clone_partial_chrome_mirror "${origin_dir}" "${mirror_dir}"
    : > "${git_log}"
    GENTOO_MIRROR_URL="file://${origin_dir}" \
    MOCK_GH_API_FAIL_ONCE=1 \
    MOCK_GH_API_MAP_DIR="${map_dir}" \
    MOCK_GH_COUNT_FILE="${gh_count}" \
    MOCK_GIT_SUB_LOG="${git_log}" \
    MOCK_GIT_VERIFY_COMMIT_OK=1 \
    NET_GH_RETRIES=2 \
    NET_RETRY_DELAY=0 \
    PATH="${bin_dir}:${PATH}" \
        "${SCRIPT_DIR}/fetch-chrome-tree.sh" "${mirror_dir}" >/dev/null 2>&1
    assert_eq "3" "$(cat "${gh_count}")" \
        "fetch-chrome-tree.sh retries transient gh api failure"
    if [[ ! -f "${extracted}/google-chrome-130.0.0.1.ebuild" ]]; then
        fail "retried gh api did not extract chrome ebuild"
    fi
    assert_eq "" "$(cat "${git_log}")" \
        "retried gh api must not trigger fallback clone"
}

test_fetch_chrome_tree_fail_closed_integrity_errors() {
    local work="${TMP_DIR}/fetch-chrome-fail-closed"
    local origin_dir="${work}/origin.git"
    local mirror_dir="${work}/gentoo-mirror"
    local bin_dir="${work}/bin"
    local git_log="${work}/git.log"
    local extracted="${mirror_dir}/www-client/google-chrome"
    local bad_oid="0000000000000000000000000000000000000000"
    local mismatch_json
    mismatch_json='{"truncated":false,"tree":[{"mode":"040000",'
    mismatch_json+="\"type\":\"tree\",\"sha\":\"${bad_oid}\","
    mismatch_json+='"path":"www-client"}]}'
    local output=""
    local rc=0

    setup_fetch_chrome_tree_work "${work}"

    clone_partial_chrome_mirror "${origin_dir}" "${mirror_dir}"
    : > "${git_log}"
    output="$(
        GENTOO_MIRROR_URL="file://${origin_dir}" \
        MOCK_GH_API_STATIC="${mismatch_json}" \
        MOCK_GIT_SUB_LOG="${git_log}" \
        MOCK_GIT_VERIFY_COMMIT_OK=1 \
        PATH="${bin_dir}:${PATH}" \
            "${SCRIPT_DIR}/fetch-chrome-tree.sh" "${mirror_dir}" 2>&1
    )" || rc="${?}"
    assert_eq "1" "${rc}" "tree-hash mismatch exits 1"
    assert_contains "${output}" "Tree hash mismatch" \
        "tree-hash mismatch reports error"
    assert_eq "" "$(cat "${git_log}")" \
        "tree-hash mismatch must not fall back to sparse clone"
    if [[ -e "${extracted}" ]]; then
        fail "tree-hash mismatch must not extract chrome tree"
    fi

    clone_partial_chrome_mirror "${origin_dir}" "${mirror_dir}"
    : > "${git_log}"
    rc=0
    output="$(
        GENTOO_MIRROR_URL="file://${origin_dir}" \
        MOCK_GH_API_STATIC='{"truncated":true,"tree":[]}' \
        MOCK_GIT_SUB_LOG="${git_log}" \
        MOCK_GIT_VERIFY_COMMIT_OK=1 \
        PATH="${bin_dir}:${PATH}" \
            "${SCRIPT_DIR}/fetch-chrome-tree.sh" "${mirror_dir}" 2>&1
    )" || rc="${?}"
    assert_eq "1" "${rc}" "truncated JSON exits 1"
    assert_contains "${output}" "truncated or malformed" \
        "truncated JSON reports error"
    assert_eq "" "$(cat "${git_log}")" \
        "truncated JSON must not fall back to sparse clone"

    clone_partial_chrome_mirror "${origin_dir}" "${mirror_dir}"
    : > "${git_log}"
    rc=0
    output="$(
        GENTOO_MIRROR_URL="file://${origin_dir}" \
        MOCK_GH_API_STATIC='{"truncated":false,"tree":"not-an-array"}' \
        MOCK_GIT_SUB_LOG="${git_log}" \
        MOCK_GIT_VERIFY_COMMIT_OK=1 \
        PATH="${bin_dir}:${PATH}" \
            "${SCRIPT_DIR}/fetch-chrome-tree.sh" "${mirror_dir}" 2>&1
    )" || rc="${?}"
    assert_eq "1" "${rc}" "malformed JSON exits 1"
    assert_contains "${output}" "truncated or malformed" \
        "malformed JSON reports error"
    assert_eq "" "$(cat "${git_log}")" \
        "malformed JSON must not fall back to sparse clone"
}

test_fetch_chrome_tree_api_fallback() {
    local work="${TMP_DIR}/fetch-chrome-fallback"
    local origin_dir="${work}/origin.git"
    local mirror_dir="${work}/gentoo-mirror"
    local bin_dir="${work}/bin"
    local git_log="${work}/git.log"
    local extracted="${mirror_dir}/www-client/google-chrome"
    local output

    setup_fetch_chrome_tree_work "${work}"
    clone_partial_chrome_mirror "${origin_dir}" "${mirror_dir}"
    : > "${git_log}"

    output="$(
        GENTOO_MIRROR_URL="file://${origin_dir}" \
        MOCK_GH_FAIL=1 \
        MOCK_GIT_SUB_LOG="${git_log}" \
        MOCK_GIT_VERIFY_COMMIT_OK=1 \
        MOCK_GIT_VERIFY_COMMIT_OUT="${MOCK_GENTOO_VALIDSIG}" \
        NET_GH_RETRIES=2 \
        NET_RETRY_DELAY=0 \
        PATH="${bin_dir}:${PATH}" \
            "${SCRIPT_DIR}/fetch-chrome-tree.sh" "${mirror_dir}" 2>&1
    )"
    assert_contains "${output}" "falling back to sparse-checkout clone" \
        "API failure logs fallback warning"
    assert_contains "$(cat "${git_log}")" "--sparse" \
        "API failure runs sparse clone"
    assert_contains "$(cat "${git_log}")" "verify-commit --raw HEAD" \
        "fallback clone verifies commit signature"
    if [[ ! -f "${extracted}/google-chrome-130.0.0.1.ebuild" ]]; then
        fail "fallback_sparse_clone did not check out chrome ebuild"
    fi
}

test_fetch_chrome_tree_fetch_fallback() {
    local work="${TMP_DIR}/fetch-chrome-oid-fallback"
    local origin_dir="${work}/origin.git"
    local mirror_dir="${work}/gentoo-mirror"
    local bin_dir="${work}/bin"
    local map_dir="${work}/gh-api-map"
    local git_log="${work}/git.log"
    local extracted="${mirror_dir}/www-client/google-chrome"
    local output

    setup_fetch_chrome_tree_work "${work}"
    clone_partial_chrome_mirror "${origin_dir}" "${mirror_dir}"
    : > "${git_log}"

    output="$(
        GENTOO_MIRROR_URL="file://${origin_dir}" \
        MOCK_GH_API_MAP_DIR="${map_dir}" \
        MOCK_GIT_FAIL_SUBS="fetch_stdin" \
        MOCK_GIT_SUB_LOG="${git_log}" \
        MOCK_GIT_VERIFY_COMMIT_OK=1 \
        MOCK_GIT_VERIFY_COMMIT_OUT="${MOCK_GENTOO_VALIDSIG}" \
        NET_GIT_RETRIES=2 \
        NET_RETRY_DELAY=0 \
        PATH="${bin_dir}:${PATH}" \
            "${SCRIPT_DIR}/fetch-chrome-tree.sh" "${mirror_dir}" 2>&1
    )"
    assert_contains "${output}" "Tree OID fetch failed" \
        "failed tree OID fetch logs fallback warning"
    assert_eq "2" "$(grep --count '^fetch-fail ' "${git_log}")" \
        "tree OID fetch retries before falling back"
    assert_contains "$(cat "${git_log}")" "--sparse" \
        "failed tree OID fetch falls back to sparse clone"
    assert_contains "$(cat "${git_log}")" "verify-commit --raw HEAD" \
        "sparse fallback verifies commit signature"
    if [[ ! -f "${extracted}/google-chrome-130.0.0.1.ebuild" ]]; then
        fail "fetch fallback did not check out chrome ebuild"
    fi
}

test_fetch_chrome_tree_retries_and_cleanup() {
    local work="${TMP_DIR}/fetch-chrome-retry-cleanup"
    local origin_dir="${work}/origin.git"
    local mirror_dir="${work}/gentoo-mirror"
    local bin_dir="${work}/bin"
    local map_dir="${work}/gh-api-map"
    local state_dir="${work}/git-state"
    local env_log="${work}/git-env.log"
    local extracted="${mirror_dir}/www-client/google-chrome"

    setup_fetch_chrome_tree_work "${work}"

    # 1. Transient git fetch --stdin failure retries and re-pipes tree OID
    clone_partial_chrome_mirror "${origin_dir}" "${mirror_dir}"
    rm --force --recursive "${state_dir}" "${env_log}"
    GENTOO_MIRROR_URL="file://${origin_dir}" \
    MOCK_GH_API_MAP_DIR="${map_dir}" \
    MOCK_GIT_ENV_LOG="${env_log}" \
    MOCK_GIT_ENV_SUBS="fetch_stdin" \
    MOCK_GIT_FAIL_ONCE_SUBS="fetch_stdin" \
    MOCK_GIT_STATE_DIR="${state_dir}" \
    MOCK_GIT_VERIFY_COMMIT_OK=1 \
    NET_GIT_RETRIES=2 \
    NET_RETRY_DELAY=0 \
    PATH="${bin_dir}:${PATH}" \
        "${SCRIPT_DIR}/fetch-chrome-tree.sh" "${mirror_dir}" >/dev/null 2>&1
    assert_eq "2" "$(cat "${state_dir}/fetch_stdin")" \
        "fetch-chrome-tree.sh retries git fetch --stdin once"
    assert_contains "$(cat "${env_log}")" "sub=fetch|" \
        "fetch-chrome-tree.sh invokes git fetch"
    assert_contains "$(cat "${env_log}")" "prompt=0|limit=1000|time=30|" \
        "fetch-chrome-tree.sh passes low-speed env vars to git fetch"
    if [[ ! -f "${extracted}/google-chrome-130.0.0.1.ebuild" ]]; then
        fail "retried git fetch --stdin did not extract chrome ebuild"
    fi

    # 2. fallback_sparse_clone cleans partial mirror_dir before retrying
    clone_partial_chrome_mirror "${origin_dir}" "${mirror_dir}"
    rm --force --recursive "${state_dir}" "${env_log}"
    GENTOO_MIRROR_URL="file://${origin_dir}" \
    MOCK_GH_FAIL=1 \
    MOCK_GIT_CLONE_PARTIAL_DIR="${mirror_dir}" \
    MOCK_GIT_ENV_LOG="${env_log}" \
    MOCK_GIT_ENV_SUBS="clone" \
    MOCK_GIT_FAIL_ONCE_SUBS="clone" \
    MOCK_GIT_STATE_DIR="${state_dir}" \
    MOCK_GIT_VERIFY_COMMIT_OK=1 \
    MOCK_GIT_VERIFY_COMMIT_OUT="${MOCK_GENTOO_VALIDSIG}" \
    NET_GH_RETRIES=1 \
    NET_GIT_RETRIES=2 \
    NET_RETRY_DELAY=0 \
    PATH="${bin_dir}:${PATH}" \
        "${SCRIPT_DIR}/fetch-chrome-tree.sh" "${mirror_dir}" >/dev/null 2>&1
    assert_eq "2" "$(cat "${state_dir}/clone")" \
        "fallback_sparse_clone retries after cleaning partial mirror dir"
    assert_contains "$(cat "${env_log}")" "sub=clone|" \
        "fallback_sparse_clone invokes git clone"
    assert_contains "$(cat "${env_log}")" "prompt=0|limit=1000|time=30|" \
        "fallback_sparse_clone passes low-speed env vars to git clone"
    if [[ -e "${mirror_dir}/partial.tmp" ]]; then
        fail "fallback_sparse_clone left partial file from failed attempt"
    fi
    if [[ ! -f "${extracted}/google-chrome-130.0.0.1.ebuild" ]]; then
        fail "retried fallback_sparse_clone did not extract chrome ebuild"
    fi
}

test_fetch_chrome_tree_sparse_checkout_retry() {
    local work="${TMP_DIR}/fetch-chrome-sparse-retry"
    local origin_dir="${work}/origin.git"
    local mirror_dir="${work}/gentoo-mirror"
    local bin_dir="${work}/bin"
    local state_dir="${work}/git-state"
    local extracted="${mirror_dir}/www-client/google-chrome"
    local rc=0

    setup_fetch_chrome_tree_work "${work}"

    # 1. Transient sparse-checkout failure skips checkout and retries
    clone_partial_chrome_mirror "${origin_dir}" "${mirror_dir}"
    rm --force --recursive "${state_dir}"
    GENTOO_MIRROR_URL="file://${origin_dir}" \
    MOCK_GH_FAIL=1 \
    MOCK_GIT_FAIL_ONCE_SUBS="sparse-checkout" \
    MOCK_GIT_STATE_DIR="${state_dir}" \
    MOCK_GIT_VERIFY_COMMIT_OK=1 \
    MOCK_GIT_VERIFY_COMMIT_OUT="${MOCK_GENTOO_VALIDSIG}" \
    NET_GH_RETRIES=1 \
    NET_GIT_RETRIES=2 \
    NET_RETRY_DELAY=0 \
    PATH="${bin_dir}:${PATH}" \
        "${SCRIPT_DIR}/fetch-chrome-tree.sh" "${mirror_dir}" >/dev/null 2>&1
    assert_eq "2" "$(cat "${state_dir}/sparse-checkout")" \
        "sparse-checkout failure triggers retry"
    assert_eq "1" "$(cat "${state_dir}/checkout")" \
        "failed sparse-checkout stops before net_git checkout"
    if [[ ! -f "${extracted}/google-chrome-130.0.0.1.ebuild" ]]; then
        fail "retried sparse-checkout did not extract chrome ebuild"
    fi

    # 2. Persistent sparse-checkout failure exits non-zero without checkout
    clone_partial_chrome_mirror "${origin_dir}" "${mirror_dir}"
    rm --force --recursive "${state_dir}"
    rc=0
    GENTOO_MIRROR_URL="file://${origin_dir}" \
    MOCK_GH_FAIL=1 \
    MOCK_GIT_FAIL_SUBS="sparse-checkout" \
    MOCK_GIT_STATE_DIR="${state_dir}" \
    MOCK_GIT_VERIFY_COMMIT_OK=1 \
    NET_GH_RETRIES=1 \
    NET_GIT_RETRIES=2 \
    NET_RETRY_DELAY=0 \
    PATH="${bin_dir}:${PATH}" \
        "${SCRIPT_DIR}/fetch-chrome-tree.sh" "${mirror_dir}" \
        >/dev/null 2>&1 || rc="${?}"
    assert_eq "128" "${rc}" \
        "persistent sparse-checkout failure exits non-zero"
    assert_eq "2" "$(cat "${state_dir}/sparse-checkout")" \
        "persistent sparse-checkout failure retries NET_GIT_RETRIES times"
    if [[ -f "${state_dir}/checkout" ]]; then
        fail "persistent sparse-checkout failure must not run checkout"
    fi
}

setup_gpg_pinning_repo() {
    local work="${1}"
    local repo_dir="${work}/repo"
    local origin_dir="${work}/origin.git"
    local seed_dir="${work}/seed"
    local bin_dir="${work}/bin"
    local user_gnupg="${work}/user-gnupg"
    local pinned_gnupg="${work}/pinned-gnupg"

    mkdir --parents \
        "${repo_dir}/.github/keys" \
        "${repo_dir}/.scripts" \
        "${bin_dir}" \
        "${user_gnupg}" \
        "${pinned_gnupg}" \
        "${work}/tmp"
    chmod 0700 "${user_gnupg}" "${pinned_gnupg}"

    cp "${SCRIPT_DIR}/fetch-chrome-tree.sh" \
        "${SCRIPT_DIR}/lib-gpg.sh" \
        "${SCRIPT_DIR}/lib-net.sh" \
        "${repo_dir}/.scripts/"
    install_mock_gh "${bin_dir}"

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

    init_test_repo_with_origin "${seed_dir}" "${origin_dir}"
    git -C "${origin_dir}" config uploadpack.allowFilter true
    git -C "${origin_dir}" config uploadpack.allowAnySHA1InWant true
    mkdir --parents "${seed_dir}/www-client/google-chrome"
}

test_fetch_chrome_tree_fallback_gpg_rejects_unpinned() {
    local work="${TMP_DIR}/fetch-chrome-gpg-reject"
    local repo_dir="${work}/repo"
    local origin_dir="${work}/origin.git"
    local seed_dir="${work}/seed"
    local mirror_dir="${work}/gentoo-mirror"
    local bin_dir="${work}/bin"
    local user_gnupg="${work}/user-gnupg"
    local pinned_gnupg="${work}/pinned-gnupg"
    local tmp_out_dir="${work}/tmp"
    local extracted="${mirror_dir}/www-client/google-chrome"
    local user_keys_before user_keys_after
    local rc=0

    setup_gpg_pinning_repo "${work}"
    printf 'EAPI=8\n# unpinned\n' \
        > "${seed_dir}/www-client/google-chrome/google-chrome-130.0.0.1.ebuild"
    git -C "${seed_dir}" add --all
    GNUPGHOME="${user_gnupg}" \
        git -C "${seed_dir}" commit \
            --gpg-sign="unpinned@example.invalid" \
            --message="unpinned chrome" --quiet
    git -C "${seed_dir}" push --quiet origin main
    clone_partial_chrome_mirror "${origin_dir}" "${mirror_dir}"
    user_keys_before="$(
        gpg --batch --homedir "${user_gnupg}" --list-keys \
            --no-auto-check-trustdb --with-colons
    )"

    GENTOO_MIRROR_URL="file://${origin_dir}" \
    GNUPGHOME="${user_gnupg}" \
    MOCK_GH_FAIL=1 \
    NET_GH_RETRIES=1 \
    NET_RETRY_DELAY=0 \
    PATH="${bin_dir}:${PATH}" \
    TMPDIR="${tmp_out_dir}" \
        "${repo_dir}/.scripts/fetch-chrome-tree.sh" "${mirror_dir}" \
        >/dev/null 2>&1 || rc="${?}"
    if (( rc == 0 )); then
        fail "fallback_sparse_clone accepted unpinned commit from GNUPGHOME"
    fi
    if [[ -e "${extracted}" ]]; then
        fail "fallback_sparse_clone left extracted tree after failed verify"
    fi
    user_keys_after="$(
        gpg --batch --homedir "${user_gnupg}" --list-keys \
            --no-auto-check-trustdb --with-colons
    )"
    assert_eq "${user_keys_before}" "${user_keys_after}" \
        "fetch-chrome-tree.sh must not mutate caller GNUPGHOME on failure"
    assert_eq "" "$(ls -A "${tmp_out_dir}")" \
        "fetch-chrome-tree.sh cleans temp dirs on verification failure"

    gpgconf --homedir "${user_gnupg}" --kill all 2>/dev/null || true
    gpgconf --homedir "${pinned_gnupg}" --kill all 2>/dev/null || true
}

test_fetch_chrome_tree_fallback_gpg_accepts_pinned() {
    local work="${TMP_DIR}/fetch-chrome-gpg-accept"
    local repo_dir="${work}/repo"
    local origin_dir="${work}/origin.git"
    local seed_dir="${work}/seed"
    local mirror_dir="${work}/gentoo-mirror"
    local bin_dir="${work}/bin"
    local user_gnupg="${work}/user-gnupg"
    local pinned_gnupg="${work}/pinned-gnupg"
    local tmp_out_dir="${work}/tmp"
    local extracted="${mirror_dir}/www-client/google-chrome"
    local user_keys_before user_keys_after
    local rc=0

    setup_gpg_pinning_repo "${work}"
    printf 'EAPI=8\n# pinned\n' \
        > "${seed_dir}/www-client/google-chrome/google-chrome-130.0.0.1.ebuild"
    git -C "${seed_dir}" add --all
    GNUPGHOME="${pinned_gnupg}" \
        git -C "${seed_dir}" commit \
            --gpg-sign="pinned@example.invalid" \
            --message="pinned chrome" --quiet
    git -C "${seed_dir}" push --quiet origin main
    clone_partial_chrome_mirror "${origin_dir}" "${mirror_dir}"
    user_keys_before="$(
        gpg --batch --homedir "${user_gnupg}" --list-keys \
            --no-auto-check-trustdb --with-colons
    )"

    GENTOO_MIRROR_URL="file://${origin_dir}" \
    GNUPGHOME="${user_gnupg}" \
    MOCK_GH_FAIL=1 \
    NET_GH_RETRIES=1 \
    NET_RETRY_DELAY=0 \
    PATH="${bin_dir}:${PATH}" \
    TMPDIR="${tmp_out_dir}" \
        "${repo_dir}/.scripts/fetch-chrome-tree.sh" "${mirror_dir}" \
        >/dev/null 2>&1 || rc="${?}"
    assert_eq "0" "${rc}" \
        "fallback_sparse_clone accepts commit signed by pinned key"
    if [[ ! -f "${extracted}/google-chrome-130.0.0.1.ebuild" ]]; then
        fail "fallback_sparse_clone did not extract pinned chrome ebuild"
    fi
    user_keys_after="$(
        gpg --batch --homedir "${user_gnupg}" --list-keys \
            --no-auto-check-trustdb --with-colons
    )"
    assert_eq "${user_keys_before}" "${user_keys_after}" \
        "fetch-chrome-tree.sh must not mutate caller GNUPGHOME on success"
    assert_eq "" "$(ls -A "${tmp_out_dir}")" \
        "fetch-chrome-tree.sh cleans temp dirs on verification success"

    gpgconf --homedir "${user_gnupg}" --kill all 2>/dev/null || true
    gpgconf --homedir "${pinned_gnupg}" --kill all 2>/dev/null || true
}

test_fetch_chrome_tree_help_and_missing_mirror_dir
test_fetch_chrome_tree_verified_happy_and_retry
test_fetch_chrome_tree_fail_closed_integrity_errors
test_fetch_chrome_tree_api_fallback
test_fetch_chrome_tree_fetch_fallback
test_fetch_chrome_tree_retries_and_cleanup
test_fetch_chrome_tree_sparse_checkout_retry
test_fetch_chrome_tree_fallback_gpg_rejects_unpinned
test_fetch_chrome_tree_fallback_gpg_accepts_pinned
echo "All fetch-chrome-tree tests passed."
