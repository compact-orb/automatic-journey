#!/usr/bin/env bash
# Offline unit tests for .scripts/lib-pr-branch.sh.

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

TMP_DIR="$(mktemp --directory)"
trap 'rm --force --recursive "${TMP_DIR}"' EXIT

test_pr_branch_git_auth() {
    local work="${TMP_DIR}/pr-branch-git-auth"
    local repo_dir="${work}/repo"
    local bin_dir="${work}/bin"
    local git_auth_log="${work}/git-auth.log"
    local token="ghs_test_shared_auth_token"
    local expected_b64
    local output

    expected_b64="$(printf 'x-access-token:%s' "${token}" | base64 --wrap=0)"
    init_test_repo "${repo_dir}"
    install_mock_git "${bin_dir}" "${REAL_GIT}"

    # shellcheck source=.scripts/lib-pr-branch.sh
    source "${SCRIPT_DIR}/lib-pr-branch.sh"

    : > "${git_auth_log}"
    output="$(
        GH_TOKEN="${token}" \
        MOCK_GIT_ENV_LOG="${git_auth_log}" \
        PATH="${bin_dir}:${PATH}" \
            pr_branch_git -C "${repo_dir}" status --short 2>&1
    )"
    local expected_line="lc=C|prompt=0|limit=1000|time=30|count=1|"
    expected_line+="key=http.https://github.com/.extraheader|"
    expected_line+="val=AUTHORIZATION: basic ${expected_b64}"
    assert_contains "$(cat "${git_auth_log}")" "${expected_line}" \
        "pr_branch_git sets ephemeral auth for default server"

    local git_cfg
    git_cfg="$(cat "${repo_dir}/.git/config")"
    assert_not_contains "${git_cfg}" "extraheader" \
        ".git/config must not persist extraheader"
    assert_not_contains "${git_cfg}" "${token}" \
        ".git/config must not persist GH_TOKEN"
    assert_not_contains "${git_cfg}" "${expected_b64}" \
        ".git/config must not persist base64 auth"
    assert_not_contains "${output}" "${token}" \
        "pr_branch_git output must not log GH_TOKEN"
    assert_not_contains "${output}" "${expected_b64}" \
        "pr_branch_git output must not log base64 auth"

    : > "${git_auth_log}"
    GH_TOKEN="${token}" \
    GITHUB_SERVER_URL="https://ghe.example.invalid/" \
    MOCK_GIT_ENV_LOG="${git_auth_log}" \
    PATH="${bin_dir}:${PATH}" \
        pr_branch_git -C "${repo_dir}" status --short >/dev/null
    expected_line="lc=C|prompt=0|limit=1000|time=30|count=1|"
    expected_line+="key=http.https://ghe.example.invalid/.extraheader|"
    expected_line+="val=AUTHORIZATION: basic ${expected_b64}"
    assert_contains "$(cat "${git_auth_log}")" "${expected_line}" \
        "pr_branch_git strips trailing slash from GITHUB_SERVER_URL"

    : > "${git_auth_log}"
    env --unset=GH_TOKEN \
        MOCK_GIT_ENV_LOG="${git_auth_log}" \
        PATH="${bin_dir}:${PATH}" \
        bash -c '
            source "'"${SCRIPT_DIR}"'/lib-pr-branch.sh"
            pr_branch_git -C "'"${repo_dir}"'" status --short >/dev/null
        '
    assert_contains "$(cat "${git_auth_log}")" \
        "lc=C|prompt=0|limit=1000|time=30|count=|key=|val=|" \
        "pr_branch_git omits auth when GH_TOKEN is unset"
}

