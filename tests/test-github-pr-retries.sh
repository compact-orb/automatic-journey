#!/usr/bin/env bash
# Offline unit tests for github-pr.sh retry, error, and failure paths.

set -euo pipefail

TESTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${TESTS_DIR}/.." && pwd)"
SCRIPT_DIR="${REPO_ROOT}/.scripts"
REAL_GIT="$(command -v git)"

# shellcheck source=tests/lib/assert.sh
source "${TESTS_DIR}/lib/assert.sh"
# shellcheck source=tests/lib/pr-helpers.sh
source "${TESTS_DIR}/lib/pr-helpers.sh"
# shellcheck source=tests/lib/mock-git.sh
source "${TESTS_DIR}/lib/mock-git.sh"

TMP_DIR="$(mktemp --directory)"
trap 'rm --force --recursive "${TMP_DIR}"' EXIT

test_github_pr_persistent_fetch_failure() {
    local work="${TMP_DIR}/pr-fetch-fail"
    local gh_log="${work}/gh.log"
    local state_dir="${work}/git-state"
    local rc=0
    local output

    setup_pr_repo "${work}"
    install_mock_gh "${work}/bin"
    install_mock_git "${work}/bin" "${REAL_GIT}"
    printf 'EAPI=8\n# updated\n' \
        > "${work}/repo/net-vpn/windscribe-bin/windscribe-bin-1.0.0.ebuild"

    output="$(
        cd "${work}/repo"
        GH_LOG="${gh_log}" \
        GITHUB_REF_NAME="main" \
        GITHUB_REPOSITORY="compact-orb/automatic-journey" \
        MOCK_GIT_FAIL_MSG="fatal: unable to access origin: simulated error" \
        MOCK_GIT_FAIL_SUBS="fetch" \
        MOCK_GIT_STATE_DIR="${state_dir}" \
        NET_GIT_RETRIES=3 \
        NET_RETRY_DELAY=0 \
        PATH="${work}/bin:${PATH}" \
            "${SCRIPT_DIR}/github-pr.sh" \
                --branch "auto-update/windscribe-bin" \
                --message "net-vpn/windscribe-bin: update to 1.0.0" \
                --target "net-vpn/windscribe-bin" 2>&1
    )" || rc="${?}"

    assert_eq "128" "${rc}" "persistent fetch failure exits non-zero"
    assert_eq "3" "$(cat "${state_dir}/fetch")" \
        "persistent fetch failure retries NET_GIT_RETRIES times"
    assert_contains "${output}" "failed to fetch" \
        "persistent fetch failure logs error"
    if [[ -f "${state_dir}/push" ]]; then
        fail "persistent fetch failure must not attempt git push"
    fi
    if [[ -f "${gh_log}" ]]; then
        fail "persistent fetch failure must not invoke gh"
    fi
}

test_github_pr_transient_git_retries() {
    local work="${TMP_DIR}/pr-git-retry"
    local gh_log="${work}/gh.log"
    local state_dir="${work}/git-state"

    setup_pr_repo "${work}"
    install_mock_gh "${work}/bin"
    install_mock_git "${work}/bin" "${REAL_GIT}"
    printf 'EAPI=8\n# transient git retry\n' \
        > "${work}/repo/net-vpn/windscribe-bin/windscribe-bin-1.0.0.ebuild"

    (
        cd "${work}/repo"
        GH_LOG="${gh_log}" \
        GITHUB_REF_NAME="main" \
        GITHUB_REPOSITORY="compact-orb/automatic-journey" \
        MOCK_GIT_FAIL_MSG="fatal: transient git failure" \
        MOCK_GIT_FAIL_ONCE_SUBS="fetch,push" \
        MOCK_GIT_STATE_DIR="${state_dir}" \
        NET_GIT_RETRIES=3 \
        NET_RETRY_DELAY=0 \
        PATH="${work}/bin:${PATH}" \
            "${SCRIPT_DIR}/github-pr.sh" \
                --branch "auto-update/windscribe-bin" \
                --message "net-vpn/windscribe-bin: update to 1.0.0" \
                --target "net-vpn/windscribe-bin" >/dev/null 2>&1
    )

    assert_eq "2" "$(cat "${state_dir}/fetch")" \
        "transient fetch error retries and recovers"
    assert_eq "2" "$(cat "${state_dir}/push")" \
        "transient push error retries and recovers"
    if ! git -C "${work}/origin.git" rev-parse --quiet --verify \
        "refs/heads/auto-update/windscribe-bin" >/dev/null; then
        fail "transient push retry did not push branch to origin"
    fi
    assert_contains "$(cat "${gh_log}")" "pr create" \
        "transient git retries proceed to gh pr create"
}

