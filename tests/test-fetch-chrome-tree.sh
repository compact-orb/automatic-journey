#!/usr/bin/env bash
# Offline unit tests for .scripts/fetch-chrome-tree.sh.

set -euo pipefail

TESTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${TESTS_DIR}/.." && pwd)"
SCRIPT_DIR="${REPO_ROOT}/.scripts"
REAL_GIT="$(command -v git)"

# shellcheck source=tests/lib/assert.sh
source "${TESTS_DIR}/lib/assert.sh"
# shellcheck source=tests/lib/git-helpers.sh
source "${TESTS_DIR}/lib/git-helpers.sh"
# shellcheck source=tests/lib/mock-gh.sh
source "${TESTS_DIR}/lib/mock-gh.sh"
# shellcheck source=tests/lib/mock-git.sh
source "${TESTS_DIR}/lib/mock-git.sh"

MOCK_GENTOO_FPR="EF9538C9E8E64311A52CDEDFA13D0EF1914E7A72"
MOCK_GENTOO_VALIDSIG="[GNUPG:] VALIDSIG ${MOCK_GENTOO_FPR} 2026-01-01"
MOCK_GENTOO_VALIDSIG+=" 1767225600 0 4 0 1 8 00 ${MOCK_GENTOO_FPR}\n"

TMP_DIR="$(mktemp --directory)"
trap 'rm --force --recursive "${TMP_DIR}"' EXIT

install_mock_chrome_tree_tools() {
    local bin_dir="${1}"
    local root_oid="${2}"
    local www_oid="${3}"
    local chrome_oid="${4}"
    local map_dir="${5}"
    local root_json www_json

    root_json="$(
        printf '{"truncated":false,"tree":[{"mode":"040000",'
        printf '"type":"tree","sha":"%s","path":"www-client"}]}' \
            "${www_oid}"
    )"
    www_json="$(
        printf '{"truncated":false,"tree":[{"mode":"040000",'
        printf '"type":"tree","sha":"%s","path":"google-chrome"}]}' \
            "${chrome_oid}"
    )"

    mkdir --parents "${map_dir}"
    printf '%s\n' "${root_json}" > "${map_dir}/${root_oid}"
    printf '%s\n' "${www_json}" > "${map_dir}/${www_oid}"

    install_mock_gh "${bin_dir}"
    install_mock_git "${bin_dir}" "${REAL_GIT}"
}

setup_fetch_chrome_tree_work() {
    local work="${1}"
    local origin_dir="${work}/origin.git"
    local seed_dir="${work}/seed"
    local bin_dir="${work}/bin"
    local map_dir="${work}/gh-api-map"
    local root_oid www_oid chrome_oid

    mkdir --parents "${bin_dir}"
    init_test_repo_with_origin "${seed_dir}" "${origin_dir}"
    git -C "${origin_dir}" config uploadpack.allowFilter true
    git -C "${origin_dir}" config uploadpack.allowAnySHA1InWant true

    mkdir --parents "${seed_dir}/www-client/google-chrome"
    printf 'EAPI=8\n# verified chrome\n' \
        > "${seed_dir}/www-client/google-chrome/google-chrome-130.0.0.1.ebuild"
    printf 'DIST google-chrome.deb 1 BLAKE2B aa SHA512 bb\n' \
        > "${seed_dir}/www-client/google-chrome/Manifest"
    git -C "${seed_dir}" add --all
    git -C "${seed_dir}" commit --message="seed chrome" --quiet
    git -C "${seed_dir}" push --quiet origin main

    root_oid="$(git -C "${origin_dir}" rev-parse 'HEAD^{tree}')"
    www_oid="$(git -C "${origin_dir}" rev-parse 'HEAD:www-client')"
    chrome_oid="$(
        git -C "${origin_dir}" rev-parse 'HEAD:www-client/google-chrome'
    )"
    install_mock_chrome_tree_tools \
        "${bin_dir}" "${root_oid}" "${www_oid}" "${chrome_oid}" "${map_dir}"
}

