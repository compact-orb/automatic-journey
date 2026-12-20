#!/usr/bin/env bash
# Offline unit tests for github-pr.sh and github-commit.sh.

set -euo pipefail

TESTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${TESTS_DIR}/.." && pwd)"
SCRIPT_DIR="${REPO_ROOT}/.scripts"
REAL_GIT="$(command -v git)"

# shellcheck source=tests/lib/assert.sh
source "${TESTS_DIR}/lib/assert.sh"
# shellcheck source=tests/lib/git-helpers.sh
source "${TESTS_DIR}/lib/git-helpers.sh"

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

install_mock_gh() {
    local bin_dir="${1}"
    local existing_pr="${2:-}"

    mkdir --parents "${bin_dir}"
    cat << EOF > "${bin_dir}/gh"
#!/usr/bin/env bash
set -euo pipefail
if [[ -n "\${GH_LOG:-}" ]]; then
    printf '%s\n' "\${*}" >> "\${GH_LOG}"
fi
if [[ "\${1:-}" == "pr" && "\${2:-}" == "list" ]]; then
    if [[ -n "${existing_pr}" ]]; then
        printf '%s\n' "${existing_pr}"
    fi
    exit 0
fi
exit 0
EOF
    chmod +x "${bin_dir}/gh"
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
}

test_github_pr_protected_branches() {
    local output
    local rc=0

    output="$("${SCRIPT_DIR}/github-pr.sh" \
        --branch main \
        --message "test update" \
        --target net-vpn/windscribe-bin 2>&1)" || rc="${?}"
    assert_eq "1" "${rc}" "github-pr.sh refuses main branch"
    assert_contains "${output}" "protected branch" \
        "github-pr.sh protected main message"

    rc=0
    output="$("${SCRIPT_DIR}/github-pr.sh" \
        --base release \
        --branch release \
        --message "test update" \
        --target net-vpn/windscribe-bin 2>&1)" || rc="${?}"
    assert_eq "1" "${rc}" "github-pr.sh refuses branch matching base"
    assert_contains "${output}" "protected branch" \
        "github-pr.sh protected base message"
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

test_github_pr_tree_unchanged_noop() {
    local work="${TMP_DIR}/pr-unchanged"
    local gh_log="${work}/gh.log"
    local pkg_dir="${work}/repo/net-vpn/windscribe-bin"
    local ebuild="${pkg_dir}/windscribe-bin-1.0.0.ebuild"
    local before_oid
    local after_oid
    local output

    setup_pr_repo "${work}"
    install_mock_gh "${work}/bin" "42"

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
    install_mock_gh "${work}/bin" "77"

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
    printf 'EAPI=8\n# updated with auth\n' \
        > "${work}/repo/net-vpn/windscribe-bin/windscribe-bin-1.0.0.ebuild"

    cat << EOF > "${work}/bin/git"
#!/usr/bin/env bash
set -euo pipefail
if [[ "\${1:-}" == "fetch" || "\${1:-}" == "push" ]]; then
    printf '%s|prompt=%s|count=%s|key=%s|val=%s\n' \
        "\${1}" "\${GIT_TERMINAL_PROMPT:-}" "\${GIT_CONFIG_COUNT:-}" \
        "\${GIT_CONFIG_KEY_0:-}" "\${GIT_CONFIG_VALUE_0:-}" \
        >> "\${GIT_AUTH_LOG}"
fi
exec "${REAL_GIT}" "\${@}"
EOF
    chmod +x "${work}/bin/git"

    output="$(
        cd "${work}/repo"
        GH_TOKEN="${token}" \
        GIT_AUTH_LOG="${git_auth_log}" \
        GITHUB_REF_NAME="main" \
        GITHUB_REPOSITORY="compact-orb/automatic-journey" \
        PATH="${work}/bin:${PATH}" \
            "${SCRIPT_DIR}/github-pr.sh" \
                --branch "auto-update/windscribe-bin" \
                --message "net-vpn/windscribe-bin: update to 1.0.0" \
                --target "net-vpn/windscribe-bin" 2>&1
    )"

    local expected_hdr="prompt=0|count=1|key=http.https://github.com/."
    expected_hdr+="extraheader|val=AUTHORIZATION: basic ${expected_b64}"
    local auth_log
    auth_log="$(cat "${git_auth_log}")"
    assert_contains "${auth_log}" "fetch|${expected_hdr}" \
        "github-pr.sh passes ephemeral auth to git fetch"
    assert_contains "${auth_log}" "push|${expected_hdr}" \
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

test_github_commit_verified_upstream() {
    local work="${TMP_DIR}/commit-test"
    local repo_dir="${work}/repo"
    local bin_dir="${work}/bin"
    local graphql_file="${work}/graphql.json"
    local output
    local rc=0

    mkdir --parents "${bin_dir}"
    init_test_repo "${repo_dir}"
    mkdir --parents "${repo_dir}/www-client/google-chrome"
    printf 'EAPI=8\n' \
        > "${repo_dir}/www-client/google-chrome/google-chrome-1.0.ebuild"
    git -C "${repo_dir}" add --all
    git -C "${repo_dir}" commit --message="initial" --quiet
    printf 'EAPI=8\n# bumped\n' \
        > "${repo_dir}/www-client/google-chrome/google-chrome-1.0.ebuild"

    output="$(
        cd "${repo_dir}"
        GITHUB_REF_NAME="main" \
            "${SCRIPT_DIR}/github-commit.sh" \
                "www-client/google-chrome" \
                "www-client/google-chrome: update" 2>&1
    )" || rc="${?}"
    assert_eq "1" "${rc}" "github-commit.sh refuses main without flag"
    assert_contains "${output}" "--verified-upstream" \
        "github-commit.sh mentions --verified-upstream"

    cat << 'EOF' > "${bin_dir}/gh"
#!/usr/bin/env bash
set -euo pipefail
if [[ "${1:-}" == "api" && "${2:-}" == "graphql" ]]; then
    cat > "${GRAPHQL_OUT}"
    printf '{"data":{"createCommitOnBranch":{"commit":{"oid":"abc"}}}}\n'
    exit 0
fi
exit 1
EOF
    chmod +x "${bin_dir}/gh"

    (
        cd "${repo_dir}"
        GITHUB_REF_NAME="main" \
        GITHUB_REPOSITORY="compact-orb/automatic-journey" \
        GRAPHQL_OUT="${graphql_file}" \
        PATH="${bin_dir}:${PATH}" \
            "${SCRIPT_DIR}/github-commit.sh" \
                --verified-upstream \
                "www-client/google-chrome" \
                "www-client/google-chrome: update" >/dev/null
    )

    local payload_branch
    payload_branch="$(jq --raw-output '.variables.input.branch.branchName' \
        "${graphql_file}")"
    assert_eq "main" "${payload_branch}" \
        "github-commit.sh GraphQL branchName"
}

test_github_pr_option_validation
test_github_pr_protected_branches
test_github_pr_clean_tree_noop
test_github_pr_create_happy_path
test_github_pr_tree_unchanged_noop
test_github_pr_edit_existing
test_github_pr_ephemeral_git_auth
test_github_commit_verified_upstream
echo "All github-pr tests passed."
