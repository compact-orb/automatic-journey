#!/usr/bin/env bash
# Offline unit tests for overlay updater scripts, lib-pr-branch.sh, and CI.

set -euo pipefail

TESTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${TESTS_DIR}/.." && pwd)"
SCRIPT_DIR="${REPO_ROOT}/.scripts"
REAL_GIT="$(command -v git)"

# shellcheck source=tests/lib/assert.sh
source "${TESTS_DIR}/lib/assert.sh"
# shellcheck source=tests/lib/git-helpers.sh
source "${TESTS_DIR}/lib/git-helpers.sh"
# shellcheck source=tests/lib/mock-curl.sh
source "${TESTS_DIR}/lib/mock-curl.sh"
# shellcheck source=tests/lib/mock-gh.sh
source "${TESTS_DIR}/lib/mock-gh.sh"
# shellcheck source=tests/lib/mock-git.sh
source "${TESTS_DIR}/lib/mock-git.sh"

TMP_DIR="$(mktemp --directory)"
trap 'rm --force --recursive "${TMP_DIR}"' EXIT

install_mock_gh_pr_list() {
    install_mock_gh "${1}"
}

push_pr_branch_ebuild() {
    local repo_dir="${1}"
    local branch="${2}"
    local pkg_rel="${3}"
    local old_name="${4}"
    local new_name="${5}"
    local content="${6:-EAPI=8}"

    git -C "${repo_dir}" checkout --quiet -b "${branch}"
    rm --force "${repo_dir}/${pkg_rel}/${old_name}"
    printf '%s\n' "${content}" > "${repo_dir}/${pkg_rel}/${new_name}"
    git -C "${repo_dir}" add --all
    git -C "${repo_dir}" commit --message="pr ${new_name}" --quiet
    git -C "${repo_dir}" push --quiet origin "${branch}"
    git -C "${repo_dir}" checkout --quiet main
    git -C "${repo_dir}" branch -D "${branch}" >/dev/null
}

setup_windscribe_work() {
    local work="${1}"
    local repo_dir="${work}/repo"
    local pkg_dir="${repo_dir}/net-vpn/windscribe-bin"
    local fixtures_dir="${work}/fixtures"

    setup_mock_updater_repo "${SCRIPT_DIR}" "${repo_dir}" \
        "update-windscribe.sh"
    mkdir --parents "${pkg_dir}" "${fixtures_dir}"
    install_mock_curl "${work}/bin"

    printf 'EAPI=8\n# windscribe template\n' \
        > "${pkg_dir}/windscribe-bin-1.0.0.ebuild"
    printf 'DIST windscribe_1.0.0_amd64.deb 10 BLAKE2B aa SHA512 bb\n' \
        > "${pkg_dir}/Manifest"
    printf 'windscribe-amd64-payload\n' \
        > "${fixtures_dir}/windscribe_2.0.0_amd64.deb"
    printf 'windscribe-arm64-payload\n' \
        > "${fixtures_dir}/windscribe_2.0.0_arm64.deb"
}

setup_amneziawg_work() {
    local work="${1}"
    local repo_dir="${work}/repo"
    local pkg_dir="${repo_dir}/net-vpn/amneziawg-modules"
    local fixtures_dir="${work}/fixtures"

    setup_mock_updater_repo "${SCRIPT_DIR}" "${repo_dir}" \
        "update-amneziawg-modules.sh"
    mkdir --parents "${pkg_dir}" "${fixtures_dir}"
    install_mock_curl "${work}/bin"

    printf 'EAPI=8\n# amneziawg template\n' \
        > "${pkg_dir}/amneziawg-modules-1.0.0.ebuild"
    printf 'DIST amneziawg-modules-1.0.0.tar.gz 10 BLAKE2B aa SHA512 bb\n' \
        > "${pkg_dir}/Manifest"
    printf 'amneziawg-tarball-payload\n' > "${fixtures_dir}/v2.0.0-1.tar.gz"
    install_mock_git "${work}/bin" "${REAL_GIT}"
}

test_scripts_help_flag() {
    local -a scripts=(
        "check-chrome-upstream.sh"
        "fetch-chrome-tree.sh"
        "github-pr.sh"
        "sync-chrome.sh"
        "update-amneziawg-modules.sh"
        "update-chrome.sh"
        "update-mcpelauncher.sh"
        "update-nightcap.sh"
        "update-windscribe.sh"
    )
    local script
    local out

    for script in "${scripts[@]}"; do
        out="$("${SCRIPT_DIR}/${script}" --help)" ||
            fail "${script} --help exited non-zero"
        assert_contains "${out}" "Usage:" "${script} --help prints Usage:"
        assert_not_contains "${out}" "Invalid version format" \
            "${script} --help does not parse --help as version"
    done
}

test_windscribe_preserves_revision_ebuild() {
    local repo_dir="${TMP_DIR}/ws-rev"
    local rev_ebuild="${repo_dir}/net-vpn/windscribe-bin/"
    rev_ebuild+="windscribe-bin-2.25.8-r1.ebuild"

    setup_mock_updater_repo "${SCRIPT_DIR}" "${repo_dir}" \
        "update-windscribe.sh"
    mkdir --parents "${repo_dir}/net-vpn/windscribe-bin"
    : > "${rev_ebuild}"

    "${repo_dir}/.scripts/update-windscribe.sh" "2.25.8" >/dev/null
    if [[ ! -f "${rev_ebuild}" ]]; then
        fail "update-windscribe.sh removed existing -r1 ebuild"
    fi
}

test_windscribe_download_failure_atomic() {
    local work="${TMP_DIR}/ws-fail"
    local pkg_dir="${work}/repo/net-vpn/windscribe-bin"
    local rc=0

    setup_windscribe_work "${work}"
    cp "${pkg_dir}/Manifest" "${work}/Manifest.orig"

    CURL_FAIL_ON="windscribe_2.0.0_arm64.deb" \
    CURL_FIXTURES_DIR="${work}/fixtures" \
    NET_CURL_RETRIES=0 \
    NET_RETRY_DELAY=0 \
    PATH="${work}/bin:${PATH}" \
        "${work}/repo/.scripts/update-windscribe.sh" "2.0.0" \
        >/dev/null 2>&1 || rc="${?}"

    if (( rc == 0 )); then
        fail "update-windscribe.sh should exit non-zero on download failure"
    fi
    if [[ ! -f "${pkg_dir}/windscribe-bin-1.0.0.ebuild" ]]; then
        fail "update-windscribe.sh removed old ebuild on failure"
    fi
    if [[ -e "${pkg_dir}/windscribe-bin-2.0.0.ebuild" ]]; then
        fail "update-windscribe.sh created new ebuild on failure"
    fi
    if ! cmp --quiet "${work}/Manifest.orig" "${pkg_dir}/Manifest"; then
        fail "update-windscribe.sh modified Manifest on failure"
    fi
}