clone_partial_chrome_mirror() {
    local origin_dir="${1}"
    local mirror_dir="${2}"

    rm --force --recursive "${mirror_dir}"
    "${REAL_GIT}" clone \
        --depth=1 \
        --filter=tree:0 \
        --no-checkout \
        --quiet \
        "file://${origin_dir}" \
        "${mirror_dir}"
}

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

test_fetch_chrome_tree_verified_and_fail_closed() {
    local work="${TMP_DIR}/fetch-chrome-verify"
    local origin_dir="${work}/origin.git"
    local mirror_dir="${work}/gentoo-mirror"
    local bin_dir="${work}/bin"
    local map_dir="${work}/gh-api-map"
    local git_log="${work}/git.log"
    local extracted="${mirror_dir}/www-client/google-chrome"
    local bad_oid="0000000000000000000000000000000000000000"
    local mismatch_json
    mismatch_json='{"truncated":false,"tree":[{"mode":"040000",'
    mismatch_json+="\"type\":\"tree\",\"sha\":\"${bad_oid}\","
    mismatch_json+='"path":"www-client"}]}'
    local output rc=0

    setup_fetch_chrome_tree_work "${work}"

    # 1. Happy path verifies tree hashes and extracts google-chrome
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

    # 2. Tree-hash mismatch fails closed without fallback
    clone_partial_chrome_mirror "${origin_dir}" "${mirror_dir}"
    : > "${git_log}"
    rc=0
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

    # 3. Truncated JSON fails closed without fallback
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

    # 4. Malformed tree JSON fails closed without fallback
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

    # 5. Transient gh api failure retries and extracts without fallback
    local gh_count="${work}/gh-tree-count"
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

test_fetch_chrome_tree_fallback_gpg_pinning() {
    local work="${TMP_DIR}/fetch-chrome-gpg-pin"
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
    local rc

    mkdir --parents \
        "${repo_dir}/.github/keys" \
        "${repo_dir}/.scripts" \
        "${bin_dir}" \
        "${user_gnupg}" \
        "${pinned_gnupg}" \
        "${tmp_out_dir}"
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
    printf 'EAPI=8\n# unpinned\n' \
        > "${seed_dir}/www-client/google-chrome/google-chrome-130.0.0.1.ebuild"
    git -C "${seed_dir}" add --all

    # 1. Fallback clone rejects commit signed by unpinned key in GNUPGHOME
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

    rc=0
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

    # 2. Fallback clone accepts commit signed by pinned key without GNUPGHOME
    printf 'EAPI=8\n# pinned\n' \
        > "${seed_dir}/www-client/google-chrome/google-chrome-130.0.0.1.ebuild"
    git -C "${seed_dir}" add --all
    GNUPGHOME="${pinned_gnupg}" \
        git -C "${seed_dir}" commit \
            --gpg-sign="pinned@example.invalid" \
            --message="pinned chrome" --quiet
    git -C "${seed_dir}" push --quiet origin main
    clone_partial_chrome_mirror "${origin_dir}" "${mirror_dir}"

    rc=0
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

test_fetch_chrome_tree_source_guard() {
    local sub_tmp="${TMP_DIR}/fetch-chrome-source-tmp"
    local caller_dir="${TMP_DIR}/fetch-chrome-caller-cwd"
    local guard_out

    mkdir --parents "${sub_tmp}" "${caller_dir}"

    guard_out="$(
        TMPDIR="${sub_tmp}" bash -c '
            cd "'"${caller_dir}"'"
            SCRIPT_DIR="/caller/scripts"
            REPO_ROOT="/caller/repo"
            source "'"${SCRIPT_DIR}/fetch-chrome-tree.sh"'"
            printf "e=%s|nullglob=%s|trap=%s|sd=%s|rr=%s|pwd=%s\n" \
                "$([[ $- == *e* ]] && echo on || echo off)" \
                "$(shopt -q nullglob && echo on || echo off)" \
                "$(trap -p EXIT)" \
                "${SCRIPT_DIR}" \
                "${REPO_ROOT}" \
                "${PWD}"
        '
    )"
    local expected="e=off|nullglob=off|trap="
    expected+="|sd=/caller/scripts|rr=/caller/repo|pwd=${caller_dir}"
    assert_eq "${expected}" "${guard_out}" \
        "sourcing fetch-chrome-tree.sh leaves state intact"
    assert_eq "" "$(find "${sub_tmp}" -mindepth 1)" \
        "sourcing fetch-chrome-tree.sh creates no temporary files"

    guard_out="$(
        bash -c '
            set -euo pipefail
            net_retry() { printf "stub-net-retry\n"; }
            gpg_verify_pinned_commit() { printf "stub-gpg-verify\n"; }
            source "'"${SCRIPT_DIR}/fetch-chrome-tree.sh"'"
            net_retry
            gpg_verify_pinned_commit
        '
    )"
    assert_eq "$(printf 'stub-net-retry\nstub-gpg-verify')" "${guard_out}" \
        "sourcing fetch-chrome-tree.sh preserves pre-defined stubs"
}

