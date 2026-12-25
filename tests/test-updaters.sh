#!/usr/bin/env bash
# Offline unit tests for overlay package updater scripts.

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

setup_vaultwarden_work() {
    local work="${1}"
    local repo_dir="${work}/repo"
    local pkg_dir="${repo_dir}/app-admin/vaultwarden"
    local fixtures_dir="${work}/fixtures"
    local src_stage="${work}/src-stage/vaultwarden-2.0.0"

    setup_mock_updater_repo "${SCRIPT_DIR}" "${repo_dir}" \
        "update-vaultwarden.sh"
    mkdir --parents "${pkg_dir}" "${fixtures_dir}" "${src_stage}"
    install_mock_curl "${work}/bin"

    printf 'EAPI=8\nRUST_MIN_VER="1.90.0"\n' \
        > "${pkg_dir}/vaultwarden-1.0.0.ebuild"
    printf 'DIST vaultwarden-1.0.0.tar.gz 10 BLAKE2B aa SHA512 bb\n' \
        > "${pkg_dir}/Manifest"

    printf '[workspace.package]\nrust-version = "1.99.0"\n' \
        > "${src_stage}/Cargo.toml"
    printf '[[package]]\nname = "vaultwarden"\nversion = "2.0.0"\n' \
        > "${src_stage}/Cargo.lock"
    tar --create --directory="${work}/src-stage" \
        --file="${fixtures_dir}/2.0.0.tar.gz" --gzip "vaultwarden-2.0.0"
    printf 'vaultwarden-crates-payload\n' \
        > "${fixtures_dir}/vaultwarden-2.0.0-crates.tar.xz"
    install_mock_git "${work}/bin" "${REAL_GIT}"
}

setup_vaultwarden_web_work() {
    local work="${1}"
    local repo_dir="${work}/repo"
    local pkg_dir="${repo_dir}/www-apps/vaultwarden-web"
    local fixtures_dir="${work}/fixtures"

    setup_mock_updater_repo "${SCRIPT_DIR}" "${repo_dir}" \
        "update-vaultwarden-web.sh"
    mkdir --parents "${pkg_dir}" "${fixtures_dir}"
    install_mock_curl "${work}/bin"
    install_mock_git "${work}/bin" "${REAL_GIT}"

    printf 'EAPI=8\n# vaultwarden-web template\n' \
        > "${pkg_dir}/vaultwarden-web-2026.10.1.ebuild"
    printf 'DIST vaultwarden-web-2026.10.1.tar.gz 10 BLAKE2B aa SHA512 bb\n' \
        > "${pkg_dir}/Manifest"
    printf 'bw-web-tarball-payload\n' \
        > "${fixtures_dir}/bw_web_v2026.11.5.tar.gz"
}

setup_mail_mcp_work() {
    local work="${1}"
    local repo_dir="${work}/repo"
    local pkg_dir="${repo_dir}/net-mail/mail-mcp"
    local fixtures_dir="${work}/fixtures"
    local src_stage="${work}/src-stage/mail-mcp-0.7.5"
    local new_sha reused_sha

    setup_mock_updater_repo "${SCRIPT_DIR}" "${repo_dir}" \
        "update-mail-mcp.sh"
    mkdir --parents "${pkg_dir}" "${fixtures_dir}" "${src_stage}"
    install_mock_curl "${work}/bin"
    install_mock_git "${work}/bin" "${REAL_GIT}"

    printf 'new-crate-payload\n' > "${fixtures_dir}/new-crate-2.0.0.crate"
    new_sha="$(
        sha256sum "${fixtures_dir}/new-crate-2.0.0.crate" | awk '{print $1}'
    )"
    reused_sha="aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
    reused_sha+="aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"

    cat > "${pkg_dir}/mail-mcp-0.6.2.ebuild" << 'EOF'
EAPI=8
RUST_MIN_VER="1.85.0"
CRATES="
	reused-crate@1.0.0
"
inherit cargo
EOF
    printf 'DIST reused-crate-1.0.0.crate 42 BLAKE2B aa SHA512 bb\n' \
        > "${pkg_dir}/Manifest"
    printf '[package]\nname = "mail-mcp"\nrust-version = "1.89"\n' \
        > "${src_stage}/Cargo.toml"
    cat > "${src_stage}/Cargo.lock" << EOF
[[package]]
name = "mail-mcp"
version = "0.7.5"

[[package]]
name = "new-crate"
version = "2.0.0"
source = "registry+https://github.com/rust-lang/crates.io-index"
checksum = "${new_sha}"

[[package]]
name = "reused-crate"
version = "1.0.0"
source = "registry+https://github.com/rust-lang/crates.io-index"
checksum = "${reused_sha}"
EOF
    tar --create --directory="${work}/src-stage" \
        --file="${fixtures_dir}/v0.7.5.tar.gz" --gzip "mail-mcp-0.7.5"
}

setup_mcp_auth_proxy_work() {
    local work="${1}"
    local repo_dir="${work}/repo"
    local pkg_dir="${repo_dir}/net-proxy/mcp-auth-proxy"
    local fixtures_dir="${work}/fixtures"
    local src_stage="${work}/src-stage/mcp-auth-proxy-2.11.5"

    setup_mock_updater_repo "${SCRIPT_DIR}" "${repo_dir}" \
        "update-mcp-auth-proxy.sh"
    mkdir --parents "${pkg_dir}" "${fixtures_dir}" "${src_stage}"
    install_mock_curl "${work}/bin"
    install_mock_git "${work}/bin" "${REAL_GIT}"

    cat << 'EOF' > "${work}/bin/go"
#!/usr/bin/env bash
set -euo pipefail
if [[ "${GOTOOLCHAIN:-}" != "local" ]]; then
    printf 'expected GOTOOLCHAIN=local, got %q\n' "${GOTOOLCHAIN:-}" >&2
    exit 1
fi
mkdir --parents "${GOMODCACHE}/cache/download"
printf 'module mock\n' > "${GOMODCACHE}/cache/download/mock.mod"
EOF
    chmod +x "${work}/bin/go"

    cat > "${pkg_dir}/mcp-auth-proxy-2.10.0.ebuild" << 'EOF'
EAPI=8
inherit go-module
BDEPEND=">=dev-lang/go-1.25.0"
EOF
    printf 'DIST mcp-auth-proxy-2.10.0.tar.gz 10 BLAKE2B aa SHA512 bb\n' \
        > "${pkg_dir}/Manifest"
    printf 'module example.com/mcp-auth-proxy\n\ngo 1.26.2\n' \
        > "${src_stage}/go.mod"
    tar --create --directory="${work}/src-stage" \
        --file="${fixtures_dir}/v2.11.5.tar.gz" --gzip \
        "mcp-auth-proxy-2.11.5"
}

