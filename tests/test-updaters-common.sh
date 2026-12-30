#!/usr/bin/env bash
# Offline cross-updater contract tests for overlay package updater scripts.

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
        "update-laughing-octo-spork.sh"
        "update-mail-mcp.sh"
        "update-mcp-auth-proxy.sh"
        "update-mcpelauncher.sh"
        "update-nightcap.sh"
        "update-vaultwarden-web.sh"
        "update-vaultwarden.sh"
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

    local -a env_updaters=(
        "update-amneziawg-modules.sh"
        "update-laughing-octo-spork.sh"
        "update-mail-mcp.sh"
        "update-mcp-auth-proxy.sh"
        "update-mcpelauncher.sh"
        "update-nightcap.sh"
        "update-vaultwarden-web.sh"
        "update-vaultwarden.sh"
        "update-windscribe.sh"
    )
    for script in "${env_updaters[@]}"; do
        out="$("${SCRIPT_DIR}/${script}" --help)" ||
            fail "${script} --help exited non-zero"
        assert_contains "${out}" "Environment:" \
            "${script} --help includes Environment section"
        assert_contains "${out}" "PR_BRANCH" \
            "${script} --help documents PR_BRANCH"
        assert_contains "${out}" "GH_TOKEN" \
            "${script} --help documents GH_TOKEN"
        assert_contains "${out}" "GITHUB_REPOSITORY" \
            "${script} --help documents GITHUB_REPOSITORY"
        assert_contains "${out}" "GITHUB_SERVER_URL" \
            "${script} --help documents GITHUB_SERVER_URL"
    done

    out="$("${SCRIPT_DIR}/update-windscribe.sh" --help)"
    assert_contains "${out}" "Releases API" \
        "update-windscribe.sh --help notes GH_TOKEN Releases API auth"
    assert_contains "${out}" "NET_MAX_TIME" \
        "update-windscribe.sh --help documents NET_MAX_TIME"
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
    install_mock_gh "${work}/bin"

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

setup_git_tag_pr_branch_repo() {
    local work="${1}"
    local repo_dir="${work}/repo"
    local bin_dir="${work}/bin"
    local pkg
    local egit_init='EAPI=8\n'
    egit_init+='EGIT_COMMIT="0000000000000000000000000000000000000000"'
    local egit_pr='EAPI=8\n'
    egit_pr+='EGIT_COMMIT="1111111111111111111111111111111111111111"'

    init_test_repo_with_origin "${repo_dir}" "${work}/origin.git"
    setup_mock_updater_repo "${SCRIPT_DIR}" "${repo_dir}" \
        "update-mcpelauncher.sh" "update-nightcap.sh"
    mkdir --parents "${bin_dir}"
    install_mock_gh "${bin_dir}"
    install_mock_git "${bin_dir}" "${REAL_GIT}"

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
}

test_pr_branch_skip_git_tag_updaters_open_pr() {
    local work="${TMP_DIR}/pr-skip-git-tag-open"
    local repo_dir="${work}/repo"
    local bin_dir="${work}/bin"
    local ls_log="${work}/ls-remote.log"
    local ls_tags pkg output

    setup_git_tag_pr_branch_repo "${work}"
    ls_tags='2222222222222222222222222222222222222222\trefs/tags/v1.2.0-qt6\n'
    ls_tags+='2222222222222222222222222222222222222222\trefs/tags/v1.2.0\n'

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
}

test_pr_branch_orphaned_git_tag_updaters() {
    local work="${TMP_DIR}/pr-skip-git-tag-orphan"
    local repo_dir="${work}/repo"
    local bin_dir="${work}/bin"
    local ls_log="${work}/ls-remote.log"
    local ls_tags pkg

    setup_git_tag_pr_branch_repo "${work}"
    ls_tags='2222222222222222222222222222222222222222\trefs/tags/v1.2.0-qt6\n'
    ls_tags+='2222222222222222222222222222222222222222\trefs/tags/v1.2.0\n'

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
        update-laughing-octo-spork.sh \
        update-mail-mcp.sh \
        update-mcp-auth-proxy.sh \
        update-nightcap.sh \
        update-vaultwarden-web.sh \
        update-vaultwarden.sh \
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

test_updaters_source_tmp_dir_and_stubs() {
    # Generic source-safety invariants are enforced by lint.sh.
    local had_nullglob=0
    shopt -q nullglob && had_nullglob=1
    shopt -s nullglob
    local -a updaters=("${SCRIPT_DIR}"/update-*.sh)
    (( had_nullglob )) || shopt -u nullglob

    if (( ${#updaters[@]} == 0 )); then
        fail "no update-*.sh scripts found in ${SCRIPT_DIR}"
    fi

    local script=""
    local name=""
    local guard_out=""
    for script in "${updaters[@]}"; do
        name="$(basename "${script}")"
        guard_out="$(
            bash --noprofile --norc -c '
                source "${1}"
                printf "%s" "${UPDATER_TMP_DIR-}"
            ' _ "${script}"
        )"
        assert_eq "" "${guard_out}" \
            "sourcing ${name} leaves UPDATER_TMP_DIR empty"
    done

    guard_out="$(
        bash -c '
            set -euo pipefail
            source "'"${SCRIPT_DIR}"'/update-nightcap.sh"
            net_git_ls_remote() { printf "stub-ls-remote\n"; }
            source "'"${SCRIPT_DIR}"'/update-vaultwarden.sh"
            net_git_ls_remote
        '
    )"
    assert_eq "stub-ls-remote" "${guard_out}" \
        "sourcing another updater preserves post-source library stubs"
}

test_updater_extract_helpers_direct() {
    local work="${TMP_DIR}/direct-extract-helpers"
    local go_mod="${work}/go.mod"
    local rust_stage="${work}/rust-stage/vaultwarden-2.0.0"
    local rust_tar="${work}/vaultwarden-2.0.0.tar.gz"
    local out

    mkdir --parents "${work}" "${rust_stage}"

    cat << 'EOF' > "${go_mod}"
module example.com/mcp-auth-proxy

// go 1.19.0
go 1.26.2
toolchain go1.26.2
EOF
    out="$(
        # shellcheck source=.scripts/update-mcp-auth-proxy.sh
        source "${SCRIPT_DIR}/update-mcp-auth-proxy.sh"
        extract_go_min_ver "${go_mod}"
    )"
    assert_eq "1.26.2" "${out}" \
        "extract_go_min_ver parses go directive directly on sourced script"

    printf '[workspace.package]\nrust-version = "1.99.0"\n' \
        > "${rust_stage}/Cargo.toml"
    tar --create --directory="${work}/rust-stage" \
        --file="${rust_tar}" --gzip "vaultwarden-2.0.0"
    out="$(
        # shellcheck source=.scripts/update-vaultwarden.sh
        source "${SCRIPT_DIR}/update-vaultwarden.sh"
        extract_rust_min_ver "${rust_tar}" "2.0.0"
    )"
    assert_eq "1.99.0" "${out}" \
        "extract_rust_min_ver parses Cargo.toml directly on sourced script"

    out="$(
        # shellcheck source=.scripts/update-vaultwarden.sh
        source "${SCRIPT_DIR}/update-vaultwarden.sh"
        net_git_ls_remote() {
            local repo="${*: -1}"
            if [[ "${repo}" == *"upstream"* ]]; then
                printf '111\trefs/tags/1.9.0\n'
                printf '222\trefs/tags/1.10.0\n'
                printf '333\trefs/tags/1.11.0\n'
            else
                printf '111\trefs/tags/1.9.0\n'
                printf '222\trefs/tags/1.10.0\n'
            fi
        }
        latest_common_tag "https://example.invalid/upstream" \
            "https://example.invalid/crates"
    )"
    assert_eq "1.10.0" "${out}" \
        "latest_common_tag intersects tags directly on sourced script"
}