test_fetch_chrome_tree_resolve_verified_child_tree_direct() {
    local work="${TMP_DIR}/fetch-chrome-direct"
    local bare_git="${work}/verify.git"
    local child_oid="1111111111111111111111111111111111111111"
    local parent_oid valid_json out=""
    local rc=0

    mkdir --parents "${bare_git}"
    git init --bare --quiet "${bare_git}"

    parent_oid="$(
        printf '040000 tree %s\twww-client\0' "${child_oid}" |
            GIT_DIR="${bare_git}" git mktree --missing -z
    )"
    valid_json="$(
        printf '{"truncated":false,"tree":[{"mode":"040000",'
        printf '"type":"tree","sha":"%s","path":"www-client"}]}' \
            "${child_oid}"
    )"

    # 1. Verified child tree resolves cleanly
    out="$(
        # shellcheck source=.scripts/fetch-chrome-tree.sh
        source "${SCRIPT_DIR}/fetch-chrome-tree.sh"
        net_gh() { printf '%s' "${valid_json}"; }
        resolve_verified_child_tree \
            "${parent_oid}" "www-client" "${bare_git}"
    )"
    assert_eq "${child_oid}" "${out}" \
        "resolve_verified_child_tree returns verified child OID"

    # 2. Transient API error returns 2
    rc=0
    (
        # shellcheck source=.scripts/fetch-chrome-tree.sh
        source "${SCRIPT_DIR}/fetch-chrome-tree.sh"
        net_gh() { return 1; }
        resolve_verified_child_tree \
            "${parent_oid}" "www-client" "${bare_git}"
    ) || rc="${?}"
    assert_eq "2" "${rc}" \
        "resolve_verified_child_tree returns 2 on API error"

    # 3. Truncated JSON fails closed with exit 1
    rc=0
    out="$(
        # shellcheck source=.scripts/fetch-chrome-tree.sh
        source "${SCRIPT_DIR}/fetch-chrome-tree.sh"
        net_gh() { printf '{"truncated":true,"tree":[]}'; }
        resolve_verified_child_tree \
            "${parent_oid}" "www-client" "${bare_git}" 2>&1
    )" || rc="${?}"
    assert_eq "1" "${rc}" \
        "resolve_verified_child_tree fails closed on truncated tree"
    assert_contains "${out}" "truncated or malformed" \
        "resolve_verified_child_tree reports truncated response"

    # 4. Tampered tree hash fails closed with exit 1
    rc=0
    out="$(
        # shellcheck source=.scripts/fetch-chrome-tree.sh
        source "${SCRIPT_DIR}/fetch-chrome-tree.sh"
        net_gh() { printf '%s' "${valid_json}"; }
        resolve_verified_child_tree \
            "2222222222222222222222222222222222222222" \
            "www-client" "${bare_git}" 2>&1
    )" || rc="${?}"
    assert_eq "1" "${rc}" \
        "resolve_verified_child_tree fails closed on hash mismatch"
    assert_contains "${out}" "Tree hash mismatch" \
        "resolve_verified_child_tree reports tree hash mismatch"

    # 5. Missing child tree fails closed with exit 1
    rc=0
    out="$(
        # shellcheck source=.scripts/fetch-chrome-tree.sh
        source "${SCRIPT_DIR}/fetch-chrome-tree.sh"
        net_gh() { printf '%s' "${valid_json}"; }
        resolve_verified_child_tree \
            "${parent_oid}" "missing-child" "${bare_git}" 2>&1
    )" || rc="${?}"
    assert_eq "1" "${rc}" \
        "resolve_verified_child_tree fails closed on missing child"
    assert_contains "${out}" "Child tree 'missing-child' not found" \
        "resolve_verified_child_tree reports missing child tree"
}

