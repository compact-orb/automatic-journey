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
count=0
if [[ -n "${MOCK_GO_COUNT_FILE:-}" ]]; then
    if [[ -f "${MOCK_GO_COUNT_FILE}" ]]; then
        count="$(cat "${MOCK_GO_COUNT_FILE}")"
    fi
    count=$(( count + 1 ))
    printf '%s\n' "${count}" > "${MOCK_GO_COUNT_FILE}"
fi
if [[ "${MOCK_GO_MODE:-}" == "hang" ]]; then
    sleep 5
    exit 0
fi
if [[ -n "${MOCK_GO_FAIL_BELOW:-}" ]] &&
    (( count < MOCK_GO_FAIL_BELOW )); then
    mkdir --parents "${GOMODCACHE}"
    printf 'stale-%d\n' "${count}" > "${GOMODCACHE}/stale-attempt.tmp"
    exit 1
fi
mkdir --parents "${GOMODCACHE}/cache/download"
printf 'module mock\n' > "${GOMODCACHE}/cache/download/mock.mod"
EOF
    chmod +x "${work}/bin/go"

    cat > "${pkg_dir}/mcp-auth-proxy-2.10.0.ebuild" << 'EOF'
EAPI=8
inherit go-module
SRC_URI="
	https://example.invalid/v${PV}.tar.gz -> ${P}.tar.gz
	https://example.invalid/${P}-deps.tar.xz
"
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

test_mcp_auth_proxy_happy_path_and_determinism() {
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
}