test_windscribe_happy_path() {
    local work="${TMP_DIR}/ws-ok"
    local pkg_dir="${work}/repo/net-vpn/windscribe-bin"
    local expected_manifest="${work}/Manifest.expected"

    setup_windscribe_work "${work}"

    CURL_FIXTURES_DIR="${work}/fixtures" \
    NET_CURL_RETRIES=0 \
    NET_RETRY_DELAY=0 \
    PATH="${work}/bin:${PATH}" \
        "${work}/repo/.scripts/update-windscribe.sh" "2.0.0" >/dev/null

    if [[ -e "${pkg_dir}/windscribe-bin-1.0.0.ebuild" ]]; then
        fail "update-windscribe.sh did not remove old ebuild on success"
    fi
    if [[ ! -f "${pkg_dir}/windscribe-bin-2.0.0.ebuild" ]]; then
        fail "update-windscribe.sh did not create new ebuild on success"
    fi
    {
        expected_dist_line "${work}/fixtures/windscribe_2.0.0_amd64.deb" \
            "windscribe_2.0.0_amd64.deb"
        expected_dist_line "${work}/fixtures/windscribe_2.0.0_arm64.deb" \
            "windscribe_2.0.0_arm64.deb"
    } | sort --unique > "${expected_manifest}"
    if ! cmp --quiet "${expected_manifest}" "${pkg_dir}/Manifest"; then
        fail "update-windscribe.sh produced unexpected Manifest contents"
    fi
}

test_amneziawg_download_failure_atomic() {
    local work="${TMP_DIR}/awg-fail"
    local pkg_dir="${work}/repo/net-vpn/amneziawg-modules"
    local rc=0

    setup_amneziawg_work "${work}"
    cp "${pkg_dir}/Manifest" "${work}/Manifest.orig"

    CURL_FIXTURES_DIR="${work}/fixtures" \
    CURL_SHOULD_FAIL=1 \
    NET_CURL_RETRIES=0 \
    NET_RETRY_DELAY=0 \
    PATH="${work}/bin:${PATH}" \
        "${work}/repo/.scripts/update-amneziawg-modules.sh" "v2.0.0-1" \
        >/dev/null 2>&1 || rc="${?}"

    if (( rc == 0 )); then
        fail "update-amneziawg-modules.sh should fail when curl fails"
    fi
    if [[ ! -f "${pkg_dir}/amneziawg-modules-1.0.0.ebuild" ]]; then
        fail "update-amneziawg-modules.sh removed old ebuild on failure"
    fi
    if [[ -e "${pkg_dir}/amneziawg-modules-2.0.0_p1.ebuild" ]]; then
        fail "update-amneziawg-modules.sh created new ebuild on failure"
    fi
    if ! cmp --quiet "${work}/Manifest.orig" "${pkg_dir}/Manifest"; then
        fail "update-amneziawg-modules.sh modified Manifest on failure"
    fi
}

test_amneziawg_happy_path() {
    local work="${TMP_DIR}/awg-ok"
    local pkg_dir="${work}/repo/net-vpn/amneziawg-modules"
    local expected_manifest="${work}/Manifest.expected"

    local sha="aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
    local ls_out="${sha}\trefs/tags/v2.0.0-1\n"

    setup_amneziawg_work "${work}"

    CURL_FIXTURES_DIR="${work}/fixtures" \
    MOCK_GIT_LS_REMOTE_OUT="${ls_out}" \
    NET_CURL_RETRIES=0 \
    NET_GIT_RETRIES=1 \
    NET_RETRY_DELAY=0 \
    PATH="${work}/bin:${PATH}" \
        "${work}/repo/.scripts/update-amneziawg-modules.sh" >/dev/null

    if [[ -e "${pkg_dir}/amneziawg-modules-1.0.0.ebuild" ]]; then
        fail "update-amneziawg-modules.sh did not remove old ebuild"
    fi
    if [[ ! -f "${pkg_dir}/amneziawg-modules-2.0.0_p1.ebuild" ]]; then
        fail "update-amneziawg-modules.sh did not create new ebuild"
    fi
    expected_dist_line "${work}/fixtures/v2.0.0-1.tar.gz" \
        "amneziawg-modules-2.0.0_p1.tar.gz" > "${expected_manifest}"
    if ! cmp --quiet "${expected_manifest}" "${pkg_dir}/Manifest"; then
        fail "update-amneziawg-modules.sh produced unexpected Manifest"
    fi
}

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

    install_mock_gh_pr_list "${bin_dir}"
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
    install_mock_gh_pr_list "${bin_dir}"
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

    install_mock_gh_pr_list "${bin_dir}"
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

test_pr_branch_open_pr_states() {
    local work="${TMP_DIR}/pr-branch-open-pr"
    local repo_dir="${work}/repo"
    local bin_dir="${work}/bin"
    local gh_log="${work}/gh.log"
    local rc=0
    local err_output

    install_mock_gh_pr_list "${bin_dir}"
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

    # 3. API failure logs gh stderr and warning and returns 1 (fail open)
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

    # 4. Missing gh CLI logs warning and returns 1 (fail open)
    rc=0
    err_output="$(
        GITHUB_REPOSITORY="compact-orb/automatic-journey" \
        PATH="" \
            pr_branch_has_open_pr "${repo_dir}" "auto-update/pkg" 2>&1
    )" || rc="${?}"
    assert_eq "1" "${rc}" "missing gh returns 1"
    assert_contains "${err_output}" "Warning:" "missing gh logs warning"

    # 5. Missing repository context logs warning and returns 1 (fail open)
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

    # 6. _pr_branch_resolve_repo and has_open_pr preserve gh repo view stderr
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

    install_mock_gh_pr_list "${bin_dir}"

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

