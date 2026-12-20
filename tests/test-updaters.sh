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

TMP_DIR="$(mktemp --directory)"
trap 'rm --force --recursive "${TMP_DIR}"' EXIT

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

    cat << EOF > "${work}/bin/git"
#!/usr/bin/env bash
set -euo pipefail
if [[ "\${1:-}" == "ls-remote" ]]; then
    printf 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\trefs/tags/v2.0.0-1\n'
    exit 0
fi
exec "${REAL_GIT}" "\${@}"
EOF
    chmod +x "${work}/bin/git"
}

test_scripts_help_flag() {
    local -a scripts=(
        "check-chrome-upstream.sh"
        "fetch-chrome-tree.sh"
        "github-pr.sh"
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

    setup_amneziawg_work "${work}"

    CURL_FIXTURES_DIR="${work}/fixtures" \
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
    mkdir --parents "${bin_dir}"
    init_test_repo "${repo_dir}"

    cat << EOF > "${bin_dir}/git"
#!/usr/bin/env bash
set -euo pipefail
printf 'lc=%s|prompt=%s|limit=%s|time=%s|count=%s|key=%s|val=%s\n' \
    "\${LC_ALL:-}" "\${GIT_TERMINAL_PROMPT:-}" \
    "\${GIT_HTTP_LOW_SPEED_LIMIT:-}" "\${GIT_HTTP_LOW_SPEED_TIME:-}" \
    "\${GIT_CONFIG_COUNT:-}" "\${GIT_CONFIG_KEY_0:-}" \
    "\${GIT_CONFIG_VALUE_0:-}" >> "\${GIT_AUTH_LOG}"
exec "${REAL_GIT}" "\${@}"
EOF
    chmod +x "${bin_dir}/git"

    # shellcheck source=.scripts/lib-pr-branch.sh
    source "${SCRIPT_DIR}/lib-pr-branch.sh"

    : > "${git_auth_log}"
    output="$(
        GH_TOKEN="${token}" \
        GIT_AUTH_LOG="${git_auth_log}" \
        PATH="${bin_dir}:${PATH}" \
            pr_branch_git -C "${repo_dir}" status --short 2>&1
    )"
    local expected_line="lc=C|prompt=0|limit=1000|time=30|count=1|"
    expected_line+="key=http.https://github.com/.extraheader|"
    expected_line+="val=AUTHORIZATION: basic ${expected_b64}"
    assert_eq "${expected_line}" "$(cat "${git_auth_log}")" \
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
    GIT_AUTH_LOG="${git_auth_log}" \
    PATH="${bin_dir}:${PATH}" \
        pr_branch_git -C "${repo_dir}" status --short >/dev/null
    expected_line="lc=C|prompt=0|limit=1000|time=30|count=1|"
    expected_line+="key=http.https://ghe.example.invalid/.extraheader|"
    expected_line+="val=AUTHORIZATION: basic ${expected_b64}"
    assert_eq "${expected_line}" "$(cat "${git_auth_log}")" \
        "pr_branch_git strips trailing slash from GITHUB_SERVER_URL"

    : > "${git_auth_log}"
    env --unset=GH_TOKEN \
        GIT_AUTH_LOG="${git_auth_log}" \
        PATH="${bin_dir}:${PATH}" \
        bash -c '
            source "'"${SCRIPT_DIR}"'/lib-pr-branch.sh"
            pr_branch_git -C "'"${repo_dir}"'" status --short >/dev/null
        '
    assert_eq "lc=C|prompt=0|limit=1000|time=30|count=|key=|val=" \
        "$(cat "${git_auth_log}")" \
        "pr_branch_git omits auth when GH_TOKEN is unset"
}

