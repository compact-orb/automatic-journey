#!/usr/bin/env bash
# Offline unit tests for github-pr.sh.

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

setup_pr_repo() {
    local work="${1}"
    local origin_dir="${work}/origin.git"
    local repo_dir="${work}/repo"

    init_test_repo_with_origin "${repo_dir}" "${origin_dir}"
    mkdir --parents "${repo_dir}/net-vpn/windscribe-bin"
    printf 'EAPI=8\n' \
        > "${repo_dir}/net-vpn/windscribe-bin/windscribe-bin-1.0.0.ebuild"
    git -C "${repo_dir}" add --all
    git -C "${repo_dir}" commit --message="initial" --quiet
    git -C "${repo_dir}" push --quiet origin main
}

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

test_github_pr_body_sections() {
    local work="${TMP_DIR}/pr-body-sections"
    local repo_dir="${work}/repo"
    local bin_dir="${work}/bin"
    local body_file="${work}/pr-body.txt"
    local ws_dir="${repo_dir}/net-vpn/windscribe-bin"
    local nc_dir="${repo_dir}/games-util/nightcap"
    local mc_dir="${repo_dir}/games-util/mcpelauncher"
    local body

    setup_pr_repo "${work}"
    mkdir --parents "${bin_dir}" "${nc_dir}" "${mc_dir}"

    printf 'DIST ws-1.0.deb 10 BLAKE2B aa SHA512 bb\n' > "${ws_dir}/Manifest"
    printf 'EAPI=8\nEGIT_REPO_URI="https://example.invalid/nc.git"\n' \
        > "${nc_dir}/nightcap-1.0.0.ebuild"
    printf 'EGIT_COMMIT="1111111111111111111111111111111111111111"\n' \
        >> "${nc_dir}/nightcap-1.0.0.ebuild"
    printf 'EAPI=8\nEGIT_REPO_URI="https://example.invalid/mc.git"\n' \
        > "${mc_dir}/mcpelauncher-1.0.0.ebuild"
    printf 'EGIT_COMMIT="2222222222222222222222222222222222222222"\n' \
        >> "${mc_dir}/mcpelauncher-1.0.0.ebuild"
    printf 'DIST json-3.7.3.zip 20 BLAKE2B cc SHA512 dd\n' \
        > "${mc_dir}/Manifest"

    git -C "${repo_dir}" add --all
    git -C "${repo_dir}" commit --message="seed body tests" --quiet
    git -C "${repo_dir}" push --quiet origin main

    install_mock_gh "${bin_dir}"

    # 1. Changed Manifest includes Manifest Checksums and checksum review line
    printf 'EAPI=8\n# updated with manifest\n' \
        > "${ws_dir}/windscribe-bin-1.0.0.ebuild"
    printf 'DIST ws-1.1.deb 12 BLAKE2B ee SHA512 ff\n' > "${ws_dir}/Manifest"
    (
        cd "${repo_dir}"
        GITHUB_REF_NAME="main" \
        GITHUB_REPOSITORY="compact-orb/automatic-journey" \
        PATH="${bin_dir}:${PATH}" \
        PR_BODY_FILE="${body_file}" \
            "${SCRIPT_DIR}/github-pr.sh" \
                --branch "auto-update/ws-manifest-changed" \
                --message "net-vpn/windscribe-bin: update to 1.1.0" \
                --target "net-vpn/windscribe-bin" >/dev/null 2>&1
    )
    body="$(cat "${body_file}")"
    assert_contains "${body}" "### Manifest Checksums" \
        "changed Manifest includes Manifest Checksums heading"
    assert_contains "${body}" "DIST ws-1.1.deb" \
        "changed Manifest includes Manifest content"
    assert_contains "${body}" "diff and checksums before merging" \
        "changed Manifest mentions checksums in review line"

    # 2. Unchanged Manifest omits Manifest Checksums and checksum review line
    git -C "${repo_dir}" checkout -- "${ws_dir}"
    printf 'EAPI=8\n# ebuild only change\n' \
        > "${ws_dir}/windscribe-bin-1.0.0.ebuild"
    : > "${body_file}"
    (
        cd "${repo_dir}"
        GITHUB_REF_NAME="main" \
        GITHUB_REPOSITORY="compact-orb/automatic-journey" \
        PATH="${bin_dir}:${PATH}" \
        PR_BODY_FILE="${body_file}" \
            "${SCRIPT_DIR}/github-pr.sh" \
                --branch "auto-update/ws-manifest-unchanged" \
                --message "net-vpn/windscribe-bin: tweak ebuild" \
                --target "net-vpn/windscribe-bin" >/dev/null 2>&1
    )
    body="$(cat "${body_file}")"
    assert_not_contains "${body}" "### Manifest Checksums" \
        "unchanged Manifest omits Manifest Checksums heading"
    assert_not_contains "${body}" "DIST ws-1.0.deb" \
        "unchanged Manifest omits unchanged Manifest content"
    assert_not_contains "${body}" "checksums" \
        "unchanged Manifest omits checksums review text"
    assert_contains "${body}" "Review the upstream release diff before" \
        "unchanged Manifest uses neutral diff review line"

    # 3. git-r3 package without Manifest mentions pinned commit only
    printf 'EAPI=8\nEGIT_REPO_URI="https://example.invalid/nc.git"\n' \
        > "${nc_dir}/nightcap-1.0.0.ebuild"
    printf 'EGIT_COMMIT="3333333333333333333333333333333333333333"\n' \
        >> "${nc_dir}/nightcap-1.0.0.ebuild"
    : > "${body_file}"
    (
        cd "${repo_dir}"
        GITHUB_REF_NAME="main" \
        GITHUB_REPOSITORY="compact-orb/automatic-journey" \
        PATH="${bin_dir}:${PATH}" \
        PR_BODY_FILE="${body_file}" \
            "${SCRIPT_DIR}/github-pr.sh" \
                --branch "auto-update/nightcap" \
                --message "games-util/nightcap: update to 1.0.0" \
                --target "games-util/nightcap" >/dev/null 2>&1
    )
    body="$(cat "${body_file}")"
    assert_not_contains "${body}" "### Manifest Checksums" \
        "git-r3 package without Manifest omits Manifest Checksums"
    assert_not_contains "${body}" "checksums" \
        "git-r3 package without Manifest omits checksums text"
    assert_contains "${body}" "### Pinned Upstream Commit" \
        "git-r3 package includes Pinned Upstream Commit heading"
    assert_contains "${body}" "3333333333333333333333333333333333333333" \
        "git-r3 package includes pinned commit SHA"
    assert_contains "${body}" "diff and pinned commit before merging" \
        "git-r3 package mentions pinned commit in review line"

    # 4. git-r3 package with unchanged Manifest omits Manifest dump
    printf 'EAPI=8\nEGIT_REPO_URI="https://example.invalid/mc.git"\n' \
        > "${mc_dir}/mcpelauncher-1.0.0.ebuild"
    printf 'EGIT_COMMIT="4444444444444444444444444444444444444444"\n' \
        >> "${mc_dir}/mcpelauncher-1.0.0.ebuild"
    : > "${body_file}"
    (
        cd "${repo_dir}"
        GITHUB_REF_NAME="main" \
        GITHUB_REPOSITORY="compact-orb/automatic-journey" \
        PATH="${bin_dir}:${PATH}" \
        PR_BODY_FILE="${body_file}" \
            "${SCRIPT_DIR}/github-pr.sh" \
                --branch "auto-update/mcpelauncher" \
                --message "games-util/mcpelauncher: update to 1.0.0" \
                --target "games-util/mcpelauncher" >/dev/null 2>&1
    )
    body="$(cat "${body_file}")"
    assert_not_contains "${body}" "### Manifest Checksums" \
        "git-r3 package with unchanged Manifest omits Manifest Checksums"
    assert_not_contains "${body}" "checksums" \
        "git-r3 package with unchanged Manifest omits checksums text"
    assert_contains "${body}" "### Pinned Upstream Commit" \
        "git-r3 package with unchanged Manifest includes pinned commit"
    assert_contains "${body}" "diff and pinned commit before merging" \
        "git-r3 package with unchanged Manifest mentions pinned commit"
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

test_github_pr_body_size_limits() {
    local work="${TMP_DIR}/pr-body-limits"
    local repo_dir="${work}/repo"
    local bin_dir="${work}/bin"
    local gh_log="${work}/gh.log"
    local body_file="${work}/pr-body.txt"
    local sub_tmp="${work}/tmp"
    local pkg_dir="${repo_dir}/net-mail/mail-mcp"
    local many_dir="${repo_dir}/dev-util/many-files"
    local body=""
    local gh_calls=""
    local manifest_bytes=0
    local i=0
    local hex128=""

    hex128="$(printf '%0128d' 0 | tr '0' 'a')"
    setup_pr_repo "${work}"
    mkdir --parents "${bin_dir}" "${sub_tmp}" "${pkg_dir}" "${many_dir}"
    printf 'EAPI=8\n' > "${pkg_dir}/mail-mcp-1.0.0.ebuild"
    printf 'EAPI=8\n' > "${many_dir}/many-files-1.0.0.ebuild"
    git -C "${repo_dir}" add --all
    git -C "${repo_dir}" commit --message="seed size limit packages" --quiet
    git -C "${repo_dir}" push --quiet origin main

    install_mock_gh "${bin_dir}"

    # 1. Small Manifest still renders verbatim and passes via --body-file.
    printf 'EAPI=8\n# small manifest update\n' \
        > "${pkg_dir}/mail-mcp-1.0.0.ebuild"
    printf 'DIST small-1.0.tar.gz 1234 BLAKE2B %s SHA512 %s\n' \
        "${hex128}" "${hex128}" > "${pkg_dir}/Manifest"
    (
        cd "${repo_dir}"
        GH_LOG="${gh_log}" \
        GITHUB_REF_NAME="main" \
        GITHUB_REPOSITORY="compact-orb/automatic-journey" \
        PATH="${bin_dir}:${PATH}" \
        PR_BODY_FILE="${body_file}" \
        TMPDIR="${sub_tmp}" \
            "${SCRIPT_DIR}/github-pr.sh" \
                --branch "auto-update/mail-mcp-small" \
                --message "net-mail/mail-mcp: small update" \
                --target "net-mail/mail-mcp" >/dev/null 2>&1
    )
    body="$(cat "${body_file}")"
    gh_calls="$(cat "${gh_log}")"
    assert_contains "${gh_calls}" "--body-file " \
        "small Manifest passes PR body via --body-file"
    assert_not_contains "${gh_calls}" "--body " \
        "small Manifest does not pass PR body via --body"
    assert_contains "${body}" "### Manifest Checksums" \
        "small Manifest includes Manifest Checksums heading"
    assert_contains "${body}" "DIST small-1.0.tar.gz" \
        "small Manifest embeds full Manifest content verbatim"
    assert_not_contains "${body}" "exceeding the inline PR body limit" \
        "small Manifest does not trigger large-Manifest summary"
    assert_eq "" "$(find "${sub_tmp}" -mindepth 1)" \
        "github-pr.sh cleans temp files including PR body file on exit"

    # 2. Large Manifest (>400 lines, >100 KiB) summarizes and stays bounded.
    printf 'EAPI=8\n# large manifest update\n' \
        > "${pkg_dir}/mail-mcp-1.0.0.ebuild"
    : > "${pkg_dir}/Manifest"
    for (( i = 1; i <= 410; i++ )); do
        printf 'DIST crate-%03d-1.0.0.crate 12345 BLAKE2B %s SHA512 %s\n' \
            "${i}" "${hex128}" "${hex128}" >> "${pkg_dir}/Manifest"
    done
    manifest_bytes="$(wc -c < "${pkg_dir}/Manifest" | tr -d '[:space:]')"
    if (( manifest_bytes <= 102400 )); then
        fail "test fixture Manifest should exceed 100 KiB (${manifest_bytes})"
    fi

    : > "${gh_log}"
    : > "${body_file}"
    (
        cd "${repo_dir}"
        GH_LOG="${gh_log}" \
        GITHUB_REF_NAME="main" \
        GITHUB_REPOSITORY="compact-orb/automatic-journey" \
        PATH="${bin_dir}:${PATH}" \
        PR_BODY_FILE="${body_file}" \
            "${SCRIPT_DIR}/github-pr.sh" \
                --branch "auto-update/mail-mcp-large" \
                --message "net-mail/mail-mcp: update to 1.1.0" \
                --target "net-mail/mail-mcp" >/dev/null 2>&1
    )
    body="$(cat "${body_file}")"
    gh_calls="$(cat "${gh_log}")"
    if (( ${#body} >= 65536 )); then
        fail "large Manifest PR body (${#body} chars) exceeds GitHub limit"
    fi
    assert_contains "${gh_calls}" "pr create" \
        "large Manifest invokes gh pr create"
    assert_contains "${gh_calls}" "--body-file " \
        "large Manifest passes body via --body-file to gh pr create"
    assert_not_contains "${gh_calls}" "--body " \
        "large Manifest does not pass --body to gh pr create"
    assert_contains "${body}" "### Manifest Checksums" \
        "large Manifest includes Manifest Checksums heading"
    assert_contains "${body}" "410 entries (${manifest_bytes} bytes)" \
        "large Manifest reports entry count and byte size"
    assert_contains "${body}" "Review the full \`net-mail/mail-mcp/Manifest\`" \
        "large Manifest directs reviewers to PR diff"
    assert_contains "${body}" "diff and checksums before merging" \
        "large Manifest retains checksum review line"
    assert_not_contains "${body}" "DIST crate-001-1.0.0.crate" \
        "large Manifest omits verbatim checksum dump"

    # 3. Updating an existing PR with a large Manifest uses --body-file.
    printf 'DIST crate-411-1.0.0.crate 12345 BLAKE2B %s SHA512 %s\n' \
        "${hex128}" "${hex128}" >> "${pkg_dir}/Manifest"
    : > "${gh_log}"
    : > "${body_file}"
    (
        cd "${repo_dir}"
        GH_LOG="${gh_log}" \
        GITHUB_REF_NAME="main" \
        GITHUB_REPOSITORY="compact-orb/automatic-journey" \
        MOCK_GH_PR_OUT="99" \
        PATH="${bin_dir}:${PATH}" \
        PR_BODY_FILE="${body_file}" \
            "${SCRIPT_DIR}/github-pr.sh" \
                --branch "auto-update/mail-mcp-large" \
                --message "net-mail/mail-mcp: update to 1.1.1" \
                --target "net-mail/mail-mcp" >/dev/null 2>&1
    )
    body="$(cat "${body_file}")"
    gh_calls="$(cat "${gh_log}")"
    if (( ${#body} >= 65536 )); then
        fail "large Manifest PR edit body (${#body} chars) exceeds limit"
    fi
    assert_contains "${gh_calls}" "pr edit 99" \
        "large Manifest update invokes gh pr edit"
    assert_contains "${gh_calls}" "--body-file " \
        "large Manifest update passes body via --body-file to gh pr edit"
    assert_not_contains "${gh_calls}" "--body " \
        "large Manifest update does not pass --body to gh pr edit"
    assert_contains "${body}" "411 entries" \
        "large Manifest update reflects updated entry count"

    # 4. Hard PR body cap truncates even extreme Changed Files sections.
    python3 - "${many_dir}" << 'EOF'
import os
import sys

base = sys.argv[1]
files_dir = os.path.join(base, "files")
os.makedirs(files_dir, exist_ok=True)
for idx in range(1100):
    name = f"patch-{idx:04d}-" + ("x" * 40) + ".patch"
    with open(os.path.join(files_dir, name), "w", encoding="utf-8") as fh:
        fh.write("x\n")
EOF
    : > "${gh_log}"
    : > "${body_file}"
    (
        cd "${repo_dir}"
        GH_LOG="${gh_log}" \
        GITHUB_REF_NAME="main" \
        GITHUB_REPOSITORY="compact-orb/automatic-journey" \
        PATH="${bin_dir}:${PATH}" \
        PR_BODY_FILE="${body_file}" \
            "${SCRIPT_DIR}/github-pr.sh" \
                --branch "auto-update/many-files" \
                --message "dev-util/many-files: bulk update" \
                --target "dev-util/many-files" >/dev/null 2>&1
    )
    body="$(cat "${body_file}")"
    if (( ${#body} >= 65536 )); then
        fail "extreme PR body (${#body} chars) exceeds GitHub 65536 limit"
    fi
    assert_contains "${body}" "truncated to fit GitHub PR body limit" \
        "extreme PR body includes truncation notice"
}

test_github_pr_source_guard() {
    local sub_tmp="${TMP_DIR}/github-pr-source-tmp"
    local caller_dir="${TMP_DIR}/github-pr-caller-cwd"
    local guard_out

    mkdir --parents "${sub_tmp}" "${caller_dir}"

    guard_out="$(
        TMPDIR="${sub_tmp}" bash -c '
            cd "'"${caller_dir}"'"
            SCRIPT_DIR="/caller/scripts"
            REPO_ROOT="/caller/repo"
            source "'"${SCRIPT_DIR}/github-pr.sh"'"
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
        "sourcing github-pr.sh leaves options, trap, vars, and cwd intact"
    assert_eq "" "$(find "${sub_tmp}" -mindepth 1)" \
        "sourcing github-pr.sh creates no temporary files"

    guard_out="$(
        bash -c '
            set -euo pipefail
            net_retry() { printf "stub-net-retry\n"; }
            pr_branch_fetch() { printf "stub-pr-fetch\n"; }
            source "'"${SCRIPT_DIR}/github-pr.sh"'"
            net_retry
            pr_branch_fetch
        '
    )"
    assert_eq "$(printf 'stub-net-retry\nstub-pr-fetch')" "${guard_out}" \
        "sourcing github-pr.sh preserves pre-defined library stubs"
}

test_github_pr_helpers_direct() {
    local work="${TMP_DIR}/github-pr-direct"
    local pkg_dir="${work}/app-misc/demo"
    local out_file="${work}/pr-body.md"
    local out
    local rc=0

    mkdir --parents "${pkg_dir}"

    # 1. Direct unit tests for is_pr_permission_error
    (
        # shellcheck source=.scripts/github-pr.sh
        source "${SCRIPT_DIR}/github-pr.sh"
        local perm_msg="GitHub Actions is not permitted to create or approve"
        perm_msg+=" pull requests"
        local msg
        for msg in \
            "${perm_msg}" \
            "GraphQL: HTTP 403 Forbidden" \
            "Resource not accessible by integration"; do
            if ! is_pr_permission_error "${msg}"; then
                exit 1
            fi
        done
        for msg in \
            "HTTP 502 Bad Gateway" \
            "network timeout" \
            ""; do
            if is_pr_permission_error "${msg}"; then
                exit 2
            fi
        done
    ) || rc="${?}"
    assert_eq "0" "${rc}" \
        "is_pr_permission_error classifies permission vs transient errors"

    # 2. Direct unit tests for build_pr_body (inline Manifest + EGIT_COMMIT)
    printf 'DIST demo-1.0.tar.gz 100 BLAKE2B abcd SHA512 1234\n' \
        > "${pkg_dir}/Manifest"
    cat > "${pkg_dir}/demo-1.0.ebuild" << 'EOF'
EAPI=8
EGIT_REPO_URI="https://github.com/example/demo.git"
EGIT_COMMIT="0123456789abcdef0123456789abcdef01234567"
EOF
    out="$(
        # shellcheck source=.scripts/github-pr.sh
        source "${SCRIPT_DIR}/github-pr.sh"
        git() {
            printf 'M\t%s/Manifest\nA\t%s/demo-1.0.ebuild\n' \
                "${pkg_dir}" "${pkg_dir}"
        }
        build_pr_body "${pkg_dir}" "main" "baseoid" "treeoid"
    )"
    assert_contains "${out}" "### Changed Files" \
        "build_pr_body renders Changed Files section"
    assert_contains "${out}" "### Manifest Checksums" \
        "build_pr_body renders Manifest Checksums section"
    assert_contains "${out}" "DIST demo-1.0.tar.gz 100" \
        "build_pr_body inlines small Manifest"
    assert_contains "${out}" "### Pinned Upstream Commit" \
        "build_pr_body renders Pinned Upstream Commit section"
    assert_contains "${out}" "https://github.com/example/demo.git" \
        "build_pr_body includes EGIT_REPO_URI"
    assert_contains "${out}" "0123456789abcdef0123456789abcdef01234567" \
        "build_pr_body includes EGIT_COMMIT"
    assert_contains "${out}" "pinned commit, and checksums before merging" \
        "build_pr_body renders combined review footer"

    # 3. Direct unit test for build_pr_body oversized Manifest summary
    printf 'DIST demo-1.0.tar.gz 100 BLAKE2B abcd SHA512 1234\n' \
        > "${pkg_dir}/Manifest"
    printf 'DIST demo-2.0.tar.gz 200 BLAKE2B ef01 SHA512 5678\n' \
        >> "${pkg_dir}/Manifest"
    out="$(
        # shellcheck source=.scripts/github-pr.sh
        source "${SCRIPT_DIR}/github-pr.sh"
        git() { printf 'M\t%s/Manifest\n' "${pkg_dir}"; }
        MANIFEST_INLINE_MAX_LINES=1 \
            build_pr_body "${pkg_dir}" "main" "baseoid" "treeoid"
    )"
    assert_contains "${out}" "Manifest has 2 entries" \
        "build_pr_body summarizes oversized Manifest entry count"
    assert_contains "${out}" "exceeding the inline PR body limit." \
        "build_pr_body explains Manifest inline limit"

    # 4. Direct unit tests for write_pr_body (normal and truncated)
    (
        # shellcheck source=.scripts/github-pr.sh
        source "${SCRIPT_DIR}/github-pr.sh"
        build_pr_body() { printf 'short pr body'; }
        write_pr_body "${out_file}"
    )
    assert_eq "short pr body" "$(cat "${out_file}")" \
        "write_pr_body writes short body verbatim"

    (
        # shellcheck source=.scripts/github-pr.sh
        source "${SCRIPT_DIR}/github-pr.sh"
        build_pr_body() { printf '%0.sx' {1..200}; }
        PR_BODY_MAX_CHARS=120 write_pr_body "${out_file}"
    )
    out="$(cat "${out_file}")"
    if (( ${#out} > 120 )); then
        fail "write_pr_body truncated length (${#out}) exceeded 120"
    fi
    assert_contains "${out}" "truncated to fit GitHub PR body limit" \
        "write_pr_body appends truncation notice when over limit"
}

test_github_pr_body_render_helpers_direct() {
    local work="${TMP_DIR}/github-pr-render-direct"
    local pkg_dir="${work}/app-misc/render-demo"
    local out=""
    local rc=0

    mkdir --parents "${pkg_dir}"
    printf 'DIST demo-1.0.tar.gz 100 BLAKE2B abcd SHA512 1234\n' \
        > "${pkg_dir}/Manifest"

    # 1. render_pr_changed_files
    out="$(
        # shellcheck source=.scripts/github-pr.sh
        source "${SCRIPT_DIR}/github-pr.sh"
        render_pr_changed_files \
            "${pkg_dir}" "main" \
            "$(printf 'M\t%s/Manifest\nA\t%s/demo-1.0.ebuild\n' \
                "${pkg_dir}" "${pkg_dir}")"
    )"
    assert_contains "${out}" \
        "Automated package update for \`${pkg_dir}\` targeting \`main\`." \
        "render_pr_changed_files prints summary header"
    assert_contains "${out}" "- \`M\` \`${pkg_dir}/Manifest\`" \
        "render_pr_changed_files lists modified Manifest"
    assert_contains "${out}" "- \`A\` \`${pkg_dir}/demo-1.0.ebuild\`" \
        "render_pr_changed_files lists added ebuild"

    # 2. render_pr_manifest_section (inline, oversized, deleted, missing)
    out="$(
        # shellcheck source=.scripts/github-pr.sh
        source "${SCRIPT_DIR}/github-pr.sh"
        render_pr_manifest_section \
            "${pkg_dir}" "$(printf 'M\t%s/Manifest\n' "${pkg_dir}")" 50 16384
    )"
    assert_contains "${out}" "### Manifest Checksums" \
        "render_pr_manifest_section prints heading for small Manifest"
    assert_contains "${out}" "DIST demo-1.0.tar.gz 100" \
        "render_pr_manifest_section inlines small Manifest"

    out="$(
        # shellcheck source=.scripts/github-pr.sh
        source "${SCRIPT_DIR}/github-pr.sh"
        render_pr_manifest_section \
            "${pkg_dir}" "$(printf 'M\t%s/Manifest\n' "${pkg_dir}")" 0 16384
    )"
    assert_contains "${out}" "Manifest has 1 entries" \
        "render_pr_manifest_section summarizes oversized Manifest"

    rc=0
    out="$(
        # shellcheck source=.scripts/github-pr.sh
        source "${SCRIPT_DIR}/github-pr.sh"
        render_pr_manifest_section \
            "${pkg_dir}" "$(printf 'D\t%s/Manifest\n' "${pkg_dir}")" 50 16384
    )" || rc="${?}"
    assert_eq "1" "${rc}" \
        "render_pr_manifest_section returns 1 when Manifest is deleted"
    assert_eq "" "${out}" \
        "render_pr_manifest_section prints nothing when Manifest is deleted"

    # 3. render_pr_egit_section (repo+commit, commit-only, absent)
    cat > "${pkg_dir}/demo-1.0.ebuild" << 'EOF'
EAPI=8
EGIT_REPO_URI="https://github.com/example/render-demo.git"
EGIT_COMMIT="aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
EOF
    out="$(
        # shellcheck source=.scripts/github-pr.sh
        source "${SCRIPT_DIR}/github-pr.sh"
        render_pr_egit_section "${pkg_dir}"
    )"
    assert_contains "${out}" "Repository: \`https://github.com/example/" \
        "render_pr_egit_section prints repository URI"
    assert_contains "${out}" "Commit: \`aaaaaaaaaaaaaaaaaaaaaaaa" \
        "render_pr_egit_section prints pinned commit"

    cat > "${pkg_dir}/demo-1.0.ebuild" << 'EOF'
EAPI=8
EGIT_COMMIT="bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
EOF
    out="$(
        # shellcheck source=.scripts/github-pr.sh
        source "${SCRIPT_DIR}/github-pr.sh"
        render_pr_egit_section "${pkg_dir}"
    )"
    assert_not_contains "${out}" "Repository:" \
        "render_pr_egit_section omits repository when EGIT_REPO_URI unset"
    assert_contains "${out}" "Commit: \`bbbbbbbbbbbbbbbbbbbbbbbb" \
        "render_pr_egit_section prints commit without repository"

    printf 'EAPI=8\n' > "${pkg_dir}/demo-1.0.ebuild"
    rc=0
    out="$(
        # shellcheck source=.scripts/github-pr.sh
        source "${SCRIPT_DIR}/github-pr.sh"
        render_pr_egit_section "${pkg_dir}"
    )" || rc="${?}"
    assert_eq "1" "${rc}" \
        "render_pr_egit_section returns 1 when EGIT_COMMIT is absent"

    # 4. render_pr_review_footer (all 4 combinations)
    out="$(
        # shellcheck source=.scripts/github-pr.sh
        source "${SCRIPT_DIR}/github-pr.sh"
        render_pr_review_footer "main" 1 1
        render_pr_review_footer "main" 1 0
        render_pr_review_footer "main" 0 1
        render_pr_review_footer "main" 0 0
    )"
    assert_contains "${out}" \
        "pinned commit, and checksums before merging into \`main\`." \
        "render_pr_review_footer renders manifest+egit footer"
    assert_contains "${out}" \
        "release diff and checksums before merging into \`main\`." \
        "render_pr_review_footer renders manifest-only footer"
    assert_contains "${out}" \
        "release diff and pinned commit before merging into \`main\`." \
        "render_pr_review_footer renders egit-only footer"
    assert_contains "${out}" \
        "Review the upstream release diff before merging into \`main\`." \
        "render_pr_review_footer renders plain footer"
}

test_github_pr_phase_helpers_direct() {
    local work="${TMP_DIR}/github-pr-phases-direct"
    local log_file="${work}/calls.log"
    local body_file="${work}/body.md"
    local out=""
    local rc=0

    mkdir --parents "${work}"
    printf 'body\n' > "${body_file}"

    # 1. parse_cli_args & validate_pr_args
    out="$(
        # shellcheck source=.scripts/github-pr.sh
        source "${SCRIPT_DIR}/github-pr.sh"
        base_branch="" branch="" commit_msg="" target_dir="" show_help=0
        parse_cli_args base_branch branch commit_msg target_dir show_help \
            --base "refs/heads/release" \
            --branch "origin/auto-update/demo" \
            --message "app-misc/demo: bump" \
            --target "app-misc/demo/"
        printf '%s|%s|%s|%s|%s\n' \
            "${base_branch}" "${branch}" "${commit_msg}" \
            "${target_dir}" "${show_help}"
    )"
    assert_eq "release|auto-update/demo|app-misc/demo: bump|app-misc/demo|0" \
        "${out}" \
        "parse_cli_args normalizes branches and strips trailing target slash"

    out="$(
        # shellcheck source=.scripts/github-pr.sh
        source "${SCRIPT_DIR}/github-pr.sh"
        base_branch="" branch="" commit_msg="" target_dir="" show_help=0
        parse_cli_args base_branch branch commit_msg target_dir show_help \
            --help >/dev/null
        printf '%s\n' "${show_help}"
    )"
    assert_eq "1" "${out}" "parse_cli_args sets show_help=1 on --help"

    rc=0
    (
        # shellcheck source=.scripts/github-pr.sh
        source "${SCRIPT_DIR}/github-pr.sh"
        validate_pr_args "main" "main" "msg" "app-misc/demo" 2>/dev/null
    ) || rc="${?}"
    assert_eq "1" "${rc}" "validate_pr_args rejects protected main branch"

    # 2. resolve_repo_context (success and missing repo)
    out="$(
        # shellcheck source=.scripts/github-pr.sh
        source "${SCRIPT_DIR}/github-pr.sh"
        _pr_branch_resolve_repo() { printf 'owner/repo\n'; }
        git() { printf 'deadbeef\n'; }
        repo="" base_oid=""
        resolve_repo_context repo base_oid
        printf '%s|%s\n' "${repo}" "${base_oid}"
    )"
    assert_eq "owner/repo|deadbeef" "${out}" \
        "resolve_repo_context populates repo and base_oid"

    rc=0
    (
        # shellcheck source=.scripts/github-pr.sh
        source "${SCRIPT_DIR}/github-pr.sh"
        _pr_branch_resolve_repo() { return 1; }
        git() { printf 'deadbeef\n'; }
        repo="" base_oid=""
        resolve_repo_context repo base_oid 2>/dev/null
    ) || rc="${?}"
    assert_eq "1" "${rc}" \
        "resolve_repo_context fails when repository cannot be resolved"

    # 3. build_target_tree
    rm --force "${log_file}"
    out="$(
        # shellcheck source=.scripts/github-pr.sh
        source "${SCRIPT_DIR}/github-pr.sh"
        git() {
            printf '%s|%s\n' "${GIT_INDEX_FILE:-}" "$*" >> "${log_file}"
            if [[ "${1}" == "write-tree" ]]; then
                printf 'treeoid123\n'
            fi
        }
        build_target_tree "${work}/tmp.idx" "baseoid123" "app-misc/demo"
    )"
    assert_eq "treeoid123" "${out}" \
        "build_target_tree outputs generated tree OID"
    assert_contains "$(cat "${log_file}")" \
        "${work}/tmp.idx|read-tree baseoid123" \
        "build_target_tree runs git read-tree with ephemeral index"
    assert_contains "$(cat "${log_file}")" \
        "${work}/tmp.idx|add --all -- app-misc/demo" \
        "build_target_tree stages target directory with ephemeral index"

    # 4. sync_remote_branch (unchanged tree skips push; changed tree pushes)
    rm --force "${log_file}"
    out="$(
        # shellcheck source=.scripts/github-pr.sh
        source "${SCRIPT_DIR}/github-pr.sh"
        pr_branch_fetch() {
            PR_BRANCH_FETCH_STATUS="fetched"
            return 0
        }
        git() { printf 'treeoid123\n'; }
        pr_branch_git() {
            printf 'unexpected-push\n' >> "${log_file}"
            return 1
        }
        tree_unchanged=0
        sync_remote_branch \
            "owner/repo" "auto-update/demo" "baseoid123" "treeoid123" \
            "app-misc/demo: bump" tree_unchanged >/dev/null
        printf '%s\n' "${tree_unchanged}"
    )"
    assert_eq "1" "${out}" \
        "sync_remote_branch marks tree_unchanged=1 when remote tree matches"
    if [[ -f "${log_file}" ]]; then
        fail "sync_remote_branch must not push when remote tree matches"
    fi

    rm --force "${log_file}"
    out="$(
        # shellcheck source=.scripts/github-pr.sh
        source "${SCRIPT_DIR}/github-pr.sh"
        pr_branch_fetch() {
            PR_BRANCH_FETCH_STATUS="missing"
            return 0
        }
        git() { printf 'commitoid999\n'; }
        pr_branch_git() {
            printf '%s\n' "$*" >> "${log_file}"
            return 0
        }
        tree_unchanged=1
        sync_remote_branch \
            "owner/repo" "auto-update/demo" "baseoid123" "treeoid123" \
            "app-misc/demo: bump" tree_unchanged >/dev/null
        printf '%s\n' "${tree_unchanged}"
    )"
    assert_eq "0" "${out}" \
        "sync_remote_branch marks tree_unchanged=0 when pushing new commit"
    assert_contains "$(cat "${log_file}")" \
        "push --force origin commitoid999:refs/heads/auto-update/demo" \
        "sync_remote_branch force-pushes generated commit"

    # 5. upsert_pull_request (existing up-to-date, existing edit, permission)
    rm --force "${log_file}"
    out="$(
        # shellcheck source=.scripts/github-pr.sh
        source "${SCRIPT_DIR}/github-pr.sh"
        pr_branch_find_open_pr() { printf '42\n'; }
        net_gh() { printf 'edit %s\n' "$*" >> "${log_file}"; }
        upsert_pull_request \
            "owner/repo" "auto-update/demo" "main" "bump" "${body_file}" 1
    )"
    assert_contains "${out}" "Existing PR #42 on owner/repo is already up to" \
        "upsert_pull_request skips edit when tree is unchanged"
    if [[ -f "${log_file}" ]]; then
        fail "upsert_pull_request must not edit unchanged existing PR"
    fi

    rm --force "${log_file}"
    (
        # shellcheck source=.scripts/github-pr.sh
        source "${SCRIPT_DIR}/github-pr.sh"
        pr_branch_find_open_pr() { printf '42\n'; }
        net_gh() { printf '%s\n' "$*" >> "${log_file}"; }
        upsert_pull_request \
            "owner/repo" "auto-update/demo" "main" "bump" "${body_file}" 0 \
            >/dev/null
    )
    assert_contains "$(cat "${log_file}")" \
        "pr edit 42 --body-file ${body_file} --repo owner/repo --title bump" \
        "upsert_pull_request edits existing PR when tree changed"

    rc=0
    (
        # shellcheck source=.scripts/github-pr.sh
        source "${SCRIPT_DIR}/github-pr.sh"
        pr_branch_find_open_pr() { printf ''; }
        net_gh_once() {
            printf 'HTTP 403: Forbidden\n' >&2
            return 1
        }
        NET_GH_RETRIES=3 NET_RETRY_DELAY=0 \
            upsert_pull_request \
                "owner/repo" "auto-update/demo" "main" "bump" \
                "${body_file}" 0 >/dev/null 2>&1
    ) || rc="${?}"
    assert_eq "1" "${rc}" \
        "upsert_pull_request maps permission stop sentinel back to exit 1"
}