test_scripts_help_flag() {
    local -a scripts=(
        "check-chrome-upstream.sh"
        "fetch-chrome-tree.sh"
        "github-pr.sh"
        "sync-chrome.sh"
        "update-amneziawg-modules.sh"
        "update-chrome.sh"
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
    install_mock_gh "${bin_dir}"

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

test_vaultwarden_happy_path_and_intersection() {
    local work="${TMP_DIR}/vw-ok"
    local pkg_dir="${work}/repo/app-admin/vaultwarden"
    local bin_dir="${work}/bin"
    local manifest_content
    local ebuild_content
    local rc=0

    setup_vaultwarden_work "${work}"
    cat << 'EOF' > "${bin_dir}/git"
#!/usr/bin/env bash
set -euo pipefail
if [[ "${1:-}" == "ls-remote" ]]; then
    repo_url="${*: -1}"
    if [[ "${repo_url}" == *"dani-garcia/vaultwarden"* ]]; then
        printf '1111111111111111111111111111111111111111\trefs/tags/1.0.0\n'
        printf '2222222222222222222222222222222222222222\trefs/tags/2.0.0\n'
        printf '3333333333333333333333333333333333333333\trefs/tags/2.1.0\n'
    elif [[ "${repo_url}" == *"gentoo-crate-dist/vaultwarden"* ]]; then
        printf '1111111111111111111111111111111111111111\trefs/tags/1.0.0\n'
        printf '2222222222222222222222222222222222222222\trefs/tags/2.0.0\n'
    fi
    exit 0
fi
exit 0
EOF
    chmod +x "${bin_dir}/git"

    CURL_FIXTURES_DIR="${work}/fixtures" \
    NET_CURL_RETRIES=0 \
    NET_GIT_RETRIES=0 \
    NET_RETRY_DELAY=0 \
    PATH="${bin_dir}:${PATH}" \
        "${work}/repo/.scripts/update-vaultwarden.sh" >/dev/null || rc="${?}"

    assert_eq "0" "${rc}" "update-vaultwarden.sh intersects tags and updates"
    if [[ -e "${pkg_dir}/vaultwarden-1.0.0.ebuild" ]]; then
        fail "update-vaultwarden.sh did not remove old ebuild"
    fi
    if [[ ! -f "${pkg_dir}/vaultwarden-2.0.0.ebuild" ]]; then
        fail "update-vaultwarden.sh did not create 2.0.0 ebuild"
    fi
    ebuild_content="$(cat "${pkg_dir}/vaultwarden-2.0.0.ebuild")"
    assert_contains "${ebuild_content}" 'RUST_MIN_VER="1.99.0"' \
        "update-vaultwarden.sh updates RUST_MIN_VER from Cargo.toml"
    manifest_content="$(cat "${pkg_dir}/Manifest")"
    assert_contains "${manifest_content}" \
        "DIST vaultwarden-2.0.0-deps.tar.xz " \
        "Manifest includes deps tarball entry"
    assert_contains "${manifest_content}" \
        "DIST vaultwarden-2.0.0.tar.gz " \
        "Manifest includes source tarball entry"
    assert_eq \
        "$(printf '%s\n' "${manifest_content}" | LC_ALL=C sort)" \
        "${manifest_content}" \
        "Manifest entries are LC_ALL=C sorted"
}

test_vaultwarden_download_failure_atomic() {
    local work="${TMP_DIR}/vw-fail"
    local pkg_dir="${work}/repo/app-admin/vaultwarden"
    local rc=0

    setup_vaultwarden_work "${work}"
    cp "${pkg_dir}/Manifest" "${work}/Manifest.orig"

    CURL_FAIL_ON="vaultwarden-2.0.0-crates.tar.xz" \
    CURL_FIXTURES_DIR="${work}/fixtures" \
    NET_CURL_RETRIES=0 \
    NET_RETRY_DELAY=0 \
    PATH="${work}/bin:${PATH}" \
        "${work}/repo/.scripts/update-vaultwarden.sh" "2.0.0" \
        >/dev/null 2>&1 || rc="${?}"

    if (( rc == 0 )); then
        fail "update-vaultwarden.sh should fail when crates download fails"
    fi
    if [[ ! -f "${pkg_dir}/vaultwarden-1.0.0.ebuild" ]]; then
        fail "update-vaultwarden.sh removed old ebuild on failure"
    fi
    if [[ -e "${pkg_dir}/vaultwarden-2.0.0.ebuild" ]]; then
        fail "update-vaultwarden.sh created new ebuild on failure"
    fi
    if ! cmp --quiet "${work}/Manifest.orig" "${pkg_dir}/Manifest"; then
        fail "update-vaultwarden.sh modified Manifest on failure"
    fi
}

test_vaultwarden_pr_branch_and_local_skip() {
    local work="${TMP_DIR}/vw-skip"
    local repo_dir="${work}/repo"
    local pkg_dir="${repo_dir}/app-admin/vaultwarden"
    local out

    init_test_repo_with_origin "${repo_dir}" "${work}/origin.git"
    setup_mock_updater_repo "${SCRIPT_DIR}" "${repo_dir}" \
        "update-vaultwarden.sh"
    mkdir --parents "${pkg_dir}" "${work}/bin"
    printf 'EAPI=8\nRUST_MIN_VER="1.90.0"\n' \
        > "${pkg_dir}/vaultwarden-1.0.0.ebuild"
    printf 'DIST vaultwarden-1.0.0.tar.gz 10 BLAKE2B aa SHA512 bb\n' \
        > "${pkg_dir}/Manifest"
    git -C "${repo_dir}" add --all
    git -C "${repo_dir}" commit --message="initial" --quiet
    git -C "${repo_dir}" push --quiet origin main

    out="$(
        "${repo_dir}/.scripts/update-vaultwarden.sh" "1.0.0"
    )"
    assert_contains "${out}" "already up to date (1.0.0)" \
        "update-vaultwarden.sh skips matching local version"

    push_pr_branch_ebuild "${repo_dir}" "auto-update/vaultwarden" \
        "app-admin/vaultwarden" "vaultwarden-1.0.0.ebuild" \
        "vaultwarden-2.0.0.ebuild"
    install_mock_gh "${work}/bin"
    out="$(
        GITHUB_REPOSITORY="owner/repo" \
        MOCK_GH_PR_OUT="44" \
        PATH="${work}/bin:${PATH}" \
        PR_BRANCH="auto-update/vaultwarden" \
            "${repo_dir}/.scripts/update-vaultwarden.sh" "2.0.0"
    )"
    assert_contains "${out}" \
        "already up to date on origin/auto-update/vaultwarden (2.0.0)" \
        "update-vaultwarden.sh skips version on open PR branch"
    if [[ ! -f "${pkg_dir}/vaultwarden-1.0.0.ebuild" ]]; then
        fail "update-vaultwarden.sh modified overlay on PR branch skip"
    fi
}

assert_vaultwarden_update_fails_atomic() {
    local work="${1}"
    local label="${2}"
    local expected_err="${3}"
    local pkg_dir="${work}/repo/app-admin/vaultwarden"
    local output
    local rc=0

    cp "${pkg_dir}/Manifest" "${work}/Manifest.orig"
    output="$(
        CURL_FIXTURES_DIR="${work}/fixtures" \
        NET_CURL_RETRIES=0 \
        NET_RETRY_DELAY=0 \
        PATH="${work}/bin:${PATH}" \
            "${work}/repo/.scripts/update-vaultwarden.sh" "2.0.0" 2>&1
    )" || rc="${?}"

    if (( rc == 0 )); then
        fail "${label}: expected non-zero exit"
    fi
    if [[ ! -f "${pkg_dir}/vaultwarden-1.0.0.ebuild" ]]; then
        fail "${label}: removed old ebuild on failure"
    fi
    if [[ -e "${pkg_dir}/vaultwarden-2.0.0.ebuild" ]]; then
        fail "${label}: created new ebuild on failure"
    fi
    if ! cmp --quiet "${work}/Manifest.orig" "${pkg_dir}/Manifest"; then
        fail "${label}: modified Manifest on failure"
    fi
    assert_contains "${output}" "${expected_err}" \
        "${label}: prints expected error to stderr"
}

test_vaultwarden_single_quoted_rust_version() {
    local work="${TMP_DIR}/vw-single-quote"
    local pkg_dir="${work}/repo/app-admin/vaultwarden"
    local src_stage="${work}/src-stage/vaultwarden-2.0.0"
    local ebuild_content
    local rc=0

    setup_vaultwarden_work "${work}"
    printf "[workspace.package]\n  rust-version = '1.99.1'  # MSRV\n" \
        > "${src_stage}/Cargo.toml"
    tar --create --directory="${work}/src-stage" \
        --file="${work}/fixtures/2.0.0.tar.gz" --gzip "vaultwarden-2.0.0"

    CURL_FIXTURES_DIR="${work}/fixtures" \
    NET_CURL_RETRIES=0 \
    NET_RETRY_DELAY=0 \
    PATH="${work}/bin:${PATH}" \
        "${work}/repo/.scripts/update-vaultwarden.sh" "2.0.0" >/dev/null ||
        rc="${?}"

    assert_eq "0" "${rc}" "single-quoted rust-version updates successfully"
    ebuild_content="$(cat "${pkg_dir}/vaultwarden-2.0.0.ebuild")"
    assert_contains "${ebuild_content}" 'RUST_MIN_VER="1.99.1"' \
        "single-quoted rust-version sets RUST_MIN_VER"
}

test_vaultwarden_rust_version_and_template_failures_atomic() {
    local work src_stage
    local extract_err="Error: Failed to extract rust-version"
    extract_err+=" from vaultwarden-2.0.0.tar.gz."
    local invalid_err="Error: Invalid or missing rust-version"
    invalid_err+=" in vaultwarden-2.0.0.tar.gz:"
    local template_err="Error: Failed to update RUST_MIN_VER"
    template_err+=" in vaultwarden-2.0.0.ebuild."

    work="${TMP_DIR}/vw-corrupt-tar"
    setup_vaultwarden_work "${work}"
    printf 'not a valid gzip archive\n' > "${work}/fixtures/2.0.0.tar.gz"
    assert_vaultwarden_update_fails_atomic "${work}" "corrupt tarball" \
        "${extract_err}"

    work="${TMP_DIR}/vw-missing-cargo"
    setup_vaultwarden_work "${work}"
    src_stage="${work}/src-stage/vaultwarden-2.0.0"
    rm --force "${src_stage}/Cargo.toml"
    printf 'readme\n' > "${src_stage}/README.md"
    tar --create --directory="${work}/src-stage" \
        --file="${work}/fixtures/2.0.0.tar.gz" --gzip "vaultwarden-2.0.0"
    assert_vaultwarden_update_fails_atomic "${work}" "missing Cargo.toml" \
        "${extract_err}"

    work="${TMP_DIR}/vw-missing-cargo-rust-ver"
    setup_vaultwarden_work "${work}"
    src_stage="${work}/src-stage/vaultwarden-2.0.0"
    printf '[workspace.package]\nname = "vaultwarden"\n' \
        > "${src_stage}/Cargo.toml"
    tar --create --directory="${work}/src-stage" \
        --file="${work}/fixtures/2.0.0.tar.gz" --gzip "vaultwarden-2.0.0"
    assert_vaultwarden_update_fails_atomic "${work}" "missing rust-version" \
        "${invalid_err} ''"

    work="${TMP_DIR}/vw-bad-rust-ver"
    setup_vaultwarden_work "${work}"
    src_stage="${work}/src-stage/vaultwarden-2.0.0"
    printf '[workspace.package]\nrust-version = "nightly"\n' \
        > "${src_stage}/Cargo.toml"
    tar --create --directory="${work}/src-stage" \
        --file="${work}/fixtures/2.0.0.tar.gz" --gzip "vaultwarden-2.0.0"
    assert_vaultwarden_update_fails_atomic "${work}" "malformed rust-version" \
        "${invalid_err} nightly"

    work="${TMP_DIR}/vw-missing-rust-min-var"
    setup_vaultwarden_work "${work}"
    printf 'EAPI=8\n# missing RUST_MIN_VER\n' \
        > "${work}/repo/app-admin/vaultwarden/vaultwarden-1.0.0.ebuild"
    assert_vaultwarden_update_fails_atomic "${work}" \
        "template missing RUST_MIN_VER" "${template_err}"
}

