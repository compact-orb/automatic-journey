#!/usr/bin/env bash
# Offline unit tests for github-pr.sh CLI, branch lifecycle, and conflicts.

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

test_github_pr_option_validation() {
    local flag
    local output
    local rc

    for flag in --base --branch --message --target; do
        rc=0
        output="$("${SCRIPT_DIR}/github-pr.sh" "${flag}" 2>&1)" || rc="${?}"
        assert_eq "1" "${rc}" "github-pr.sh ${flag} missing value exit"
        assert_contains "${output}" "${flag}" \
            "github-pr.sh ${flag} mentions flag"
        assert_contains "${output}" "Usage:" \
            "github-pr.sh ${flag} prints usage"
        assert_not_contains "${output}" "unbound variable" \
            "github-pr.sh ${flag} no unbound variable"
    done

    rc=0
    "${SCRIPT_DIR}/github-pr.sh" --branch auto-update/test \
        >/dev/null 2>&1 || rc="${?}"
    assert_eq "1" "${rc}" "github-pr.sh requires --message and --target"

    local prefix
    for prefix in "refs/heads/" "origin/"; do
        rc=0
        output="$("${SCRIPT_DIR}/github-pr.sh" \
            --branch "${prefix}" \
            --message "test update" \
            --target net-vpn/windscribe-bin 2>&1)" || rc="${?}"
        assert_eq "1" "${rc}" \
            "github-pr.sh rejects prefix-only --branch ${prefix}"
        assert_contains "${output}" "Usage:" \
            "github-pr.sh prefix-only --branch ${prefix} prints usage"

        rc=0
        output="$("${SCRIPT_DIR}/github-pr.sh" \
            --base "${prefix}" \
            --branch auto-update/test \
            --message "test update" \
            --target net-vpn/windscribe-bin 2>&1)" || rc="${?}"
        assert_eq "1" "${rc}" \
            "github-pr.sh rejects prefix-only --base ${prefix}"
        assert_contains "${output}" "Usage:" \
            "github-pr.sh prefix-only --base ${prefix} prints usage"
    done

    local flag
    for flag in --help -h; do
        rc=0
        output="$("${SCRIPT_DIR}/github-pr.sh" "${flag}" 2>&1)" || rc="${?}"
        assert_eq "0" "${rc}" "github-pr.sh ${flag} exits 0"
        assert_contains "${output}" "--help, -h" \
            "github-pr.sh ${flag} lists --help, -h"
        assert_contains "${output}" "GITHUB_REF_NAME" \
            "github-pr.sh ${flag} documents GITHUB_REF_NAME"
        assert_contains "${output}" "GITHUB_REPOSITORY" \
            "github-pr.sh ${flag} documents GITHUB_REPOSITORY"
        assert_contains "${output}" "GH_TOKEN" \
            "github-pr.sh ${flag} documents GH_TOKEN"
        assert_contains "${output}" "GITHUB_SERVER_URL" \
            "github-pr.sh ${flag} documents GITHUB_SERVER_URL"
        assert_contains "${output}" "NET_GH_RETRIES" \
            "github-pr.sh ${flag} documents NET_GH_RETRIES"
    done
}

test_github_pr_protected_branches() {
    local output
    local branch
    local rc=0

    for branch in "main" "refs/heads/main" "origin/main"; do
        rc=0
        output="$("${SCRIPT_DIR}/github-pr.sh" \
            --branch "${branch}" \
            --message "test update" \
            --target net-vpn/windscribe-bin 2>&1)" || rc="${?}"
        assert_eq "1" "${rc}" "github-pr.sh refuses ${branch}"
        assert_contains "${output}" "protected branch" \
            "github-pr.sh protected ${branch} message"
    done

    for branch in "release" "refs/heads/release" "origin/release"; do
        rc=0
        output="$("${SCRIPT_DIR}/github-pr.sh" \
            --base release \
            --branch "${branch}" \
            --message "test update" \
            --target net-vpn/windscribe-bin 2>&1)" || rc="${?}"
        assert_eq "1" "${rc}" \
            "github-pr.sh refuses ${branch} matching base release"
        assert_contains "${output}" "protected branch" \
            "github-pr.sh protected ${branch} base message"
    done

    rc=0
    output="$("${SCRIPT_DIR}/github-pr.sh" \
        --base origin/release \
        --branch refs/heads/release \
        --message "test update" \
        --target net-vpn/windscribe-bin 2>&1)" || rc="${?}"
    assert_eq "1" "${rc}" \
        "github-pr.sh refuses prefixed branch matching prefixed base"
    assert_contains "${output}" "protected branch" \
        "github-pr.sh protected prefixed base message"
}