test_github_pr_create_pr_attempt_direct() {
    local work="${TMP_DIR}/github-pr-attempt-direct"
    local body_file="${work}/body.md"
    local stderr_file="${work}/stderr.log"
    local calls_file="${work}/calls.log"
    local rc=0

    mkdir --parents "${work}"
    printf 'body\n' > "${body_file}"

    # Verify create_pr_attempt returns sentinel without calling exit in the
    # same shell, remaps genuine sentinel rc on transient errors, and sets
    # conflict_pr on "already exists".
    (
        # shellcheck source=.scripts/github-pr.sh
        source "${SCRIPT_DIR}/github-pr.sh"

        local attempt_rc=0
        local conflict_pr=""
        local call_count=0

        # 1. Direct permission error returns sentinel without aborting shell
        rm --force "${calls_file}"
        net_gh_once() {
            printf 'call\n' >> "${calls_file}"
            printf 'HTTP 403: Resource not accessible by integration\n' >&2
            return 1
        }
        attempt_rc=0
        create_pr_attempt \
            "owner/repo" "auto-update/demo" "main" "bump" "${body_file}" \
            "conflict_pr" 2>"${stderr_file}" || attempt_rc="${?}"
        assert_eq "${_GITHUB_PR_PERM_ERROR_RC}" "${attempt_rc}" \
            "create_pr_attempt returns NET_RETRY_STOP_RC sentinel directly"
        assert_contains "$(cat "${stderr_file}")" \
            "Allow GitHub Actions to create and approve pull requests" \
            "create_pr_attempt prints permission remediation hint"

        # 2. Under net_retry with NET_RETRY_STOP_RC, aborts after 1 attempt
        rm --force "${calls_file}"
        attempt_rc=0
        NET_RETRY_ATTEMPTS=4 \
        NET_RETRY_DELAY=0 \
        NET_RETRY_LABEL="gh pr create" \
        NET_RETRY_STOP_RC="${_GITHUB_PR_PERM_ERROR_RC}" \
            net_retry create_pr_attempt \
                "owner/repo" "auto-update/demo" "main" "bump" \
                "${body_file}" "conflict_pr" 2>"${stderr_file}" \
            || attempt_rc="${?}"
        call_count="$(wc -l < "${calls_file}" | tr -d '[:space:]')"
        assert_eq "${_GITHUB_PR_PERM_ERROR_RC}" "${attempt_rc}" \
            "net_retry returns sentinel immediately on permission error"
        assert_eq "1" "${call_count}" \
            "net_retry stops after 1 attempt on permission error"
        assert_not_contains "$(cat "${stderr_file}")" "retrying in" \
            "net_retry does not log retry warning on permission sentinel"

        # 3. Genuine exit code matching sentinel on transient error remaps to 1
        rm --force "${calls_file}"
        attempt_rc=0
        net_gh_once() {
            printf 'call\n' >> "${calls_file}"
            printf 'HTTP 502 Bad Gateway\n' >&2
            return "${_GITHUB_PR_PERM_ERROR_RC}"
        }
        NET_RETRY_ATTEMPTS=3 \
        NET_RETRY_DELAY=0 \
        NET_RETRY_LABEL="gh pr create" \
        NET_RETRY_STOP_RC="${_GITHUB_PR_PERM_ERROR_RC}" \
            net_retry create_pr_attempt \
                "owner/repo" "auto-update/demo" "main" "bump" \
                "${body_file}" "conflict_pr" 2>"${stderr_file}" \
            || attempt_rc="${?}"
        call_count="$(wc -l < "${calls_file}" | tr -d '[:space:]')"
        assert_eq "1" "${attempt_rc}" \
            "create_pr_attempt remaps transient sentinel rc to 1"
        assert_eq "3" "${call_count}" \
            "transient error with genuine sentinel rc still retries"

        # 4. Already-exists conflict sets conflict_pr via explicit var name
        conflict_pr=""
        net_gh_once() {
            printf 'a pull request for branch already exists\n' >&2
            return 1
        }
        pr_branch_find_open_pr() { printf '99\n'; }
        attempt_rc=0
        create_pr_attempt \
            "owner/repo" "auto-update/demo" "main" "bump" "${body_file}" \
            "conflict_pr" 2>"${stderr_file}" || attempt_rc="${?}"
        assert_eq "0" "${attempt_rc}" \
            "create_pr_attempt returns 0 when existing PR resolves conflict"
        assert_eq "99" "${conflict_pr}" \
            "create_pr_attempt populates caller conflict_pr variable"
    ) || rc="${?}"
    assert_eq "0" "${rc}" \
        "direct create_pr_attempt suite completed without subshell abort"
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
test_github_pr_persistent_fetch_failure
test_github_pr_transient_git_retries
test_github_pr_transient_gh_retries
test_github_pr_repo_view_retry
test_github_pr_fetch_warning_diagnostics
test_github_pr_missing_context_error
test_github_pr_body_sections
test_github_pr_create_conflict_edit_failure
test_github_pr_create_conflict_edit_recovery
test_github_pr_create_conflict_single_attempt_list
test_github_pr_base64_failure_aborts_git
test_github_pr_permission_error_fail_fast
test_github_pr_transient_errors_exhaust_retries
test_github_pr_diff_failure_aborts
test_github_pr_body_size_limits
test_github_pr_source_guard
test_github_pr_helpers_direct
test_github_pr_body_render_helpers_direct
test_github_pr_phase_helpers_direct
test_github_pr_create_pr_attempt_direct
echo "All github-pr tests passed."