test_vaultwarden_empty_tag_intersection() {
    local work="${TMP_DIR}/vw-empty-intersect"
    local pkg_dir="${work}/repo/app-admin/vaultwarden"
    local bin_dir="${work}/bin"
    local output
    local rc=0

    setup_vaultwarden_work "${work}"
    cp "${pkg_dir}/Manifest" "${work}/Manifest.orig"
    cat << 'EOF' > "${bin_dir}/git"
#!/usr/bin/env bash
set -euo pipefail
if [[ "${1:-}" == "ls-remote" ]]; then
    repo_url="${*: -1}"
    if [[ "${repo_url}" == *"dani-garcia/vaultwarden"* ]]; then
        printf '1111111111111111111111111111111111111111\trefs/tags/2.0.0\n'
    elif [[ "${repo_url}" == *"gentoo-crate-dist/vaultwarden"* ]]; then
        printf '2222222222222222222222222222222222222222\trefs/tags/1.5.0\n'
    fi
    exit 0
fi
exit 0
EOF
    chmod +x "${bin_dir}/git"

    output="$(
        CURL_FIXTURES_DIR="${work}/fixtures" \
        NET_CURL_RETRIES=0 \
        NET_GIT_RETRIES=0 \
        NET_RETRY_DELAY=0 \
        PATH="${bin_dir}:${PATH}" \
            "${work}/repo/.scripts/update-vaultwarden.sh" 2>&1
    )" || rc="${?}"

    assert_eq "1" "${rc}" "empty tag intersection exits 1"
    assert_contains "${output}" "Error: Could not determine version." \
        "empty tag intersection reports version determination error"
    if [[ ! -f "${pkg_dir}/vaultwarden-1.0.0.ebuild" ]]; then
        fail "empty tag intersection removed existing ebuild"
    fi
    if ! cmp --quiet "${work}/Manifest.orig" "${pkg_dir}/Manifest"; then
        fail "empty tag intersection modified Manifest"
    fi
}

write_vaultwarden_git_crates_template() {
    local ebuild="${1}"
    local old_a="aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
    local old_b="bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
    local gh="https://github.com"
    local m_dir="mimalloc-%commit%/contrib/rust"
    local o_dir="openidconnect-rs-%commit%"

    cat > "${ebuild}" << EOF
EAPI=8
RUST_MIN_VER="1.90.0"

declare -A GIT_CRATES=(
	[mimalloc]="${gh}/microsoft/mimalloc;${old_a};${m_dir}"
	[mimalloc-sys]="${gh}/microsoft/mimalloc;${old_a};${m_dir}/sys"
	[openidconnect]="${gh}/ramosbugs/openidconnect-rs;${old_b};${o_dir}"
)

inherit cargo
EOF
}

test_vaultwarden_git_crates_update_and_dedup() {
    local work="${TMP_DIR}/vw-git-crates-ok"
    local pkg_dir="${work}/repo/app-admin/vaultwarden"
    local src_stage="${work}/src-stage/vaultwarden-2.0.0"
    local new_a="1111111111111111111111111111111111111111"
    local new_b="2222222222222222222222222222222222222222"
    local gh="https://github.com"
    local m_dir="mimalloc-%commit%/contrib/rust"
    local o_dir="openidconnect-rs-%commit%"
    local ebuild_content manifest_content curl_log_content
    local mimalloc_fetches expected_line
    local rc=0

    setup_vaultwarden_work "${work}"
    write_vaultwarden_git_crates_template \
        "${pkg_dir}/vaultwarden-1.0.0.ebuild"
    cat > "${src_stage}/Cargo.lock" << EOF
[[package]]
name = "mimalloc"
version = "0.1.48"
source = "git+${gh}/microsoft/mimalloc?rev=${new_a}#${new_a}"

[[package]]
name = "mimalloc-sys"
version = "0.1.48"
source = "git+${gh}/microsoft/mimalloc.git?branch=main#${new_a}"

[[package]]
name = "openidconnect"
version = "4.0.0"
source = "git+${gh}/ramosbugs/openidconnect-rs#${new_b}"

[[package]]
name = "serde"
version = "1.0.0"
source = "registry+https://github.com/rust-lang/crates.io-index"
EOF
    tar --create --directory="${work}/src-stage" \
        --file="${work}/fixtures/2.0.0.tar.gz" --gzip "vaultwarden-2.0.0"
    printf 'mimalloc-archive-payload\n' \
        > "${work}/fixtures/${new_a}.tar.gz"
    printf 'openidconnect-archive-payload\n' \
        > "${work}/fixtures/${new_b}.tar.gz"

    CURL_FIXTURES_DIR="${work}/fixtures" \
    CURL_LOG="${work}/curl.log" \
    NET_CURL_RETRIES=0 \
    NET_RETRY_DELAY=0 \
    PATH="${work}/bin:${PATH}" \
        "${work}/repo/.scripts/update-vaultwarden.sh" "2.0.0" >/dev/null ||
        rc="${?}"

    assert_eq "0" "${rc}" "GIT_CRATES update succeeds"
    ebuild_content="$(cat "${pkg_dir}/vaultwarden-2.0.0.ebuild")"
    expected_line="[mimalloc]=\"${gh}/microsoft/mimalloc;${new_a};${m_dir}\""
    assert_contains "${ebuild_content}" "${expected_line}" \
        "mimalloc commit pin updated and basedir preserved"
    expected_line="[mimalloc-sys]=\"${gh}/microsoft/mimalloc;${new_a}"
    expected_line+=";${m_dir}/sys\""
    assert_contains "${ebuild_content}" "${expected_line}" \
        "mimalloc-sys commit pin updated and basedir preserved"
    expected_line="[openidconnect]=\"${gh}/ramosbugs/openidconnect-rs"
    expected_line+=";${new_b};${o_dir}\""
    assert_contains "${ebuild_content}" "${expected_line}" \
        "openidconnect commit pin updated and basedir preserved"

    curl_log_content="$(cat "${work}/curl.log")"
    mimalloc_fetches="$(
        grep --count --fixed-strings \
            "${gh}/microsoft/mimalloc/archive/${new_a}.tar.gz" \
            <<< "${curl_log_content}"
    )"
    assert_eq "1" "${mimalloc_fetches}" \
        "shared microsoft/mimalloc repo archive is downloaded once"

    manifest_content="$(cat "${pkg_dir}/Manifest")"
    assert_eq "4" \
        "$(wc --lines < "${pkg_dir}/Manifest" | tr --delete ' ')" \
        "Manifest contains 4 DIST entries"
    assert_contains "${manifest_content}" \
        "DIST mimalloc-${new_a}.gh.tar.gz " \
        "Manifest includes deduplicated mimalloc distfile"
    assert_contains "${manifest_content}" \
        "DIST openidconnect-rs-${new_b}.gh.tar.gz " \
        "Manifest includes openidconnect-rs distfile"
    assert_eq \
        "$(printf '%s\n' "${manifest_content}" | LC_ALL=C sort)" \
        "${manifest_content}" \
        "Manifest with git crates is LC_ALL=C sorted"
    python3 "${SCRIPT_DIR}/check-manifests.py" "${work}/repo" >/dev/null
}