test_mcp_auth_proxy_download_failure_atomic() {
    local work="${TMP_DIR}/map-fail"
    local pkg_dir="${work}/repo/net-proxy/mcp-auth-proxy"
    local rel_dir="${work}/release-assets"
    local rc=0

    setup_mcp_auth_proxy_work "${work}"
    cp "${pkg_dir}/Manifest" "${work}/Manifest.orig"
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
    assert_mcp_auth_proxy_atomic_failure "${work}" "download failure"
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

assert_mcp_auth_proxy_atomic_failure() {
    local work="${1}"
    local label="${2}"
    local pkg_dir="${work}/repo/net-proxy/mcp-auth-proxy"
    local rel_dir="${work}/release-assets"

    if [[ ! -f "${pkg_dir}/mcp-auth-proxy-2.10.0.ebuild" || \
        -e "${pkg_dir}/mcp-auth-proxy-2.11.5.ebuild" ]]; then
        fail "${label}: mutated ebuilds on failure"
    fi
    if ! cmp --quiet "${work}/Manifest.orig" "${pkg_dir}/Manifest"; then
        fail "${label}: modified Manifest on failure"
    fi
    if [[ -e "${rel_dir}" ]]; then
        fail "${label}: staged release assets on failure"
    fi
}

test_mcp_auth_proxy_go_mod_download_retries_and_timeout() {
    local work="${TMP_DIR}/map-go-retry"
    local pkg_dir="${work}/repo/net-proxy/mcp-auth-proxy"
    local rel_dir="${work}/release-assets"
    local go_state="${work}/go-attempts"
    local tar_list
    local rc=0

    setup_mcp_auth_proxy_work "${work}"
    CURL_FIXTURES_DIR="${work}/fixtures" \
    MOCK_GO_COUNT_FILE="${go_state}" \
    MOCK_GO_FAIL_BELOW=2 \
    NET_CURL_RETRIES=0 \
    NET_GO_RETRIES=2 \
    NET_GO_TIMEOUT=5 \
    NET_RETRY_DELAY=0 \
    PATH="${work}/bin:${PATH}" \
    RELEASE_ASSETS_DIR="${rel_dir}" \
        "${work}/repo/.scripts/update-mcp-auth-proxy.sh" "v2.11.5" \
        >/dev/null 2>&1 || rc="${?}"

    assert_eq "0" "${rc}" \
        "update-mcp-auth-proxy.sh recovers from transient go mod download"
    assert_eq "2" "$(cat "${go_state}")" \
        "update-mcp-auth-proxy.sh retried go mod download once"
    if [[ ! -f "${pkg_dir}/mcp-auth-proxy-2.11.5.ebuild" ]]; then
        fail "go mod retry recovery did not create new ebuild"
    fi
    tar_list="$(
        tar --list --file="${rel_dir}/mcp-auth-proxy-2.11.5-deps.tar.xz"
    )"
    assert_contains "${tar_list}" "go-mod/cache/download/mock.mod" \
        "deps tarball contains downloaded module after retry"
    assert_not_contains "${tar_list}" "stale-attempt.tmp" \
        "deps tarball excludes stale cache files from failed attempt"
    python3 "${SCRIPT_DIR}/check-manifests.py" "${work}/repo" >/dev/null

    work="${TMP_DIR}/map-go-fail"
    pkg_dir="${work}/repo/net-proxy/mcp-auth-proxy"
    rel_dir="${work}/release-assets"
    go_state="${work}/go-attempts"
    setup_mcp_auth_proxy_work "${work}"
    cp "${pkg_dir}/Manifest" "${work}/Manifest.orig"
    rc=0
    CURL_FIXTURES_DIR="${work}/fixtures" \
    MOCK_GO_COUNT_FILE="${go_state}" \
    MOCK_GO_FAIL_BELOW=5 \
    NET_CURL_RETRIES=0 \
    NET_GO_RETRIES=2 \
    NET_GO_TIMEOUT=5 \
    NET_RETRY_DELAY=0 \
    PATH="${work}/bin:${PATH}" \
    RELEASE_ASSETS_DIR="${rel_dir}" \
        "${work}/repo/.scripts/update-mcp-auth-proxy.sh" "v2.11.5" \
        >/dev/null 2>&1 || rc="${?}"

    assert_eq "1" "${rc}" \
        "update-mcp-auth-proxy.sh fails on persistent go mod download error"
    assert_eq "2" "$(cat "${go_state}")" \
        "update-mcp-auth-proxy.sh stops after NET_GO_RETRIES attempts"
    assert_mcp_auth_proxy_atomic_failure "${work}" \
        "persistent go mod download failure"

    work="${TMP_DIR}/map-go-timeout"
    pkg_dir="${work}/repo/net-proxy/mcp-auth-proxy"
    rel_dir="${work}/release-assets"
    go_state="${work}/go-attempts"
    setup_mcp_auth_proxy_work "${work}"
    cp "${pkg_dir}/Manifest" "${work}/Manifest.orig"
    rc=0
    CURL_FIXTURES_DIR="${work}/fixtures" \
    MOCK_GO_COUNT_FILE="${go_state}" \
    MOCK_GO_MODE="hang" \
    NET_CURL_RETRIES=0 \
    NET_GO_RETRIES=1 \
    NET_GO_TIMEOUT=1 \
    NET_RETRY_DELAY=0 \
    PATH="${work}/bin:${PATH}" \
    RELEASE_ASSETS_DIR="${rel_dir}" \
        "${work}/repo/.scripts/update-mcp-auth-proxy.sh" "v2.11.5" \
        >/dev/null 2>&1 || rc="${?}"

    assert_eq "124" "${rc}" \
        "update-mcp-auth-proxy.sh enforces NET_GO_TIMEOUT"
    assert_eq "1" "$(cat "${go_state}")" \
        "timeout test ran single go mod download attempt"
    assert_mcp_auth_proxy_atomic_failure "${work}" \
        "go mod download timeout failure"
}