test_pr_branch_list_and_match() {
    local work="${TMP_DIR}/pr-branch-list"
    local repo_dir="${work}/repo"
    local bin_dir="${work}/bin"
    local chrome_dir="${repo_dir}/www-client/google-chrome"
    local output
    local expected_list

    install_mock_gh "${bin_dir}"
    init_test_repo_with_origin "${repo_dir}" "${work}/origin.git"
    mkdir --parents "${chrome_dir}"
    printf 'EAPI=8\n' > "${chrome_dir}/google-chrome-130.0.0.1.ebuild"
    git -C "${repo_dir}" add --all
    git -C "${repo_dir}" commit --message="initial" --quiet
    git -C "${repo_dir}" push --quiet origin main

    git -C "${repo_dir}" checkout --quiet -b "auto-update/google-chrome"
    rm --force "${chrome_dir}/google-chrome-130.0.0.1.ebuild"
    printf 'EAPI=8\n' > "${chrome_dir}/google-chrome-131.0.0.2.ebuild"
    printf 'EAPI=8\n' > "${chrome_dir}/google-chrome-131.0.0.1-r1.ebuild"
    git -C "${repo_dir}" add --all
    git -C "${repo_dir}" commit --message="pr update" --quiet
    git -C "${repo_dir}" push --quiet origin "auto-update/google-chrome"
    git -C "${repo_dir}" checkout --quiet main
    git -C "${repo_dir}" branch -D "auto-update/google-chrome" >/dev/null

    # shellcheck source=.scripts/lib-pr-branch.sh
    source "${SCRIPT_DIR}/lib-pr-branch.sh"

    output="$(
        GITHUB_REPOSITORY="compact-orb/automatic-journey" \
        MOCK_GH_OPEN_BRANCH="auto-update/google-chrome" \
        MOCK_GH_PR_OUT="42" \
        PATH="${bin_dir}:${PATH}" \
            pr_branch_list_ebuilds "${repo_dir}" "auto-update/google-chrome" \
                "www-client/google-chrome" "google-chrome"
    )"
    expected_list="$(printf '%s\n%s' \
        "google-chrome-131.0.0.1-r1.ebuild" \
        "google-chrome-131.0.0.2.ebuild")"
    assert_eq "${expected_list}" "${output}" "pr_branch_list_ebuilds sorted"

    if ! GITHUB_REPOSITORY="compact-orb/automatic-journey" \
        MOCK_GH_OPEN_BRANCH="auto-update/google-chrome" \
        MOCK_GH_PR_OUT="42" \
        PATH="${bin_dir}:${PATH}" \
        pr_branch_has_ebuild_version "${repo_dir}" \
            "auto-update/google-chrome" "www-client/google-chrome" \
            "google-chrome" "131.0.0.2"; then
        fail "pr_branch_has_ebuild_version should match exact version"
    fi
    if ! GITHUB_REPOSITORY="compact-orb/automatic-journey" \
        MOCK_GH_OPEN_BRANCH="auto-update/google-chrome" \
        MOCK_GH_PR_OUT="42" \
        PATH="${bin_dir}:${PATH}" \
        pr_branch_has_ebuild_version "${repo_dir}" \
            "origin/auto-update/google-chrome" "www-client/google-chrome" \
            "google-chrome" "131.0.0.1"; then
        fail "pr_branch_has_ebuild_version should match -r1 revision"
    fi
    if GITHUB_REPOSITORY="compact-orb/automatic-journey" \
        MOCK_GH_OPEN_BRANCH="auto-update/google-chrome" \
        MOCK_GH_PR_OUT="42" \
        PATH="${bin_dir}:${PATH}" \
        pr_branch_has_ebuild_version "${repo_dir}" \
            "auto-update/google-chrome" "www-client/google-chrome" \
            "google-chrome" "131.0.0.3"; then
        fail "pr_branch_has_ebuild_version should not match newer version"
    fi

    local rc=0
    local err_output
    err_output="$(
        GITHUB_REPOSITORY="compact-orb/automatic-journey" \
        MOCK_GH_OPEN_BRANCH="auto-update/google-chrome" \
        MOCK_GH_PR_OUT="42" \
        PATH="${bin_dir}:${PATH}" \
            pr_branch_list_ebuilds "${repo_dir}" "auto-update/nonexistent" \
                "www-client/google-chrome" "google-chrome" 2>&1
    )" || rc="${?}"
    assert_eq "1" "${rc}" "missing PR branch returns 1"
    assert_eq "" "${err_output}" "missing PR branch logs no warning"
}

test_pr_branch_fetch_auth_and_fail_open() {
    local work="${TMP_DIR}/pr-branch-fetch"
    local repo_dir="${work}/repo"
    local bin_dir="${work}/bin"
    local git_auth_log="${work}/git-auth.log"
    local token="ghs_test_pr_helper_token"
    local expected_b64

    expected_b64="$(printf 'x-access-token:%s' "${token}" | base64 --wrap=0)"
    install_mock_gh "${bin_dir}"
    init_test_repo_with_origin "${repo_dir}" "${work}/origin.git"
    mkdir --parents "${bin_dir}" "${repo_dir}/pkg"
    printf 'EAPI=8\n' > "${repo_dir}/pkg/pkg-1.0.ebuild"
    git -C "${repo_dir}" add --all
    git -C "${repo_dir}" commit --message="initial" --quiet
    git -C "${repo_dir}" push --quiet origin main
    push_pr_branch_ebuild "${repo_dir}" "auto-update/pkg" "pkg" \
        "pkg-1.0.ebuild" "pkg-2.0.ebuild"

    install_mock_git "${bin_dir}" "${REAL_GIT}"

    # shellcheck source=.scripts/lib-pr-branch.sh
    source "${SCRIPT_DIR}/lib-pr-branch.sh"

    GH_TOKEN="${token}" \
    GITHUB_REPOSITORY="compact-orb/automatic-journey" \
    MOCK_GH_PR_OUT="42" \
    MOCK_GIT_ENV_LOG="${git_auth_log}" \
    MOCK_GIT_ENV_SUBS="fetch" \
    PATH="${bin_dir}:${PATH}" \
        pr_branch_fetch "${repo_dir}" "auto-update/pkg"

    local expected_fetch="sub=fetch|lc=C|prompt=0|limit=1000|time=30|count=1|"
    expected_fetch+="key=http.https://github.com/.extraheader|"
    expected_fetch+="val=AUTHORIZATION: basic ${expected_b64}"
    assert_contains "$(cat "${git_auth_log}")" "${expected_fetch}" \
        "pr_branch_fetch passes ephemeral auth"
    assert_not_contains "$(cat "${repo_dir}/.git/config")" "${token}" \
        "pr_branch_fetch must not persist GH_TOKEN"

    git -C "${repo_dir}" remote set-url origin "file://${work}/missing.git"
    local rc=0
    local err_output
    err_output="$(
        GITHUB_REPOSITORY="compact-orb/automatic-journey" \
        GIT_AUTH_LOG="${git_auth_log}" \
        MOCK_GH_PR_OUT="42" \
        NET_GIT_RETRIES=2 \
        NET_RETRY_DELAY=0 \
        PATH="${bin_dir}:${PATH}" \
            pr_branch_fetch "${repo_dir}" "auto-update/pkg" 2>&1
    )" || rc="${?}"
    assert_eq "1" "${rc}" "fetch error fails open with rc 1"
    assert_contains "${err_output}" "missing.git" \
        "non-strict fetch error prints captured git fetch stderr"
    assert_contains "${err_output}" "Warning: failed to fetch" \
        "fetch error logs warning"

    rc=0
    err_output="$(
        GITHUB_REPOSITORY="compact-orb/automatic-journey" \
        GIT_AUTH_LOG="${git_auth_log}" \
        NET_GIT_RETRIES=1 \
        NET_RETRY_DELAY=0 \
        PATH="${bin_dir}:${PATH}" \
            pr_branch_fetch --no-open-pr-check --strict \
                "${repo_dir}" "auto-update/pkg" 2>&1
    )" || rc="${?}"
    if (( rc == 0 )); then
        fail "strict fetch error should return non-zero"
    fi
    assert_contains "${err_output}" "missing.git" \
        "strict fetch error prints captured git fetch stderr"
    assert_contains "${err_output}" "Error: failed to fetch" \
        "strict fetch error uses Error prefix"
    assert_not_contains "${err_output}" "Warning: failed to fetch" \
        "strict fetch error avoids Warning prefix"

    git -C "${repo_dir}" remote remove origin
    rc=0
    err_output="$(
        PATH="${bin_dir}:${PATH}" \
            pr_branch_fetch --no-open-pr-check --strict \
                "${repo_dir}" "auto-update/pkg" 2>&1
    )" || rc="${?}"
    assert_eq "1" "${rc}" "strict missing origin remote returns 1"
    assert_contains "${err_output}" \
        "Error: origin remote unavailable for auto-update/pkg." \
        "strict missing origin uses Error prefix"
    assert_not_contains "${err_output}" "Warning: origin remote unavailable" \
        "strict missing origin avoids Warning prefix"
}