test_github_pr_clean_tree_noop() {
    local repo_dir="${TMP_DIR}/clean-repo"
    local msg

    init_test_repo "${repo_dir}"
    mkdir --parents "${repo_dir}/pkg"
    printf 'placeholder\n' > "${repo_dir}/pkg/file.txt"
    git -C "${repo_dir}" add pkg/file.txt
    git -C "${repo_dir}" commit --message="init" --quiet

    msg="$(
        cd "${repo_dir}"
        "${SCRIPT_DIR}/github-pr.sh" \
            --branch auto-update/pkg \
            --message "pkg: update" \
            --target pkg
    )"
    assert_eq "No changes in pkg." "${msg}" "clean tree no-op message"
}

test_github_pr_create_happy_path() {
    local work="${TMP_DIR}/pr-create"
    local gh_log="${work}/gh.log"

    setup_pr_repo "${work}"
    install_mock_gh "${work}/bin"
    printf 'EAPI=8\n# updated\n' \
        > "${work}/repo/net-vpn/windscribe-bin/windscribe-bin-1.0.0.ebuild"

    (
        cd "${work}/repo"
        GH_LOG="${gh_log}" \
        GITHUB_REF_NAME="main" \
        GITHUB_REPOSITORY="compact-orb/automatic-journey" \
        PATH="${work}/bin:${PATH}" \
            "${SCRIPT_DIR}/github-pr.sh" \
                --branch "auto-update/windscribe-bin" \
                --message "net-vpn/windscribe-bin: update to 1.0.0" \
                --target "net-vpn/windscribe-bin" >/dev/null 2>&1
    )

    if ! git -C "${work}/origin.git" rev-parse --quiet --verify \
        "refs/heads/auto-update/windscribe-bin" >/dev/null; then
        fail "github-pr.sh did not push update branch to origin"
    fi
    assert_contains "$(cat "${gh_log}")" "pr create" \
        "github-pr.sh invokes gh pr create"
}