test_pr_branch_list_and_match() {
    local work="${TMP_DIR}/pr-branch-list"
    local repo_dir="${work}/repo"
    local chrome_dir="${repo_dir}/www-client/google-chrome"
    local output
    local expected_list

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
        pr_branch_list_ebuilds "${repo_dir}" "auto-update/google-chrome" \
            "www-client/google-chrome" "google-chrome"
    )"
    expected_list="$(printf '%s\n%s' \
        "google-chrome-131.0.0.1-r1.ebuild" \
        "google-chrome-131.0.0.2.ebuild")"
    assert_eq "${expected_list}" "${output}" "pr_branch_list_ebuilds sorted"

    if ! pr_branch_has_ebuild_version "${repo_dir}" \
        "auto-update/google-chrome" "www-client/google-chrome" \
        "google-chrome" "131.0.0.2"; then
        fail "pr_branch_has_ebuild_version should match exact version"
    fi
    if ! pr_branch_has_ebuild_version "${repo_dir}" \
        "origin/auto-update/google-chrome" "www-client/google-chrome" \
        "google-chrome" "131.0.0.1"; then
        fail "pr_branch_has_ebuild_version should match -r1 revision"
    fi
    if pr_branch_has_ebuild_version "${repo_dir}" \
        "auto-update/google-chrome" "www-client/google-chrome" \
        "google-chrome" "131.0.0.3"; then
        fail "pr_branch_has_ebuild_version should not match newer version"
    fi

    local rc=0
    local err_output
    err_output="$(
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
    init_test_repo_with_origin "${repo_dir}" "${work}/origin.git"
    mkdir --parents "${bin_dir}" "${repo_dir}/pkg"
    printf 'EAPI=8\n' > "${repo_dir}/pkg/pkg-1.0.ebuild"
    git -C "${repo_dir}" add --all
    git -C "${repo_dir}" commit --message="initial" --quiet
    git -C "${repo_dir}" push --quiet origin main
    push_pr_branch_ebuild "${repo_dir}" "auto-update/pkg" "pkg" \
        "pkg-1.0.ebuild" "pkg-2.0.ebuild"

    cat << EOF > "${bin_dir}/git"
#!/usr/bin/env bash
set -euo pipefail
for arg in "\${@}"; do
    if [[ "\${arg}" == "fetch" ]]; then
        printf 'fetch|prompt=%s|count=%s|key=%s|val=%s\n' \
            "\${GIT_TERMINAL_PROMPT:-}" "\${GIT_CONFIG_COUNT:-}" \
            "\${GIT_CONFIG_KEY_0:-}" "\${GIT_CONFIG_VALUE_0:-}" \
            >> "\${GIT_AUTH_LOG}"
        break
    fi
done
exec "${REAL_GIT}" "\${@}"
EOF
    chmod +x "${bin_dir}/git"

    # shellcheck source=.scripts/lib-pr-branch.sh
    source "${SCRIPT_DIR}/lib-pr-branch.sh"

    GH_TOKEN="${token}" \
    GIT_AUTH_LOG="${git_auth_log}" \
    PATH="${bin_dir}:${PATH}" \
        pr_branch_fetch "${repo_dir}" "auto-update/pkg"

    local expected_fetch="fetch|prompt=0|count=1|"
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
        NET_GIT_RETRIES=2 \
        NET_RETRY_DELAY=0 \
            pr_branch_fetch "${repo_dir}" "auto-update/pkg" 2>&1
    )" || rc="${?}"
    assert_eq "1" "${rc}" "fetch error fails open with rc 1"
    assert_contains "${err_output}" "Warning:" "fetch error logs warning"
}