test_pr_branch_fetch_retries_and_missing_ref() {
    local work="${TMP_DIR}/pr-branch-fetch-retry"
    local repo_dir="${work}/repo"
    local bin_dir="${work}/bin"
    local state_dir="${work}/git-state"
    local rc=0

    install_mock_gh "${bin_dir}"
    install_mock_git "${bin_dir}" "${REAL_GIT}"
    init_test_repo_with_origin "${repo_dir}" "${work}/origin.git"
    mkdir --parents "${bin_dir}" "${repo_dir}/pkg"
    printf 'EAPI=8\n' > "${repo_dir}/pkg/pkg-1.0.ebuild"
    git -C "${repo_dir}" add --all
    git -C "${repo_dir}" commit --message="initial" --quiet
    git -C "${repo_dir}" push --quiet origin main
    push_pr_branch_ebuild "${repo_dir}" "auto-update/pkg" "pkg" \
        "pkg-1.0.ebuild" "pkg-2.0.ebuild"

    # shellcheck source=.scripts/lib-pr-branch.sh
    source "${SCRIPT_DIR}/lib-pr-branch.sh"

    rm --force --recursive "${state_dir}"
    GITHUB_REPOSITORY="compact-orb/automatic-journey" \
    MOCK_GH_PR_OUT="42" \
    MOCK_GIT_FAIL_MSG="fatal: simulated transport error" \
    MOCK_GIT_FAIL_ONCE_SUBS="fetch" \
    MOCK_GIT_STATE_DIR="${state_dir}" \
    NET_GIT_RETRIES=3 \
    NET_RETRY_DELAY=0 \
    PATH="${bin_dir}:${PATH}" \
        pr_branch_fetch "${repo_dir}" "auto-update/pkg" 2>/dev/null
    assert_eq "fetched" "${PR_BRANCH_FETCH_STATUS}" \
        "pr_branch_fetch sets status to fetched on recovery"
    assert_eq "2" "$(cat "${state_dir}/fetch")" \
        "pr_branch_fetch retries transient failure and recovers"

    rm --force --recursive "${state_dir}"
    rc=0
    GITHUB_REPOSITORY="compact-orb/automatic-journey" \
    MOCK_GH_PR_OUT="42" \
    MOCK_GIT_STATE_DIR="${state_dir}" \
    NET_GIT_RETRIES=3 \
    NET_RETRY_DELAY=0 \
    PATH="${bin_dir}:${PATH}" \
        pr_branch_fetch "${repo_dir}" "auto-update/missing" \
        >/dev/null 2>&1 || rc="${?}"
    assert_eq "1" "${rc}" "pr_branch_fetch returns 1 for missing remote ref"
    assert_eq "missing" "${PR_BRANCH_FETCH_STATUS}" \
        "pr_branch_fetch sets status to missing on missing remote ref"
    assert_eq "1" "$(cat "${state_dir}/fetch")" \
        "pr_branch_fetch exits immediately without retry on missing ref"
}