test_vaultwarden_git_crates_dropped() {
    local work src_stage pkg_dir ebuild_content manifest_content
    local new_a="3333333333333333333333333333333333333333"
    local gh="https://github.com"
    local rc=0

    work="${TMP_DIR}/vw-git-crates-partial-drop"
    pkg_dir="${work}/repo/app-admin/vaultwarden"
    src_stage="${work}/src-stage/vaultwarden-2.0.0"
    setup_vaultwarden_work "${work}"
    write_vaultwarden_git_crates_template \
        "${pkg_dir}/vaultwarden-1.0.0.ebuild"
    cat > "${src_stage}/Cargo.lock" << EOF
[[package]]
name = "mimalloc"
version = "0.1.48"
source = "git+${gh}/microsoft/mimalloc#${new_a}"

[[package]]
name = "mimalloc-sys"
version = "0.1.48"
source = "git+${gh}/microsoft/mimalloc#${new_a}"

[[package]]
name = "openidconnect"
version = "4.0.1"
source = "registry+https://github.com/rust-lang/crates.io-index"
EOF
    tar --create --directory="${work}/src-stage" \
        --file="${work}/fixtures/2.0.0.tar.gz" --gzip "vaultwarden-2.0.0"
    printf 'mimalloc-payload\n' > "${work}/fixtures/${new_a}.tar.gz"

    CURL_FIXTURES_DIR="${work}/fixtures" \
    NET_CURL_RETRIES=0 \
    NET_RETRY_DELAY=0 \
    PATH="${work}/bin:${PATH}" \
        "${work}/repo/.scripts/update-vaultwarden.sh" "2.0.0" >/dev/null ||
        rc="${?}"

    assert_eq "0" "${rc}" "partial GIT_CRATES drop succeeds"
    ebuild_content="$(cat "${pkg_dir}/vaultwarden-2.0.0.ebuild")"
    assert_not_contains "${ebuild_content}" "[openidconnect]=" \
        "dropped openidconnect entry is removed from GIT_CRATES"
    assert_contains "${ebuild_content}" "[mimalloc]=" \
        "remaining mimalloc entry stays in GIT_CRATES"
    manifest_content="$(cat "${pkg_dir}/Manifest")"
    assert_not_contains "${manifest_content}" "openidconnect-rs-" \
        "dropped crate distfile is omitted from Manifest"
    assert_contains "${manifest_content}" \
        "DIST mimalloc-${new_a}.gh.tar.gz " \
        "remaining crate distfile is present in Manifest"
    bash -n "${pkg_dir}/vaultwarden-2.0.0.ebuild"
    python3 "${SCRIPT_DIR}/check-manifests.py" "${work}/repo" >/dev/null

    work="${TMP_DIR}/vw-git-crates-all-dropped"
    pkg_dir="${work}/repo/app-admin/vaultwarden"
    src_stage="${work}/src-stage/vaultwarden-2.0.0"
    setup_vaultwarden_work "${work}"
    write_vaultwarden_git_crates_template \
        "${pkg_dir}/vaultwarden-1.0.0.ebuild"
    cat > "${src_stage}/Cargo.lock" << 'EOF'
[[package]]
name = "vaultwarden"
version = "2.0.0"
EOF
    tar --create --directory="${work}/src-stage" \
        --file="${work}/fixtures/2.0.0.tar.gz" --gzip "vaultwarden-2.0.0"

    rc=0
    CURL_FIXTURES_DIR="${work}/fixtures" \
    NET_CURL_RETRIES=0 \
    NET_RETRY_DELAY=0 \
    PATH="${work}/bin:${PATH}" \
        "${work}/repo/.scripts/update-vaultwarden.sh" "2.0.0" >/dev/null ||
        rc="${?}"

    assert_eq "0" "${rc}" "dropping all GIT_CRATES succeeds"
    ebuild_content="$(cat "${pkg_dir}/vaultwarden-2.0.0.ebuild")"
    assert_not_contains "${ebuild_content}" "GIT_CRATES" \
        "empty GIT_CRATES block is removed when all git crates drop"
    assert_eq "2" \
        "$(wc --lines < "${pkg_dir}/Manifest" | tr --delete ' ')" \
        "Manifest has only src and deps when all git crates drop"
    bash -n "${pkg_dir}/vaultwarden-2.0.0.ebuild"
    python3 "${SCRIPT_DIR}/check-manifests.py" "${work}/repo" >/dev/null
}

test_vaultwarden_git_crates_failures_atomic() {
    local work src_stage pkg_dir
    local sha="4444444444444444444444444444444444444444"
    local gh="https://github.com"

    work="${TMP_DIR}/vw-unmapped-crate"
    pkg_dir="${work}/repo/app-admin/vaultwarden"
    src_stage="${work}/src-stage/vaultwarden-2.0.0"
    setup_vaultwarden_work "${work}"
    write_vaultwarden_git_crates_template \
        "${pkg_dir}/vaultwarden-1.0.0.ebuild"
    cat > "${src_stage}/Cargo.lock" << EOF
[[package]]
name = "new-git-crate"
version = "0.1.0"
source = "git+${gh}/org/new-git-crate#${sha}"
EOF
    tar --create --directory="${work}/src-stage" \
        --file="${work}/fixtures/2.0.0.tar.gz" --gzip "vaultwarden-2.0.0"
    assert_vaultwarden_update_fails_atomic "${work}" \
        "unmapped git crate with GIT_CRATES" \
        "Error: Unmapped git crate in Cargo.lock: new-git-crate"

    work="${TMP_DIR}/vw-unmapped-no-block"
    src_stage="${work}/src-stage/vaultwarden-2.0.0"
    setup_vaultwarden_work "${work}"
    cat > "${src_stage}/Cargo.lock" << EOF
[[package]]
name = "new-git-crate"
version = "0.1.0"
source = "git+${gh}/org/new-git-crate#${sha}"
EOF
    tar --create --directory="${work}/src-stage" \
        --file="${work}/fixtures/2.0.0.tar.gz" --gzip "vaultwarden-2.0.0"
    assert_vaultwarden_update_fails_atomic "${work}" \
        "unmapped git crate without GIT_CRATES" \
        "Error: Unmapped git crate in Cargo.lock: new-git-crate"

    work="${TMP_DIR}/vw-repo-changed"
    pkg_dir="${work}/repo/app-admin/vaultwarden"
    src_stage="${work}/src-stage/vaultwarden-2.0.0"
    setup_vaultwarden_work "${work}"
    write_vaultwarden_git_crates_template \
        "${pkg_dir}/vaultwarden-1.0.0.ebuild"
    cat > "${src_stage}/Cargo.lock" << EOF
[[package]]
name = "mimalloc"
version = "0.1.48"
source = "git+${gh}/other-org/mimalloc#${sha}"
EOF
    tar --create --directory="${work}/src-stage" \
        --file="${work}/fixtures/2.0.0.tar.gz" --gzip "vaultwarden-2.0.0"
    assert_vaultwarden_update_fails_atomic "${work}" \
        "changed crate repo URL" \
        "Error: GIT_CRATES repo URL changed for mimalloc:"

    work="${TMP_DIR}/vw-non-github"
    pkg_dir="${work}/repo/app-admin/vaultwarden"
    src_stage="${work}/src-stage/vaultwarden-2.0.0"
    setup_vaultwarden_work "${work}"
    write_vaultwarden_git_crates_template \
        "${pkg_dir}/vaultwarden-1.0.0.ebuild"
    cat > "${src_stage}/Cargo.lock" << EOF
[[package]]
name = "mimalloc"
version = "0.1.48"
source = "git+https://gitlab.com/microsoft/mimalloc#${sha}"
EOF
    tar --create --directory="${work}/src-stage" \
        --file="${work}/fixtures/2.0.0.tar.gz" --gzip "vaultwarden-2.0.0"
    assert_vaultwarden_update_fails_atomic "${work}" \
        "non-GitHub git crate host" \
        "Error: Unsupported non-GitHub git crate URL for mimalloc:"

    work="${TMP_DIR}/vw-missing-lock"
    src_stage="${work}/src-stage/vaultwarden-2.0.0"
    setup_vaultwarden_work "${work}"
    rm --force "${src_stage}/Cargo.lock"
    tar --create --directory="${work}/src-stage" \
        --file="${work}/fixtures/2.0.0.tar.gz" --gzip "vaultwarden-2.0.0"
    assert_vaultwarden_update_fails_atomic "${work}" \
        "missing Cargo.lock" \
        "Error: Failed to extract Cargo.lock from vaultwarden-2.0.0.tar.gz."

    work="${TMP_DIR}/vw-crate-dl-fail"
    pkg_dir="${work}/repo/app-admin/vaultwarden"
    src_stage="${work}/src-stage/vaultwarden-2.0.0"
    setup_vaultwarden_work "${work}"
    write_vaultwarden_git_crates_template \
        "${pkg_dir}/vaultwarden-1.0.0.ebuild"
    cat > "${src_stage}/Cargo.lock" << EOF
[[package]]
name = "mimalloc"
version = "0.1.48"
source = "git+${gh}/microsoft/mimalloc#${sha}"
EOF
    tar --create --directory="${work}/src-stage" \
        --file="${work}/fixtures/2.0.0.tar.gz" --gzip "vaultwarden-2.0.0"
    cp "${pkg_dir}/Manifest" "${work}/Manifest.orig"

    local rc=0
    CURL_FAIL_ON="${sha}.tar.gz" \
    CURL_FIXTURES_DIR="${work}/fixtures" \
    NET_CURL_RETRIES=0 \
    NET_RETRY_DELAY=0 \
    PATH="${work}/bin:${PATH}" \
        "${work}/repo/.scripts/update-vaultwarden.sh" "2.0.0" \
        >/dev/null 2>&1 || rc="${?}"
    if (( rc == 0 )); then
        fail "git crate download failure should exit non-zero"
    fi
    if [[ ! -f "${pkg_dir}/vaultwarden-1.0.0.ebuild" ]]; then
        fail "git crate download failure removed old ebuild"
    fi
    if [[ -e "${pkg_dir}/vaultwarden-2.0.0.ebuild" ]]; then
        fail "git crate download failure created new ebuild"
    fi
    if ! cmp --quiet "${work}/Manifest.orig" "${pkg_dir}/Manifest"; then
        fail "git crate download failure modified Manifest"
    fi
}

test_git_crates_unit_tests() {
    PYTHONDONTWRITEBYTECODE=1 \
        python3 -m unittest "${TESTS_DIR}/test_git_crates.py"
}

test_vaultwarden_web_happy_path() {
    local work="${TMP_DIR}/vww-ok"
    local pkg_dir="${work}/repo/www-apps/vaultwarden-web"
    local manifest_content
    local tags
    local rc=0

    setup_vaultwarden_web_work "${work}"
    tags='1111111111111111111111111111111111111111\trefs/tags/v2026.8.0\n'
    tags+='2222222222222222222222222222222222222222\trefs/tags/v2026.11.5\n'
    tags+='3333333333333333333333333333333333333333\trefs/tags/nightly\n'

    CURL_FIXTURES_DIR="${work}/fixtures" \
    MOCK_GIT_LS_REMOTE_OUT="${tags}" \
    NET_CURL_RETRIES=0 \
    NET_GIT_RETRIES=0 \
    NET_RETRY_DELAY=0 \
    PATH="${work}/bin:${PATH}" \
        "${work}/repo/.scripts/update-vaultwarden-web.sh" >/dev/null ||
        rc="${?}"

    assert_eq "0" "${rc}" "update-vaultwarden-web.sh updates from tags"
    if [[ -e "${pkg_dir}/vaultwarden-web-2026.10.1.ebuild" ]]; then
        fail "update-vaultwarden-web.sh did not remove old ebuild"
    fi
    if [[ ! -f "${pkg_dir}/vaultwarden-web-2026.11.5.ebuild" ]]; then
        fail "update-vaultwarden-web.sh did not create 2026.11.5 ebuild"
    fi
    manifest_content="$(cat "${pkg_dir}/Manifest")"
    assert_contains "${manifest_content}" \
        "DIST vaultwarden-web-2026.11.5.tar.gz " \
        "Manifest includes vaultwarden-web distfile entry"
    python3 "${SCRIPT_DIR}/check-manifests.py" "${work}/repo" >/dev/null
}

