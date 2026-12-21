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

    output="$("${SCRIPT_DIR}/github-pr.sh" --help)"
    assert_contains "${output}" "GITHUB_REF_NAME" \
        "github-pr.sh --help documents GITHUB_REF_NAME default"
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
        "create_pr_attempt returns net_gh pr edit failure status"
    assert_eq "2" "$(cat "${state_dir}/pr_create")" \
        "create_pr_attempt retries after failed pr edit"
    assert_contains "$(cat "${gh_log}")" "pr edit 88" \
        "create_pr_attempt attempts to edit existing PR #88"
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
            "PR_APP_ID" \
            "permission error ${idx} mentions PR_APP_ID secret"
        assert_contains "${stderr_out}" \
            "PR_APP_PRIVATE_KEY" \
            "permission error ${idx} mentions PR_APP_PRIVATE_KEY secret"
        assert_contains "${stderr_out}" \
            "Allow GitHub Actions to create and approve pull requests" \
            "permission error ${idx} prints remediation hint"
        assert_contains "${stderr_out}" \
            "Cleaning up newly created remote branch" \
            "permission error ${idx} logs branch cleanup"
        assert_not_contains "${stderr_out}" "retrying in" \
            "permission error ${idx} does not retry"
        if git -C "${work}/origin.git" rev-parse --quiet --verify \
            "refs/heads/auto-update/windscribe-bin" >/dev/null 2>&1; then
            fail "permission error ${idx} left newly created remote branch"
        fi
    done
}

test_github_pr_permission_error_preserves_existing_branch() {
    local work="${TMP_DIR}/pr-perm-preserve-existing"
    local gh_log="${work}/gh.log"
    local state_dir="${work}/state"
    local stderr_log="${work}/stderr.log"
    local pkg_dir="${work}/repo/net-vpn/windscribe-bin"
    local ebuild="${pkg_dir}/windscribe-bin-1.0.0.ebuild"
    local pr_branch="auto-update/windscribe-bin"
    local err_msg="GraphQL: GitHub Actions is not permitted to create or "
    err_msg+="approve pull requests (createPullRequest)"
    local rc=0
    local stderr_out=""

    setup_pr_repo "${work}"
    mkdir --parents "${state_dir}"
    install_mock_gh "${work}/bin"

    git -C "${work}/repo" checkout --quiet -b "${pr_branch}"
    printf 'EAPI=8\n# preexisting remote branch\n' > "${ebuild}"
    git -C "${work}/repo" add --all
    git -C "${work}/repo" commit --message="preexisting branch" --quiet
    git -C "${work}/repo" push --quiet origin "${pr_branch}"
    git -C "${work}/repo" checkout --quiet main
    git -C "${work}/repo" branch -D "${pr_branch}" >/dev/null

    printf 'EAPI=8\n# updated on preexisting branch\n' > "${ebuild}"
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
                --branch "${pr_branch}" \
                --message "net-vpn/windscribe-bin: update to 1.0.1" \
                --target "net-vpn/windscribe-bin" \
                >/dev/null 2>"${stderr_log}"
    ) || rc="${?}"

    stderr_out="$(cat "${stderr_log}")"
    assert_eq "1" "${rc}" \
        "permission error on preexisting branch exits non-zero"
    assert_eq "1" "$(cat "${state_dir}/pr_create")" \
        "permission error on preexisting branch calls gh pr create once"
    assert_not_contains "${stderr_out}" \
        "Cleaning up newly created remote branch" \
        "permission error on preexisting branch does not run cleanup"
    if ! git -C "${work}/origin.git" rev-parse --quiet --verify \
        "refs/heads/${pr_branch}" >/dev/null 2>&1; then
        fail "permission error deleted preexisting remote branch"
    fi
}

test_github_pr_permission_error_cleanup_failure() {
    local work="${TMP_DIR}/pr-perm-cleanup-fail"
    local gh_log="${work}/gh.log"
    local state_dir="${work}/state"
    local stderr_log="${work}/stderr.log"
    local pr_branch="auto-update/windscribe-bin"
    local rc=0
    local stderr_out=""

    setup_pr_repo "${work}"
    mkdir --parents "${state_dir}" "${work}/bin"
    install_mock_gh "${work}/bin"

    cat << EOF > "${work}/bin/git"
#!/usr/bin/env bash
set -euo pipefail
for arg in "\${@}"; do
    if [[ "\${arg}" == :refs/heads/* ]]; then
        printf 'remote: simulated delete failure\n' >&2
        exit 1
    fi
done
exec "${REAL_GIT}" "\${@}"
EOF
    chmod +x "${work}/bin/git"

    printf 'EAPI=8\n# cleanup fail\n' \
        > "${work}/repo/net-vpn/windscribe-bin/windscribe-bin-1.0.0.ebuild"
    (
        cd "${work}/repo"
        GH_ERR_MSG="HTTP 403: Forbidden" \
        GH_LOG="${gh_log}" \
        GITHUB_REF_NAME="main" \
        GITHUB_REPOSITORY="compact-orb/automatic-journey" \
        MOCK_GH_PR_CREATE_FAIL=1 \
        MOCK_GH_PR_CREATE_RC=3 \
        MOCK_GH_STATE_DIR="${state_dir}" \
        NET_GH_RETRIES=4 \
        NET_GIT_RETRIES=1 \
        NET_RETRY_DELAY=0 \
        PATH="${work}/bin:${PATH}" \
            "${SCRIPT_DIR}/github-pr.sh" \
                --branch "${pr_branch}" \
                --message "net-vpn/windscribe-bin: update to 1.0.2" \
                --target "net-vpn/windscribe-bin" \
                >/dev/null 2>"${stderr_log}"
    ) || rc="${?}"

    stderr_out="$(cat "${stderr_log}")"
    assert_eq "3" "${rc}" \
        "cleanup failure preserves original permission error exit code"
    assert_contains "${stderr_out}" \
        "Warning: failed to delete remote branch ${pr_branch}" \
        "cleanup failure logs warning"
    assert_contains "${stderr_out}" "PR_APP_ID" \
        "cleanup failure still prints GitHub App remediation hint"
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
test_github_pr_base64_failure_aborts_git
test_github_pr_permission_error_fail_fast
test_github_pr_permission_error_preserves_existing_branch
test_github_pr_permission_error_cleanup_failure
test_github_pr_transient_errors_exhaust_retries
test_github_pr_diff_failure_aborts
echo "All github-pr tests passed."