test_github_pr_prefixed_branch_normalization() {
    local work="${TMP_DIR}/pr-prefixed-branch"
    local gh_log="${work}/gh.log"
    local gh_calls=""
    local canonical_branch="auto-update/windscribe-bin"
    local expected_list=""

    setup_pr_repo "${work}"
    install_mock_gh "${work}/bin"
    printf 'EAPI=8\n# prefixed refs/heads update\n' \
        > "${work}/repo/net-vpn/windscribe-bin/windscribe-bin-1.0.0.ebuild"

    (
        cd "${work}/repo"
        GH_LOG="${gh_log}" \
        GITHUB_REPOSITORY="compact-orb/automatic-journey" \
        PATH="${work}/bin:${PATH}" \
            "${SCRIPT_DIR}/github-pr.sh" \
                --base "origin/main" \
                --branch "refs/heads/${canonical_branch}" \
                --message "net-vpn/windscribe-bin: update to 1.0.0" \
                --target "net-vpn/windscribe-bin" >/dev/null 2>&1
    )

    if ! git -C "${work}/origin.git" rev-parse --quiet --verify \
        "refs/heads/${canonical_branch}" >/dev/null; then
        fail "github-pr.sh did not push canonical refs/heads branch"
    fi
    if git -C "${work}/origin.git" rev-parse --quiet --verify \
        "refs/heads/refs/heads/${canonical_branch}" >/dev/null 2>&1; then
        fail "github-pr.sh pushed duplicate refs/heads/ prefix"
    fi

    gh_calls="$(cat "${gh_log}")"
    expected_list="pr list --base main --head ${canonical_branch} "
    expected_list+="--jq .[0].number // empty --json number --limit 1 "
    expected_list+="--repo compact-orb/automatic-journey --state open"
    assert_contains "${gh_calls}" "${expected_list}" \
        "github-pr.sh queries open PR with canonical branches and --limit 1"
    assert_contains "${gh_calls}" "--base main" \
        "github-pr.sh passes canonical --base to gh"
    assert_contains "${gh_calls}" "--head ${canonical_branch}" \
        "github-pr.sh passes canonical --head to gh"
    assert_not_contains "${gh_calls}" "refs/heads/" \
        "github-pr.sh does not pass refs/heads/ prefix to gh"
    assert_not_contains "${gh_calls}" "origin/" \
        "github-pr.sh does not pass origin/ prefix to gh"

    : > "${gh_log}"
    printf 'EAPI=8\n# prefixed origin/ update\n' \
        > "${work}/repo/net-vpn/windscribe-bin/windscribe-bin-1.0.0.ebuild"
    (
        cd "${work}/repo"
        GH_LOG="${gh_log}" \
        GITHUB_REPOSITORY="compact-orb/automatic-journey" \
        PATH="${work}/bin:${PATH}" \
            "${SCRIPT_DIR}/github-pr.sh" \
                --base "refs/heads/release" \
                --branch "origin/${canonical_branch}" \
                --message "net-vpn/windscribe-bin: update to 1.0.1" \
                --target "net-vpn/windscribe-bin" >/dev/null 2>&1
    )

    if git -C "${work}/origin.git" rev-parse --quiet --verify \
        "refs/heads/origin/${canonical_branch}" >/dev/null 2>&1; then
        fail "github-pr.sh pushed origin/ prefix to refs/heads"
    fi
    gh_calls="$(cat "${gh_log}")"
    assert_contains "${gh_calls}" "--base release" \
        "github-pr.sh strips refs/heads/ from --base"
    assert_contains "${gh_calls}" "--head ${canonical_branch}" \
        "github-pr.sh strips origin/ from --branch"
    assert_not_contains "${gh_calls}" "refs/heads/" \
        "github-pr.sh strips refs/heads/ from all gh calls"
    assert_not_contains "${gh_calls}" "origin/" \
        "github-pr.sh strips origin/ from all gh calls"
}

test_github_pr_tree_unchanged_noop() {
    local work="${TMP_DIR}/pr-unchanged"
    local gh_log="${work}/gh.log"
    local pkg_dir="${work}/repo/net-vpn/windscribe-bin"
    local ebuild="${pkg_dir}/windscribe-bin-1.0.0.ebuild"
    local before_oid
    local after_oid
    local output

    setup_pr_repo "${work}"
    install_mock_gh "${work}/bin"

    git -C "${work}/repo" checkout --quiet -b "auto-update/windscribe-bin"
    printf 'EAPI=8\n# same update\n' > "${ebuild}"
    git -C "${work}/repo" add --all
    git -C "${work}/repo" commit --message="existing pr commit" --quiet
    git -C "${work}/repo" push --quiet origin "auto-update/windscribe-bin"
    before_oid="$(git -C "${work}/origin.git" rev-parse \
        "refs/heads/auto-update/windscribe-bin")"
    git -C "${work}/repo" checkout --quiet main
    git -C "${work}/repo" branch -D "auto-update/windscribe-bin" >/dev/null

    printf 'EAPI=8\n# same update\n' > "${ebuild}"

    output="$(
        cd "${work}/repo"
        GH_LOG="${gh_log}" \
        GITHUB_REF_NAME="main" \
        GITHUB_REPOSITORY="compact-orb/automatic-journey" \
        MOCK_GH_PR_OUT="42" \
        PATH="${work}/bin:${PATH}" \
            "${SCRIPT_DIR}/github-pr.sh" \
                --branch "auto-update/windscribe-bin" \
                --message "net-vpn/windscribe-bin: update to 1.0.0" \
                --target "net-vpn/windscribe-bin" 2>&1
    )"

    after_oid="$(git -C "${work}/origin.git" rev-parse \
        "refs/heads/auto-update/windscribe-bin")"
    assert_eq "${before_oid}" "${after_oid}" \
        "tree_unchanged skips force push"
    assert_contains "${output}" "already matches generated tree" \
        "tree_unchanged logs remote match"
    assert_contains "${output}" "Existing PR #42" \
        "tree_unchanged logs existing PR up to date"
    assert_not_contains "$(cat "${gh_log}")" "pr edit" \
        "tree_unchanged does not call gh pr edit"
    assert_not_contains "$(cat "${gh_log}")" "pr create" \
        "tree_unchanged does not call gh pr create"
}