test_vaultwarden_web_download_failure_atomic() {
    local work="${TMP_DIR}/vww-fail"
    local pkg_dir="${work}/repo/www-apps/vaultwarden-web"
    local rc=0

    setup_vaultwarden_web_work "${work}"
    cp "${pkg_dir}/Manifest" "${work}/Manifest.orig"

    CURL_FAIL_ON="bw_web_v2026.11.5.tar.gz" \
    CURL_FIXTURES_DIR="${work}/fixtures" \
    NET_CURL_RETRIES=0 \
    NET_RETRY_DELAY=0 \
    PATH="${work}/bin:${PATH}" \
        "${work}/repo/.scripts/update-vaultwarden-web.sh" "v2026.11.5" \
        >/dev/null 2>&1 || rc="${?}"

    if (( rc == 0 )); then
        fail "update-vaultwarden-web.sh should fail when download fails"
    fi
    if [[ ! -f "${pkg_dir}/vaultwarden-web-2026.10.1.ebuild" ]]; then
        fail "update-vaultwarden-web.sh removed old ebuild on failure"
    fi
    if [[ -e "${pkg_dir}/vaultwarden-web-2026.11.5.ebuild" ]]; then
        fail "update-vaultwarden-web.sh created new ebuild on failure"
    fi
    if ! cmp --quiet "${work}/Manifest.orig" "${pkg_dir}/Manifest"; then
        fail "update-vaultwarden-web.sh modified Manifest on failure"
    fi
}

test_vaultwarden_web_pr_branch_and_local_skip() {
    local work="${TMP_DIR}/vww-skip"
    local repo_dir="${work}/repo"
    local pkg_dir="${repo_dir}/www-apps/vaultwarden-web"
    local out

    init_test_repo_with_origin "${repo_dir}" "${work}/origin.git"
    setup_mock_updater_repo "${SCRIPT_DIR}" "${repo_dir}" \
        "update-vaultwarden-web.sh"
    mkdir --parents "${pkg_dir}" "${work}/bin"
    printf 'EAPI=8\n# vaultwarden-web template\n' \
        > "${pkg_dir}/vaultwarden-web-2026.10.1.ebuild"
    printf 'DIST vaultwarden-web-2026.10.1.tar.gz 10 BLAKE2B aa SHA512 bb\n' \
        > "${pkg_dir}/Manifest"
    git -C "${repo_dir}" add --all
    git -C "${repo_dir}" commit --message="initial" --quiet
    git -C "${repo_dir}" push --quiet origin main

    out="$(
        "${repo_dir}/.scripts/update-vaultwarden-web.sh" "2026.10.1"
    )"
    assert_contains "${out}" "already up to date (2026.10.1)" \
        "update-vaultwarden-web.sh skips matching local version"

    push_pr_branch_ebuild "${repo_dir}" "auto-update/vaultwarden-web" \
        "www-apps/vaultwarden-web" "vaultwarden-web-2026.10.1.ebuild" \
        "vaultwarden-web-2026.11.5.ebuild"
    install_mock_gh "${work}/bin"
    out="$(
        GITHUB_REPOSITORY="owner/repo" \
        MOCK_GH_PR_OUT="45" \
        PATH="${work}/bin:${PATH}" \
        PR_BRANCH="auto-update/vaultwarden-web" \
            "${repo_dir}/.scripts/update-vaultwarden-web.sh" "v2026.11.5"
    )"
    assert_contains "${out}" \
        "already up to date on origin/auto-update/vaultwarden-web (2026.11.5)" \
        "update-vaultwarden-web.sh skips version on open PR branch"
    if [[ ! -f "${pkg_dir}/vaultwarden-web-2026.10.1.ebuild" ]]; then
        fail "update-vaultwarden-web.sh modified overlay on PR branch skip"
    fi
}

test_mail_mcp_happy_path_and_failures_atomic() {
    local work="${TMP_DIR}/mm-ok"
    local pkg_dir="${work}/repo/net-mail/mail-mcp"
    local src_stage="${work}/src-stage/mail-mcp-0.7.5"
    local curl_log="${work}/curl.log"
    local ebuild_content manifest_content output tags
    local rc=0

    setup_mail_mcp_work "${work}"
    tags='1111111111111111111111111111111111111111\trefs/tags/v0.6.2\n'
    tags+='2222222222222222222222222222222222222222\trefs/tags/v0.7.5\n'

    CURL_FIXTURES_DIR="${work}/fixtures" \
    CURL_LOG="${curl_log}" \
    MOCK_GIT_LS_REMOTE_OUT="${tags}" \
    NET_CURL_RETRIES=0 \
    NET_GIT_RETRIES=0 \
    NET_RETRY_DELAY=0 \
    PATH="${work}/bin:${PATH}" \
        "${work}/repo/.scripts/update-mail-mcp.sh" >/dev/null || rc="${?}"

    assert_eq "0" "${rc}" "update-mail-mcp.sh updates from tags"
    if [[ -e "${pkg_dir}/mail-mcp-0.6.2.ebuild" ]]; then
        fail "update-mail-mcp.sh did not remove old ebuild"
    fi
    ebuild_content="$(cat "${pkg_dir}/mail-mcp-0.7.5.ebuild")"
    assert_contains "${ebuild_content}" 'RUST_MIN_VER="1.89.0"' \
        "update-mail-mcp.sh normalizes rust-version 1.89 -> 1.89.0"
    assert_contains "${ebuild_content}" "new-crate@2.0.0" \
        "update-mail-mcp.sh adds new crate to CRATES"
    assert_contains "${ebuild_content}" "reused-crate@1.0.0" \
        "update-mail-mcp.sh preserves reused crate in CRATES"
    manifest_content="$(cat "${pkg_dir}/Manifest")"
    assert_contains "${manifest_content}" \
        "DIST reused-crate-1.0.0.crate 42 BLAKE2B aa SHA512 bb" \
        "update-mail-mcp.sh reuses existing Manifest hash"
    assert_contains "${manifest_content}" "DIST new-crate-2.0.0.crate " \
        "update-mail-mcp.sh adds fetched new crate to Manifest"
    assert_not_contains "$(cat "${curl_log}")" "reused-crate-1.0.0.crate" \
        "update-mail-mcp.sh skips downloading reused crate"
    python3 "${SCRIPT_DIR}/check-manifests.py" "${work}/repo" >/dev/null

    work="${TMP_DIR}/mm-fail"
    pkg_dir="${work}/repo/net-mail/mail-mcp"
    setup_mail_mcp_work "${work}"
    cp "${pkg_dir}/Manifest" "${work}/Manifest.orig"
    rc=0
    CURL_FAIL_ON="new-crate-2.0.0.crate" \
    CURL_FIXTURES_DIR="${work}/fixtures" \
    NET_CURL_RETRIES=0 \
    NET_RETRY_DELAY=0 \
    PATH="${work}/bin:${PATH}" \
        "${work}/repo/.scripts/update-mail-mcp.sh" "v0.7.5" \
        >/dev/null 2>&1 || rc="${?}"
    if (( rc == 0 )); then
        fail "update-mail-mcp.sh should fail on crate download error"
    fi
    if [[ ! -f "${pkg_dir}/mail-mcp-0.6.2.ebuild" || \
        -e "${pkg_dir}/mail-mcp-0.7.5.ebuild" ]]; then
        fail "update-mail-mcp.sh mutated ebuilds on download failure"
    fi
    if ! cmp --quiet "${work}/Manifest.orig" "${pkg_dir}/Manifest"; then
        fail "update-mail-mcp.sh modified Manifest on download failure"
    fi

    work="${TMP_DIR}/mm-gitdep"
    pkg_dir="${work}/repo/net-mail/mail-mcp"
    src_stage="${work}/src-stage/mail-mcp-0.7.5"
    setup_mail_mcp_work "${work}"
    cp "${pkg_dir}/Manifest" "${work}/Manifest.orig"
    cat >> "${src_stage}/Cargo.lock" << 'EOF'

[[package]]
name = "evil-git"
version = "0.1.0"
source = "git+https://github.com/org/evil-git#111111111111"
EOF
    tar --create --directory="${work}/src-stage" \
        --file="${work}/fixtures/v0.7.5.tar.gz" --gzip "mail-mcp-0.7.5"
    rc=0
    output="$(
        CURL_FIXTURES_DIR="${work}/fixtures" \
        NET_CURL_RETRIES=0 \
        NET_RETRY_DELAY=0 \
        PATH="${work}/bin:${PATH}" \
            "${work}/repo/.scripts/update-mail-mcp.sh" "v0.7.5" 2>&1
    )" || rc="${?}"
    if (( rc == 0 )); then
        fail "update-mail-mcp.sh should reject non-crates.io dep"
    fi
    assert_contains "${output}" "unsupported non-crates.io dep" \
        "update-mail-mcp.sh explains non-crates.io rejection"
    if [[ ! -f "${pkg_dir}/mail-mcp-0.6.2.ebuild" || \
        -e "${pkg_dir}/mail-mcp-0.7.5.ebuild" ]]; then
        fail "update-mail-mcp.sh mutated ebuilds on git dep error"
    fi
    if ! cmp --quiet "${work}/Manifest.orig" "${pkg_dir}/Manifest"; then
        fail "update-mail-mcp.sh modified Manifest on git dep error"
    fi

    work="${TMP_DIR}/mm-sha-mismatch"
    pkg_dir="${work}/repo/net-mail/mail-mcp"
    setup_mail_mcp_work "${work}"
    cp "${pkg_dir}/Manifest" "${work}/Manifest.orig"
    printf 'corrupted-crate-payload\n' \
        > "${work}/fixtures/new-crate-2.0.0.crate"
    rc=0
    output="$(
        CURL_FIXTURES_DIR="${work}/fixtures" \
        NET_CURL_RETRIES=0 \
        NET_RETRY_DELAY=0 \
        PATH="${work}/bin:${PATH}" \
            "${work}/repo/.scripts/update-mail-mcp.sh" "v0.7.5" 2>&1
    )" || rc="${?}"
    if (( rc == 0 )); then
        fail "update-mail-mcp.sh should reject crate SHA-256 mismatch"
    fi
    assert_contains "${output}" "SHA-256 mismatch for new-crate-2.0.0.crate" \
        "update-mail-mcp.sh reports crate SHA-256 mismatch"
    if [[ ! -f "${pkg_dir}/mail-mcp-0.6.2.ebuild" || \
        -e "${pkg_dir}/mail-mcp-0.7.5.ebuild" ]]; then
        fail "update-mail-mcp.sh mutated ebuilds on SHA-256 mismatch"
    fi
    if ! cmp --quiet "${work}/Manifest.orig" "${pkg_dir}/Manifest"; then
        fail "update-mail-mcp.sh modified Manifest on SHA-256 mismatch"
    fi

    work="${TMP_DIR}/mm-no-sha"
    pkg_dir="${work}/repo/net-mail/mail-mcp"
    src_stage="${work}/src-stage/mail-mcp-0.7.5"
    setup_mail_mcp_work "${work}"
    cp "${pkg_dir}/Manifest" "${work}/Manifest.orig"
    cat > "${src_stage}/Cargo.lock" << 'EOF'