test_updater_stage_and_path_helpers_direct() {
    local work="${TMP_DIR}/direct-stage-helpers"
    local mcpe_repo="${work}/mcpe-repo"
    local mcpe_sha="1234567890abcdef1234567890abcdef12345678"
    local out
    local rc=0

    mkdir --parents "${mcpe_repo}/games-util/mcpelauncher"
    printf 'EAPI=8\nEGIT_COMMIT="0000000000000000000000000000000000000000"\n' \
        > "${mcpe_repo}/games-util/mcpelauncher/mcpelauncher-1.0.0.ebuild"

    out="$(
        # shellcheck source=.scripts/update-mail-mcp.sh
        source "${SCRIPT_DIR}/update-mail-mcp.sh"
        fetch_crate_dist "../escape" "1.0.0" "deadbeef" \
            "${work}" "${work}/out.dist" 2>&1
    )" || rc="${?}"
    assert_eq "1" "${rc}" "fetch_crate_dist rejects path traversal"
    assert_contains "${out}" "crate path escapes work dir" \
        "fetch_crate_dist reports path escape error"

    rc=0
    out="$(
        # shellcheck source=.scripts/update-mcpelauncher.sh
        source "${SCRIPT_DIR}/update-mcpelauncher.sh"
        stage_pkg "mcpelauncher" "https://example.invalid/repo" "badver" 2>&1
    )" || rc="${?}"
    assert_eq "1" "${rc}" \
        "stage_pkg returns 1 on invalid version when sourced"
    assert_contains "${out}" \
        "Error: Invalid version format for mcpelauncher: badver" \
        "stage_pkg delegates validation to validate_updater_version"

    rc=0
    out="$(
        # shellcheck source=.scripts/update-mcpelauncher.sh
        source "${SCRIPT_DIR}/update-mcpelauncher.sh"
        stage_pkg "mcpelauncher" "https://example.invalid/repo" \
            "v1.1.0-qt6" "" "${mcpe_repo}" 2>&1
    )" || rc="${?}"
    assert_eq "1" "${rc}" \
        "stage_pkg fails when stage_root and UPDATER_TMP_DIR are empty"
    assert_contains "${out}" "Error: Staging directory is not set." \
        "stage_pkg reports unset staging directory"

    out="$(
        # shellcheck source=.scripts/update-mcpelauncher.sh
        source "${SCRIPT_DIR}/update-mcpelauncher.sh"
        resolve_tag_commit() { printf '%s\n' "${mcpe_sha}"; }
        create_updater_tmp_dir
        stage_pkg "mcpelauncher" "https://example.invalid/repo" \
            "v1.1.0-qt6" "" "${mcpe_repo}" >/dev/null
        test -f "${UPDATER_TMP_DIR}/mcpelauncher/mcpelauncher-1.1.0.ebuild"
        printf '%s\n' "${UPDATER_TMP_DIR}"
    )"
    if [[ -z "${out}" || -e "${out}" ]]; then
        fail "stage_pkg fallback UPDATER_TMP_DIR should be created and cleaned"
    fi
}

test_scripts_help_flag
test_updaters_source_tmp_dir_and_stubs
test_updater_extract_helpers_direct
test_updater_stage_and_path_helpers_direct
test_pr_branch_skip_download_updaters
test_pr_branch_orphaned_and_api_fail_download_updaters
test_pr_branch_newer_version_and_manual_run
test_pr_branch_skip_git_tag_updaters_open_pr
test_pr_branch_orphaned_git_tag_updaters
test_updaters_select_latest_template
test_updater_validation_error_hints
echo "All common updater tests passed."