test_mcp_auth_proxy_missing_go_and_gomod_guards() {
    local work pkg_dir rel_dir no_go_bin tool out rc

    work="${TMP_DIR}/map-no-go"
    pkg_dir="${work}/repo/net-proxy/mcp-auth-proxy"
    rel_dir="${work}/release-assets"
    no_go_bin="${work}/no-go-bin"
    setup_mcp_auth_proxy_work "${work}"
    cp "${pkg_dir}/Manifest" "${work}/Manifest.orig"
    mkdir --parents "${no_go_bin}"
    for tool in bash dirname env; do
        ln --symbolic "$(command -v "${tool}")" "${no_go_bin}/${tool}"
    done
    ln --symbolic "$(python3 -c 'import sys; print(sys.executable)')" \
        "${no_go_bin}/python3"
    rc=0
    out="$(
        PATH="${no_go_bin}" \
        RELEASE_ASSETS_DIR="${rel_dir}" \
            "${work}/repo/.scripts/update-mcp-auth-proxy.sh" "v2.11.5" 2>&1
    )" || rc="${?}"
    assert_eq "1" "${rc}" "missing go binary exits 1"
    assert_contains "${out}" \
        "Error: go toolchain is required to build deps tarball." \
        "missing go binary logs clear error"
    assert_mcp_auth_proxy_atomic_failure "${work}" "missing go binary"

    work="${TMP_DIR}/map-missing-gomod"
    pkg_dir="${work}/repo/net-proxy/mcp-auth-proxy"
    rel_dir="${work}/release-assets"
    setup_mcp_auth_proxy_work "${work}"
    cp "${pkg_dir}/Manifest" "${work}/Manifest.orig"
    rm --force "${work}/src-stage/mcp-auth-proxy-2.11.5/go.mod"
    tar --create --directory="${work}/src-stage" \
        --file="${work}/fixtures/v2.11.5.tar.gz" --gzip \
        "mcp-auth-proxy-2.11.5"
    rc=0
    out="$(
        CURL_FIXTURES_DIR="${work}/fixtures" \
        NET_CURL_RETRIES=0 \
        NET_RETRY_DELAY=0 \
        PATH="${work}/bin:${PATH}" \
        RELEASE_ASSETS_DIR="${rel_dir}" \
            "${work}/repo/.scripts/update-mcp-auth-proxy.sh" "v2.11.5" 2>&1
    )" || rc="${?}"
    assert_eq "1" "${rc}" "missing go.mod exits 1"
    assert_contains "${out}" "Error: Missing go.mod in" \
        "missing go.mod logs clear error"
    assert_mcp_auth_proxy_atomic_failure "${work}" "missing go.mod"
}