test_github_pr_edit_existing() {
    local work="${TMP_DIR}/pr-edit"
    local gh_log="${work}/gh.log"
    local pkg_dir="${work}/repo/net-vpn/windscribe-bin"
    local ebuild="${pkg_dir}/windscribe-bin-1.0.0.ebuild"
    local before_oid
    local after_oid
    local output

    setup_pr_repo "${work}"
    install_mock_gh "${work}/bin"

    git -C "${work}/repo" checkout --quiet -b "auto-update/windscribe-bin"
    printf 'EAPI=8\n# older pr update\n' > "${ebuild}"
    git -C "${work}/repo" add --all
    git -C "${work}/repo" commit --message="older pr commit" --quiet
    git -C "${work}/repo" push --quiet origin "auto-update/windscribe-bin"
    before_oid="$(git -C "${work}/origin.git" rev-parse \
        "refs/heads/auto-update/windscribe-bin")"
    git -C "${work}/repo" checkout --quiet main
    git -C "${work}/repo" branch -D "auto-update/windscribe-bin" >/dev/null

    printf 'EAPI=8\n# newer pr update\n' > "${ebuild}"

    output="$(
        cd "${work}/repo"
        GH_LOG="${gh_log}" \
        GITHUB_REF_NAME="main" \
        GITHUB_REPOSITORY="compact-orb/automatic-journey" \
        MOCK_GH_PR_OUT="77" \
        PATH="${work}/bin:${PATH}" \
            "${SCRIPT_DIR}/github-pr.sh" \
                --branch "auto-update/windscribe-bin" \
                --message "net-vpn/windscribe-bin: update to 1.0.1" \
                --target "net-vpn/windscribe-bin" 2>&1
    )"

    after_oid="$(git -C "${work}/origin.git" rev-parse \
        "refs/heads/auto-update/windscribe-bin")"
    if [[ "${before_oid}" == "${after_oid}" ]]; then
        fail "existing PR edit should push updated commit to remote branch"
    fi
    assert_contains "${output}" "Updating existing PR #77" \
        "existing PR edit logs update"
    assert_contains "$(cat "${gh_log}")" "pr edit 77" \
        "existing PR edit calls gh pr edit"
    assert_not_contains "$(cat "${gh_log}")" "pr create" \
        "existing PR edit does not call gh pr create"
}