test_pr_branch_open_pr_found_and_orphaned() {
    local work="${TMP_DIR}/pr-branch-open-pr-found"
    local repo_dir="${work}/repo"
    local bin_dir="${work}/bin"
    local gh_log="${work}/gh.log"
    local rc=0
    local err_output

    install_mock_gh "${bin_dir}"
    init_test_repo "${repo_dir}"

    # shellcheck source=.scripts/lib-pr-branch.sh
    source "${SCRIPT_DIR}/lib-pr-branch.sh"

    # 1. Open PR returns 0 and passes alphabetical GNU-long options
    : > "${gh_log}"
    local found_pr
    found_pr="$(
        GH_LOG="${gh_log}" \
        GITHUB_REF_NAME="main" \
        MOCK_GH_PR_OUT="77" \
        PATH="${bin_dir}:${PATH}" \
            pr_branch_find_open_pr \
                "compact-orb/automatic-journey" "origin/auto-update/pkg"
    )"
    assert_eq "77" "${found_pr}" \
        "pr_branch_find_open_pr returns open PR number"
    local expected_args="pr list --base main --head auto-update/pkg "
    expected_args+="--jq .[0].number // empty --json number --limit 1 "
    expected_args+="--repo compact-orb/automatic-journey --state open"
    assert_eq "${expected_args}" "$(cat "${gh_log}")" \
        "pr_branch_find_open_pr passes expected gh pr list arguments"

    : > "${gh_log}"
    if ! GH_LOG="${gh_log}" \
        GITHUB_REF_NAME="main" \
        GITHUB_REPOSITORY="compact-orb/automatic-journey" \
        MOCK_GH_PR_OUT="77" \
        PATH="${bin_dir}:${PATH}" \
        pr_branch_has_open_pr "${repo_dir}" "origin/auto-update/pkg"; then
        fail "pr_branch_has_open_pr should return 0 when PR is open"
    fi
    assert_eq "${expected_args}" "$(cat "${gh_log}")" \
        "pr_branch_has_open_pr passes expected gh pr list arguments"

    # 2. Orphaned branch (empty gh pr list) returns 1 with no warning
    rc=0
    err_output="$(
        GITHUB_REPOSITORY="compact-orb/automatic-journey" \
        MOCK_GH_PR_OUT="" \
        PATH="${bin_dir}:${PATH}" \
            pr_branch_has_open_pr "${repo_dir}" "auto-update/pkg" 2>&1
    )" || rc="${?}"
    assert_eq "1" "${rc}" "orphaned branch returns 1"
    assert_eq "" "${err_output}" "orphaned branch logs no warning"
}

test_pr_branch_open_pr_api_and_cli_failures() {
    local work="${TMP_DIR}/pr-branch-open-pr-api"
    local repo_dir="${work}/repo"
    local bin_dir="${work}/bin"
    local rc=0
    local err_output

    install_mock_gh "${bin_dir}"
    init_test_repo "${repo_dir}"

    # shellcheck source=.scripts/lib-pr-branch.sh
    source "${SCRIPT_DIR}/lib-pr-branch.sh"

    # 1. API failure logs gh stderr and warning and returns 1 (fail open)
    rc=0
    err_output="$(
        GITHUB_REPOSITORY="compact-orb/automatic-journey" \
        MOCK_GH_PR_ERR="HTTP 401: Bad credentials" \
        MOCK_GH_PR_FAIL=1 \
        NET_GH_RETRIES=2 \
        NET_RETRY_DELAY=0 \
        PATH="${bin_dir}:${PATH}" \
            pr_branch_has_open_pr "${repo_dir}" "auto-update/pkg" 2>&1
    )" || rc="${?}"
    assert_eq "1" "${rc}" "gh pr list error returns 1"
    assert_contains "${err_output}" "HTTP 401: Bad credentials" \
        "gh pr list error preserves gh stderr"
    assert_contains "${err_output}" "Warning: failed to query open PR" \
        "gh pr list error logs warning"

    # 2. Missing gh CLI logs warning and returns 1 (fail open)
    rc=0
    err_output="$(
        GITHUB_REPOSITORY="compact-orb/automatic-journey" \
        PATH="" \
            pr_branch_has_open_pr "${repo_dir}" "auto-update/pkg" 2>&1
    )" || rc="${?}"
    assert_eq "1" "${rc}" "missing gh returns 1"
    assert_contains "${err_output}" "Warning:" "missing gh logs warning"
}

test_pr_branch_open_pr_repo_resolution_failures() {
    local work="${TMP_DIR}/pr-branch-open-pr-repo"
    local repo_dir="${work}/repo"
    local bin_dir="${work}/bin"
    local rc=0
    local err_output

    install_mock_gh "${bin_dir}"
    init_test_repo "${repo_dir}"

    # 1. Missing repository context logs warning and returns 1 (fail open)
    rc=0
    err_output="$(
        env --unset=GITHUB_REPOSITORY \
            MOCK_GH_REPO="" \
            NET_GH_RETRIES=2 \
            NET_RETRY_DELAY=0 \
            PATH="${bin_dir}:${PATH}" \
            bash -c '
                source "'"${SCRIPT_DIR}"'/lib-pr-branch.sh"
                pr_branch_has_open_pr "'"${repo_dir}"'" "auto-update/pkg"
            ' 2>&1
    )" || rc="${?}"
    assert_eq "1" "${rc}" "missing repo context returns 1"
    assert_contains "${err_output}" "Warning:" \
        "missing repo context logs warning"

    # 2. _pr_branch_resolve_repo and has_open_pr preserve gh repo view stderr
    rc=0
    err_output="$(
        env --unset=GITHUB_REPOSITORY \
            MOCK_GH_REPO_ERR="gh: authentication required" \
            MOCK_GH_REPO_FAIL=1 \
            NET_GH_RETRIES=1 \
            NET_RETRY_DELAY=0 \
            PATH="${bin_dir}:${PATH}" \
            bash -c '
                source "'"${SCRIPT_DIR}"'/lib-pr-branch.sh"
                _pr_branch_resolve_repo "'"${repo_dir}"'"
            ' 2>&1
    )" || rc="${?}"
    assert_eq "1" "${rc}" "_pr_branch_resolve_repo returns 1 on gh failure"
    assert_contains "${err_output}" "gh: authentication required" \
        "_pr_branch_resolve_repo preserves gh repo view stderr"

    rc=0
    err_output="$(
        env --unset=GITHUB_REPOSITORY \
            MOCK_GH_REPO_ERR="gh: authentication required" \
            MOCK_GH_REPO_FAIL=1 \
            NET_GH_RETRIES=1 \
            NET_RETRY_DELAY=0 \
            PATH="${bin_dir}:${PATH}" \
            bash -c '
                source "'"${SCRIPT_DIR}"'/lib-pr-branch.sh"
                pr_branch_has_open_pr "'"${repo_dir}"'" "auto-update/pkg"
            ' 2>&1
    )" || rc="${?}"
    assert_eq "1" "${rc}" "repo view failure in has_open_pr returns 1"
    assert_contains "${err_output}" "Warning:" \
        "repo view failure in has_open_pr logs warning"
    assert_contains "${err_output}" "gh: authentication required" \
        "pr_branch_has_open_pr preserves gh repo view stderr"
}