[[package]]
name = "mail-mcp"
version = "0.7.5"

[[package]]
name = "new-crate"
version = "2.0.0"
source = "registry+https://github.com/rust-lang/crates.io-index"
EOF
    tar --create --directory="${work}/src-stage" \
        --file="${work}/fixtures/v0.7.5.tar.gz" --gzip "mail-mcp-0.7.5"
    rc=0
    output="$(
        CURL_FIXTURES_DIR="${work}/fixtures" \
        NET_CURL_RETRIES=0 \
        NET_RETRY_DELAY=0 \
        PATH="${work}/bin:${PATH}" \
            "${work}/repo/.scripts/update-mail-mcp.sh" "v0.7.5" 2>&1
    )" || rc="${?}"
    if (( rc == 0 )); then
        fail "update-mail-mcp.sh should reject missing crate checksum"
    fi
    assert_contains "${output}" "invalid or missing SHA-256 checksum" \
        "update-mail-mcp.sh reports missing crate checksum"
    if [[ ! -f "${pkg_dir}/mail-mcp-0.6.2.ebuild" || \
        -e "${pkg_dir}/mail-mcp-0.7.5.ebuild" ]]; then
        fail "update-mail-mcp.sh mutated ebuilds on missing checksum"
    fi
    if ! cmp --quiet "${work}/Manifest.orig" "${pkg_dir}/Manifest"; then
        fail "update-mail-mcp.sh modified Manifest on missing checksum"
    fi

    work="${TMP_DIR}/mm-bad-sha"
    pkg_dir="${work}/repo/net-mail/mail-mcp"
    src_stage="${work}/src-stage/mail-mcp-0.7.5"
    setup_mail_mcp_work "${work}"
    cp "${pkg_dir}/Manifest" "${work}/Manifest.orig"
    cat > "${src_stage}/Cargo.lock" << 'EOF'
[[package]]
name = "mail-mcp"
version = "0.7.5"

[[package]]
name = "new-crate"
version = "2.0.0"
source = "registry+https://github.com/rust-lang/crates.io-index"
checksum = "not-a-valid-sha256"
EOF
    tar --create --directory="${work}/src-stage" \
        --file="${work}/fixtures/v0.7.5.tar.gz" --gzip "mail-mcp-0.7.5"
    rc=0
    output="$(
        CURL_FIXTURES_DIR="${work}/fixtures" \
        NET_CURL_RETRIES=0 \
        NET_RETRY_DELAY=0 \
        PATH="${work}/bin:${PATH}" \
            "${work}/repo/.scripts/update-mail-mcp.sh" "v0.7.5" 2>&1
    )" || rc="${?}"
    if (( rc == 0 )); then
        fail "update-mail-mcp.sh should reject malformed crate checksum"
    fi
    assert_contains "${output}" "invalid or missing SHA-256 checksum" \
        "update-mail-mcp.sh reports malformed crate checksum"
    if [[ ! -f "${pkg_dir}/mail-mcp-0.6.2.ebuild" || \
        -e "${pkg_dir}/mail-mcp-0.7.5.ebuild" ]]; then
        fail "update-mail-mcp.sh mutated ebuilds on malformed checksum"
    fi
    if ! cmp --quiet "${work}/Manifest.orig" "${pkg_dir}/Manifest"; then
        fail "update-mail-mcp.sh modified Manifest on malformed checksum"
    fi
}

test_mail_mcp_cargo_lock_validation_atomic() {
    local work pkg_dir src_stage canary output rc sha
    local ok_sha="bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
    ok_sha+="bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"

    work="${TMP_DIR}/mm-rel-traversal"
    pkg_dir="${work}/repo/net-mail/mail-mcp"
    src_stage="${work}/src-stage/mail-mcp-0.7.5"
    setup_mail_mcp_work "${work}"
    cp "${pkg_dir}/Manifest" "${work}/Manifest.orig"
    canary="${TMP_DIR}/canary-0.0.1.crate"
    printf 'keep-me\n' > "${canary}"
    cat > "${src_stage}/Cargo.lock" << EOF
[[package]]
name = "mail-mcp"
version = "0.7.5"

[[package]]
name = "../../canary"
version = "0.0.1"
source = "registry+https://github.com/rust-lang/crates.io-index"
checksum = "${ok_sha}"
EOF
    tar --create --directory="${work}/src-stage" \
        --file="${work}/fixtures/v0.7.5.tar.gz" --gzip "mail-mcp-0.7.5"
    rc=0
    output="$(
        CURL_FIXTURES_DIR="${work}/fixtures" \
        NET_CURL_RETRIES=0 \
        NET_RETRY_DELAY=0 \
        PATH="${work}/bin:${PATH}" \
            "${work}/repo/.scripts/update-mail-mcp.sh" "v0.7.5" 2>&1
    )" || rc="${?}"
    if (( rc == 0 )); then
        fail "update-mail-mcp.sh should reject relative path traversal"
    fi
    assert_contains "${output}" "invalid Cargo.lock crate name" \
        "update-mail-mcp.sh rejects relative traversal crate name"
    if [[ ! -f "${canary}" ]]; then
        fail "update-mail-mcp.sh deleted canary on relative traversal"
    fi
    if [[ ! -f "${pkg_dir}/mail-mcp-0.6.2.ebuild" || \
        -e "${pkg_dir}/mail-mcp-0.7.5.ebuild" ]]; then
        fail "update-mail-mcp.sh mutated ebuilds on relative traversal"
    fi
    if ! cmp --quiet "${work}/Manifest.orig" "${pkg_dir}/Manifest"; then
        fail "update-mail-mcp.sh modified Manifest on relative traversal"
    fi

    work="${TMP_DIR}/mm-abs-traversal"
    pkg_dir="${work}/repo/net-mail/mail-mcp"
    src_stage="${work}/src-stage/mail-mcp-0.7.5"
    setup_mail_mcp_work "${work}"
    cp "${pkg_dir}/Manifest" "${work}/Manifest.orig"
    mkdir --parents "${work}/outside"
    canary="${work}/outside/canary-0.0.1.crate"
    printf 'keep-me\n' > "${canary}"
    cat > "${src_stage}/Cargo.lock" << EOF
[[package]]
name = "mail-mcp"
version = "0.7.5"