test_mcp_auth_proxy_gomod_directive_and_bdepend_guards() {
    local work pkg_dir rel_dir out rc

    work="${TMP_DIR}/map-missing-go-dir"
    pkg_dir="${work}/repo/net-proxy/mcp-auth-proxy"
    rel_dir="${work}/release-assets"
    setup_mcp_auth_proxy_work "${work}"
    cp "${pkg_dir}/Manifest" "${work}/Manifest.orig"
    printf 'module example.com/mcp-auth-proxy\n' \
        > "${work}/src-stage/mcp-auth-proxy-2.11.5/go.mod"
    tar --create --directory="${work}/src-stage" \
        --file="${work}/fixtures/v2.11.5.tar.gz" --gzip \
        "mcp-auth-proxy-2.11.5"
    rc=0
    out="$(
        CURL_FIXTURES_DIR="${work}/fixtures" \
        NET_CURL_RETRIES=0 \
        NET_RETRY_DELAY=0 \
        PATH="${work}/bin:${PATH}" \
        RELEASE_ASSETS_DIR="${rel_dir}" \
            "${work}/repo/.scripts/update-mcp-auth-proxy.sh" "v2.11.5" 2>&1
    )" || rc="${?}"
    assert_eq "1" "${rc}" "missing go directive exits 1"
    assert_contains "${out}" \
        "Error: Invalid or missing go directive in go.mod:" \
        "missing go directive logs clear error"
    assert_mcp_auth_proxy_atomic_failure "${work}" "missing go directive"

    work="${TMP_DIR}/map-invalid-go-dir"
    pkg_dir="${work}/repo/net-proxy/mcp-auth-proxy"
    rel_dir="${work}/release-assets"
    setup_mcp_auth_proxy_work "${work}"
    cp "${pkg_dir}/Manifest" "${work}/Manifest.orig"
    printf 'module example.com/mcp-auth-proxy\n\ngo invalid\n' \
        > "${work}/src-stage/mcp-auth-proxy-2.11.5/go.mod"
    tar --create --directory="${work}/src-stage" \
        --file="${work}/fixtures/v2.11.5.tar.gz" --gzip \
        "mcp-auth-proxy-2.11.5"
    rc=0
    out="$(
        CURL_FIXTURES_DIR="${work}/fixtures" \
        NET_CURL_RETRIES=0 \
        NET_RETRY_DELAY=0 \
        PATH="${work}/bin:${PATH}" \
        RELEASE_ASSETS_DIR="${rel_dir}" \
            "${work}/repo/.scripts/update-mcp-auth-proxy.sh" "v2.11.5" 2>&1
    )" || rc="${?}"
    assert_eq "1" "${rc}" "invalid go directive exits 1"
    assert_contains "${out}" \
        "Error: Invalid or missing go directive in go.mod:" \
        "invalid go directive logs clear error"
    assert_mcp_auth_proxy_atomic_failure "${work}" "invalid go directive"

    work="${TMP_DIR}/map-missing-bdepend"
    pkg_dir="${work}/repo/net-proxy/mcp-auth-proxy"
    rel_dir="${work}/release-assets"
    setup_mcp_auth_proxy_work "${work}"
    cp "${pkg_dir}/Manifest" "${work}/Manifest.orig"
    printf 'EAPI=8\ninherit go-module\n' \
        > "${pkg_dir}/mcp-auth-proxy-2.10.0.ebuild"
    rc=0
    out="$(
        CURL_FIXTURES_DIR="${work}/fixtures" \
        NET_CURL_RETRIES=0 \
        NET_RETRY_DELAY=0 \
        PATH="${work}/bin:${PATH}" \
        RELEASE_ASSETS_DIR="${rel_dir}" \
            "${work}/repo/.scripts/update-mcp-auth-proxy.sh" "v2.11.5" 2>&1
    )" || rc="${?}"
    assert_eq "1" "${rc}" "missing BDEPEND exits 1"
    assert_contains "${out}" \
        "Error: Failed to update BDEPEND in mcp-auth-proxy-2.11.5.ebuild." \
        "missing BDEPEND logs clear error"
    assert_mcp_auth_proxy_atomic_failure "${work}" "missing BDEPEND"
}

test_update_go_bdepend_direct() {
    local work="${TMP_DIR}/map-direct-bdep"
    local src_dir="${work}/src"
    local ebuild="${work}/mcp-auth-proxy-2.11.5.ebuild"
    local out rc=0

    mkdir --parents "${src_dir}"
    printf 'module example.com/mcp-auth-proxy\n\ngo 1.26.2\n' \
        > "${src_dir}/go.mod"
    printf 'EAPI=8\ninherit go-module\nBDEPEND=">=dev-lang/go-1.25.0"\n' \
        > "${ebuild}"

    out="$(
        # shellcheck source=.scripts/update-mcp-auth-proxy.sh
        source "${SCRIPT_DIR}/update-mcp-auth-proxy.sh"
        update_go_bdepend "${src_dir}" "${ebuild}"
    )"
    assert_contains "${out}" 'Setting BDEPEND=">=dev-lang/go-1.26.2"' \
        "update_go_bdepend logs updated BDEPEND directly"
    assert_contains "$(cat "${ebuild}")" 'BDEPEND=">=dev-lang/go-1.26.2"' \
        "update_go_bdepend rewrites BDEPEND in staged ebuild"

    printf 'EAPI=8\ninherit go-module\n' > "${ebuild}"
    rc=0
    out="$(
        # shellcheck source=.scripts/update-mcp-auth-proxy.sh
        source "${SCRIPT_DIR}/update-mcp-auth-proxy.sh"
        update_go_bdepend "${src_dir}" "${ebuild}" 2>&1
    )" || rc="${?}"
    assert_eq "1" "${rc}" "update_go_bdepend fails when BDEPEND is absent"
    assert_contains "${out}" \
        "Error: Failed to update BDEPEND in mcp-auth-proxy-2.11.5.ebuild." \
        "update_go_bdepend reports missing BDEPEND line"

    printf 'module example.com/mcp-auth-proxy\n\ngo badver\n' \
        > "${src_dir}/go.mod"
    rc=0
    out="$(
        # shellcheck source=.scripts/update-mcp-auth-proxy.sh
        source "${SCRIPT_DIR}/update-mcp-auth-proxy.sh"
        update_go_bdepend "${src_dir}" "${ebuild}" 2>&1
    )" || rc="${?}"
    assert_eq "1" "${rc}" "update_go_bdepend fails on invalid go directive"
    assert_contains "${out}" \
        "Error: Invalid or missing go directive in go.mod:" \
        "update_go_bdepend reports invalid go directive"

    rm --force "${src_dir}/go.mod"
    rc=0
    out="$(
        # shellcheck source=.scripts/update-mcp-auth-proxy.sh
        source "${SCRIPT_DIR}/update-mcp-auth-proxy.sh"
        update_go_bdepend "${src_dir}" "${ebuild}" 2>&1
    )" || rc="${?}"
    assert_eq "1" "${rc}" "update_go_bdepend fails when go.mod is missing"
    assert_contains "${out}" "Error: Missing go.mod in ${src_dir}." \
        "update_go_bdepend reports missing go.mod path"
}