test_github_pr_ephemeral_git_auth() {
    local work="${TMP_DIR}/pr-ephemeral-auth"
    local git_auth_log="${work}/git-auth.log"
    local token="ghs_test_ephemeral_token_value"
    local expected_b64
    local output

    expected_b64="$(printf 'x-access-token:%s' "${token}" | base64 --wrap=0)"
    setup_pr_repo "${work}"
    install_mock_gh "${work}/bin"
    install_mock_git "${work}/bin" "${REAL_GIT}"
    printf 'EAPI=8\n# updated with auth\n' \
        > "${work}/repo/net-vpn/windscribe-bin/windscribe-bin-1.0.0.ebuild"

    output="$(
        cd "${work}/repo"
        GH_TOKEN="${token}" \
        GITHUB_REF_NAME="main" \
        GITHUB_REPOSITORY="compact-orb/automatic-journey" \
        MOCK_GIT_ENV_LOG="${git_auth_log}" \
        MOCK_GIT_ENV_SUBS="fetch,push" \
        PATH="${work}/bin:${PATH}" \
            "${SCRIPT_DIR}/github-pr.sh" \
                --branch "auto-update/windscribe-bin" \
                --message "net-vpn/windscribe-bin: update to 1.0.0" \
                --target "net-vpn/windscribe-bin" 2>&1
    )"

    local expected_hdr="prompt=0|limit=1000|time=30|count=1|"
    expected_hdr+="key=http.https://github.com/.extraheader|"
    expected_hdr+="val=AUTHORIZATION: basic ${expected_b64}"
    local auth_log
    auth_log="$(cat "${git_auth_log}")"
    assert_contains "${auth_log}" "sub=fetch|lc=C|${expected_hdr}" \
        "github-pr.sh passes ephemeral auth to git fetch"
    assert_contains "${auth_log}" "sub=push|lc=C|${expected_hdr}" \
        "github-pr.sh passes ephemeral auth to git push"

    local git_cfg
    git_cfg="$(cat "${work}/repo/.git/config")"
    assert_not_contains "${git_cfg}" "extraheader" \
        ".git/config must not persist extraheader"
    assert_not_contains "${git_cfg}" "${token}" \
        ".git/config must not persist GH_TOKEN"
    assert_not_contains "${output}" "${token}" \
        "github-pr.sh output must not log GH_TOKEN"
    assert_not_contains "${output}" "${expected_b64}" \
        "github-pr.sh output must not log base64 auth"
}

test_github_pr_force_pushed_tracking_ref() {
    local work="${TMP_DIR}/pr-force-fetch"
    local gh_log="${work}/gh.log"
    local pkg_dir="${work}/repo/net-vpn/windscribe-bin"
    local ebuild="${pkg_dir}/windscribe-bin-1.0.0.ebuild"
    local pr_branch="auto-update/windscribe-bin"
    local remote_ref="refs/remotes/origin/${pr_branch}"
    local commit_a
    local commit_b
    local tracking_oid
    local output

    setup_pr_repo "${work}"
    install_mock_gh "${work}/bin"

    git -C "${work}/repo" checkout --quiet -b "${pr_branch}"
    printf 'EAPI=8\n# commit A\n' > "${ebuild}"
    git -C "${work}/repo" add --all
    git -C "${work}/repo" commit --message="commit A" --quiet
    commit_a="$(git -C "${work}/repo" rev-parse HEAD)"
    git -C "${work}/repo" push --quiet origin "${pr_branch}"
    git -C "${work}/repo" checkout --quiet main
    git -C "${work}/repo" branch -D "${pr_branch}" >/dev/null

    git -C "${work}/repo" fetch --depth=1 --no-tags --quiet origin \
        "+refs/heads/${pr_branch}:${remote_ref}"
    tracking_oid="$(git -C "${work}/repo" rev-parse "${remote_ref}")"
    assert_eq "${commit_a}" "${tracking_oid}" \
        "initial tracking ref points to commit A"

    git -C "${work}/repo" checkout --quiet -b "${pr_branch}" main
    printf 'EAPI=8\n# commit B\n' > "${ebuild}"
    git -C "${work}/repo" add --all
    git -C "${work}/repo" commit --message="commit B" --quiet
    commit_b="$(git -C "${work}/repo" rev-parse HEAD)"
    git -C "${work}/repo" push --force --quiet origin "${pr_branch}"
    git -C "${work}/repo" checkout --quiet main
    git -C "${work}/repo" branch -D "${pr_branch}" >/dev/null

    printf 'EAPI=8\n# commit B\n' > "${ebuild}"

    output="$(
        cd "${work}/repo"
        GH_LOG="${gh_log}" \
        GITHUB_REF_NAME="main" \
        GITHUB_REPOSITORY="compact-orb/automatic-journey" \
        MOCK_GH_PR_OUT="61" \
        NET_GIT_RETRIES=2 \
        NET_RETRY_DELAY=0 \
        PATH="${work}/bin:${PATH}" \
            "${SCRIPT_DIR}/github-pr.sh" \
                --branch "${pr_branch}" \
                --message "net-vpn/windscribe-bin: update to 1.0.0" \
                --target "net-vpn/windscribe-bin" 2>&1
    )"

    tracking_oid="$(git -C "${work}/repo" rev-parse "${remote_ref}")"
    assert_eq "${commit_b}" "${tracking_oid}" \
        "force-fetch updates tracking ref after non-fast-forward push"
    assert_contains "${output}" "already matches generated tree" \
        "force-fetch detects unchanged tree on rewritten remote branch"
    assert_not_contains "$(cat "${gh_log}")" "pr edit" \
        "force-fetch skips gh pr edit when rewritten remote matches"
    assert_not_contains "$(cat "${gh_log}")" "pr create" \
        "force-fetch skips gh pr create when rewritten remote matches"
}