[[package]]
name = "${work}/outside/canary"
version = "0.0.1"
source = "registry+https://github.com/rust-lang/crates.io-index"
checksum = "${ok_sha}"
EOF
    tar --create --directory="${work}/src-stage" \
        --file="${work}/fixtures/v0.7.5.tar.gz" --gzip "mail-mcp-0.7.5"
    rc=0
    output="$(
        CURL_FAIL_ON="canary-0.0.1.crate" \
        CURL_FIXTURES_DIR="${work}/fixtures" \
        NET_CURL_RETRIES=0 \
        NET_RETRY_DELAY=0 \
        PATH="${work}/bin:${PATH}" \
            "${work}/repo/.scripts/update-mail-mcp.sh" "v0.7.5" 2>&1
    )" || rc="${?}"
    if (( rc == 0 )); then
        fail "update-mail-mcp.sh should reject absolute path traversal"
    fi
    assert_contains "${output}" "invalid Cargo.lock crate name" \
        "update-mail-mcp.sh rejects absolute traversal crate name"
    if [[ ! -f "${canary}" ]]; then
        fail "update-mail-mcp.sh deleted canary on absolute traversal"
    fi
    if [[ ! -f "${pkg_dir}/mail-mcp-0.6.2.ebuild" || \
        -e "${pkg_dir}/mail-mcp-0.7.5.ebuild" ]]; then
        fail "update-mail-mcp.sh mutated ebuilds on absolute traversal"
    fi
    if ! cmp --quiet "${work}/Manifest.orig" "${pkg_dir}/Manifest"; then
        fail "update-mail-mcp.sh modified Manifest on absolute traversal"
    fi

    work="${TMP_DIR}/mm-shell-inject"
    pkg_dir="${work}/repo/net-mail/mail-mcp"
    src_stage="${work}/src-stage/mail-mcp-0.7.5"
    setup_mail_mcp_work "${work}"
    cp "${pkg_dir}/Manifest" "${work}/Manifest.orig"
    cat > "${src_stage}/Cargo.lock" << EOF
[[package]]
name = "mail-mcp"
version = "0.7.5"

[[package]]
name = "demo"
version = '1.0.0?\$(inert_marker)'
source = "registry+https://github.com/rust-lang/crates.io-index"
checksum = "${ok_sha}"
EOF
    tar --create --directory="${work}/src-stage" \
        --file="${work}/fixtures/v0.7.5.tar.gz" --gzip "mail-mcp-0.7.5"
    rc=0
    output="$(
        CURL_FIXTURES_DIR="${work}/fixtures" \
        NET_CURL_RETRIES=0 \
        NET_RETRY_DELAY=0 \
        PATH="${work}/bin:${PATH}" \
            "${work}/repo/.scripts/update-mail-mcp.sh" "v0.7.5" 2>&1
    )" || rc="${?}"
    if (( rc == 0 )); then
        fail "update-mail-mcp.sh should reject shell-injection version"
    fi
    assert_contains "${output}" "invalid Cargo.lock crate version" \
        "update-mail-mcp.sh rejects shell-injection crate version"
    if [[ ! -f "${pkg_dir}/mail-mcp-0.6.2.ebuild" || \
        -e "${pkg_dir}/mail-mcp-0.7.5.ebuild" ]]; then
        fail "update-mail-mcp.sh mutated ebuilds on shell-injection version"
    fi
    if ! cmp --quiet "${work}/Manifest.orig" "${pkg_dir}/Manifest"; then
        fail "update-mail-mcp.sh modified Manifest on shell-injection version"
    fi

    work="${TMP_DIR}/mm-nonstring"
    pkg_dir="${work}/repo/net-mail/mail-mcp"
    src_stage="${work}/src-stage/mail-mcp-0.7.5"
    setup_mail_mcp_work "${work}"
    cp "${pkg_dir}/Manifest" "${work}/Manifest.orig"
    cat > "${src_stage}/Cargo.lock" << EOF
[[package]]
name = "mail-mcp"
version = "0.7.5"

[[package]]
name = 123
version = "1.0.0"
source = "registry+https://github.com/rust-lang/crates.io-index"
checksum = "${ok_sha}"
EOF
    tar --create --directory="${work}/src-stage" \
        --file="${work}/fixtures/v0.7.5.tar.gz" --gzip "mail-mcp-0.7.5"
    rc=0
    output="$(
        CURL_FIXTURES_DIR="${work}/fixtures" \
        NET_CURL_RETRIES=0 \
        NET_RETRY_DELAY=0 \
        PATH="${work}/bin:${PATH}" \
            "${work}/repo/.scripts/update-mail-mcp.sh" "v0.7.5" 2>&1
    )" || rc="${?}"
    if (( rc == 0 )); then
        fail "update-mail-mcp.sh should reject non-string crate name"
    fi
    assert_contains "${output}" "invalid Cargo.lock crate name" \
        "update-mail-mcp.sh rejects non-string TOML crate name"
    if [[ ! -f "${pkg_dir}/mail-mcp-0.6.2.ebuild" || \
        -e "${pkg_dir}/mail-mcp-0.7.5.ebuild" ]]; then
        fail "update-mail-mcp.sh mutated ebuilds on non-string crate name"
    fi
    if ! cmp --quiet "${work}/Manifest.orig" "${pkg_dir}/Manifest"; then
        fail "update-mail-mcp.sh modified Manifest on non-string crate name"
    fi

    work="${TMP_DIR}/mm-bad-semver"
    pkg_dir="${work}/repo/net-mail/mail-mcp"
    src_stage="${work}/src-stage/mail-mcp-0.7.5"
    setup_mail_mcp_work "${work}"
    cp "${pkg_dir}/Manifest" "${work}/Manifest.orig"
    cat > "${src_stage}/Cargo.lock" << EOF
[[package]]
name = "mail-mcp"
version = "0.7.5"

[[package]]
name = "demo"
version = "1.0.0-alpha..1"
source = "registry+https://github.com/rust-lang/crates.io-index"
checksum = "${ok_sha}"
EOF
    tar --create --directory="${work}/src-stage" \
        --file="${work}/fixtures/v0.7.5.tar.gz" --gzip "mail-mcp-0.7.5"
    rc=0
    output="$(
        CURL_FIXTURES_DIR="${work}/fixtures" \
        NET_CURL_RETRIES=0 \
        NET_RETRY_DELAY=0 \
        PATH="${work}/bin:${PATH}" \
            "${work}/repo/.scripts/update-mail-mcp.sh" "v0.7.5" 2>&1
    )" || rc="${?}"
    if (( rc == 0 )); then
        fail "update-mail-mcp.sh should reject dotted traversal in SemVer"
    fi
    assert_contains "${output}" "invalid Cargo.lock crate version" \
        "update-mail-mcp.sh rejects .. in SemVer prerelease"
    if [[ ! -f "${pkg_dir}/mail-mcp-0.6.2.ebuild" || \
        -e "${pkg_dir}/mail-mcp-0.7.5.ebuild" ]]; then
        fail "update-mail-mcp.sh mutated ebuilds on invalid SemVer"
    fi

    work="${TMP_DIR}/mm-valid-semver"
    pkg_dir="${work}/repo/net-mail/mail-mcp"
    src_stage="${work}/src-stage/mail-mcp-0.7.5"
    setup_mail_mcp_work "${work}"
    printf 'rc-crate-payload\n' \
        > "${work}/fixtures/rc_crate-1.0.0-rc.1+build.2.crate"
    sha="$(
        sha256sum "${work}/fixtures/rc_crate-1.0.0-rc.1+build.2.crate" \
            | awk '{print $1}'
    )"
    cat >> "${src_stage}/Cargo.lock" << EOF

[[package]]
name = "rc_crate"
version = "1.0.0-rc.1+build.2"
source = "registry+https://github.com/rust-lang/crates.io-index"
checksum = "${sha}"
EOF
    tar --create --directory="${work}/src-stage" \
        --file="${work}/fixtures/v0.7.5.tar.gz" --gzip "mail-mcp-0.7.5"
    rc=0
    CURL_FIXTURES_DIR="${work}/fixtures" \
    NET_CURL_RETRIES=0 \
    NET_RETRY_DELAY=0 \
    PATH="${work}/bin:${PATH}" \
        "${work}/repo/.scripts/update-mail-mcp.sh" "v0.7.5" \
        >/dev/null 2>&1 || rc="${?}"
    assert_eq "0" "${rc}" \
        "update-mail-mcp.sh accepts valid SemVer prerelease and build metadata"
    assert_contains "$(cat "${pkg_dir}/mail-mcp-0.7.5.ebuild")" \
        "rc_crate@1.0.0-rc.1+build.2" \
        "update-mail-mcp.sh writes valid prerelease+build crate to CRATES"
}

test_mail_mcp_pr_branch_and_local_skip() {
    local work="${TMP_DIR}/mm-skip"
    local repo_dir="${work}/repo"
    local pkg_dir="${repo_dir}/net-mail/mail-mcp"
    local out

    init_test_repo_with_origin "${repo_dir}" "${work}/origin.git"
    setup_mock_updater_repo "${SCRIPT_DIR}" "${repo_dir}" "update-mail-mcp.sh"
    mkdir --parents "${pkg_dir}" "${work}/bin"
    printf 'EAPI=8\nRUST_MIN_VER="1.85.0"\n' \
        > "${pkg_dir}/mail-mcp-0.6.2.ebuild"
    git -C "${repo_dir}" add --all
    git -C "${repo_dir}" commit --message="initial" --quiet
    git -C "${repo_dir}" push --quiet origin main

    out="$("${repo_dir}/.scripts/update-mail-mcp.sh" "v0.6.2")"
    assert_contains "${out}" "already up to date (0.6.2)" \
        "update-mail-mcp.sh skips matching local version"

    push_pr_branch_ebuild "${repo_dir}" "auto-update/mail-mcp" \
        "net-mail/mail-mcp" "mail-mcp-0.6.2.ebuild" "mail-mcp-0.7.5.ebuild"
    install_mock_gh "${work}/bin"
    out="$(
        GITHUB_REPOSITORY="owner/repo" \
        MOCK_GH_PR_OUT="46" \
        PATH="${work}/bin:${PATH}" \
        PR_BRANCH="auto-update/mail-mcp" \
            "${repo_dir}/.scripts/update-mail-mcp.sh" "v0.7.5"
    )"
    assert_contains "${out}" \
        "already up to date on origin/auto-update/mail-mcp (0.7.5)" \
        "update-mail-mcp.sh skips version on open PR branch"
}