test_stage_release_assets_direct() {
    local work="${TMP_DIR}/map-direct-assets"
    local deps_dist="mcp-auth-proxy-2.11.5-deps.tar.xz"
    local deps_path="${work}/${deps_dist}"
    local rel_dir="${work}/release"
    local out

    mkdir --parents "${work}"
    printf 'mock-deps-tarball\n' > "${deps_path}"

    out="$(
        # shellcheck source=.scripts/update-mcp-auth-proxy.sh
        source "${SCRIPT_DIR}/update-mcp-auth-proxy.sh"
        RELEASE_ASSETS_DIR="${rel_dir}" \
            stage_release_assets "mcp-auth-proxy" "2.11.5" \
                "${deps_path}" "${deps_dist}"
    )"
    assert_contains "${out}" \
        "Staged release asset ${deps_dist} in ${rel_dir}." \
        "stage_release_assets logs staged asset location"
    if ! cmp --quiet "${deps_path}" "${rel_dir}/${deps_dist}"; then
        fail "stage_release_assets did not copy deps tarball intact"
    fi
    local expected_env
    expected_env="$(
        printf 'tag=deps/mcp-auth-proxy-2.11.5\nasset=%s\n' "${deps_dist}"
    )"
    assert_eq "${expected_env}" "$(cat "${rel_dir}/release.env")" \
        "stage_release_assets writes expected release.env"

    out="$(
        # shellcheck source=.scripts/update-mcp-auth-proxy.sh
        source "${SCRIPT_DIR}/update-mcp-auth-proxy.sh"
        env -u RELEASE_ASSETS_DIR bash -c '
            source "${1}/update-mcp-auth-proxy.sh"
            stage_release_assets "mcp-auth-proxy" "2.11.5" "${2}" "${3}"
        ' _ "${SCRIPT_DIR}" "${deps_path}" "${deps_dist}"
    )"
    assert_contains "${out}" \
        "Note: RELEASE_ASSETS_DIR unset; ${deps_dist} was not saved." \
        "stage_release_assets logs unset note"
    local expected_hint="Set RELEASE_ASSETS_DIR to stage it for"
    expected_hint+=" tag deps/mcp-auth-proxy-2.11.5."
    assert_contains "${out}" "${expected_hint}" \
        "stage_release_assets logs unset tag hint"
}

test_update_go_bdepend_direct
test_stage_release_assets_direct
test_mcp_auth_proxy_happy_path_and_determinism
test_mcp_auth_proxy_download_failure_atomic
test_mcp_auth_proxy_unset_release_assets_dir
test_mcp_auth_proxy_pr_branch_and_local_skip
test_mcp_auth_proxy_go_mod_download_retries_and_timeout
test_mcp_auth_proxy_missing_go_and_gomod_guards
test_mcp_auth_proxy_gomod_directive_and_bdepend_guards
echo "All update-mcp-auth-proxy tests passed."