test_fetch_chrome_tree_parse_args_direct() {
    local out=""
    local rc=0

    # 1. Default mirror directory when no arguments are passed
    out="$(
        # shellcheck source=.scripts/fetch-chrome-tree.sh
        source "${SCRIPT_DIR}/fetch-chrome-tree.sh"
        SHOW_HELP=0
        MIRROR_ARG=""
        parse_args
        printf 'help=%s|mirror=%s\n' "${SHOW_HELP}" "${MIRROR_ARG}"
    )"
    assert_eq "help=0|mirror=/tmp/gentoo-mirror" "${out}" \
        "parse_args defaults to /tmp/gentoo-mirror"

    # 2. Explicit positional mirror directory
    out="$(
        # shellcheck source=.scripts/fetch-chrome-tree.sh
        source "${SCRIPT_DIR}/fetch-chrome-tree.sh"
        SHOW_HELP=0
        MIRROR_ARG=""
        parse_args "/custom/mirror"
        printf 'help=%s|mirror=%s\n' "${SHOW_HELP}" "${MIRROR_ARG}"
    )"
    assert_eq "help=0|mirror=/custom/mirror" "${out}" \
        "parse_args accepts positional mirror_dir"

    # 3. End-of-options marker allows dash-prefixed mirror_dir
    out="$(
        # shellcheck source=.scripts/fetch-chrome-tree.sh
        source "${SCRIPT_DIR}/fetch-chrome-tree.sh"
        SHOW_HELP=0
        MIRROR_ARG=""
        parse_args -- -dash-mirror
        printf 'help=%s|mirror=%s\n' "${SHOW_HELP}" "${MIRROR_ARG}"
    )"
    assert_eq "help=0|mirror=-dash-mirror" "${out}" \
        "parse_args supports -- separator"

    # 4. Help flags set SHOW_HELP=1 and exit 0
    local flag
    for flag in -h --help; do
        out="$(
            # shellcheck source=.scripts/fetch-chrome-tree.sh
            source "${SCRIPT_DIR}/fetch-chrome-tree.sh"
            SHOW_HELP=0
            MIRROR_ARG=""
            parse_args "${flag}"
            printf 'help=%s\n' "${SHOW_HELP}"
        )"
        assert_eq "help=1" "${out}" \
            "parse_args ${flag} sets SHOW_HELP=1"
    done

    # 5. Unknown option fails with exit 1 and prints usage to stderr
    rc=0
    out="$(
        # shellcheck source=.scripts/fetch-chrome-tree.sh
        source "${SCRIPT_DIR}/fetch-chrome-tree.sh"
        parse_args --bogus 2>&1
    )" || rc="${?}"
    assert_eq "1" "${rc}" "parse_args rejects unknown option with exit 1"
    assert_contains "${out}" "Error: Unknown option: --bogus" \
        "parse_args reports unknown option"
    assert_contains "${out}" "Usage: fetch-chrome-tree.sh" \
        "parse_args prints usage on unknown option"
}