test_github_pr_missing_remote_ref_stale_tracking() {
    local work="${TMP_DIR}/pr-missing-ref"
    local gh_log="${work}/gh.log"
    local state_dir="${work}/git-state"
    local pkg_dir="${work}/repo/net-vpn/windscribe-bin"
    local ebuild="${pkg_dir}/windscribe-bin-1.0.0.ebuild"
    local pr_branch="auto-update/windscribe-bin"
    local remote_ref="refs/remotes/origin/${pr_branch}"

    setup_pr_repo "${work}"
    install_mock_gh "${work}/bin"
    install_mock_git "${work}/bin" "${REAL_GIT}"

    git -C "${work}/repo" checkout --quiet -b "${pr_branch}"
    printf 'EAPI=8\n# deleted remote content\n' > "${ebuild}"
    git -C "${work}/repo" add --all
    git -C "${work}/repo" commit --message="remote branch" --quiet
    git -C "${work}/repo" push --quiet origin "${pr_branch}"
    git -C "${work}/repo" checkout --quiet main
    git -C "${work}/repo" branch -D "${pr_branch}" >/dev/null

    git -C "${work}/repo" fetch --depth=1 --no-tags --quiet origin \
        "+refs/heads/${pr_branch}:${remote_ref}"
    git -C "${work}/origin.git" branch -D "${pr_branch}" >/dev/null

    printf 'EAPI=8\n# deleted remote content\n' > "${ebuild}"

    (
        cd "${work}/repo"
        GH_LOG="${gh_log}" \
        GITHUB_REF_NAME="main" \
        GITHUB_REPOSITORY="compact-orb/automatic-journey" \
        MOCK_GIT_STATE_DIR="${state_dir}" \
        NET_GIT_RETRIES=3 \
        NET_RETRY_DELAY=0 \
        PATH="${work}/bin:${PATH}" \
            "${SCRIPT_DIR}/github-pr.sh" \
                --branch "${pr_branch}" \
                --message "net-vpn/windscribe-bin: update to 1.0.0" \
                --target "net-vpn/windscribe-bin" >/dev/null 2>&1
    )

    assert_eq "1" "$(cat "${state_dir}/fetch")" \
        "missing remote ref does not retry fetch"
    if ! git -C "${work}/origin.git" rev-parse --quiet --verify \
        "refs/heads/${pr_branch}" >/dev/null; then
        fail "stale local tracking ref prevented pushing recreated PR branch"
    fi
    assert_contains "$(cat "${gh_log}")" "pr create" \
        "missing remote ref proceeds to gh pr create"
}