test_pr_branch_gh_retries_and_timeout() {
    local work="${TMP_DIR}/pr-branch-gh-retry"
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

    # 3. _pr_branch_resolve_repo enforces NET_GH_TIMEOUT and logs exit 124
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

    # 3b. pr_branch_has_open_pr surfaces gh repo view stderr and fails open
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

    # shellcheck source=.scripts/lib-pr-branch.sh
    source "${SCRIPT_DIR}/lib-pr-branch.sh"

    # 4. pr_branch_has_open_pr retries transient gh pr list failure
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

    # 5. pr_branch_has_open_pr respects NET_GH_RETRIES on persistent failure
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

    # 6. pr_branch_has_open_pr enforces NET_GH_TIMEOUT on hanging gh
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

setup_pr_skip_download_repo() {
    local work="${1}"
    local repo_dir="${work}/repo"
    local fixtures_dir="${work}/fixtures"

    init_test_repo_with_origin "${repo_dir}" "${work}/origin.git"
    setup_mock_updater_repo "${SCRIPT_DIR}" "${repo_dir}" \
        "update-windscribe.sh" "update-amneziawg-modules.sh"
    mkdir --parents "${fixtures_dir}" \
        "${repo_dir}/net-vpn/windscribe-bin" \
        "${repo_dir}/net-vpn/amneziawg-modules"
    install_mock_curl "${work}/bin"
    install_mock_gh_pr_list "${work}/bin"

    printf 'EAPI=8\n' \
        > "${repo_dir}/net-vpn/windscribe-bin/windscribe-bin-2.25.0.ebuild"
    printf 'DIST windscribe_2.25.0_amd64.deb 1 BLAKE2B aa SHA512 bb\n' \
        > "${repo_dir}/net-vpn/windscribe-bin/Manifest"
    printf 'EAPI=8\n' \
        > "${repo_dir}/net-vpn/amneziawg-modules/amneziawg-modules-1.0.0.ebuild"
    printf 'DIST amneziawg-modules-1.0.0.tar.gz 1 BLAKE2B aa SHA512 bb\n' \
        > "${repo_dir}/net-vpn/amneziawg-modules/Manifest"
    git -C "${repo_dir}" add --all
    git -C "${repo_dir}" commit --message="initial" --quiet
    git -C "${repo_dir}" push --quiet origin main

    push_pr_branch_ebuild "${repo_dir}" "auto-update/windscribe-bin" \
        "net-vpn/windscribe-bin" "windscribe-bin-2.25.0.ebuild" \
        "windscribe-bin-2.25.8.ebuild"
    push_pr_branch_ebuild "${repo_dir}" "auto-update/amneziawg-modules" \
        "net-vpn/amneziawg-modules" "amneziawg-modules-1.0.0.ebuild" \
        "amneziawg-modules-2.0.0_p1.ebuild"

    printf 'ws-amd64\n' > "${fixtures_dir}/windscribe_2.25.8_amd64.deb"
    printf 'ws-arm64\n' > "${fixtures_dir}/windscribe_2.25.8_arm64.deb"
    printf 'ws-amd64-new\n' > "${fixtures_dir}/windscribe_2.26.0_amd64.deb"
    printf 'ws-arm64-new\n' > "${fixtures_dir}/windscribe_2.26.0_arm64.deb"
    printf 'awg-tar\n' > "${fixtures_dir}/v2.0.0-1.tar.gz"
}

test_pr_branch_skip_download_updaters() {
    local work="${TMP_DIR}/pr-skip-dl"
    local curl_log="${work}/curl.log"
    local output

    setup_pr_skip_download_repo "${work}"

    : > "${curl_log}"
    output="$(
        CURL_FIXTURES_DIR="${work}/fixtures" \
        CURL_LOG="${curl_log}" \
        GITHUB_REPOSITORY="compact-orb/automatic-journey" \
        MOCK_GH_PR_OUT="42" \
        PR_BRANCH="auto-update/windscribe-bin" \
        PATH="${work}/bin:${PATH}" \
            "${work}/repo/.scripts/update-windscribe.sh" "2.25.8"
    )"
    assert_contains "${output}" \
        "already up to date on origin/auto-update/windscribe-bin" \
        "windscribe logs PR branch up-to-date"
    assert_eq "" "$(cat "${curl_log}")" \
        "windscribe skips curl when PR branch matches"

    : > "${curl_log}"
    output="$(
        CURL_FIXTURES_DIR="${work}/fixtures" \
        CURL_LOG="${curl_log}" \
        GITHUB_REPOSITORY="compact-orb/automatic-journey" \
        MOCK_GH_PR_OUT="43" \
        PR_BRANCH="auto-update/amneziawg-modules" \
        PATH="${work}/bin:${PATH}" \
            "${work}/repo/.scripts/update-amneziawg-modules.sh" "v2.0.0-1"
    )"
    assert_contains "${output}" \
        "already up to date on origin/auto-update/amneziawg-modules" \
        "amneziawg logs PR branch up-to-date"
    assert_eq "" "$(cat "${curl_log}")" \
        "amneziawg skips curl when PR branch matches"
}

test_pr_branch_orphaned_and_api_fail_download_updaters() {
    local work="${TMP_DIR}/pr-orphan-dl"
    local curl_log="${work}/curl.log"
    local ws_dir="${work}/repo/net-vpn/windscribe-bin"
    local awg_dir="${work}/repo/net-vpn/amneziawg-modules"
    local output

    setup_pr_skip_download_repo "${work}"

    # 1. Orphaned windscribe branch (no open PR) proceeds with update
    : > "${curl_log}"
    CURL_FIXTURES_DIR="${work}/fixtures" \
    CURL_LOG="${curl_log}" \
    GITHUB_REPOSITORY="compact-orb/automatic-journey" \
    MOCK_GH_PR_OUT="" \
    NET_CURL_RETRIES=0 \
    NET_RETRY_DELAY=0 \
    PR_BRANCH="auto-update/windscribe-bin" \
    PATH="${work}/bin:${PATH}" \
        "${work}/repo/.scripts/update-windscribe.sh" "2.25.8" >/dev/null
    assert_contains "$(cat "${curl_log}")" "windscribe_2.25.8_amd64.deb" \
        "orphaned windscribe branch downloads amd64 deb"
    if [[ ! -f "${ws_dir}/windscribe-bin-2.25.8.ebuild" ]]; then
        fail "orphaned windscribe branch did not create 2.25.8 ebuild"
    fi

    # 2. Orphaned amneziawg branch (no open PR) proceeds with update
    : > "${curl_log}"
    CURL_FIXTURES_DIR="${work}/fixtures" \
    CURL_LOG="${curl_log}" \
    GITHUB_REPOSITORY="compact-orb/automatic-journey" \
    MOCK_GH_PR_OUT="" \
    NET_CURL_RETRIES=0 \
    NET_RETRY_DELAY=0 \
    PR_BRANCH="auto-update/amneziawg-modules" \
    PATH="${work}/bin:${PATH}" \
        "${work}/repo/.scripts/update-amneziawg-modules.sh" "v2.0.0-1" \
        >/dev/null
    assert_contains "$(cat "${curl_log}")" "v2.0.0-1.tar.gz" \
        "orphaned amneziawg branch downloads tarball"
    if [[ ! -f "${awg_dir}/amneziawg-modules-2.0.0_p1.ebuild" ]]; then
        fail "orphaned amneziawg branch did not create 2.0.0_p1 ebuild"
    fi

    # 3. API failure during open PR lookup fails open with warning
    git -C "${work}/repo" checkout -- .
    git -C "${work}/repo" clean -fd -- net-vpn/windscribe-bin >/dev/null
    : > "${curl_log}"
    output="$(
        CURL_FIXTURES_DIR="${work}/fixtures" \
        CURL_LOG="${curl_log}" \
        GITHUB_REPOSITORY="compact-orb/automatic-journey" \
        MOCK_GH_PR_FAIL=1 \
        NET_CURL_RETRIES=0 \
        NET_RETRY_DELAY=0 \
        PR_BRANCH="auto-update/windscribe-bin" \
        PATH="${work}/bin:${PATH}" \
            "${work}/repo/.scripts/update-windscribe.sh" "2.25.8" 2>&1
    )"
    assert_contains "${output}" "Warning:" \
        "API failure during open PR check logs warning"
    assert_contains "$(cat "${curl_log}")" "windscribe_2.25.8_amd64.deb" \
        "API failure proceeds with windscribe download"
    if [[ ! -f "${ws_dir}/windscribe-bin-2.25.8.ebuild" ]]; then
        fail "API failure did not create windscribe 2.25.8 ebuild"
    fi
}