test_pr_branch_find_open_pr() {
    local work="${TMP_DIR}/pr-branch-find-open-pr"
    local bin_dir="${work}/bin"
    local gh_log="${work}/gh.log"
    local pr_out=""
    local err_output=""
    local expected_args=""
    local rc=0

    install_mock_gh "${bin_dir}"

    # shellcheck source=.scripts/lib-pr-branch.sh
    source "${SCRIPT_DIR}/lib-pr-branch.sh"

    # 1. Returns PR number and normalizes prefixed head and base branches
    : > "${gh_log}"
    pr_out="$(
        GH_LOG="${gh_log}" \
        MOCK_GH_PR_OUT="91" \
        PATH="${bin_dir}:${PATH}" \
            pr_branch_find_open_pr \
                "compact-orb/automatic-journey" \
                "refs/heads/auto-update/pkg" \
                "origin/release"
    )"
    assert_eq "91" "${pr_out}" \
        "pr_branch_find_open_pr returns open PR number"
    expected_args="pr list --base release --head auto-update/pkg "
    expected_args+="--jq .[0].number // empty --json number --limit 1 "
    expected_args+="--repo compact-orb/automatic-journey --state open"
    assert_eq "${expected_args}" "$(cat "${gh_log}")" \
        "pr_branch_find_open_pr normalizes branches and passes --limit 1"

    # 2. Returns empty stdout and exit 0 when no open PR exists
    pr_out="$(
        MOCK_GH_PR_OUT="" \
        PATH="${bin_dir}:${PATH}" \
            pr_branch_find_open_pr \
                "compact-orb/automatic-journey" \
                "auto-update/pkg" \
                "main"
    )"
    assert_eq "" "${pr_out}" \
        "pr_branch_find_open_pr returns empty string when no PR is open"

    # 3. Propagates API error exit status and stderr (fail closed)
    rc=0
    err_output="$(
        MOCK_GH_PR_ERR="HTTP 500: Internal Server Error" \
        MOCK_GH_PR_FAIL=1 \
        NET_GH_RETRIES=1 \
        NET_RETRY_DELAY=0 \
        PATH="${bin_dir}:${PATH}" \
            pr_branch_find_open_pr \
                "compact-orb/automatic-journey" \
                "auto-update/pkg" \
                "main" 2>&1
    )" || rc="${?}"
    assert_eq "1" "${rc}" \
        "pr_branch_find_open_pr fails closed on gh error"
    assert_contains "${err_output}" "HTTP 500: Internal Server Error" \
        "pr_branch_find_open_pr preserves gh stderr"

    # 4. Rejects empty or prefix-only inputs without invoking gh
    rm --force "${gh_log}"
    rc=0
    GH_LOG="${gh_log}" \
    PATH="${bin_dir}:${PATH}" \
        pr_branch_find_open_pr "" "auto-update/pkg" "main" || rc="${?}"
    assert_eq "1" "${rc}" "pr_branch_find_open_pr rejects empty repo"

    rc=0
    GH_LOG="${gh_log}" \
    PATH="${bin_dir}:${PATH}" \
        pr_branch_find_open_pr \
            "compact-orb/automatic-journey" "refs/heads/" "main" || rc="${?}"
    assert_eq "1" "${rc}" \
        "pr_branch_find_open_pr rejects prefix-only head branch"

    rc=0
    GH_LOG="${gh_log}" \
    PATH="${bin_dir}:${PATH}" \
        pr_branch_find_open_pr \
            "compact-orb/automatic-journey" "auto-update/pkg" "origin/" ||
        rc="${?}"
    assert_eq "1" "${rc}" \
        "pr_branch_find_open_pr rejects prefix-only base branch"

    if [[ -f "${gh_log}" ]]; then
        fail "pr_branch_find_open_pr must not invoke gh on empty inputs"
    fi
}