test_github_pr_create_conflict_edit_failure() {
    local work="${TMP_DIR}/pr-conflict-edit-fail"
    local gh_log="${work}/gh.log"
    local state_dir="${work}/state"
    local rc=0

    setup_pr_repo "${work}"
    mkdir --parents "${state_dir}"
    install_mock_gh "${work}/bin"
    printf 'EAPI=8\n# conflict edit fail\n' \
        > "${work}/repo/net-vpn/windscribe-bin/windscribe-bin-1.0.0.ebuild"

    (
        cd "${work}/repo"
        GH_LOG="${gh_log}" \
        GITHUB_REF_NAME="main" \
        GITHUB_REPOSITORY="compact-orb/automatic-journey" \
        MOCK_GH_PR_CREATE_CONFLICT=1 \
        MOCK_GH_PR_EDIT_FAIL=1 \
        MOCK_GH_PR_EDIT_RC=5 \
        MOCK_GH_PR_OUT_AFTER_FIRST="88" \
        MOCK_GH_STATE_DIR="${state_dir}" \
        NET_GH_RETRIES=2 \
        NET_RETRY_DELAY=0 \
        PATH="${work}/bin:${PATH}" \
            "${SCRIPT_DIR}/github-pr.sh" \
                --branch "auto-update/windscribe-bin" \
                --message "net-vpn/windscribe-bin: update to 1.0.3" \
                --target "net-vpn/windscribe-bin" >/dev/null 2>&1
    ) || rc="${?}"

    assert_eq "5" "${rc}" \
        "conflict pr edit failure propagates exact gh pr edit exit status"
    assert_eq "1" "$(cat "${state_dir}/pr_create")" \
        "conflict exits create retry loop without re-running gh pr create"
    assert_eq "2" "$(cat "${state_dir}/pr_list")" \
        "conflict performs one initial and one conflict gh pr list call"
    assert_eq "2" "$(cat "${state_dir}/pr_edit")" \
        "conflict retries gh pr edit with a single retry layer"
    assert_contains "$(cat "${gh_log}")" "pr edit 88" \
        "conflict attempts to edit existing PR #88"
}

test_github_pr_create_conflict_edit_recovery() {
    local work="${TMP_DIR}/pr-conflict-edit-recover"
    local gh_log="${work}/gh.log"
    local state_dir="${work}/state"
    local rc=0

    setup_pr_repo "${work}"
    mkdir --parents "${state_dir}"
    install_mock_gh "${work}/bin"
    printf 'EAPI=8\n# conflict edit recovery\n' \
        > "${work}/repo/net-vpn/windscribe-bin/windscribe-bin-1.0.0.ebuild"

    (
        cd "${work}/repo"
        GH_LOG="${gh_log}" \
        GITHUB_REF_NAME="main" \
        GITHUB_REPOSITORY="compact-orb/automatic-journey" \
        MOCK_GH_PR_CREATE_CONFLICT=1 \
        MOCK_GH_PR_EDIT_FAIL_ONCE=1 \
        MOCK_GH_PR_OUT_AFTER_FIRST="88" \
        MOCK_GH_STATE_DIR="${state_dir}" \
        NET_GH_RETRIES=2 \
        NET_RETRY_DELAY=0 \
        PATH="${work}/bin:${PATH}" \
            "${SCRIPT_DIR}/github-pr.sh" \
                --branch "auto-update/windscribe-bin" \
                --message "net-vpn/windscribe-bin: update to 1.0.4" \
                --target "net-vpn/windscribe-bin" >/dev/null 2>&1
    ) || rc="${?}"

    assert_eq "0" "${rc}" \
        "conflict recovers from transient gh pr edit failure"
    assert_eq "1" "$(cat "${state_dir}/pr_create")" \
        "transient conflict edit failure does not re-run gh pr create"
    assert_eq "2" "$(cat "${state_dir}/pr_list")" \
        "transient conflict edit recovery performs two gh pr list calls"
    assert_eq "2" "$(cat "${state_dir}/pr_edit")" \
        "transient conflict edit failure retries gh pr edit once"
    assert_contains "$(cat "${gh_log}")" "pr edit 88" \
        "transient conflict edit recovery updates existing PR #88"
}