test_pr_branch_newer_version_and_manual_run() {
    local work="${TMP_DIR}/pr-skip-bypass"
    local curl_log="${work}/curl.log"
    local ws_dir="${work}/repo/net-vpn/windscribe-bin"

    setup_pr_skip_download_repo "${work}"

    : > "${curl_log}"
    CURL_FIXTURES_DIR="${work}/fixtures" \
    CURL_LOG="${curl_log}" \
    GITHUB_REPOSITORY="compact-orb/automatic-journey" \
    MOCK_GH_PR_OUT="42" \
    NET_CURL_RETRIES=0 \
    NET_RETRY_DELAY=0 \
    PR_BRANCH="auto-update/windscribe-bin" \
    PATH="${work}/bin:${PATH}" \
        "${work}/repo/.scripts/update-windscribe.sh" "2.26.0" >/dev/null
    assert_contains "$(cat "${curl_log}")" "windscribe_2.26.0_amd64.deb" \
        "newer version downloads amd64 deb"
    assert_contains "$(cat "${curl_log}")" "windscribe_2.26.0_arm64.deb" \
        "newer version downloads arm64 deb"
    if [[ ! -f "${ws_dir}/windscribe-bin-2.26.0.ebuild" ]]; then
        fail "newer upstream version did not create 2.26.0 ebuild"
    fi

    git -C "${work}/repo" checkout -- .
    git -C "${work}/repo" clean -fd -- net-vpn/windscribe-bin >/dev/null
    : > "${curl_log}"
    CURL_FIXTURES_DIR="${work}/fixtures" \
    CURL_LOG="${curl_log}" \
    NET_CURL_RETRIES=0 \
    NET_RETRY_DELAY=0 \
    PATH="${work}/bin:${PATH}" \
        "${work}/repo/.scripts/update-windscribe.sh" "2.25.8" >/dev/null
    assert_contains "$(cat "${curl_log}")" "windscribe_2.25.8_amd64.deb" \
        "manual run without PR_BRANCH bypasses PR skip"
}