test_fetch_chrome_tree_resolve_chrome_tree_oid_direct() {
    local work="${TMP_DIR}/fetch-chrome-resolve-oid"
    local bare_git="${work}/verify.git"
    local chrome_oid="3333333333333333333333333333333333333333"
    local www_oid root_oid root_json www_json
    local out=""
    local rc=0

    mkdir --parents "${bare_git}"
    git init --bare --quiet "${bare_git}"

    www_oid="$(
        printf '040000 tree %s\tgoogle-chrome\0' "${chrome_oid}" |
            GIT_DIR="${bare_git}" git mktree --missing -z
    )"
    root_oid="$(
        printf '040000 tree %s\twww-client\0' "${www_oid}" |
            GIT_DIR="${bare_git}" git mktree --missing -z
    )"
    root_json="$(
        printf '{"truncated":false,"tree":[{"mode":"040000",'
        printf '"type":"tree","sha":"%s","path":"www-client"}]}' \
            "${www_oid}"
    )"
    www_json="$(
        printf '{"truncated":false,"tree":[{"mode":"040000",'
        printf '"type":"tree","sha":"%s","path":"google-chrome"}]}' \
            "${chrome_oid}"
    )"

    # 1. Happy path resolves www-client -> google-chrome in sequence
    out="$(
        # shellcheck source=.scripts/fetch-chrome-tree.sh
        source "${SCRIPT_DIR}/fetch-chrome-tree.sh"
        net_gh() {
            case "${2}" in
                *"/${root_oid}") printf '%s' "${root_json}" ;;
                *"/${www_oid}") printf '%s' "${www_json}" ;;
                *) return 1 ;;
            esac
        }
        resolve_chrome_tree_oid "${root_oid}" "${bare_git}"
    )"
    assert_eq "${chrome_oid}" "${out}" \
        "resolve_chrome_tree_oid resolves two-hop chrome tree OID"

    # 2. Transient API error on first hop returns 2
    rc=0
    (
        # shellcheck source=.scripts/fetch-chrome-tree.sh
        source "${SCRIPT_DIR}/fetch-chrome-tree.sh"
        net_gh() { return 1; }
        resolve_chrome_tree_oid "${root_oid}" "${bare_git}"
    ) || rc="${?}"
    assert_eq "2" "${rc}" \
        "resolve_chrome_tree_oid returns 2 on first-hop API error"

    # 3. Transient API error on second hop returns 2
    rc=0
    (
        # shellcheck source=.scripts/fetch-chrome-tree.sh
        source "${SCRIPT_DIR}/fetch-chrome-tree.sh"
        net_gh() {
            case "${2}" in
                *"/${root_oid}") printf '%s' "${root_json}" ;;
                *) return 1 ;;
            esac
        }
        resolve_chrome_tree_oid "${root_oid}" "${bare_git}"
    ) || rc="${?}"
    assert_eq "2" "${rc}" \
        "resolve_chrome_tree_oid returns 2 on second-hop API error"

    # 4. Integrity failure on first hop fails closed with exit 1
    rc=0
    out="$(
        # shellcheck source=.scripts/fetch-chrome-tree.sh
        source "${SCRIPT_DIR}/fetch-chrome-tree.sh"
        net_gh() { printf '{"truncated":true,"tree":[]}'; }
        resolve_chrome_tree_oid "${root_oid}" "${bare_git}" 2>&1
    )" || rc="${?}"
    assert_eq "1" "${rc}" \
        "resolve_chrome_tree_oid fails closed on first-hop error"
    assert_contains "${out}" "truncated or malformed" \
        "resolve_chrome_tree_oid reports first-hop integrity error"

    # 5. Integrity failure on second hop fails closed with exit 1
    rc=0
    out="$(
        # shellcheck source=.scripts/fetch-chrome-tree.sh
        source "${SCRIPT_DIR}/fetch-chrome-tree.sh"
        net_gh() {
            case "${2}" in
                *"/${root_oid}") printf '%s' "${root_json}" ;;
                *) printf '{"truncated":true,"tree":[]}' ;;
            esac
        }
        resolve_chrome_tree_oid "${root_oid}" "${bare_git}" 2>&1
    )" || rc="${?}"
    assert_eq "1" "${rc}" \
        "resolve_chrome_tree_oid fails closed on second-hop error"
    assert_contains "${out}" "truncated or malformed" \
        "resolve_chrome_tree_oid reports second-hop integrity error"
}