test_github_pr_transient_gh_retries() {
    local work="${TMP_DIR}/pr-gh-retry"
    local gh_log="${work}/gh.log"
    local state_dir="${work}/state"

    setup_pr_repo "${work}"
    mkdir --parents "${state_dir}"
    install_mock_gh "${work}/bin"
    printf 'EAPI=8\n# transient gh create\n' \
        > "${work}/repo/net-vpn/windscribe-bin/windscribe-bin-1.0.0.ebuild"

    (
        cd "${work}/repo"
        GH_LOG="${gh_log}" \
        GITHUB_REF_NAME="main" \
        GITHUB_REPOSITORY="compact-orb/automatic-journey" \
        MOCK_GH_PR_CREATE_FAIL_ONCE=1 \
        MOCK_GH_PR_LIST_FAIL_ONCE=1 \
        MOCK_GH_STATE_DIR="${state_dir}" \
        NET_GIT_RETRIES=3 \
        NET_RETRY_DELAY=0 \
        PATH="${work}/bin:${PATH}" \
            "${SCRIPT_DIR}/github-pr.sh" \
                --branch "auto-update/windscribe-bin" \
                --message "net-vpn/windscribe-bin: update to 1.0.0" \
                --target "net-vpn/windscribe-bin" >/dev/null 2>&1
    )
    assert_eq "2" "$(cat "${state_dir}/pr_list")" \
        "gh pr list retries once before succeeding"
    assert_eq "2" "$(cat "${state_dir}/pr_create")" \
        "gh pr create retries once before succeeding"

    rm --force "${state_dir}"/* "${gh_log}"
    printf 'EAPI=8\n# transient gh edit\n' \
        > "${work}/repo/net-vpn/windscribe-bin/windscribe-bin-1.0.0.ebuild"
    (
        cd "${work}/repo"
        GH_LOG="${gh_log}" \
        GITHUB_REF_NAME="main" \
        GITHUB_REPOSITORY="compact-orb/automatic-journey" \
        MOCK_GH_PR_EDIT_FAIL_ONCE=1 \
        MOCK_GH_PR_OUT="55" \
        MOCK_GH_STATE_DIR="${state_dir}" \
        NET_GIT_RETRIES=3 \
        NET_RETRY_DELAY=0 \
        PATH="${work}/bin:${PATH}" \
            "${SCRIPT_DIR}/github-pr.sh" \
                --branch "auto-update/windscribe-bin" \
                --message "net-vpn/windscribe-bin: update to 1.0.1" \
                --target "net-vpn/windscribe-bin" >/dev/null 2>&1
    )
    assert_eq "2" "$(cat "${state_dir}/pr_edit")" \
        "gh pr edit retries once before succeeding"

    rm --force "${state_dir}"/* "${gh_log}"
    printf 'EAPI=8\n# create conflict recovery\n' \
        > "${work}/repo/net-vpn/windscribe-bin/windscribe-bin-1.0.0.ebuild"
    (
        cd "${work}/repo"
        GH_LOG="${gh_log}" \
        GITHUB_REF_NAME="main" \
        GITHUB_REPOSITORY="compact-orb/automatic-journey" \
        MOCK_GH_PR_CREATE_CONFLICT=1 \
        MOCK_GH_PR_CREATE_FAIL_ONCE=1 \
        MOCK_GH_PR_OUT_AFTER_FIRST="88" \
        MOCK_GH_STATE_DIR="${state_dir}" \
        NET_GIT_RETRIES=3 \
        NET_RETRY_DELAY=0 \
        PATH="${work}/bin:${PATH}" \
            "${SCRIPT_DIR}/github-pr.sh" \
                --branch "auto-update/windscribe-bin" \
                --message "net-vpn/windscribe-bin: update to 1.0.2" \
                --target "net-vpn/windscribe-bin" >/dev/null 2>&1
    )
    assert_eq "2" "$(cat "${state_dir}/pr_create")" \
        "gh pr create conflict stops after already-exists recovery"
    assert_contains "$(cat "${gh_log}")" "pr edit 88" \
        "gh pr create conflict falls back to updating existing PR #88"
}

test_github_pr_repo_view_retry() {
    local work="${TMP_DIR}/pr-repo-view-retry"
    local gh_log="${work}/gh.log"
    local state_dir="${work}/state"

    setup_pr_repo "${work}"
    install_mock_gh "${work}/bin"
    printf 'EAPI=8\n# repo view retry\n' \
        > "${work}/repo/net-vpn/windscribe-bin/windscribe-bin-1.0.0.ebuild"

    (
        cd "${work}/repo"
        env --unset=GITHUB_REPOSITORY \
            GH_LOG="${gh_log}" \
            GITHUB_REF_NAME="main" \
            MOCK_GH_REPO="compact-orb/automatic-journey" \
            MOCK_GH_REPO_FAIL_ONCE=1 \
            MOCK_GH_STATE_DIR="${state_dir}" \
            NET_GH_RETRIES=2 \
            NET_RETRY_DELAY=0 \
            PATH="${work}/bin:${PATH}" \
            "${SCRIPT_DIR}/github-pr.sh" \
                --branch "auto-update/windscribe-bin" \
                --message "net-vpn/windscribe-bin: update to 1.0.0" \
                --target "net-vpn/windscribe-bin" >/dev/null 2>&1
    )
    assert_eq "2" "$(cat "${state_dir}/repo_view")" \
        "gh repo view retries once before succeeding"
    assert_contains "$(cat "${gh_log}")" "pr create" \
        "gh repo view retry proceeds to gh pr create"
}

test_github_pr_fetch_warning_diagnostics() {
    local work="${TMP_DIR}/pr-fetch-warn"
    local gh_log="${work}/gh.log"
    local stderr_log="${work}/stderr.log"
    local rc=0

    setup_pr_repo "${work}"
    install_mock_gh "${work}/bin"
    install_mock_git "${work}/bin" "${REAL_GIT}"
    printf 'EAPI=8\n# fetch warning\n' \
        > "${work}/repo/net-vpn/windscribe-bin/windscribe-bin-1.0.0.ebuild"

    (
        cd "${work}/repo"
        GH_LOG="${gh_log}" \
        GITHUB_REF_NAME="main" \
        GITHUB_REPOSITORY="compact-orb/automatic-journey" \
        MOCK_GIT_FAIL_MSG="fatal: authentication failed" \
        MOCK_GIT_FAIL_SUBS="fetch" \
        NET_GIT_RETRIES=1 \
        NET_RETRY_DELAY=0 \
        PATH="${work}/bin:${PATH}" \
            "${SCRIPT_DIR}/github-pr.sh" \
                --branch "auto-update/windscribe-bin" \
                --message "net-vpn/windscribe-bin: update to 1.0.0" \
                --target "net-vpn/windscribe-bin" \
                >/dev/null 2>"${stderr_log}"
    ) || rc="${?}"

    assert_eq "128" "${rc}" "single-attempt fetch failure exits 128"
    assert_contains "$(cat "${stderr_log}")" "Error: failed to fetch" \
        "github-pr.sh prints error to stderr via strict pr_branch_fetch"
    assert_not_contains "$(cat "${stderr_log}")" "Warning: failed to fetch" \
        "github-pr.sh does not label strict fetch abort as Warning"
    assert_contains "$(cat "${stderr_log}")" "authentication failed" \
        "github-pr.sh preserves underlying git fetch stderr"
}

test_github_pr_missing_context_error() {
    local work="${TMP_DIR}/pr-missing-context"
    local output
    local rc=0

    setup_pr_repo "${work}"
    install_mock_gh "${work}/bin"
    printf 'EAPI=8\n# missing context\n' \
        > "${work}/repo/net-vpn/windscribe-bin/windscribe-bin-1.0.0.ebuild"

    output="$(
        cd "${work}/repo"
        env --unset=GITHUB_REPOSITORY \
            GITHUB_REF_NAME="main" \
            MOCK_GH_ERR_MSG="gh: authentication required" \
            MOCK_GH_FAIL=1 \
            NET_GH_RETRIES=1 \
            NET_RETRY_DELAY=0 \
            PATH="${work}/bin:${PATH}" \
            "${SCRIPT_DIR}/github-pr.sh" \
                --branch "auto-update/windscribe-bin" \
                --message "net-vpn/windscribe-bin: update to 1.0.0" \
                --target "net-vpn/windscribe-bin" 2>&1
    )" || rc="${?}"

    assert_eq "1" "${rc}" "missing repo context exits 1"
    assert_contains "${output}" "gh: authentication required" \
        "missing context preserves gh repo view stderr"
    assert_contains "${output}" \
        "Error: Missing repository or HEAD OID context." \
        "missing context reports base error"
    assert_contains "${output}" "GITHUB_REPOSITORY" \
        "missing context suggests GITHUB_REPOSITORY"
    assert_contains "${output}" "gh auth login" \
        "missing context suggests gh auth login"
}

test_github_pr_base64_failure_aborts_git() {
    local work="${TMP_DIR}/pr-base64-fail"
    local bin_dir="${work}/bin"
    local git_log="${work}/git.log"
    local b64_count="${work}/b64-count"
    local rc=0

    mkdir --parents "${bin_dir}"
    cat << EOF > "${bin_dir}/base64"
#!/usr/bin/env bash
set -euo pipefail
count=0
if [[ -f "${b64_count}" ]]; then
    count="\$(cat "${b64_count}")"
fi
count=\$(( count + 1 ))
printf '%s\n' "\${count}" > "${b64_count}"
exit 42
EOF
    chmod +x "${bin_dir}/base64"
    install_mock_git "${bin_dir}" "${REAL_GIT}"

    (
        # shellcheck source=.scripts/lib-net.sh
        source "${SCRIPT_DIR}/lib-net.sh"
        # shellcheck source=.scripts/lib-pr-branch.sh
        source "${SCRIPT_DIR}/lib-pr-branch.sh"
        GH_TOKEN="ghs_test_token" \
        MOCK_GIT_LOG="${git_log}" \
        MOCK_GIT_NO_EXEC=1 \
        NET_RETRY_ATTEMPTS=2 \
        NET_RETRY_DELAY=0 \
        PATH="${bin_dir}:${PATH}" \
            net_retry pr_branch_git push origin main >/dev/null 2>&1
    ) || rc="${?}"

    assert_eq "42" "${rc}" \
        "pr_branch_git propagates base64 failure under net_retry"
    assert_eq "2" "$(cat "${b64_count}")" \
        "net_retry retries pr_branch_git on base64 failure"
    if [[ -f "${git_log}" ]]; then
        fail "pr_branch_git must not invoke git when base64 fails"
    fi
}

test_github_pr_permission_error_fail_fast() {
    local work="${TMP_DIR}/pr-perm-fail-fast"
    local gh_log="${work}/gh.log"
    local state_dir="${work}/state"
    local stderr_log="${work}/stderr.log"
    local graphql_err
    graphql_err="GraphQL: GitHub Actions is not permitted to create or "
    graphql_err+="approve pull requests (createPullRequest)"
    local -a errors=(
        "${graphql_err}"
        "HTTP 403: Forbidden"
        "Resource not accessible by integration"
    )
    local err_msg
    local rc=0
    local stderr_out=""
    local idx=0

    setup_pr_repo "${work}"
    mkdir --parents "${state_dir}"
    install_mock_gh "${work}/bin"

    for err_msg in "${errors[@]}"; do
        idx=$(( idx + 1 ))
        rm --force "${state_dir}"/* "${gh_log}" "${stderr_log}"
        printf 'EAPI=8\n# perm error %d\n' "${idx}" \
            > "${work}/repo/net-vpn/windscribe-bin/windscribe-bin-1.0.0.ebuild"
        rc=0
        (
            cd "${work}/repo"
            GH_ERR_MSG="${err_msg}" \
            GH_LOG="${gh_log}" \
            GITHUB_REF_NAME="main" \
            GITHUB_REPOSITORY="compact-orb/automatic-journey" \
            MOCK_GH_PR_CREATE_FAIL=1 \
            MOCK_GH_STATE_DIR="${state_dir}" \
            NET_GH_RETRIES=4 \
            NET_RETRY_DELAY=0 \
            PATH="${work}/bin:${PATH}" \
                "${SCRIPT_DIR}/github-pr.sh" \
                    --branch "auto-update/windscribe-bin" \
                    --message "net-vpn/windscribe-bin: update to 1.0.${idx}" \
                    --target "net-vpn/windscribe-bin" \
                    >/dev/null 2>"${stderr_log}"
        ) || rc="${?}"

        stderr_out="$(cat "${stderr_log}")"
        assert_eq "1" "${rc}" \
            "permission error ${idx} exits non-zero"
        assert_eq "1" "$(cat "${state_dir}/pr_create")" \
            "permission error ${idx} calls gh pr create once"
        assert_contains "${stderr_out}" "${err_msg}" \
            "permission error ${idx} preserves original stderr"
        assert_contains "${stderr_out}" \
            "Allow GitHub Actions to create and approve pull requests" \
            "permission error ${idx} prints remediation hint"
        assert_not_contains "${stderr_out}" "retrying in" \
            "permission error ${idx} does not retry"
    done
}

test_github_pr_transient_errors_exhaust_retries() {
    local work="${TMP_DIR}/pr-transient-exhaust"
    local gh_log="${work}/gh.log"
    local state_dir="${work}/state"
    local stderr_log="${work}/stderr.log"
    local -a errors=(
        "HTTP 502 Bad Gateway"
        "HTTP 503 Service Unavailable"
    )
    local err_msg
    local rc=0
    local stderr_out=""
    local idx=0

    setup_pr_repo "${work}"
    mkdir --parents "${state_dir}"
    install_mock_gh "${work}/bin"

    for err_msg in "${errors[@]}"; do
        idx=$(( idx + 1 ))
        rm --force "${state_dir}"/* "${gh_log}" "${stderr_log}"
        printf 'EAPI=8\n# transient error %d\n' "${idx}" \
            > "${work}/repo/net-vpn/windscribe-bin/windscribe-bin-1.0.0.ebuild"
        rc=0
        (
            cd "${work}/repo"
            GH_ERR_MSG="${err_msg}" \
            GH_LOG="${gh_log}" \
            GITHUB_REF_NAME="main" \
            GITHUB_REPOSITORY="compact-orb/automatic-journey" \
            MOCK_GH_PR_CREATE_FAIL=1 \
            MOCK_GH_STATE_DIR="${state_dir}" \
            NET_GH_RETRIES=3 \
            NET_RETRY_DELAY=0 \
            PATH="${work}/bin:${PATH}" \
                "${SCRIPT_DIR}/github-pr.sh" \
                    --branch "auto-update/windscribe-bin" \
                    --message "net-vpn/windscribe-bin: update to 1.1.${idx}" \
                    --target "net-vpn/windscribe-bin" \
                    >/dev/null 2>"${stderr_log}"
        ) || rc="${?}"

        stderr_out="$(cat "${stderr_log}")"
        assert_eq "1" "${rc}" \
            "transient error ${idx} exits non-zero after exhausting retries"
        assert_eq "3" "$(cat "${state_dir}/pr_create")" \
            "transient error ${idx} retries up to NET_GH_RETRIES"
        assert_contains "${stderr_out}" "${err_msg}" \
            "transient error ${idx} preserves original stderr"
        assert_contains "${stderr_out}" "retrying in" \
            "transient error ${idx} logs retry attempts"
        assert_not_contains "${stderr_out}" "repository Actions settings" \
            "transient error ${idx} does not print permission hint"
    done
}

test_github_pr_diff_failure_aborts() {
    local work="${TMP_DIR}/pr-diff-fail"
    local gh_log="${work}/gh.log"
    local sub_tmp="${work}/tmp"
    local output=""
    local rc=0

    setup_pr_repo "${work}"
    mkdir --parents "${sub_tmp}"
    install_mock_gh "${work}/bin"
    install_mock_git "${work}/bin" "${REAL_GIT}"
    printf 'EAPI=8\n# diff failure test\n' \
        > "${work}/repo/net-vpn/windscribe-bin/windscribe-bin-1.0.0.ebuild"

    output="$(
        cd "${work}/repo"
        GH_LOG="${gh_log}" \
        GITHUB_REF_NAME="main" \
        GITHUB_REPOSITORY="compact-orb/automatic-journey" \
        MOCK_GIT_FAIL_MSG="fatal: simulated diff error" \
        MOCK_GIT_FAIL_SUBS="diff" \
        NET_GIT_RETRIES=1 \
        NET_RETRY_DELAY=0 \
        PATH="${work}/bin:${PATH}" \
        TMPDIR="${sub_tmp}" \
            "${SCRIPT_DIR}/github-pr.sh" \
                --branch "auto-update/windscribe-bin" \
                --message "net-vpn/windscribe-bin: update to 1.0.0" \
                --target "net-vpn/windscribe-bin" 2>&1
    )" || rc="${?}"

    if (( rc == 0 )); then
        fail "github-pr.sh should exit non-zero when git diff fails"
    fi
    assert_contains "${output}" "fatal: simulated diff error" \
        "git diff failure preserves git stderr"
    if [[ -f "${gh_log}" ]]; then
        fail "git diff failure must abort before invoking gh"
    fi
    assert_eq "" "$(find "${sub_tmp}" -mindepth 1)" \
        "github-pr.sh EXIT trap cleans tmp_index on git diff failure"
}

test_github_pr_persistent_fetch_failure
test_github_pr_transient_git_retries
test_github_pr_transient_gh_retries
test_github_pr_repo_view_retry
test_github_pr_fetch_warning_diagnostics
test_github_pr_missing_context_error
test_github_pr_base64_failure_aborts_git
test_github_pr_permission_error_fail_fast
test_github_pr_transient_errors_exhaust_retries
test_github_pr_diff_failure_aborts
echo "All github-pr retry tests passed."