test_pr_branch_skip_git_tag_updaters() {
    local work="${TMP_DIR}/pr-skip-git-tag"
    local repo_dir="${work}/repo"
    local bin_dir="${work}/bin"
    local ls_log="${work}/ls-remote.log"
    local pkg
    local output
    local egit_init='EAPI=8\n'
    egit_init+='EGIT_COMMIT="0000000000000000000000000000000000000000"'
    local egit_pr='EAPI=8\n'
    egit_pr+='EGIT_COMMIT="1111111111111111111111111111111111111111"'

    init_test_repo_with_origin "${repo_dir}" "${work}/origin.git"
    setup_mock_updater_repo "${SCRIPT_DIR}" "${repo_dir}" \
        "update-mcpelauncher.sh" "update-nightcap.sh"
    mkdir --parents "${bin_dir}"
    install_mock_gh_pr_list "${bin_dir}"

    for pkg in mcpelauncher mcpelauncher-ui-qt nightcap; do
        mkdir --parents "${repo_dir}/games-util/${pkg}"
        printf '%b\n' "${egit_init}" \
            > "${repo_dir}/games-util/${pkg}/${pkg}-1.0.0.ebuild"
    done
    git -C "${repo_dir}" add --all
    git -C "${repo_dir}" commit --message="initial" --quiet
    git -C "${repo_dir}" push --quiet origin main

    for pkg in mcpelauncher mcpelauncher-ui-qt nightcap; do
        push_pr_branch_ebuild "${repo_dir}" "auto-update/${pkg}" \
            "games-util/${pkg}" "${pkg}-1.0.0.ebuild" "${pkg}-1.2.0.ebuild" \
            "$(printf '%b' "${egit_pr}")"
    done

    local ls_tags
    ls_tags='2222222222222222222222222222222222222222\trefs/tags/v1.2.0-qt6\n'
    ls_tags+='2222222222222222222222222222222222222222\trefs/tags/v1.2.0\n'
    install_mock_git "${bin_dir}" "${REAL_GIT}"

    for pkg in mcpelauncher mcpelauncher-ui-qt; do
        : > "${ls_log}"
        output="$(
            GITHUB_REPOSITORY="compact-orb/automatic-journey" \
            MOCK_GH_PR_OUT="44" \
            MOCK_GIT_LS_REMOTE_LOG="${ls_log}" \
            MOCK_GIT_LS_REMOTE_OUT="${ls_tags}" \
            PR_BRANCH="auto-update/${pkg}" \
            PATH="${bin_dir}:${PATH}" \
                "${repo_dir}/.scripts/update-mcpelauncher.sh" \
                    "${pkg}" "v1.2.0-qt6"
        )"
        assert_contains "${output}" \
            "already up to date on origin/auto-update/${pkg}" \
            "${pkg} skips on PR branch match"
        assert_eq "" "$(cat "${ls_log}")" "${pkg} skips resolve_tag_commit"
    done

    : > "${ls_log}"
    output="$(
        GITHUB_REPOSITORY="compact-orb/automatic-journey" \
        MOCK_GH_PR_OUT="45" \
        MOCK_GIT_LS_REMOTE_LOG="${ls_log}" \
        MOCK_GIT_LS_REMOTE_OUT="${ls_tags}" \
        PR_BRANCH="auto-update/nightcap" \
        PATH="${bin_dir}:${PATH}" \
            "${repo_dir}/.scripts/update-nightcap.sh" "v1.2.0"
    )"
    assert_contains "${output}" \
        "already up to date on origin/auto-update/nightcap" \
        "nightcap skips on PR branch match"
    assert_eq "" "$(cat "${ls_log}")" "nightcap skips resolve_tag_commit"

    # Orphaned PR branches proceed with tag resolution and ebuild creation
    for pkg in mcpelauncher mcpelauncher-ui-qt; do
        : > "${ls_log}"
        GITHUB_REPOSITORY="compact-orb/automatic-journey" \
        MOCK_GH_PR_OUT="" \
        MOCK_GIT_LS_REMOTE_LOG="${ls_log}" \
        MOCK_GIT_LS_REMOTE_OUT="${ls_tags}" \
        NET_GIT_RETRIES=1 \
        NET_RETRY_DELAY=0 \
        PR_BRANCH="auto-update/${pkg}" \
        PATH="${bin_dir}:${PATH}" \
            "${repo_dir}/.scripts/update-mcpelauncher.sh" \
                "${pkg}" "v1.2.0-qt6" >/dev/null
        assert_contains "$(cat "${ls_log}")" "ls-remote" \
            "orphaned ${pkg} branch resolves tag commit"
        if [[ ! -f "${repo_dir}/games-util/${pkg}/${pkg}-1.2.0.ebuild" ]]; then
            fail "orphaned ${pkg} branch did not create 1.2.0 ebuild"
        fi
    done

    : > "${ls_log}"
    GITHUB_REPOSITORY="compact-orb/automatic-journey" \
    MOCK_GH_PR_OUT="" \
    MOCK_GIT_LS_REMOTE_LOG="${ls_log}" \
    MOCK_GIT_LS_REMOTE_OUT="${ls_tags}" \
    NET_GIT_RETRIES=1 \
    NET_RETRY_DELAY=0 \
    PR_BRANCH="auto-update/nightcap" \
    PATH="${bin_dir}:${PATH}" \
        "${repo_dir}/.scripts/update-nightcap.sh" "v1.2.0" >/dev/null
    assert_contains "$(cat "${ls_log}")" "ls-remote" \
        "orphaned nightcap branch resolves tag commit"
    if [[ ! -f "${repo_dir}/games-util/nightcap/nightcap-1.2.0.ebuild" ]]; then
        fail "orphaned nightcap branch did not create 1.2.0 ebuild"
    fi
}

test_reusable_package_update_workflow() {
    local workflow="${REPO_ROOT}/.github/workflows/reusable-package-update.yml"
    local py_bin

    if ! py_bin="$(find_yaml_python)"; then
        fail "python3 with PyYAML is required for workflow verification"
    fi

    "${py_bin}" - "${workflow}" << 'EOF'
from pathlib import Path
import sys
import yaml

path = Path(sys.argv[1])
lines = path.read_text(encoding="utf-8").splitlines()
for lineno, line in enumerate(lines, start=1):
    if len(line) > 80:
        sys.exit(f"{path}:{lineno} exceeds 80 columns ({len(line)})")

data = yaml.safe_load("\n".join(lines))
on_block = data.get("on", data.get(True))
wf_secrets = on_block["workflow_call"].get("secrets", {})
assert set(wf_secrets.keys()) == {"PR_APP_ID", "PR_APP_PRIVATE_KEY"}
assert wf_secrets["PR_APP_ID"].get("required") is False
assert wf_secrets["PR_APP_PRIVATE_KEY"].get("required") is False

jobs = data.get("jobs", {})
assert list(jobs.keys()) == ["update", "open-pr"]

update_job = jobs["update"]
assert update_job.get("permissions") == {
    "contents": "read",
    "pull-requests": "read",
}
assert update_job.get("outputs", {}) == {
    "artifact-name": "${{ steps.target.outputs.artifact-name }}",
    "has-changes": "${{ steps.check-changes.outputs.has-changes }}",
    "path": "${{ steps.target.outputs.path }}",
}
u_steps = {s["name"]: s for s in update_job["steps"]}
assert u_steps["Validate Target"]["run"].strip() == (
    "./.scripts/reusable-package-update.sh validate-target"
)
assert (
    u_steps["Checkout Repository"]["with"].get("persist-credentials") is False
)
assert u_steps["Run Update Script"]["env"].get("GH_TOKEN") == (
    "${{ secrets.GITHUB_TOKEN }}"
)
assert u_steps["Run Update Script"]["run"].strip() == (
    "./.scripts/reusable-package-update.sh run-update"
)
assert u_steps["Check for Changes"]["run"].strip() == (
    "./.scripts/reusable-package-update.sh check-changes"
)
install_step = u_steps["Install Validation Tools"]
assert (
    install_step["if"] == "steps.check-changes.outputs.has-changes == 'true'"
)
assert install_step["uses"] == "./.github/actions/install-validation-tools"
assert "GH_TOKEN" not in (u_steps["Validate Changes"].get("env") or {})
assert u_steps["Validate Changes"]["run"].strip() == "./lint.sh"
assert "apt-get" not in u_steps["Validate Changes"]["run"]
assert u_steps["Upload Updated Package"]["uses"] == (
    "actions/upload-artifact@v7"
)
assert u_steps["Upload Updated Package"]["with"].get("retention-days") == 1
assert "has-changes == 'true'" in u_steps["Upload Updated Package"]["if"]

pr_job = jobs["open-pr"]
assert pr_job.get("needs") == "update"
assert pr_job.get("if") == "needs.update.outputs.has-changes == 'true'"
assert pr_job.get("permissions") == {
    "contents": "write",
    "pull-requests": "write",
}
p_steps = {s["name"]: s for s in pr_job["steps"]}
assert "Validate Target" not in p_steps
assert (
    p_steps["Checkout Repository"]["with"].get("persist-credentials") is False
)
assert p_steps["Download Updated Package"]["uses"] == (
    "actions/download-artifact@v8"
)
assert p_steps["Download Updated Package"]["with"]["name"] == (
    "${{ needs.update.outputs.artifact-name }}"
)
assert p_steps["Download Updated Package"]["with"]["path"].startswith(
    "${{ runner.temp }}/"
)
assert p_steps["Restore Updated Package"]["env"]["TARGET"] == (
    "${{ needs.update.outputs.path }}"
)
assert p_steps["Restore Updated Package"]["run"].strip() == (
    "./.scripts/reusable-package-update.sh restore-artifact"
)
app_step = p_steps["Generate GitHub App Token"]
assert app_step.get("id") == "app-token"
assert "secrets.PR_APP_ID != ''" in app_step["if"]
assert "secrets.PR_APP_PRIVATE_KEY != ''" in app_step["if"]
assert app_step["uses"] == "actions/create-github-app-token@v2"
assert app_step["with"] == {
    "app-id": "${{ secrets.PR_APP_ID }}",
    "permission-contents": "write",
    "permission-pull-requests": "write",
    "private-key": "${{ secrets.PR_APP_PRIVATE_KEY }}",
    "repositories": "${{ github.event.repository.name }}",
}
pr_step = p_steps["Open Pull Request"]
assert pr_step["env"].get("GH_TOKEN") == (
    "${{ steps.app-token.outputs.token || secrets.GITHUB_TOKEN }}"
)
assert pr_step["env"].get("TARGET") == "${{ needs.update.outputs.path }}"
assert pr_step["run"].strip() == (
    "./.scripts/reusable-package-update.sh open-pr"
)

expected_secrets = {
    "PR_APP_ID": "${{ secrets.PR_APP_ID }}",
    "PR_APP_PRIVATE_KEY": "${{ secrets.PR_APP_PRIVATE_KEY }}",
}
workflows_dir = path.parent
for name in (
    "update-amneziawg-modules.yml",
    "update-chrome.yml",
    "update-mcpelauncher.yml",
    "update-nightcap.yml",
    "update-windscribe.yml",
):
    caller = yaml.safe_load((workflows_dir / name).read_text(encoding="utf-8"))
    for job in caller["jobs"].values():
        assert job["uses"] == "./.github/workflows/reusable-package-update.yml"
        assert job.get("secrets") == expected_secrets
EOF
}