test_fetch_chrome_tree_fetch_oid_direct() {
    local work="${TMP_DIR}/fetch-chrome-fetch-oid"
    local mirror_dir="${work}/mirror"
    local log_file="${work}/fetch.log"
    local count_file="${work}/fetch.count"
    local oid="4444444444444444444444444444444444444444"
    local rc=0

    mkdir --parents "${mirror_dir}"

    # 1. Explicit mirror_dir passes -C and pipes tree OID on stdin
    : > "${log_file}"
    (
        # shellcheck source=.scripts/fetch-chrome-tree.sh
        source "${SCRIPT_DIR}/fetch-chrome-tree.sh"
        net_git() {
            local stdin_val
            stdin_val="$(cat)"
            printf 'lazy=%s|stdin=%s|args=%s\n' \
                "${GIT_NO_LAZY_FETCH:-}" "${stdin_val}" "${*}" \
                >> "${log_file}"
        }
        _fetch_chrome_tree_oid "${oid}" "${mirror_dir}"
    )
    local expected_args="-C ${mirror_dir} -c fetch.negotiationAlgorithm=noop"
    expected_args+=" fetch --no-filter --no-tags --no-write-fetch-head"
    expected_args+=" --stdin origin"
    assert_eq "lazy=1|stdin=${oid}|args=${expected_args}" \
        "$(cat "${log_file}")" \
        "_fetch_chrome_tree_oid passes -C mirror_dir and pipes OID"

    # 2. Omitted mirror_dir defaults to -C .
    : > "${log_file}"
    (
        # shellcheck source=.scripts/fetch-chrome-tree.sh
        source "${SCRIPT_DIR}/fetch-chrome-tree.sh"
        net_git() {
            cat >/dev/null
            printf '%s\n' "${*}" >> "${log_file}"
        }
        _fetch_chrome_tree_oid "${oid}"
    )
    assert_contains "$(cat "${log_file}")" "-C . -c " \
        "_fetch_chrome_tree_oid defaults mirror_dir to ."

    # 3. Retrying via net_retry re-pipes OID and succeeds on second attempt
    : > "${log_file}"
    rm --force "${count_file}"
    (
        # shellcheck source=.scripts/fetch-chrome-tree.sh
        source "${SCRIPT_DIR}/fetch-chrome-tree.sh"
        net_git() {
            local stdin_val count=0
            stdin_val="$(cat)"
            if [[ -f "${count_file}" ]]; then
                count="$(cat "${count_file}")"
            fi
            count=$(( count + 1 ))
            printf '%d\n' "${count}" > "${count_file}"
            printf '%d:%s\n' "${count}" "${stdin_val}" >> "${log_file}"
            if (( count == 1 )); then
                return 128
            fi
        }
        NET_GIT_RETRIES=2 NET_RETRY_DELAY=0 \
            net_retry _fetch_chrome_tree_oid "${oid}" "${mirror_dir}" \
            2>/dev/null
    )
    assert_eq "2" "$(cat "${count_file}")" \
        "_fetch_chrome_tree_oid retries once through net_retry"
    assert_eq "$(printf '1:%s\n2:%s' "${oid}" "${oid}")" \
        "$(cat "${log_file}")" \
        "_fetch_chrome_tree_oid re-pipes tree OID on retry"

    # 4. Persistent failure returns non-zero after NET_GIT_RETRIES attempts
    rm --force "${count_file}"
    rc=0
    (
        # shellcheck source=.scripts/fetch-chrome-tree.sh
        source "${SCRIPT_DIR}/fetch-chrome-tree.sh"
        net_git() {
            local count=0
            cat >/dev/null
            if [[ -f "${count_file}" ]]; then
                count="$(cat "${count_file}")"
            fi
            count=$(( count + 1 ))
            printf '%d\n' "${count}" > "${count_file}"
            return 128
        }
        NET_GIT_RETRIES=2 NET_RETRY_DELAY=0 \
            net_retry _fetch_chrome_tree_oid "${oid}" "${mirror_dir}" \
            2>/dev/null
    ) || rc="${?}"
    assert_eq "128" "${rc}" \
        "_fetch_chrome_tree_oid propagates persistent fetch failure"
    assert_eq "2" "$(cat "${count_file}")" \
        "_fetch_chrome_tree_oid exhausts NET_GIT_RETRIES on failure"
}