test_pr_branch_fetch_retries_and_missing_ref() {
    local work="${TMP_DIR}/pr-branch-fetch-retry"
    local repo_dir="${work}/repo"
    local bin_dir="${work}/bin"
    local fetch_count="${work}/fetch-count"
    local rc=0

    init_test_repo_with_origin "${repo_dir}" "${work}/origin.git"
    mkdir --parents "${bin_dir}" "${repo_dir}/pkg"
    printf 'EAPI=8\n' > "${repo_dir}/pkg/pkg-1.0.ebuild"
    git -C "${repo_dir}" add --all
    git -C "${repo_dir}" commit --message="initial" --quiet
    git -C "${repo_dir}" push --quiet origin main
    push_pr_branch_ebuild "${repo_dir}" "auto-update/pkg" "pkg" \
        "pkg-1.0.ebuild" "pkg-2.0.ebuild"

    cat << EOF > "${bin_dir}/git"
#!/usr/bin/env bash
set -euo pipefail
for arg in "\${@}"; do
    if [[ "\${arg}" == "fetch" ]]; then
        count=0
        if [[ -f "${fetch_count}" ]]; then
            count="\$(cat "${fetch_count}")"
        fi
        count=\$(( count + 1 ))
        printf '%s\n' "\${count}" > "${fetch_count}"
        if [[ "\${MOCK_FETCH_MODE:-}" == "transient" && \${count} -eq 1 ]]; then
            printf 'fatal: simulated transport error\n' >&2
            exit 128
        fi
        break
    fi
done
exec "${REAL_GIT}" "\${@}"
EOF
    chmod +x "${bin_dir}/git"

    # shellcheck source=.scripts/lib-pr-branch.sh
    source "${SCRIPT_DIR}/lib-pr-branch.sh"

    rm --force "${fetch_count}"
    MOCK_FETCH_MODE="transient" \
    NET_GIT_RETRIES=3 \
    NET_RETRY_DELAY=0 \
    PATH="${bin_dir}:${PATH}" \
        pr_branch_fetch "${repo_dir}" "auto-update/pkg" 2>/dev/null
    assert_eq "2" "$(cat "${fetch_count}")" \
        "pr_branch_fetch retries transient failure and recovers"

    rm --force "${fetch_count}"
    rc=0
    NET_GIT_RETRIES=3 \
    NET_RETRY_DELAY=0 \
    PATH="${bin_dir}:${PATH}" \
        pr_branch_fetch "${repo_dir}" "auto-update/missing" \
        >/dev/null 2>&1 || rc="${?}"
    assert_eq "1" "${rc}" "pr_branch_fetch returns 1 for missing remote ref"
    assert_eq "1" "$(cat "${fetch_count}")" \
        "pr_branch_fetch exits immediately without retry on missing ref"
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

test_pr_branch_newer_version_and_manual_run() {
    local work="${TMP_DIR}/pr-skip-bypass"
    local curl_log="${work}/curl.log"
    local ws_dir="${work}/repo/net-vpn/windscribe-bin"

    setup_pr_skip_download_repo "${work}"

    : > "${curl_log}"
    CURL_FIXTURES_DIR="${work}/fixtures" \
    CURL_LOG="${curl_log}" \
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

    cat << EOF > "${bin_dir}/git"
#!/usr/bin/env bash
set -euo pipefail
if [[ "\${1:-}" == "ls-remote" ]]; then
    printf '%s\n' "\${*}" >> "\${LS_REMOTE_LOG}"
    exit 0
fi
exec "${REAL_GIT}" "\${@}"
EOF
    chmod +x "${bin_dir}/git"

    for pkg in mcpelauncher mcpelauncher-ui-qt; do
        : > "${ls_log}"
        output="$(
            LS_REMOTE_LOG="${ls_log}" \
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
        LS_REMOTE_LOG="${ls_log}" \
        PR_BRANCH="auto-update/nightcap" \
        PATH="${bin_dir}:${PATH}" \
            "${repo_dir}/.scripts/update-nightcap.sh" "v1.2.0"
    )"
    assert_contains "${output}" \
        "already up to date on origin/auto-update/nightcap" \
        "nightcap skips on PR branch match"
    assert_eq "" "$(cat "${ls_log}")" "nightcap skips resolve_tag_commit"
}