test_pr_branch_resolve_repo_retries() {
    local work="${TMP_DIR}/pr-branch-resolve-repo-retry"
    local repo_dir="${work}/repo"
    local bin_dir="${work}/bin"
    local gh_count="${work}/gh.count"
    local out=""
    local err_output=""
    local rc=0

    init_test_repo "${repo_dir}"
    install_mock_gh "${bin_dir}"

    # 1. _pr_branch_resolve_repo retries transient gh repo view failure
    rm --force "${gh_count}"
    out="$(
        env --unset=GITHUB_REPOSITORY \
            MOCK_GH_COUNT_FILE="${gh_count}" \
            MOCK_GH_FAIL_BELOW=2 \
            MOCK_GH_REPO="compact-orb/automatic-journey" \
            NET_GH_RETRIES=3 \
            NET_GH_TIMEOUT=5 \
            NET_RETRY_DELAY=0 \
            PATH="${bin_dir}:${PATH}" \
            bash -c '
                source "'"${SCRIPT_DIR}"'/lib-pr-branch.sh"
                _pr_branch_resolve_repo "'"${repo_dir}"'"
            ' 2>/dev/null
    )"
    assert_eq "compact-orb/automatic-journey" "${out}" \
        "_pr_branch_resolve_repo recovers after transient gh failure"
    assert_eq "2" "$(cat "${gh_count}")" \
        "_pr_branch_resolve_repo retries transient gh failure once"

    # 2. _pr_branch_resolve_repo respects NET_GH_RETRIES and replays stderr
    rm --force "${gh_count}"
    rc=0
    err_output="$(
        env --unset=GITHUB_REPOSITORY \
            MOCK_GH_COUNT_FILE="${gh_count}" \
            MOCK_GH_ERR_MSG="simulated gh failure" \
            MOCK_GH_FAIL=1 \
            NET_GH_RETRIES=2 \
            NET_GH_TIMEOUT=5 \
            NET_RETRY_DELAY=0 \
            PATH="${bin_dir}:${PATH}" \
            bash -c '
                source "'"${SCRIPT_DIR}"'/lib-pr-branch.sh"
                _pr_branch_resolve_repo "'"${repo_dir}"'"
            ' 2>&1
    )" || rc="${?}"
    assert_eq "1" "${rc}" \
        "_pr_branch_resolve_repo returns 1 when retries exhausted"
    assert_eq "2" "$(cat "${gh_count}")" \
        "_pr_branch_resolve_repo stops after NET_GH_RETRIES attempts"
    assert_contains "${err_output}" "simulated gh failure" \
        "_pr_branch_resolve_repo replays gh stderr on failure"
    assert_contains "${err_output}" \
        "Warning: failed to resolve repository via gh (exit 1)." \
        "_pr_branch_resolve_repo logs exit status on failure"
}

test_pr_branch_resolve_repo_timeout_and_fail_open() {
    local work="${TMP_DIR}/pr-branch-resolve-repo-timeout"
    local repo_dir="${work}/repo"
    local bin_dir="${work}/bin"
    local gh_count="${work}/gh.count"
    local err_output=""
    local rc=0

    init_test_repo "${repo_dir}"
    install_mock_gh "${bin_dir}"

    # 1. _pr_branch_resolve_repo enforces NET_GH_TIMEOUT and logs exit 124
    rm --force "${gh_count}"
    rc=0
    err_output="$(
        env --unset=GITHUB_REPOSITORY \
            MOCK_GH_COUNT_FILE="${gh_count}" \
            MOCK_GH_MODE="hang" \
            NET_GH_RETRIES=1 \
            NET_GH_TIMEOUT=1 \
            NET_RETRY_DELAY=0 \
            PATH="${bin_dir}:${PATH}" \
            bash -c '
                source "'"${SCRIPT_DIR}"'/lib-pr-branch.sh"
                _pr_branch_resolve_repo "'"${repo_dir}"'"
            ' 2>&1
    )" || rc="${?}"
    assert_eq "1" "${rc}" \
        "_pr_branch_resolve_repo fails when gh repo view times out"
    assert_eq "1" "$(cat "${gh_count}")" \
        "_pr_branch_resolve_repo invokes gh once before timeout exit"
    assert_contains "${err_output}" \
        "Warning: failed to resolve repository via gh (exit 124)." \
        "_pr_branch_resolve_repo logs timeout exit status"

    # 2. pr_branch_has_open_pr surfaces gh repo view stderr and fails open
    rm --force "${gh_count}"
    rc=0
    err_output="$(
        env --unset=GITHUB_REPOSITORY \
            MOCK_GH_COUNT_FILE="${gh_count}" \
            MOCK_GH_ERR_MSG="simulated gh failure" \
            MOCK_GH_FAIL=1 \
            NET_GH_RETRIES=1 \
            NET_GH_TIMEOUT=5 \
            NET_RETRY_DELAY=0 \
            PATH="${bin_dir}:${PATH}" \
            bash -c '
                source "'"${SCRIPT_DIR}"'/lib-pr-branch.sh"
                pr_branch_has_open_pr "'"${repo_dir}"'" "auto-update/pkg"
            ' 2>&1
    )" || rc="${?}"
    assert_eq "1" "${rc}" \
        "pr_branch_has_open_pr fails open when gh repo view fails"
    assert_contains "${err_output}" "simulated gh failure" \
        "pr_branch_has_open_pr preserves gh repo view stderr"
    assert_contains "${err_output}" \
        "Warning: failed to resolve repository via gh (exit 1)." \
        "pr_branch_has_open_pr logs repo resolution exit status"
    assert_contains "${err_output}" \
        "Warning: repository context unavailable for auto-update/pkg;" \
        "pr_branch_has_open_pr still logs fallback warning"
}