test_github_pr_create_conflict_single_attempt_list() {
    local work="${TMP_DIR}/pr-conflict-single-list"
    local bin_dir="${work}/bin"
    local gh_log="${work}/gh.log"
    local state_dir="${work}/state"
    local stderr_log="${work}/stderr.log"
    local stderr_out=""
    local rc=0

    setup_pr_repo "${work}"
    mkdir --parents "${bin_dir}" "${state_dir}"
    cat << 'EOF' > "${bin_dir}/gh"
#!/usr/bin/env bash
set -euo pipefail

sub="${1:-}_${2:-}"
printf '%s\n' "${*}" >> "${GH_LOG}"

count=0
if [[ -f "${MOCK_GH_STATE_DIR}/${sub}" ]]; then
    count="$(cat "${MOCK_GH_STATE_DIR}/${sub}")"
fi
count=$(( count + 1 ))
printf '%s\n' "${count}" > "${MOCK_GH_STATE_DIR}/${sub}"

case "${sub}" in
    pr_list)
        if (( count == 1 )); then
            exit 0
        fi
        if (( count == 2 )); then
            printf 'HTTP 502 Bad Gateway\n' >&2
            exit 1
        fi
        printf '88\n'
        exit 0
        ;;
    pr_create)
        printf 'a pull request for branch already exists\n' >&2
        exit 1
        ;;
    pr_edit)
        exit 0
        ;;
esac
exit 1
EOF
    chmod +x "${bin_dir}/gh"
    printf 'EAPI=8\n# conflict single-attempt list\n' \
        > "${work}/repo/net-vpn/windscribe-bin/windscribe-bin-1.0.0.ebuild"

    (
        cd "${work}/repo"
        GH_LOG="${gh_log}" \
        GITHUB_REF_NAME="main" \
        GITHUB_REPOSITORY="compact-orb/automatic-journey" \
        MOCK_GH_STATE_DIR="${state_dir}" \
        NET_GH_RETRIES=2 \
        NET_RETRY_DELAY=0 \
        PATH="${bin_dir}:${PATH}" \
            "${SCRIPT_DIR}/github-pr.sh" \
                --branch "auto-update/windscribe-bin" \
                --message "net-vpn/windscribe-bin: update to 1.0.5" \
                --target "net-vpn/windscribe-bin" \
                >/dev/null 2>"${stderr_log}"
    ) || rc="${?}"

    stderr_out="$(cat "${stderr_log}")"
    assert_eq "0" "${rc}" \
        "outer retry recovers when conflict gh pr list fails once"
    assert_eq "2" "$(cat "${state_dir}/pr_create")" \
        "outer net_retry retries gh pr create after single-attempt list fail"
    assert_eq "3" "$(cat "${state_dir}/pr_list")" \
        "conflict lookup runs one gh pr list per outer attempt"
    assert_eq "1" "$(cat "${state_dir}/pr_edit")" \
        "conflict runs gh pr edit once after outer recovery"
    assert_not_contains "${stderr_out}" "Warning: gh pr list failed" \
        "conflict lookup does not run nested gh pr list retries"
    assert_contains "${stderr_out}" "Warning: gh pr create failed" \
        "outer net_retry handles retry after conflict lookup failure"
    assert_contains "$(cat "${gh_log}")" "pr edit 88" \
        "conflict single-attempt lookup recovers and edits PR #88"
}

test_github_pr_option_validation
test_github_pr_protected_branches
test_github_pr_clean_tree_noop
test_github_pr_create_happy_path
test_github_pr_prefixed_branch_normalization
test_github_pr_tree_unchanged_noop
test_github_pr_edit_existing
test_github_pr_ephemeral_git_auth
test_github_pr_force_pushed_tracking_ref
test_github_pr_missing_remote_ref_stale_tracking
test_github_pr_create_conflict_edit_failure
test_github_pr_create_conflict_edit_recovery
test_github_pr_create_conflict_single_attempt_list
echo "All github-pr lifecycle tests passed."