test_fetch_chrome_tree_fallback_sparse_clone_direct() {
    local work="${TMP_DIR}/fetch-chrome-fallback-direct"
    local origin_dir="${work}/origin.git"
    local mirror_dir="${work}/gentoo-mirror"
    local caller_dir="${work}/caller-cwd"
    local bin_dir="${work}/bin"
    local state_dir="${work}/git-state"
    local verify_log="${work}/verify.log"
    local key_file="${work}/custom-key.asc"
    local extracted="${mirror_dir}/www-client/google-chrome"
    local out=""
    local rc=0

    setup_fetch_chrome_tree_work "${work}"
    mkdir --parents "${caller_dir}"
    printf 'dummy key\n' > "${key_file}"

    # 1. Happy path accepts explicit args, forwards GPG params, keeps PWD
    clone_partial_chrome_mirror "${origin_dir}" "${mirror_dir}"
    : > "${verify_log}"
    out="$(
        cd "${caller_dir}"
        PATH="${bin_dir}:${PATH}"
        # shellcheck source=.scripts/fetch-chrome-tree.sh
        source "${SCRIPT_DIR}/fetch-chrome-tree.sh"
        gpg_verify_pinned_commit() {
            printf 'args=%s\n' "${*}" >> "${verify_log}"
            return 0
        }
        fallback_sparse_clone \
            "${mirror_dir}" \
            "file://${origin_dir}" \
            "Custom fallback reason" \
            "${key_file}" \
            custom_gpg_track 2>&1
        printf 'PWD=%s\n' "${PWD}"
    )"
    assert_contains "${out}" \
        "Warning: Custom fallback reason; falling back to sparse-checkout" \
        "fallback_sparse_clone logs custom reason"
    assert_contains "${out}" "PWD=${caller_dir}" \
        "fallback_sparse_clone preserves caller working directory"
    assert_eq "args=${mirror_dir} HEAD ${key_file} custom_gpg_track" \
        "$(cat "${verify_log}")" \
        "fallback_sparse_clone forwards key_file and gpg_track_var"
    if [[ ! -f "${extracted}/google-chrome-130.0.0.1.ebuild" ]]; then
        fail "fallback_sparse_clone did not check out chrome ebuild"
    fi

    # 2. Transient clone failure retries after cleaning partial mirror dir
    clone_partial_chrome_mirror "${origin_dir}" "${mirror_dir}"
    rm --force --recursive "${state_dir}"
    (
        cd "${caller_dir}"
        MOCK_GIT_CLONE_PARTIAL_DIR="${mirror_dir}" \
        MOCK_GIT_FAIL_ONCE_SUBS="clone" \
        MOCK_GIT_STATE_DIR="${state_dir}" \
        NET_GIT_RETRIES=2 \
        NET_RETRY_DELAY=0 \
        PATH="${bin_dir}:${PATH}" \
            bash -c '
                set -euo pipefail
                source "'"${SCRIPT_DIR}/fetch-chrome-tree.sh"'"
                gpg_verify_pinned_commit() { return 0; }
                fallback_sparse_clone "'"${mirror_dir}"'" \
                    "file://'"${origin_dir}"'"
            ' >/dev/null 2>&1
    )
    assert_eq "2" "$(cat "${state_dir}/clone")" \
        "fallback_sparse_clone retries transient clone failure"
    if [[ -e "${mirror_dir}/partial.tmp" ]]; then
        fail "fallback_sparse_clone left partial file after retry"
    fi
    if [[ ! -f "${extracted}/google-chrome-130.0.0.1.ebuild" ]]; then
        fail "fallback_sparse_clone retry did not check out chrome ebuild"
    fi

    # 3. Persistent clone failure propagates exit code and skips GPG verify
    clone_partial_chrome_mirror "${origin_dir}" "${mirror_dir}"
    rm --force --recursive "${state_dir}"
    : > "${verify_log}"
    rc=0
    (
        cd "${caller_dir}"
        MOCK_GIT_FAIL_SUBS="sparse-checkout" \
        MOCK_GIT_STATE_DIR="${state_dir}" \
        NET_GIT_RETRIES=2 \
        NET_RETRY_DELAY=0 \
        PATH="${bin_dir}:${PATH}" \
            bash -c '
                set -euo pipefail
                source "'"${SCRIPT_DIR}/fetch-chrome-tree.sh"'"
                gpg_verify_pinned_commit() {
                    printf "called\n" >> "'"${verify_log}"'"
                    return 0
                }
                fallback_sparse_clone "'"${mirror_dir}"'" \
                    "file://'"${origin_dir}"'"
            ' >/dev/null 2>&1
    ) || rc="${?}"
    assert_eq "128" "${rc}" \
        "fallback_sparse_clone propagates persistent clone exit code"
    assert_eq "" "$(cat "${verify_log}")" \
        "fallback_sparse_clone skips GPG verification after clone failure"

    # 4. Failed GPG verification removes extracted chrome tree and returns 1
    clone_partial_chrome_mirror "${origin_dir}" "${mirror_dir}"
    rc=0
    (
        cd "${caller_dir}"
        PATH="${bin_dir}:${PATH}"
        # shellcheck source=.scripts/fetch-chrome-tree.sh
        source "${SCRIPT_DIR}/fetch-chrome-tree.sh"
        gpg_verify_pinned_commit() { return 1; }
        fallback_sparse_clone \
            "${mirror_dir}" "file://${origin_dir}" >/dev/null 2>&1
    ) || rc="${?}"
    assert_eq "1" "${rc}" \
        "fallback_sparse_clone returns 1 when GPG verification fails"
    if [[ -e "${extracted}" ]]; then
        fail "fallback_sparse_clone left chrome tree after failed GPG verify"
    fi
}

test_fetch_chrome_tree_help_and_missing_mirror_dir
test_fetch_chrome_tree_verified_and_fail_closed
test_fetch_chrome_tree_api_fallback
test_fetch_chrome_tree_fetch_fallback
test_fetch_chrome_tree_retries_and_cleanup
test_fetch_chrome_tree_sparse_checkout_retry
test_fetch_chrome_tree_fallback_gpg_pinning
test_fetch_chrome_tree_source_guard
test_fetch_chrome_tree_resolve_verified_child_tree_direct
test_fetch_chrome_tree_parse_args_direct
test_fetch_chrome_tree_resolve_chrome_tree_oid_direct
test_fetch_chrome_tree_fetch_oid_direct
test_fetch_chrome_tree_fallback_sparse_clone_direct
echo "All fetch-chrome-tree tests passed."