test_pr_branch_has_open_pr_retries_and_timeout() {
    local work="${TMP_DIR}/pr-branch-has-open-pr-retry"
    local repo_dir="${work}/repo"
    local bin_dir="${work}/bin"
    local gh_count="${work}/gh.count"
    local err_output=""
    local rc=0

    init_test_repo "${repo_dir}"
    install_mock_gh "${bin_dir}"

    # shellcheck source=.scripts/lib-pr-branch.sh
    source "${SCRIPT_DIR}/lib-pr-branch.sh"

    # 1. pr_branch_has_open_pr retries transient gh pr list failure
    rm --force "${gh_count}"
    if ! GITHUB_REPOSITORY="compact-orb/automatic-journey" \
        MOCK_GH_COUNT_FILE="${gh_count}" \
        MOCK_GH_FAIL_BELOW=2 \
        MOCK_GH_PR_OUT="77" \
        NET_GH_RETRIES=3 \
        NET_GH_TIMEOUT=5 \
        NET_RETRY_DELAY=0 \
        PATH="${bin_dir}:${PATH}" \
        pr_branch_has_open_pr "${repo_dir}" "auto-update/pkg" 2>/dev/null; then
        fail "pr_branch_has_open_pr should recover after transient gh failure"
    fi
    assert_eq "2" "$(cat "${gh_count}")" \
        "pr_branch_has_open_pr retries transient gh failure once"

    # 2. pr_branch_has_open_pr respects NET_GH_RETRIES on persistent failure
    rm --force "${gh_count}"
    rc=0
    err_output="$(
        GITHUB_REPOSITORY="compact-orb/automatic-journey" \
        MOCK_GH_COUNT_FILE="${gh_count}" \
        MOCK_GH_ERR_MSG="simulated gh failure" \
        MOCK_GH_FAIL=1 \
        NET_GH_RETRIES=2 \
        NET_GH_TIMEOUT=5 \
        NET_RETRY_DELAY=0 \
        PATH="${bin_dir}:${PATH}" \
            pr_branch_has_open_pr "${repo_dir}" "auto-update/pkg" 2>&1
    )" || rc="${?}"
    assert_eq "1" "${rc}" \
        "pr_branch_has_open_pr returns 1 when retries exhausted"
    assert_eq "2" "$(cat "${gh_count}")" \
        "pr_branch_has_open_pr stops after NET_GH_RETRIES attempts"
    assert_contains "${err_output}" "Warning: failed to query open PR" \
        "pr_branch_has_open_pr logs warning after retries exhausted"

    # 3. pr_branch_has_open_pr enforces NET_GH_TIMEOUT on hanging gh
    rm --force "${gh_count}"
    rc=0
    err_output="$(
        GITHUB_REPOSITORY="compact-orb/automatic-journey" \
        MOCK_GH_COUNT_FILE="${gh_count}" \
        MOCK_GH_MODE="hang" \
        NET_GH_RETRIES=1 \
        NET_GH_TIMEOUT=1 \
        NET_RETRY_DELAY=0 \
        PATH="${bin_dir}:${PATH}" \
            pr_branch_has_open_pr "${repo_dir}" "auto-update/pkg" 2>&1
    )" || rc="${?}"
    assert_eq "1" "${rc}" \
        "pr_branch_has_open_pr returns 1 when gh pr list times out"
    assert_eq "1" "$(cat "${gh_count}")" \
        "pr_branch_has_open_pr invokes gh once before timeout exit"
    assert_contains "${err_output}" "(exit 124)" \
        "pr_branch_has_open_pr reports timeout exit code 124"
}

test_pr_branch_refs_heads_normalization() {
    local work="${TMP_DIR}/pr-refs-heads"
    local repo_dir="${work}/repo"
    local bin_dir="${work}/bin"
    local output

    init_test_repo_with_origin "${repo_dir}" "${work}/origin.git"
    setup_mock_updater_repo "${SCRIPT_DIR}" "${repo_dir}" "update-nightcap.sh"
    install_mock_gh "${bin_dir}"

    mkdir --parents "${repo_dir}/games-util/nightcap"
    printf 'EAPI=8\nEGIT_COMMIT="0"\n' \
        > "${repo_dir}/games-util/nightcap/nightcap-1.0.0.ebuild"
    git -C "${repo_dir}" add --all
    git -C "${repo_dir}" commit --message="initial" --quiet
    git -C "${repo_dir}" push --quiet origin main

    push_pr_branch_ebuild "${repo_dir}" "auto-update/nightcap" \
        "games-util/nightcap" "nightcap-1.0.0.ebuild" "nightcap-1.2.0.ebuild"

    output="$(
        GITHUB_REPOSITORY="compact-orb/automatic-journey" \
        MOCK_GH_PR_OUT="46" \
        PR_BRANCH="refs/heads/auto-update/nightcap" \
        PATH="${bin_dir}:${PATH}" \
            "${repo_dir}/.scripts/update-nightcap.sh" "v1.2.0"
    )"
    assert_contains "${output}" \
        "already up to date on origin/auto-update/nightcap (1.2.0)." \
        "nightcap normalizes refs/heads/ PR_BRANCH in skip message"
    assert_not_contains "${output}" "refs/heads/" \
        "nightcap skip message omits refs/heads/ prefix"
}