test_reusable_package_update_workflow() {
    local workflow="${REPO_ROOT}/.github/workflows/reusable-package-update.yml"
    local py_bin=""
    local candidate

    for candidate in python3 /usr/bin/python3; do
        if command -v "${candidate}" >/dev/null 2>&1 &&
            "${candidate}" -c 'import yaml' 2>/dev/null; then
            py_bin="${candidate}"
            break
        fi
    done
    if [[ -z "${py_bin}" ]]; then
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
jobs = data.get("jobs", {})
assert list(jobs.keys()) == ["update", "open-pr"]

update_job = jobs["update"]
assert update_job.get("permissions") == {"contents": "read"}
assert update_job.get("outputs", {}).get("has-changes") == (
    "${{ steps.check-changes.outputs.has-changes }}"
)
u_steps = {s["name"]: s for s in update_job["steps"]}
assert (
    u_steps["Checkout Repository"]["with"].get("persist-credentials") is False
)
assert u_steps["Run Update Script"]["env"].get("GH_TOKEN") == (
    "${{ secrets.GITHUB_TOKEN }}"
)
assert "GH_TOKEN" not in (u_steps["Validate Changes"].get("env") or {})
assert "./lint.sh" in u_steps["Validate Changes"]["run"]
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
assert (
    p_steps["Checkout Repository"]["with"].get("persist-credentials") is False
)
assert p_steps["Download Updated Package"]["with"]["path"].startswith(
    "${{ runner.temp }}/"
)
assert 'rm --force --recursive -- "${target}"' in (
    p_steps["Restore Updated Package"]["run"]
)
pr_step = p_steps["Open Pull Request"]
assert pr_step["env"].get("GH_TOKEN") == "${{ secrets.GITHUB_TOKEN }}"
assert "source ./.scripts/ebuild-common.sh" in pr_step["run"]
assert "select_latest_ebuild" in pr_step["run"]
assert "ebuilds[0]" not in pr_step["run"]
assert "extract_version" in pr_step["run"]
assert "./.scripts/github-pr.sh" in pr_step["run"]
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

    setup_mock_updater_repo "${SCRIPT_DIR}" "${git_repo}" \
        "update-mcpelauncher.sh" "update-nightcap.sh"
    mkdir --parents "${bin_dir}" \
        "${git_repo}/games-util/mcpelauncher" \
        "${git_repo}/games-util/nightcap"
    cat << EOF > "${bin_dir}/git"
#!/usr/bin/env bash
set -euo pipefail
if [[ "\${1:-}" == "ls-remote" ]]; then
    printf '%s\trefs/tags/v2.0.0-qt6\n' "${sha}"
    printf '%s\trefs/tags/v2.0.0\n' "${sha}"
    exit 0
fi
exec "${REAL_GIT}" "\${@}"
EOF
    chmod +x "${bin_dir}/git"

    local mdir="${git_repo}/games-util/mcpelauncher"
    printf 'EAPI=8\n# old-mcpe\nEGIT_COMMIT="0"\n' \
        > "${mdir}/mcpelauncher-1.9.0.ebuild"
    printf 'EAPI=8\n# new-mcpe\nEGIT_COMMIT="0"\n' \
        > "${mdir}/mcpelauncher-1.10.0.ebuild"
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
    NET_GIT_RETRIES=1 NET_RETRY_DELAY=0 PATH="${bin_dir}:${PATH}" \
        "${git_repo}/.scripts/update-nightcap.sh" "v2.0.0" >/dev/null
    assert_contains "$(cat "${ndir}/nightcap-2.0.0.ebuild")" \
        "# rel-nightcap" "nightcap copies 1.0.0 template over _rc1"
    if [[ -e "${ndir}/nightcap-1.0.0_rc1.ebuild" || \
        -e "${ndir}/nightcap-1.0.0.ebuild" ]]; then
        fail "nightcap did not clean up superseded ebuilds"
    fi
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
test_pr_branch_skip_download_updaters
test_pr_branch_newer_version_and_manual_run
test_pr_branch_skip_git_tag_updaters
test_reusable_package_update_workflow
test_updaters_select_latest_template
echo "All updater tests passed."