test_updaters_select_latest_template() {
    local work="${TMP_DIR}/latest-tpl"
    local ws_dir="${work}/ws/repo/net-vpn/windscribe-bin"
    local awg_dir="${work}/awg/repo/net-vpn/amneziawg-modules"
    local git_repo="${work}/git/repo"
    local bin_dir="${work}/git/bin"
    local sha="aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"

    setup_windscribe_work "${work}/ws"
    rm --force "${ws_dir}/windscribe-bin-1.0.0.ebuild"
    printf 'EAPI=8\n# base-template\n' \
        > "${ws_dir}/windscribe-bin-1.9.0.ebuild"
    printf 'EAPI=8\n# rev-template\n' \
        > "${ws_dir}/windscribe-bin-1.9.0-r1.ebuild"
    CURL_FIXTURES_DIR="${work}/ws/fixtures" \
    NET_CURL_RETRIES=0 \
    NET_RETRY_DELAY=0 \
    PATH="${work}/ws/bin:${PATH}" \
        "${work}/ws/repo/.scripts/update-windscribe.sh" "2.0.0" >/dev/null
    assert_contains "$(cat "${ws_dir}/windscribe-bin-2.0.0.ebuild")" \
        "# rev-template" "windscribe copies -r1 template"
    if [[ -e "${ws_dir}/windscribe-bin-1.9.0.ebuild" || \
        -e "${ws_dir}/windscribe-bin-1.9.0-r1.ebuild" ]]; then
        fail "windscribe did not clean up superseded ebuilds"
    fi

    setup_amneziawg_work "${work}/awg"
    rm --force "${awg_dir}/amneziawg-modules-1.0.0.ebuild"
    printf 'EAPI=8\n# old-1.9\n' \
        > "${awg_dir}/amneziawg-modules-1.9.0.ebuild"
    printf 'EAPI=8\n# new-1.10\n' \
        > "${awg_dir}/amneziawg-modules-1.10.0.ebuild"
    CURL_FIXTURES_DIR="${work}/awg/fixtures" \
    NET_CURL_RETRIES=0 \
    NET_GIT_RETRIES=1 \
    NET_RETRY_DELAY=0 \
    PATH="${work}/awg/bin:${PATH}" \
        "${work}/awg/repo/.scripts/update-amneziawg-modules.sh" \
            "v2.0.0-1" >/dev/null
    assert_contains "$(cat "${awg_dir}/amneziawg-modules-2.0.0_p1.ebuild")" \
        "# new-1.10" "amneziawg copies 1.10.0 template over 1.9.0"
    if [[ -e "${awg_dir}/amneziawg-modules-1.9.0.ebuild" || \
        -e "${awg_dir}/amneziawg-modules-1.10.0.ebuild" ]]; then
        fail "amneziawg did not clean up superseded ebuilds"
    fi

    local ls_out="${sha}\trefs/tags/v2.0.0-qt6\n${sha}\trefs/tags/v2.0.0\n"
    setup_mock_updater_repo "${SCRIPT_DIR}" "${git_repo}" \
        "update-mcpelauncher.sh" "update-nightcap.sh"
    mkdir --parents \
        "${git_repo}/games-util/mcpelauncher" \
        "${git_repo}/games-util/nightcap"
    install_mock_git "${bin_dir}" "${REAL_GIT}"

    local mdir="${git_repo}/games-util/mcpelauncher"
    printf 'EAPI=8\n# old-mcpe\nEGIT_COMMIT="0"\n' \
        > "${mdir}/mcpelauncher-1.9.0.ebuild"
    printf 'EAPI=8\n# new-mcpe\nEGIT_COMMIT="0"\n' \
        > "${mdir}/mcpelauncher-1.10.0.ebuild"
    MOCK_GIT_LS_REMOTE_OUT="${ls_out}" \
    NET_GIT_RETRIES=1 NET_RETRY_DELAY=0 PATH="${bin_dir}:${PATH}" \
        "${git_repo}/.scripts/update-mcpelauncher.sh" \
            "mcpelauncher" "v2.0.0-qt6" >/dev/null
    assert_contains "$(cat "${mdir}/mcpelauncher-2.0.0.ebuild")" \
        "# new-mcpe" "mcpelauncher copies 1.10.0 template over 1.9.0"
    if [[ -e "${mdir}/mcpelauncher-1.9.0.ebuild" || \
        -e "${mdir}/mcpelauncher-1.10.0.ebuild" ]]; then
        fail "mcpelauncher did not clean up superseded ebuilds"
    fi

    local ndir="${git_repo}/games-util/nightcap"
    printf 'EAPI=8\n# rc-nightcap\nEGIT_COMMIT="0"\n' \
        > "${ndir}/nightcap-1.0.0_rc1.ebuild"
    printf 'EAPI=8\n# rel-nightcap\nEGIT_COMMIT="0"\n' \
        > "${ndir}/nightcap-1.0.0.ebuild"
    MOCK_GIT_LS_REMOTE_OUT="${ls_out}" \
    NET_GIT_RETRIES=1 NET_RETRY_DELAY=0 PATH="${bin_dir}:${PATH}" \
        "${git_repo}/.scripts/update-nightcap.sh" "v2.0.0" >/dev/null
    assert_contains "$(cat "${ndir}/nightcap-2.0.0.ebuild")" \
        "# rel-nightcap" "nightcap copies 1.0.0 template over _rc1"
    if [[ -e "${ndir}/nightcap-1.0.0_rc1.ebuild" || \
        -e "${ndir}/nightcap-1.0.0.ebuild" ]]; then
        fail "nightcap did not clean up superseded ebuilds"
    fi
}