test_pr_branch_ls_tree_failure_and_trap_preservation() {
    local work="${TMP_DIR}/pr-branch-ls-tree-trap"
    local repo_dir="${work}/repo"
    local bin_dir="${work}/bin"
    local sub_tmp="${work}/tmp"
    local trap_marker="${work}/caller-trap.txt"
    local output=""
    local rc=0

    install_mock_gh "${bin_dir}"
    install_mock_git "${bin_dir}" "${REAL_GIT}"
    init_test_repo_with_origin "${repo_dir}" "${work}/origin.git"
    mkdir --parents "${repo_dir}/pkg" "${sub_tmp}"
    printf 'EAPI=8\n' > "${repo_dir}/pkg/pkg-1.0.ebuild"
    git -C "${repo_dir}" add --all
    git -C "${repo_dir}" commit --message="initial" --quiet
    git -C "${repo_dir}" push --quiet origin main
    push_pr_branch_ebuild "${repo_dir}" "auto-update/pkg" "pkg" \
        "pkg-1.0.ebuild" "pkg-2.0.ebuild"

    # shellcheck source=.scripts/lib-pr-branch.sh
    source "${SCRIPT_DIR}/lib-pr-branch.sh"

    # 1. git ls-tree failure propagates non-zero exit status
    rc=0
    output="$(
        GITHUB_REPOSITORY="compact-orb/automatic-journey" \
        MOCK_GH_PR_OUT="42" \
        MOCK_GIT_FAIL_MSG="fatal: simulated ls-tree error" \
        MOCK_GIT_FAIL_SUBS="ls-tree" \
        PATH="${bin_dir}:${PATH}" \
            pr_branch_list_ebuilds "${repo_dir}" "auto-update/pkg" \
                "pkg" "pkg" 2>&1
    )" || rc="${?}"
    assert_eq "1" "${rc}" "git ls-tree failure returns 1"
    assert_contains "${output}" "fatal: simulated ls-tree error" \
        "git ls-tree failure preserves git stderr"

    # 2. Empty git ls-tree output succeeds with zero entries
    rc=0
    output="$(
        GITHUB_REPOSITORY="compact-orb/automatic-journey" \
        MOCK_GH_PR_OUT="42" \
        PATH="${bin_dir}:${PATH}" \
            pr_branch_list_ebuilds "${repo_dir}" "auto-update/pkg" \
                "missing-dir" "pkg" 2>&1
    )" || rc="${?}"
    assert_eq "0" "${rc}" "empty git ls-tree output returns 0"
    assert_eq "" "${output}" "empty git ls-tree output emits zero entries"

    # 3. Subshell-trapped helpers preserve caller EXIT trap and clean temp files
    output="$(
        env --unset=GITHUB_REPOSITORY \
            MOCK_GH_PR_ERR="HTTP 500: simulated error" \
            MOCK_GH_PR_FAIL=1 \
            MOCK_GH_REPO_ERR="gh: auth required" \
            MOCK_GH_REPO_FAIL=1 \
            NET_GH_RETRIES=1 \
            NET_RETRY_DELAY=0 \
            PATH="${bin_dir}:${PATH}" \
            TMPDIR="${sub_tmp}" \
            bash -euo pipefail -c '
                trap "printf caller-trap-ran > \"'"${trap_marker}"'\"" EXIT
                source "'"${SCRIPT_DIR}"'/lib-pr-branch.sh"
                ok_out="$(
                    pr_branch_run_capture_stderr bash -c \
                        "printf ok-out; printf hidden-err >&2"
                )"
                printf "ok=%s\n" "${ok_out}"
                fail_rc=0
                pr_branch_run_capture_stderr bash -c \
                    "printf visible-err >&2; exit 7" || fail_rc="${?}"
                printf "fail_rc=%d\n" "${fail_rc}"
                _pr_branch_resolve_repo "'"${repo_dir}"'" >/dev/null || true
                GITHUB_REPOSITORY="compact-orb/automatic-journey" \
                    pr_branch_has_open_pr "'"${repo_dir}"'" \
                        "auto-update/pkg" || true
            ' 2>&1
    )"
    assert_contains "${output}" "ok=ok-out" \
        "stderr helper preserves stdout on success"
    assert_not_contains "${output}" "hidden-err" \
        "stderr helper suppresses stderr on success"
    assert_contains "${output}" "visible-err" \
        "stderr helper replays stderr on failure"
    assert_contains "${output}" "fail_rc=7" \
        "stderr helper preserves non-zero exit code"
    assert_eq "caller-trap-ran" "$(cat "${trap_marker}")" \
        "library helpers preserve caller EXIT trap"
    assert_eq "" "$(find "${sub_tmp}" -mindepth 1)" \
        "library helpers leave no temporary files behind"
}

test_pr_branch_git_auth
test_pr_branch_list_and_match
test_pr_branch_fetch_auth_and_fail_open
test_pr_branch_fetch_retries_and_missing_ref
test_pr_branch_open_pr_found_and_orphaned
test_pr_branch_open_pr_api_and_cli_failures
test_pr_branch_open_pr_repo_resolution_failures
test_pr_branch_find_open_pr
test_pr_branch_resolve_repo_retries
test_pr_branch_resolve_repo_timeout_and_fail_open
test_pr_branch_has_open_pr_retries_and_timeout
test_pr_branch_refs_heads_normalization
test_pr_branch_ls_tree_failure_and_trap_preservation
echo "All pr-branch tests passed."