test_mcp_auth_proxy_happy_path_and_failures_atomic() {
    local work="${TMP_DIR}/map-ok"
    local pkg_dir="${work}/repo/net-proxy/mcp-auth-proxy"
    local rel_dir="${work}/release-assets"
    local work2="${TMP_DIR}/map-ok-repeat"
    local pkg_dir2="${work2}/repo/net-proxy/mcp-auth-proxy"
    local rel_dir2="${work2}/release-assets"
    local ebuild_content manifest_content tags
    local rc=0

    setup_mcp_auth_proxy_work "${work}"
    tags='1111111111111111111111111111111111111111\trefs/tags/v2.10.0\n'
    tags+='2222222222222222222222222222222222222222\trefs/tags/v2.11.5\n'

    CURL_FIXTURES_DIR="${work}/fixtures" \
    MOCK_GIT_LS_REMOTE_OUT="${tags}" \
    NET_CURL_RETRIES=0 \
    NET_GIT_RETRIES=0 \
    NET_RETRY_DELAY=0 \
    PATH="${work}/bin:${PATH}" \
    RELEASE_ASSETS_DIR="${rel_dir}" \
        "${work}/repo/.scripts/update-mcp-auth-proxy.sh" >/dev/null ||
        rc="${?}"

    assert_eq "0" "${rc}" "update-mcp-auth-proxy.sh updates from tags"
    if [[ -e "${pkg_dir}/mcp-auth-proxy-2.10.0.ebuild" ]]; then
        fail "update-mcp-auth-proxy.sh did not remove old ebuild"
    fi
    ebuild_content="$(cat "${pkg_dir}/mcp-auth-proxy-2.11.5.ebuild")"
    assert_contains "${ebuild_content}" 'BDEPEND=">=dev-lang/go-1.26.2"' \
        "update-mcp-auth-proxy.sh updates Go BDEPEND from go.mod"
    manifest_content="$(cat "${pkg_dir}/Manifest")"
    assert_contains "${manifest_content}" \
        "DIST mcp-auth-proxy-2.11.5-deps.tar.xz " \
        "Manifest includes deps tarball entry"
    assert_contains "${manifest_content}" \
        "DIST mcp-auth-proxy-2.11.5.tar.gz " \
        "Manifest includes source tarball entry"
    if [[ ! -f "${rel_dir}/mcp-auth-proxy-2.11.5-deps.tar.xz" ]]; then
        fail "update-mcp-auth-proxy.sh did not stage deps tarball"
    fi
    assert_contains "$(cat "${rel_dir}/release.env")" \
        "tag=deps/mcp-auth-proxy-2.11.5" \
        "release.env records deps tag"
    assert_contains "$(cat "${rel_dir}/release.env")" \
        "asset=mcp-auth-proxy-2.11.5-deps.tar.xz" \
        "release.env records deps asset filename"
    python3 "${SCRIPT_DIR}/check-manifests.py" "${work}/repo" >/dev/null

    setup_mcp_auth_proxy_work "${work2}"
    rc=0
    CURL_FIXTURES_DIR="${work}/fixtures" \
    GOTOOLCHAIN="auto" \
    MOCK_GIT_LS_REMOTE_OUT="${tags}" \
    NET_CURL_RETRIES=0 \
    NET_GIT_RETRIES=0 \
    NET_RETRY_DELAY=0 \
    PATH="${work2}/bin:${PATH}" \
    RELEASE_ASSETS_DIR="${rel_dir2}" \
    XZ_OPT='-T2 -9' \
        "${work2}/repo/.scripts/update-mcp-auth-proxy.sh" >/dev/null ||
        rc="${?}"
    assert_eq "0" "${rc}" \
        "update-mcp-auth-proxy.sh succeeds with ambient XZ_OPT"
    if ! cmp --quiet \
        "${rel_dir}/mcp-auth-proxy-2.11.5-deps.tar.xz" \
        "${rel_dir2}/mcp-auth-proxy-2.11.5-deps.tar.xz"; then
        fail "update-mcp-auth-proxy.sh deps tarball is not deterministic"
    fi
    assert_eq "${manifest_content}" "$(cat "${pkg_dir2}/Manifest")" \
        "update-mcp-auth-proxy.sh produces identical Manifest across runs"

    work="${TMP_DIR}/map-fail"
    pkg_dir="${work}/repo/net-proxy/mcp-auth-proxy"
    rel_dir="${work}/release-assets"
    setup_mcp_auth_proxy_work "${work}"
    cp "${pkg_dir}/Manifest" "${work}/Manifest.orig"
    rc=0
    CURL_FAIL_ON="v2.11.5.tar.gz" \
    CURL_FIXTURES_DIR="${work}/fixtures" \
    NET_CURL_RETRIES=0 \
    NET_RETRY_DELAY=0 \
    PATH="${work}/bin:${PATH}" \
    RELEASE_ASSETS_DIR="${rel_dir}" \
        "${work}/repo/.scripts/update-mcp-auth-proxy.sh" "v2.11.5" \
        >/dev/null 2>&1 || rc="${?}"
    if (( rc == 0 )); then
        fail "update-mcp-auth-proxy.sh should fail on download error"
    fi
    if [[ ! -f "${pkg_dir}/mcp-auth-proxy-2.10.0.ebuild" || \
        -e "${pkg_dir}/mcp-auth-proxy-2.11.5.ebuild" ]]; then
        fail "update-mcp-auth-proxy.sh mutated ebuilds on failure"
    fi
    if ! cmp --quiet "${work}/Manifest.orig" "${pkg_dir}/Manifest"; then
        fail "update-mcp-auth-proxy.sh modified Manifest on failure"
    fi
    if [[ -e "${rel_dir}" ]]; then
        fail "update-mcp-auth-proxy.sh staged release assets on failure"
    fi
}

test_mcp_auth_proxy_pr_branch_and_local_skip() {
    local work="${TMP_DIR}/map-skip"
    local repo_dir="${work}/repo"
    local pkg_dir="${repo_dir}/net-proxy/mcp-auth-proxy"
    local out

    init_test_repo_with_origin "${repo_dir}" "${work}/origin.git"
    setup_mock_updater_repo "${SCRIPT_DIR}" "${repo_dir}" \
        "update-mcp-auth-proxy.sh"
    mkdir --parents "${pkg_dir}" "${work}/bin"
    printf 'EAPI=8\nBDEPEND=">=dev-lang/go-1.25.0"\n' \
        > "${pkg_dir}/mcp-auth-proxy-2.10.0.ebuild"
    git -C "${repo_dir}" add --all
    git -C "${repo_dir}" commit --message="initial" --quiet
    git -C "${repo_dir}" push --quiet origin main

    out="$("${repo_dir}/.scripts/update-mcp-auth-proxy.sh" "v2.10.0")"
    assert_contains "${out}" "already up to date (2.10.0)" \
        "update-mcp-auth-proxy.sh skips matching local version"

    push_pr_branch_ebuild "${repo_dir}" "auto-update/mcp-auth-proxy" \
        "net-proxy/mcp-auth-proxy" "mcp-auth-proxy-2.10.0.ebuild" \
        "mcp-auth-proxy-2.11.5.ebuild"
    install_mock_gh "${work}/bin"
    out="$(
        GITHUB_REPOSITORY="owner/repo" \
        MOCK_GH_PR_OUT="47" \
        PATH="${work}/bin:${PATH}" \
        PR_BRANCH="auto-update/mcp-auth-proxy" \
            "${repo_dir}/.scripts/update-mcp-auth-proxy.sh" "v2.11.5"
    )"
    assert_contains "${out}" \
        "already up to date on origin/auto-update/mcp-auth-proxy (2.11.5)" \
        "update-mcp-auth-proxy.sh skips version on open PR branch"
}

test_scripts_help_flag
test_git_crates_unit_tests
test_windscribe_preserves_revision_ebuild
test_windscribe_download_failure_atomic
test_windscribe_happy_path
test_amneziawg_download_failure_atomic
test_amneziawg_happy_path
test_vaultwarden_happy_path_and_intersection
test_vaultwarden_download_failure_atomic
test_vaultwarden_pr_branch_and_local_skip
test_vaultwarden_single_quoted_rust_version
test_vaultwarden_rust_version_and_template_failures_atomic
test_vaultwarden_empty_tag_intersection
test_vaultwarden_git_crates_update_and_dedup
test_vaultwarden_git_crates_dropped
test_vaultwarden_git_crates_failures_atomic
test_vaultwarden_web_happy_path
test_vaultwarden_web_download_failure_atomic
test_vaultwarden_web_pr_branch_and_local_skip
test_mail_mcp_happy_path_and_failures_atomic
test_mail_mcp_cargo_lock_validation_atomic
test_mail_mcp_pr_branch_and_local_skip
test_mcp_auth_proxy_happy_path_and_failures_atomic
test_mcp_auth_proxy_pr_branch_and_local_skip
test_pr_branch_skip_download_updaters
test_pr_branch_orphaned_and_api_fail_download_updaters
test_pr_branch_newer_version_and_manual_run
test_pr_branch_skip_git_tag_updaters
test_updaters_select_latest_template
test_mcpelauncher_all_mode_rollback
test_nightcap_missing_egit_commit_atomic
test_updater_validation_error_hints
echo "All updater tests passed."