test_mcpelauncher_all_mode_rollback() {
    local work="${TMP_DIR}/mcpe-rollback"
    local repo_dir="${work}/repo"
    local bin_dir="${work}/bin"
    local m_dir="${repo_dir}/games-util/mcpelauncher"
    local ui_dir="${repo_dir}/games-util/mcpelauncher-ui-qt"
    local sha="3333333333333333333333333333333333333333"
    local rc=0

    setup_mock_updater_repo "${SCRIPT_DIR}" "${repo_dir}" \
        "update-mcpelauncher.sh"
    mkdir --parents "${bin_dir}" "${m_dir}" "${ui_dir}"

    printf 'EAPI=8\nEGIT_COMMIT="0000000000000000000000000000000000000000"\n' \
        > "${m_dir}/mcpelauncher-1.0.0.ebuild"
    printf 'EAPI=8\n# intentionally missing EGIT_COMMIT\n' \
        > "${ui_dir}/mcpelauncher-ui-qt-1.0.0.ebuild"

    install_mock_git "${bin_dir}" "${REAL_GIT}"

    MOCK_GIT_LS_REMOTE_OUT="${sha}\trefs/tags/v2.0.0-qt6\n" \
    NET_GIT_RETRIES=1 \
    NET_RETRY_DELAY=0 \
    PATH="${bin_dir}:${PATH}" \
        "${repo_dir}/.scripts/update-mcpelauncher.sh" "all" "v2.0.0-qt6" \
        >/dev/null 2>&1 || rc="${?}"

    if (( rc == 0 )); then
        fail "update-mcpelauncher.sh all mode should fail on ui-qt error"
    fi
    if [[ ! -f "${m_dir}/mcpelauncher-1.0.0.ebuild" ]]; then
        fail "all-mode failure removed mcpelauncher old ebuild"
    fi
    if [[ -e "${m_dir}/mcpelauncher-2.0.0.ebuild" ]]; then
        fail "all-mode failure left mcpelauncher updated"
    fi
    if [[ ! -f "${ui_dir}/mcpelauncher-ui-qt-1.0.0.ebuild" ]]; then
        fail "all-mode failure removed mcpelauncher-ui-qt old ebuild"
    fi
    if [[ -e "${ui_dir}/mcpelauncher-ui-qt-2.0.0.ebuild" ]]; then
        fail "all-mode failure created mcpelauncher-ui-qt new ebuild"
    fi
}

test_nightcap_missing_egit_commit_atomic() {
    local work="${TMP_DIR}/nightcap-fail"
    local repo_dir="${work}/repo"
    local bin_dir="${work}/bin"
    local ndir="${repo_dir}/games-util/nightcap"
    local sha="4444444444444444444444444444444444444444"
    local rc=0

    setup_mock_updater_repo "${SCRIPT_DIR}" "${repo_dir}" "update-nightcap.sh"
    mkdir --parents "${bin_dir}" "${ndir}"
    printf 'EAPI=8\n# missing EGIT_COMMIT\n' > "${ndir}/nightcap-1.0.0.ebuild"

    install_mock_git "${bin_dir}" "${REAL_GIT}"

    MOCK_GIT_LS_REMOTE_OUT="${sha}\trefs/tags/v2.0.0\n" \
    NET_GIT_RETRIES=1 \
    NET_RETRY_DELAY=0 \
    PATH="${bin_dir}:${PATH}" \
        "${repo_dir}/.scripts/update-nightcap.sh" "v2.0.0" \
        >/dev/null 2>&1 || rc="${?}"

    if (( rc == 0 )); then
        fail "update-nightcap.sh should fail when EGIT_COMMIT is missing"
    fi
    if [[ ! -f "${ndir}/nightcap-1.0.0.ebuild" ]]; then
        fail "update-nightcap.sh removed old ebuild on pin failure"
    fi
    if [[ -e "${ndir}/nightcap-2.0.0.ebuild" ]]; then
        fail "update-nightcap.sh left new ebuild in overlay on pin failure"
    fi
}

