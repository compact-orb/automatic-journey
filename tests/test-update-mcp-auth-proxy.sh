#!/usr/bin/env bash
# Offline unit tests for .scripts/update-mcp-auth-proxy.sh.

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

test_mcp_auth_proxy_unset_release_assets_dir() {
    local work="${TMP_DIR}/map-unset-rel"
    local pkg_dir="${work}/repo/net-proxy/mcp-auth-proxy"
    local out manifest_content
    local rc=0

    setup_mcp_auth_proxy_work "${work}"

    out="$(
        env -u RELEASE_ASSETS_DIR \
            CURL_FIXTURES_DIR="${work}/fixtures" \
            NET_CURL_RETRIES=0 \
            NET_RETRY_DELAY=0 \
            PATH="${work}/bin:${PATH}" \
            "${work}/repo/.scripts/update-mcp-auth-proxy.sh" "v2.11.5"
    )" || rc="${?}"

    assert_eq "0" "${rc}" \
        "update-mcp-auth-proxy.sh succeeds with RELEASE_ASSETS_DIR unset"
    assert_contains "${out}" \
        "Note: RELEASE_ASSETS_DIR unset; mcp-auth-proxy-2.11.5-deps.tar.xz" \
        "unset RELEASE_ASSETS_DIR explains tarball was not saved"
    assert_contains "${out}" "was not saved." \
        "unset RELEASE_ASSETS_DIR explicitly notes file was not saved"
    local stage_hint="Set RELEASE_ASSETS_DIR to stage it for"
    stage_hint+=" tag deps/mcp-auth-proxy-2.11.5."
    assert_contains "${out}" "${stage_hint}" \
        "unset RELEASE_ASSETS_DIR instructs how to stage for deps tag"
    if [[ -e "${pkg_dir}/mcp-auth-proxy-2.10.0.ebuild" ]]; then
        fail "unset RELEASE_ASSETS_DIR did not remove old ebuild"
    fi
    if [[ ! -f "${pkg_dir}/mcp-auth-proxy-2.11.5.ebuild" ]]; then
        fail "unset RELEASE_ASSETS_DIR did not create new ebuild"
    fi
    manifest_content="$(cat "${pkg_dir}/Manifest")"
    assert_contains "${manifest_content}" \
        "DIST mcp-auth-proxy-2.11.5-deps.tar.xz " \
        "unset RELEASE_ASSETS_DIR still updates Manifest deps entry"
    python3 "${SCRIPT_DIR}/check-manifests.py" "${work}/repo" >/dev/null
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

test_mcp_auth_proxy_happy_path_and_failures_atomic
test_mcp_auth_proxy_unset_release_assets_dir
test_mcp_auth_proxy_pr_branch_and_local_skip
echo "All update-mcp-auth-proxy tests passed."