test_pr_branch_refs_heads_normalization() {
    local work="${TMP_DIR}/pr-refs-heads"
    local repo_dir="${work}/repo"
    local bin_dir="${work}/bin"
    local output

    init_test_repo_with_origin "${repo_dir}" "${work}/origin.git"
    setup_mock_updater_repo "${SCRIPT_DIR}" "${repo_dir}" "update-nightcap.sh"
    install_mock_gh_pr_list "${bin_dir}"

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

test_validation_tools_action_and_lint() {
    local py_bin
    local work="${TMP_DIR}/lint-action-check"
    local err_out

    if ! py_bin="$(find_yaml_python)"; then
        fail "python3 with PyYAML is required for action verification"
    fi

    "${py_bin}" - "${REPO_ROOT}" << 'EOF'
from pathlib import Path
import sys
import yaml

root = Path(sys.argv[1])
action_path = root / ".github/actions/install-validation-tools/action.yml"
lines = action_path.read_text(encoding="utf-8").splitlines()
for lineno, line in enumerate(lines, start=1):
    if len(line) > 80:
        sys.exit(f"{action_path}:{lineno} exceeds 80 columns ({len(line)})")

action = yaml.safe_load("\n".join(lines))
assert action["runs"]["using"] == "composite"
steps = action["runs"]["steps"]
assert len(steps) == 1
assert steps[0]["shell"] == "bash"
assert steps[0]["run"].strip() == "./.scripts/install-validation-tools.sh"
script_text = (
    root / ".scripts/install-validation-tools.sh"
).read_text(encoding="utf-8")
for token in (
    "Acquire::Retries=5",
    "Acquire::http::Timeout=30",
    "Acquire::https::Timeout=30",
    "DPkg::Lock::Timeout=60",
    "DEBIAN_FRONTEND=noninteractive",
    "python3-yaml",
    "shellcheck",
):
    assert token in script_text, f"missing {token}"

ci_path = root / ".github/workflows/ci.yml"
ci = yaml.safe_load(ci_path.read_text(encoding="utf-8"))
ci_steps = {s["name"]: s for s in ci["jobs"]["ci"]["steps"]}
assert ci_steps["Install Validation Tools"]["uses"] == (
    "./.github/actions/install-validation-tools"
)

for wf in sorted((root / ".github/workflows").glob("*.yml")):
    text = wf.read_text(encoding="utf-8")
    assert "apt-get" not in text, f"{wf} still contains apt-get"
EOF

    mkdir --parents "${work}/.github/actions/bad-action"
    cp --recursive "${REPO_ROOT}/.github/workflows" "${work}/.github/"
    cat << 'EOF' > "${work}/.github/actions/bad-action/action.yml"
name: Bad Action
runs:
  using: composite
  steps:
    - shell: bash
      run: sudo apt-get update
EOF
    if err_out="$(
        "${py_bin}" "${SCRIPT_DIR}/check-workflow-yaml.py" "${work}" 2>&1
    )"; then
        fail "check-workflow-yaml.py accepted action missing apt_tokens"
    fi
    assert_contains "${err_out}" "bad-action/action.yml apt-get step missing" \
        "check-workflow-yaml.py reports missing apt token in composite action"
}

test_updater_validation_error_hints() {
    local output
    local rc
    local script

    rc=0
    output="$("${SCRIPT_DIR}/update-mcpelauncher.sh" "bogus-target" 2>&1)" ||
        rc="${?}"
    assert_eq "1" "${rc}" "update-mcpelauncher.sh rejects invalid target"
    assert_contains "${output}" "Error: Invalid target bogus-target" \
        "invalid target error names rejected target"
    assert_contains "${output}" "mcpelauncher-ui-qt" \
        "invalid target error lists accepted targets"
    assert_contains "${output}" "Usage: update-mcpelauncher.sh [options]" \
        "invalid target error prints usage with [options]"

    for script in \
        update-amneziawg-modules.sh \
        update-nightcap.sh \
        update-windscribe.sh
    do
        rc=0
        output="$("${SCRIPT_DIR}/${script}" "badver" 2>&1)" || rc="${?}"
        assert_eq "1" "${rc}" "${script} rejects invalid version"
        assert_contains "${output}" "Error: Invalid version format:" \
            "${script} invalid version error prefix"
        assert_contains "${output}" "expected " \
            "${script} invalid version states expected format"
        assert_contains "${output}" "explicit tag or version" \
            "${script} invalid version suggests explicit argument"

        rc=0
        output="$("${SCRIPT_DIR}/${script}" "v" 2>&1)" || rc="${?}"
        assert_eq "1" "${rc}" "${script} rejects empty version"
        assert_contains "${output}" "Error: Could not determine version." \
            "${script} empty version error prefix"
        assert_contains "${output}" "explicit tag or version" \
            "${script} empty version suggests explicit argument"
    done

    rc=0
    output="$(
        "${SCRIPT_DIR}/update-mcpelauncher.sh" "mcpelauncher" "badver" 2>&1
    )" || rc="${?}"
    assert_eq "1" "${rc}" "update-mcpelauncher.sh rejects invalid version"
    assert_contains "${output}" \
        "Error: Invalid version format for mcpelauncher:" \
        "update-mcpelauncher.sh invalid version error prefix"
    assert_contains "${output}" "expected N.N or vN.N-qt6" \
        "update-mcpelauncher.sh invalid version states expected format"
    assert_contains "${output}" "explicit tag or version" \
        "update-mcpelauncher.sh invalid version suggests explicit argument"

    rc=0
    output="$(
        "${SCRIPT_DIR}/update-mcpelauncher.sh" "mcpelauncher" "v-qt6" 2>&1
    )" || rc="${?}"
    assert_eq "1" "${rc}" "update-mcpelauncher.sh rejects empty version"
    assert_contains "${output}" \
        "Error: Could not determine version for mcpelauncher." \
        "update-mcpelauncher.sh empty version error prefix"
    assert_contains "${output}" "explicit tag or version" \
        "update-mcpelauncher.sh empty version suggests explicit argument"
}

test_pr_branch_ls_tree_failure_and_trap_preservation() {
    local work="${TMP_DIR}/pr-branch-ls-tree-trap"
    local repo_dir="${work}/repo"
    local bin_dir="${work}/bin"
    local sub_tmp="${work}/tmp"
    local trap_marker="${work}/caller-trap.txt"
    local output=""
    local rc=0

    install_mock_gh_pr_list "${bin_dir}"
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

test_scripts_help_flag
test_windscribe_preserves_revision_ebuild
test_windscribe_download_failure_atomic
test_windscribe_happy_path
test_amneziawg_download_failure_atomic
test_amneziawg_happy_path
test_pr_branch_git_auth
test_pr_branch_list_and_match
test_pr_branch_fetch_auth_and_fail_open
test_pr_branch_fetch_retries_and_missing_ref
test_pr_branch_open_pr_states
test_pr_branch_find_open_pr
test_pr_branch_gh_retries_and_timeout
test_pr_branch_skip_download_updaters
test_pr_branch_orphaned_and_api_fail_download_updaters
test_pr_branch_newer_version_and_manual_run
test_pr_branch_skip_git_tag_updaters
test_reusable_package_update_workflow
test_updaters_select_latest_template
test_mcpelauncher_all_mode_rollback
test_nightcap_missing_egit_commit_atomic
test_pr_branch_refs_heads_normalization
test_validation_tools_action_and_lint
test_updater_validation_error_hints
test_pr_branch_ls_tree_failure_and_trap_preservation
echo "All updater tests passed."
