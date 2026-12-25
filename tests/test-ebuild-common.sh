#!/usr/bin/env bash
# Offline unit tests for ebuild-common.sh and lib-net.sh helpers.

set -euo pipefail

TESTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${TESTS_DIR}/.." && pwd)"
SCRIPT_DIR="${REPO_ROOT}/.scripts"

# shellcheck source=tests/lib/assert.sh
source "${TESTS_DIR}/lib/assert.sh"
# shellcheck source=tests/lib/mock-curl.sh
source "${TESTS_DIR}/lib/mock-curl.sh"
# shellcheck source=tests/lib/mock-gh.sh
source "${TESTS_DIR}/lib/mock-gh.sh"
# shellcheck source=tests/lib/mock-git.sh
source "${TESTS_DIR}/lib/mock-git.sh"
# shellcheck source=.scripts/ebuild-common.sh
source "${SCRIPT_DIR}/ebuild-common.sh"

TMP_DIR="$(mktemp --directory)"
trap 'rm --force --recursive "${TMP_DIR}"' EXIT

test_ebuild_is_up_to_date() {
    local pkg_dir="${TMP_DIR}/windscribe-bin"
    mkdir --parents "${pkg_dir}"
    : > "${pkg_dir}/windscribe-bin-2.25.8-r1.ebuild"

    if ! ebuild_is_up_to_date "${pkg_dir}" "windscribe-bin" "2.25.8"; then
        fail "expected revisioned ebuild -r1 to match target version"
    fi
    if ebuild_is_up_to_date "${pkg_dir}" "windscribe-bin" "2.25.9"; then
        fail "unexpected match for newer version 2.25.9"
    fi
    if ebuild_is_up_to_date "${pkg_dir}" "windscribe-bin" "2.25"; then
        fail "unexpected prefix match for version 2.25"
    fi

    : > "${pkg_dir}/windscribe-bin-2.26.0.ebuild"
    if ! ebuild_is_up_to_date "${pkg_dir}" "windscribe-bin" "2.26.0"; then
        fail "expected exact ebuild to match target version"
    fi
}

test_resolve_tag_commit() {
    local sha_tag="1111111111111111111111111111111111111111"
    local sha_peeled="2222222222222222222222222222222222222222"
    local sha_direct="3333333333333333333333333333333333333333"
    local actual_sha

    actual_sha="$(
        net_git_ls_remote() {
            printf '%s\trefs/tags/v1.0.0\n' "${sha_tag}"
            printf '%s\trefs/tags/v1.0.0^{}\n' "${sha_peeled}"
        }
        resolve_tag_commit "https://example.invalid/repo" "v1.0.0"
    )"
    assert_eq "${sha_peeled}" "${actual_sha}" "resolve_tag_commit peeled"

    actual_sha="$(
        net_git_ls_remote() {
            printf '%s\trefs/tags/v1.0.0\n' "${sha_direct}"
        }
        resolve_tag_commit "https://example.invalid/repo" "v1.0.0"
    )"
    assert_eq "${sha_direct}" "${actual_sha}" "resolve_tag_commit direct"

    if (
        net_git_ls_remote() { printf ''; }
        resolve_tag_commit "https://example.invalid/repo" "v1.0.0"
    ) >/dev/null 2>&1; then
        fail "resolve_tag_commit should fail on empty output"
    fi
}

test_rewrite_ebuild_var() {
    local sample="${TMP_DIR}/rewrite-sample.ebuild"
    local rc=0

    cat > "${sample}" << 'EOF'
EAPI=8
BDEPEND=">=dev-lang/go-1.25.0"
RUST_MIN_VER="1.90.0"
EOF

    rewrite_ebuild_var "${sample}" \
        '^BDEPEND=">=dev-lang/go-[^"]*"' \
        'BDEPEND=">=dev-lang/go-1.26.2"'
    assert_contains "$(cat "${sample}")" 'BDEPEND=">=dev-lang/go-1.26.2"' \
        "rewrite_ebuild_var rewrites slash-bearing variable in place"
    assert_contains "$(cat "${sample}")" 'RUST_MIN_VER="1.90.0"' \
        "rewrite_ebuild_var preserves unrelated lines"

    rewrite_ebuild_var "${sample}" \
        '^RUST_MIN_VER=".*"' \
        'RUST_MIN_VER="1.99.0"' \
        'RUST_MIN_VER="1.99.0"'
    assert_contains "$(cat "${sample}")" 'RUST_MIN_VER="1.99.0"' \
        "rewrite_ebuild_var supports explicit expected verification string"

    rc=0
    rewrite_ebuild_var "${sample}" \
        '^MISSING_VAR=".*"' \
        'MISSING_VAR="1.0"' >/dev/null 2>&1 || rc="${?}"
    assert_eq "1" "${rc}" \
        "rewrite_ebuild_var returns 1 when pattern does not match"

    rc=0
    rewrite_ebuild_var "${TMP_DIR}/nonexistent.ebuild" \
        '^EAPI=.*' 'EAPI=8' >/dev/null 2>&1 || rc="${?}"
    assert_eq "1" "${rc}" \
        "rewrite_ebuild_var returns 1 when target file is missing"
}

test_pin_egit_commit() {
    local sha="2222222222222222222222222222222222222222"
    local good_ebuild="${TMP_DIR}/good.ebuild"
    local bad_ebuild="${TMP_DIR}/bad.ebuild"
    local custom_ebuild="${TMP_DIR}/staged-nightcap.ebuild"
    local err_out=""
    local rc=0

    printf 'EAPI=8\nEGIT_COMMIT="0000000000000000000000000000000000000000"\n' \
        > "${good_ebuild}"
    pin_egit_commit "${good_ebuild}" "${sha}"
    assert_contains "$(cat "${good_ebuild}")" "EGIT_COMMIT=\"${sha}\"" \
        "pin_egit_commit updates EGIT_COMMIT"

    printf 'EAPI=8\n' > "${bad_ebuild}"
    rc=0
    err_out="$(pin_egit_commit "${bad_ebuild}" "${sha}" 2>&1)" || rc="${?}"
    assert_eq "1" "${rc}" \
        "pin_egit_commit should fail when EGIT_COMMIT is absent"
    assert_contains "${err_out}" \
        "Error: Failed to pin EGIT_COMMIT in bad.ebuild." \
        "pin_egit_commit logs basename by default on error"
    assert_not_contains "${err_out}" "${TMP_DIR}" \
        "pin_egit_commit does not log deleted temp directory path"
    if [[ -e "${bad_ebuild}" ]]; then
        fail "pin_egit_commit should remove unpinned ebuild on error"
    fi

    local custom_label="games-util/nightcap/nightcap-1.0.0.ebuild"
    printf 'EAPI=8\n' > "${custom_ebuild}"
    rc=0
    err_out="$(
        pin_egit_commit "${custom_ebuild}" "${sha}" "${custom_label}" 2>&1
    )" || rc="${?}"
    assert_eq "1" "${rc}" \
        "pin_egit_commit fails with custom display name when EGIT_COMMIT absent"
    assert_contains "${err_out}" \
        "Error: Failed to pin EGIT_COMMIT in ${custom_label}." \
        "pin_egit_commit logs optional display name on error"
    assert_not_contains "${err_out}" "${TMP_DIR}" \
        "pin_egit_commit with display name omits temp directory path"
    if [[ -e "${custom_ebuild}" ]]; then
        fail "pin_egit_commit with display name removes unpinned ebuild"
    fi
}

test_local_dist_manifest_entry() {
    local sample_path="${TMP_DIR}/local-sample-1.0.tar.xz"
    local actual_dist
    local expected_dist

    printf 'local-sample-payload' > "${sample_path}"

    actual_dist="$(
        local_dist_manifest_entry "${sample_path}" "custom-1.0.tar.xz"
    )"
    expected_dist="$(
        expected_dist_line "${sample_path}" "custom-1.0.tar.xz"
    )"
    assert_eq "${expected_dist}" "${actual_dist}" \
        "local_dist_manifest_entry explicit dist name"

    actual_dist="$(local_dist_manifest_entry "${sample_path}")"
    expected_dist="$(
        expected_dist_line "${sample_path}" "local-sample-1.0.tar.xz"
    )"
    assert_eq "${expected_dist}" "${actual_dist}" \
        "local_dist_manifest_entry default basename"

    if local_dist_manifest_entry "${TMP_DIR}/missing-local.tar.xz" \
        "missing-local.tar.xz" >/dev/null 2>&1; then
        fail "local_dist_manifest_entry should fail for missing file"
    fi
}

test_dist_manifest_entry() {
    local bin_dir="${TMP_DIR}/bin-dist"
    local sample_path="${TMP_DIR}/sample-1.0.tar.gz"
    local actual_dist
    local expected_dist

    install_mock_curl "${bin_dir}"

    actual_dist="$(
        CURL_STATIC_BODY="sample-payload" \
        NET_CURL_RETRIES=0 \
        NET_RETRY_DELAY=0 \
        PATH="${bin_dir}:${PATH}" \
            dist_manifest_entry "https://example.invalid/sample.tar.gz" \
                "${sample_path}" "sample-1.0.tar.gz"
    )"
    expected_dist="$(expected_dist_line "${sample_path}" "sample-1.0.tar.gz")"
    assert_eq "${expected_dist}" "${actual_dist}" "dist_manifest_entry"

    if CURL_SHOULD_FAIL=1 \
        NET_CURL_RETRIES=0 \
        NET_RETRY_DELAY=0 \
        PATH="${bin_dir}:${PATH}" \
            dist_manifest_entry "https://example.invalid/fail.tar.gz" \
                "${TMP_DIR}/missing.tar.gz" "fail.tar.gz" \
                >/dev/null 2>&1; then
        fail "dist_manifest_entry should fail when curl fails"
    fi
}

test_widevine_manifest_entry() {
    local bin_dir="${TMP_DIR}/bin-wv"
    local sample_path="${TMP_DIR}/libwidevinecdm.so"
    local actual_dist expected_dist b2 dist_name

    install_mock_curl "${bin_dir}"

    actual_dist="$(
        CURL_STATIC_BODY="widevine-sample-payload" \
        NET_CURL_RETRIES=0 \
        NET_RETRY_DELAY=0 \
        PATH="${bin_dir}:${PATH}" \
            widevine_manifest_entry \
                "https://example.invalid/libwidevinecdm.so" \
                "${sample_path}"
    )"
    b2="$(b2sum "${sample_path}" | awk '{print $1}')"
    dist_name="libwidevinecdm-${b2:0:16}.so"
    expected_dist="$(expected_dist_line "${sample_path}" "${dist_name}")"
    assert_eq "${expected_dist}" "${actual_dist}" \
        "widevine_manifest_entry derives 16-char BLAKE2B distfile name"
}

test_extract_version() {
    local p1="net-vpn/windscribe-bin/windscribe-bin-2.25.8-r1.ebuild"
    local p2="games-util/mcpelauncher-ui-qt/"
    p2+="mcpelauncher-ui-qt-1.1.0-r2.ebuild"
    local p3="net-vpn/amneziawg-modules/"
    p3+="amneziawg-modules-1.0.20250521_p1.ebuild"

    assert_eq "2.25.8-r1" \
        "$(extract_version "net-vpn/windscribe-bin" "${p1}")" \
        "extract_version windscribe revisioned"
    assert_eq "1.1.0-r2" \
        "$(extract_version "games-util/mcpelauncher-ui-qt/" "${p2}")" \
        "extract_version hyphenated pkg revisioned"
    assert_eq "1.0.20250521_p1" \
        "$(extract_version "net-vpn/amneziawg-modules" "${p3}")" \
        "extract_version patch version"
}

test_net_curl_flags_and_http_rejection() {
    local bin_dir="${TMP_DIR}/bin-net-curl"
    local args_log="${TMP_DIR}/curl-args.log"
    local required_flag

    install_mock_curl "${bin_dir}"

    CURL_ARGS_LOG="${args_log}" \
    PATH="${bin_dir}:${PATH}" \
        net_curl --location "https://example.invalid/file"

    for required_flag in \
        "--connect-timeout" \
        "--max-time" \
        "--proto" \
        "=https" \
        "--proto-redir" \
        "--retry-all-errors" \
        "--tlsv1.2"; do
        if ! grep --fixed-strings --line-regexp --quiet -- "${required_flag}" \
            "${args_log}"; then
            fail "net_curl missing expected flag: ${required_flag}"
        fi
    done

    if NET_CURL_RETRIES=0 net_curl "http://127.0.0.1:1/insecure" \
        >/dev/null 2>&1; then
        fail "net_curl should reject plain http:// URLs"
    fi
}

test_net_git_ls_remote_retry() {
    local bin_dir="${TMP_DIR}/bin-net-git"
    local state_file="${TMP_DIR}/git-attempts"
    local env_log="${TMP_DIR}/git-ls-remote-env.log"
    local out

    install_mock_git "${bin_dir}"

    out="$(
        MOCK_GIT_COUNT_FILE="${state_file}" \
        MOCK_GIT_ENV_LOG="${env_log}" \
        MOCK_GIT_FAIL_BELOW=2 \
        MOCK_GIT_STDOUT='deadbeef\trefs/heads/main\n' \
        NET_GIT_RETRIES=3 \
        NET_RETRY_DELAY=0 \
        PATH="${bin_dir}:${PATH}" \
            net_git_ls_remote "https://example.invalid/repo.git" HEAD \
            2>/dev/null
    )"
    assert_contains "${out}" "deadbeef" \
        "net_git_ls_remote returns mocked ref after retry"
    assert_eq "2" "$(cat "${state_file}")" \
        "net_git_ls_remote retries once before succeeding"
    assert_contains "$(cat "${env_log}")" "prompt=0|limit=1000|time=30" \
        "net_git_ls_remote sets prompt and low-speed env vars"
}

test_net_git_and_net_gh() {
    local bin_dir="${TMP_DIR}/bin-net-git-gh"
    local git_env_log="${TMP_DIR}/net-git-env.log"
    local gh_state="${TMP_DIR}/gh-attempts"
    local out rc=0

    install_mock_git "${bin_dir}"
    install_mock_gh "${bin_dir}"

    MOCK_GIT_ENV_LOG="${git_env_log}" \
    MOCK_GIT_ENV_OVERWRITE=1 \
    MOCK_GIT_NO_EXEC=1 \
    PATH="${bin_dir}:${PATH}" \
        net_git status --short
    assert_contains "$(cat "${git_env_log}")" \
        "prompt=0|limit=1000|time=30|" \
        "net_git sets default low-speed limits"
    assert_contains "$(cat "${git_env_log}")" "args=status --short" \
        "net_git passes arguments through"

    GIT_HTTP_LOW_SPEED_LIMIT=2048 \
    GIT_HTTP_LOW_SPEED_TIME=45 \
    MOCK_GIT_ENV_LOG="${git_env_log}" \
    MOCK_GIT_ENV_OVERWRITE=1 \
    MOCK_GIT_NO_EXEC=1 \
    PATH="${bin_dir}:${PATH}" \
        net_git fetch origin
    assert_contains "$(cat "${git_env_log}")" \
        "prompt=0|limit=2048|time=45|" \
        "net_git honors custom low-speed limits"
    assert_contains "$(cat "${git_env_log}")" "args=fetch origin" \
        "net_git passes fetch arguments through"

    rm --force "${gh_state}"
    out="$(
        MOCK_GH_COUNT_FILE="${gh_state}" \
        MOCK_GH_FAIL_BELOW=2 \
        MOCK_GH_OK_TEMPLATE="gh-ok-%d" \
        NET_GH_RETRIES=3 \
        NET_GH_TIMEOUT=5 \
        NET_RETRY_DELAY=0 \
        PATH="${bin_dir}:${PATH}" \
            net_gh api repos/example/repo 2>/dev/null
    )"
    assert_eq "gh-ok-2" "${out}" "net_gh recovers after transient failure"
    assert_eq "2" "$(cat "${gh_state}")" "net_gh retries once"

    rm --force "${gh_state}"
    rc=0
    MOCK_GH_COUNT_FILE="${gh_state}" \
    MOCK_GH_FAIL_BELOW=2 \
    MOCK_GH_OK_TEMPLATE="gh-ok-%d" \
    NET_GH_RETRIES=1 \
    NET_GH_TIMEOUT=5 \
    NET_RETRY_DELAY=0 \
    PATH="${bin_dir}:${PATH}" \
        net_gh api repos/example/repo >/dev/null 2>&1 || rc="${?}"
    assert_eq "1" "${rc}" "net_gh returns exit code when retries exhausted"
    assert_eq "1" "$(cat "${gh_state}")" \
        "net_gh stops after NET_GH_RETRIES attempts"

    rm --force "${gh_state}"
    rc=0
    MOCK_GH_COUNT_FILE="${gh_state}" \
    MOCK_GH_MODE="hang" \
    NET_GH_RETRIES=1 \
    NET_GH_TIMEOUT=1 \
    NET_RETRY_DELAY=0 \
    PATH="${bin_dir}:${PATH}" \
        net_gh api repos/example/repo >/dev/null 2>&1 || rc="${?}"
    assert_eq "124" "${rc}" "net_gh enforces per-attempt timeout"

    rm --force "${gh_state}"
    rc=0
    MOCK_GH_COUNT_FILE="${gh_state}" \
    MOCK_GH_FAIL_BELOW=2 \
    NET_GH_TIMEOUT=5 \
    PATH="${bin_dir}:${PATH}" \
        net_gh_once api repos/example/repo >/dev/null 2>&1 || rc="${?}"
    assert_eq "1" "${rc}" "net_gh_once returns single-attempt failure"
    assert_eq "1" "$(cat "${gh_state}")" \
        "net_gh_once runs gh only once without retrying"

    rm --force "${gh_state}"
    rc=0
    MOCK_GH_COUNT_FILE="${gh_state}" \
    MOCK_GH_MODE="hang" \
    NET_GH_TIMEOUT=1 \
    PATH="${bin_dir}:${PATH}" \
        net_gh_once api repos/example/repo >/dev/null 2>&1 || rc="${?}"
    assert_eq "124" "${rc}" "net_gh_once enforces NET_GH_TIMEOUT"
}

test_net_go() {
    local bin_dir="${TMP_DIR}/bin-net-go"
    local go_state="${TMP_DIR}/go-attempts"
    local out rc=0

    mkdir --parents "${bin_dir}"
    cat << 'EOF' > "${bin_dir}/go"
#!/usr/bin/env bash
set -euo pipefail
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
    exit 1
fi
printf 'go-ok-%d\n' "${count}"
EOF
    chmod +x "${bin_dir}/go"

    rm --force "${go_state}"
    out="$(
        MOCK_GO_COUNT_FILE="${go_state}" \
        MOCK_GO_FAIL_BELOW=2 \
        NET_GO_RETRIES=3 \
        NET_GO_TIMEOUT=5 \
        NET_RETRY_DELAY=0 \
        PATH="${bin_dir}:${PATH}" \
            net_go mod download 2>/dev/null
    )"
    assert_eq "go-ok-2" "${out}" "net_go recovers after transient failure"
    assert_eq "2" "$(cat "${go_state}")" "net_go retries once"

    rm --force "${go_state}"
    rc=0
    MOCK_GO_COUNT_FILE="${go_state}" \
    MOCK_GO_FAIL_BELOW=3 \
    NET_GO_RETRIES=2 \
    NET_GO_TIMEOUT=5 \
    NET_RETRY_DELAY=0 \
    PATH="${bin_dir}:${PATH}" \
        net_go mod download >/dev/null 2>&1 || rc="${?}"
    assert_eq "1" "${rc}" "net_go returns exit code on retry exhaustion"
    assert_eq "2" "$(cat "${go_state}")" \
        "net_go stops after NET_GO_RETRIES attempts"

    rm --force "${go_state}"
    rc=0
    MOCK_GO_COUNT_FILE="${go_state}" \
    MOCK_GO_MODE="hang" \
    NET_GO_RETRIES=1 \
    NET_GO_TIMEOUT=1 \
    NET_RETRY_DELAY=0 \
    PATH="${bin_dir}:${PATH}" \
        net_go mod download >/dev/null 2>&1 || rc="${?}"
    assert_eq "124" "${rc}" "net_go enforces per-attempt timeout"

    rm --force "${go_state}"
    rc=0
    MOCK_GO_COUNT_FILE="${go_state}" \
    MOCK_GO_FAIL_BELOW=2 \
    NET_GO_TIMEOUT=5 \
    PATH="${bin_dir}:${PATH}" \
        net_go_once mod download >/dev/null 2>&1 || rc="${?}"
    assert_eq "1" "${rc}" "net_go_once returns single-attempt failure"
    assert_eq "1" "$(cat "${go_state}")" \
        "net_go_once runs go only once without retrying"

    rm --force "${go_state}"
    rc=0
    MOCK_GO_COUNT_FILE="${go_state}" \
    MOCK_GO_MODE="hang" \
    NET_GO_TIMEOUT=1 \
    PATH="${bin_dir}:${PATH}" \
        net_go_once mod download >/dev/null 2>&1 || rc="${?}"
    assert_eq "124" "${rc}" "net_go_once enforces NET_GO_TIMEOUT"

    rm --force "${go_state}"
    out="$(
        MOCK_GO_COUNT_FILE="${go_state}" \
        NET_GO_TIMEOUT=0 \
        PATH="${bin_dir}:${PATH}" \
            net_go_once mod download
    )"
    assert_eq "go-ok-1" "${out}" \
        "net_go_once succeeds with NET_GO_TIMEOUT=0"
}

test_select_latest_ebuild() {
    local d_num="${TMP_DIR}/sel-num"
    local d_rev="${TMP_DIR}/sel-rev"
    local d_suf="${TMP_DIR}/sel-suf"
    local d_live="${TMP_DIR}/sel-live"
    local d_only_live="${TMP_DIR}/sel-only-live"
    local d_pfx="${TMP_DIR}/sel-pfx"
    local d_empty="${TMP_DIR}/sel-empty"
    local flag
    local help_out
    local silent_out
    local rc=0

    mkdir --parents "${d_num}" "${d_rev}" "${d_suf}" \
        "${d_live}" "${d_only_live}" "${d_pfx}" "${d_empty}"

    : > "${d_num}/foo-1.9.0.ebuild"
    : > "${d_num}/foo-1.10.0.ebuild"
    assert_eq "${d_num}/foo-1.10.0.ebuild" \
        "$(select_latest_ebuild "${d_num}" "foo")" \
        "select_latest_ebuild multi-digit numeric version"

    : > "${d_rev}/windscribe-bin-2.25.8.ebuild"
    : > "${d_rev}/windscribe-bin-2.25.8-r1.ebuild"
    assert_eq "${d_rev}/windscribe-bin-2.25.8-r1.ebuild" \
        "$(select_latest_ebuild "${d_rev}" "windscribe-bin")" \
        "select_latest_ebuild revision -r1 over base"

    : > "${d_rev}/windscribe-bin-2.25.8-r10.ebuild"
    assert_eq "${d_rev}/windscribe-bin-2.25.8-r10.ebuild" \
        "$(select_latest_ebuild "${d_rev}" "windscribe-bin")" \
        "select_latest_ebuild revision -r10 over -r1"

    : > "${d_suf}/bar-1.0.0_alpha1.ebuild"
    : > "${d_suf}/bar-1.0.0_beta1.ebuild"
    : > "${d_suf}/bar-1.0.0_pre1.ebuild"
    : > "${d_suf}/bar-1.0.0_rc1.ebuild"
    : > "${d_suf}/bar-1.0.0.ebuild"
    assert_eq "${d_suf}/bar-1.0.0.ebuild" \
        "$(select_latest_ebuild "${d_suf}" "bar")" \
        "select_latest_ebuild release over pre-releases"

    : > "${d_suf}/bar-1.0.0_p1.ebuild"
    assert_eq "${d_suf}/bar-1.0.0_p1.ebuild" \
        "$(select_latest_ebuild "${d_suf}" "bar")" \
        "select_latest_ebuild patchlevel _p1 over release"

    : > "${d_live}/baz-1.0.0.ebuild"
    : > "${d_live}/baz-9999.ebuild"
    : > "${d_live}/baz-1.9999.ebuild"
    assert_eq "${d_live}/baz-1.0.0.ebuild" \
        "$(select_latest_ebuild "${d_live}" "baz")" \
        "select_latest_ebuild excludes 9999 when versioned exists"

    : > "${d_only_live}/baz-9999.ebuild"
    assert_eq "${d_only_live}/baz-9999.ebuild" \
        "$(select_latest_ebuild "${d_only_live}" "baz")" \
        "select_latest_ebuild falls back to 9999 if only live"

    : > "${d_pfx}/mcpelauncher-1.0.0.ebuild"
    : > "${d_pfx}/mcpelauncher-ui-qt-2.0.0.ebuild"
    assert_eq "${d_pfx}/mcpelauncher-1.0.0.ebuild" \
        "$(select_latest_ebuild "${d_pfx}" "mcpelauncher")" \
        "select_latest_ebuild ignores unrelated hyphenated pkg"

    if select_latest_ebuild "${d_empty}" "foo" >/dev/null 2>&1; then
        fail "select_latest_ebuild should fail on empty directory"
    fi
    if select_latest_ebuild "${TMP_DIR}/missing" "foo" >/dev/null 2>&1; then
        fail "select_latest_ebuild should fail on missing directory"
    fi

    for flag in --help -h; do
        rc=0
        help_out="$(
            python3 "${SCRIPT_DIR}/select-latest-ebuild.py" "${flag}" 2>&1
        )" || rc="${?}"
        assert_eq "0" "${rc}" \
            "select-latest-ebuild.py ${flag} exits 0"
        assert_contains "${help_out}" "usage: select-latest-ebuild.py" \
            "select-latest-ebuild.py ${flag} prints usage"
        assert_contains "${help_out}" "target_dir" \
            "select-latest-ebuild.py ${flag} documents target_dir"
        assert_contains "${help_out}" "pkg_name" \
            "select-latest-ebuild.py ${flag} documents pkg_name"
    done

    rc=0
    silent_out="$(
        python3 "${SCRIPT_DIR}/select-latest-ebuild.py" \
            "${d_empty}" "foo" 2>&1
    )" || rc="${?}"
    assert_eq "1" "${rc}" "select-latest-ebuild.py empty dir exits 1"
    assert_eq "" "${silent_out}" "select-latest-ebuild.py empty dir is silent"

    rc=0
    silent_out="$(
        python3 "${SCRIPT_DIR}/select-latest-ebuild.py" \
            "${TMP_DIR}/missing" "foo" 2>&1
    )" || rc="${?}"
    assert_eq "1" "${rc}" "select-latest-ebuild.py missing dir exits 1"
    assert_eq "" "${silent_out}" \
        "select-latest-ebuild.py missing dir is silent"

    rc=0
    silent_out="$(
        python3 "${SCRIPT_DIR}/select-latest-ebuild.py" \
            "${d_pfx}" "nonexistent" 2>&1
    )" || rc="${?}"
    assert_eq "1" "${rc}" "select-latest-ebuild.py non-matching dir exits 1"
    assert_eq "" "${silent_out}" \
        "select-latest-ebuild.py non-matching dir is silent"
}

test_net_retry() {
    local bin_dir="${TMP_DIR}/bin-net-retry"
    local state_file="${TMP_DIR}/net-retry-attempts"
    local out
    local rc=0

    mkdir --parents "${bin_dir}"
    cat << EOF > "${bin_dir}/flaky-cmd"
#!/usr/bin/env bash
set -euo pipefail
count=0
if [[ -f "${state_file}" ]]; then
    count="\$(cat "${state_file}")"
fi
count=\$(( count + 1 ))
printf '%s\n' "\${count}" > "${state_file}"
if (( count < 3 )); then
    exit 7
fi
printf 'recovered\n'
EOF
    chmod +x "${bin_dir}/flaky-cmd"

    out="$(
        NET_GIT_RETRIES=3 \
        NET_RETRY_DELAY=0 \
        PATH="${bin_dir}:${PATH}" \
            net_retry flaky-cmd 2>/dev/null
    )"
    assert_eq "recovered" "${out}" "net_retry returns stdout after retries"
    assert_eq "3" "$(cat "${state_file}")" "net_retry runs until success"

    rm --force "${state_file}"
    NET_GIT_RETRIES=2 \
    NET_RETRY_DELAY=0 \
    PATH="${bin_dir}:${PATH}" \
        net_retry flaky-cmd >/dev/null 2>&1 || rc="${?}"
    assert_eq "7" "${rc}" "net_retry returns command exit code on exhaustion"
    assert_eq "2" "$(cat "${state_file}")" \
        "net_retry stops after NET_GIT_RETRIES attempts"

    local fn_state="${TMP_DIR}/net-retry-fn-attempts"
    local fn_after="${TMP_DIR}/net-retry-fn-after"
    _test_net_retry_multi_cmd() {
        local count=0
        if [[ -f "${fn_state}" ]]; then
            count="$(cat "${fn_state}")"
        fi
        count=$(( count + 1 ))
        printf '%s\n' "${count}" > "${fn_state}"
        if (( count < 3 )); then
            (exit 9) || return
        fi
        printf 'reached-%d\n' "${count}" >> "${fn_after}"
        printf 'fn-recovered\n'
    }

    rm --force "${fn_state}" "${fn_after}"
    out="$(
        NET_GIT_RETRIES=3 \
        NET_RETRY_DELAY=0 \
            net_retry _test_net_retry_multi_cmd 2>/dev/null
    )"
    assert_eq "fn-recovered" "${out}" \
        "net_retry recovers multi-command shell function"
    assert_eq "3" "$(cat "${fn_state}")" \
        "net_retry retries multi-command shell function until success"
    assert_eq "reached-3" "$(cat "${fn_after}")" \
        "guarded multi-command function skips trailing commands on failure"

    rm --force "${fn_state}" "${fn_after}"
    rc=0
    NET_GIT_RETRIES=2 \
    NET_RETRY_DELAY=0 \
        net_retry _test_net_retry_multi_cmd >/dev/null 2>&1 || rc="${?}"
    assert_eq "9" "${rc}" \
        "net_retry propagates multi-command function exit code"
    assert_eq "2" "$(cat "${fn_state}")" \
        "net_retry exhausts multi-command function attempts"
    if [[ -e "${fn_after}" ]]; then
        fail "guarded multi-command function must not run trailing command"
    fi

    local stop_err
    rm --force "${state_file}"
    rc=0
    stop_err="$(
        NET_GIT_RETRIES=3 \
        NET_RETRY_DELAY=0 \
        NET_RETRY_STOP_RC=7 \
        PATH="${bin_dir}:${PATH}" \
            net_retry flaky-cmd 2>&1
    )" || rc="${?}"
    assert_eq "7" "${rc}" \
        "net_retry returns NET_RETRY_STOP_RC immediately"
    assert_eq "1" "$(cat "${state_file}")" \
        "net_retry stops after first attempt on NET_RETRY_STOP_RC"
    assert_eq "" "${stop_err}" \
        "net_retry emits no retry warning on NET_RETRY_STOP_RC"

    rm --force "${state_file}"
    out="$(
        NET_GIT_RETRIES=3 \
        NET_RETRY_DELAY=0 \
        NET_RETRY_STOP_RC=99 \
        PATH="${bin_dir}:${PATH}" \
            net_retry flaky-cmd 2>/dev/null
    )"
    assert_eq "recovered" "${out}" \
        "net_retry still retries when exit code differs from NET_RETRY_STOP_RC"
    assert_eq "3" "$(cat "${state_file}")" \
        "net_retry runs until success when NET_RETRY_STOP_RC does not match"
}

test_parse_updater_args() {
    local output
    local rc=0

    dummy_usage() {
        printf 'Usage: dummy [options] [args]\n'
    }

    output="$(parse_updater_args dummy_usage --help)"
    assert_eq "Usage: dummy [options] [args]" "${output}" \
        "parse_updater_args --help prints usage"

    output="$(parse_updater_args dummy_usage -h)"
    assert_eq "Usage: dummy [options] [args]" "${output}" \
        "parse_updater_args -h prints usage"

    output="$(parse_updater_args dummy_usage --bad-flag 2>&1)" || rc="${?}"
    assert_eq "1" "${rc}" "parse_updater_args rejects unknown option"
    assert_contains "${output}" "Unknown option: --bad-flag" \
        "parse_updater_args reports unknown option"
    assert_contains "${output}" "Usage:" \
        "parse_updater_args prints usage on error"

    parse_updater_args dummy_usage -- -v1.0.0 extra
    assert_eq "2" "${#UPDATER_ARGS[@]}" \
        "parse_updater_args preserves args after --"
    assert_eq "-v1.0.0" "${UPDATER_ARGS[0]}" \
        "parse_updater_args keeps dashed arg after --"
    assert_eq "extra" "${UPDATER_ARGS[1]}" \
        "parse_updater_args keeps trailing positional arg"
}

test_latest_git_tag() {
    local actual_tag

    actual_tag="$(
        net_git_ls_remote() {
            printf 'aaa\trefs/tags/v1.9.0\n'
            printf 'bbb\trefs/tags/v1.10.0\n'
            printf 'ccc\trefs/tags/v1X20.0\n'
            printf 'ddd\trefs/tags/v2.0.0-rc1\n'
        }
        latest_git_tag "https://example.invalid/repo" '^v[0-9]+(\.[0-9]+)+$'
    )"
    assert_eq "v1.10.0" "${actual_tag}" \
        "latest_git_tag version-sorts and preserves literal dot in regex"

    if (
        net_git_ls_remote() { return 128; }
        latest_git_tag "https://example.invalid/repo" '^v[0-9]+(\.[0-9]+)+$'
    ) >/dev/null 2>&1; then
        fail "latest_git_tag should propagate net_git_ls_remote failure"
    fi
}

test_find_template_ebuild() {
    local pkg_dir="${TMP_DIR}/tpl-pkg"
    local empty_dir="${TMP_DIR}/tpl-empty"
    local output
    local rc=0

    mkdir --parents "${pkg_dir}" "${empty_dir}"
    : > "${pkg_dir}/demo-1.0.0.ebuild"
    : > "${pkg_dir}/demo-1.2.0.ebuild"

    assert_eq "${pkg_dir}/demo-1.2.0.ebuild" \
        "$(find_template_ebuild "${pkg_dir}" "demo")" \
        "find_template_ebuild selects latest ebuild"

    output="$(find_template_ebuild "${empty_dir}" "demo" 2>&1)" || rc="${?}"
    assert_eq "1" "${rc}" "find_template_ebuild fails on empty directory"
    assert_contains "${output}" "No template ebuild found" \
        "find_template_ebuild logs error on empty directory"
}

test_package_is_up_to_date() {
    local repo_dir="${TMP_DIR}/pkg-up-to-date"
    local pkg_dir="${repo_dir}/games-util/nightcap"
    local output

    mkdir --parents "${pkg_dir}"
    : > "${pkg_dir}/nightcap-1.0.0.ebuild"

    output="$(
        package_is_up_to_date "${repo_dir}" "games-util/nightcap" \
            "nightcap" "1.0.0" "Nightcap"
    )"
    assert_eq "Nightcap is already up to date (1.0.0)." "${output}" \
        "package_is_up_to_date detects local match"

    local expected_pr="Nightcap is already up to date on "
    expected_pr+="origin/auto-update/nightcap (2.0.0)."

    output="$(
        pr_branch_has_ebuild_version() { return 0; }
        PR_BRANCH="refs/heads/auto-update/nightcap" \
            package_is_up_to_date "${repo_dir}" "games-util/nightcap" \
                "nightcap" "2.0.0" "Nightcap"
    )"
    assert_eq "${expected_pr}" "${output}" \
        "package_is_up_to_date strips refs/heads/ prefix in skip message"

    output="$(
        pr_branch_has_ebuild_version() { return 0; }
        PR_BRANCH="origin/auto-update/nightcap" \
            package_is_up_to_date "${repo_dir}" "games-util/nightcap" \
                "nightcap" "2.0.0" "Nightcap"
    )"
    assert_eq "${expected_pr}" "${output}" \
        "package_is_up_to_date strips origin/ prefix in skip message"

    if (
        pr_branch_has_ebuild_version() { return 1; }
        PR_BRANCH="auto-update/nightcap" \
            package_is_up_to_date "${repo_dir}" "games-util/nightcap" \
                "nightcap" "2.0.0" "Nightcap"
    ) >/dev/null 2>&1; then
        fail "package_is_up_to_date should return 1 when update is needed"
    fi
}

test_commit_staged_ebuild() {
    local overlay_dir="${TMP_DIR}/commit-overlay"
    local stage_dir="${TMP_DIR}/commit-stage"
    local target_ebuild="${overlay_dir}/demo-2.0.0.ebuild"

    mkdir --parents "${overlay_dir}" "${stage_dir}"
    printf 'EAPI=8\n# old\n' > "${overlay_dir}/demo-1.0.0.ebuild"
    printf 'EAPI=8\n# existing-target\n' > "${target_ebuild}"
    printf 'EAPI=8\n# staged-new\n' > "${stage_dir}/demo-2.0.0.ebuild"
    printf 'DIST demo-2.0.0.tar.gz 1 BLAKE2B aa SHA512 bb\n' \
        > "${stage_dir}/Manifest"

    commit_staged_ebuild "${overlay_dir}" "demo" \
        "${stage_dir}/demo-2.0.0.ebuild" "${target_ebuild}" \
        "${overlay_dir}/demo-1.0.0.ebuild" "${stage_dir}/Manifest" >/dev/null

    if [[ -e "${overlay_dir}/demo-1.0.0.ebuild" ]]; then
        fail "commit_staged_ebuild did not remove old ebuild"
    fi
    if [[ ! -f "${target_ebuild}" ]]; then
        fail "commit_staged_ebuild deleted target ebuild during cleanup"
    fi
    assert_contains "$(cat "${target_ebuild}")" "# staged-new" \
        "commit_staged_ebuild wrote staged ebuild content"
    assert_contains "$(cat "${overlay_dir}/Manifest")" "demo-2.0.0.tar.gz" \
        "commit_staged_ebuild copied staged Manifest"
}

test_validate_updater_version() {
    local output
    local rc=0

    validate_updater_version "1.2.3" "v1.2.3"
    validate_updater_version "2026.11.5" "v2026.11.5"

    local expected_empty="Error: Could not determine version. "
    expected_empty+="Pass an explicit tag or version (e.g. v0.7.5)."
    rc=0
    output="$(validate_updater_version "" "v0.7.5" 2>&1)" || rc="${?}"
    assert_eq "1" "${rc}" "validate_updater_version rejects empty version"
    assert_eq "${expected_empty}" "${output}" \
        "validate_updater_version formats default empty error"

    local expected_hint="(expected N.N[.N...] or vN.N[.N...]; "
    expected_hint+="pass an explicit tag or version)."
    rc=0
    output="$(validate_updater_version "badver" "v0.7.5" 2>&1)" || rc="${?}"
    assert_eq "1" "${rc}" "validate_updater_version rejects invalid version"
    assert_contains "${output}" "Error: Invalid version format: badver " \
        "validate_updater_version default invalid prefix"
    assert_contains "${output}" "${expected_hint}" \
        "validate_updater_version default invalid format hint"

    validate_updater_version "1.0.20250521_p1" \
        "v1.0.0 or v1.0.0-1" \
        "N.N, N.N_pN, or vN.N-N" \
        '^[0-9]+(\.[0-9]+)+(_p[0-9]+)?$'

    rc=0
    output="$(
        validate_updater_version "1.0.0_p1" "v0.7.5" 2>&1
    )" || rc="${?}"
    assert_eq "1" "${rc}" \
        "validate_updater_version rejects _p under default regex"

    rc=0
    output="$(
        validate_updater_version "" \
            "v1.2.3-qt6" "N.N or vN.N-qt6" "" "mcpelauncher" 2>&1
    )" || rc="${?}"
    assert_eq "1" "${rc}" \
        "validate_updater_version rejects empty version with pkg label"
    assert_contains "${output}" \
        "Error: Could not determine version for mcpelauncher." \
        "validate_updater_version includes pkg label on empty error"

    rc=0
    output="$(
        validate_updater_version "badver" \
            "v1.2.3-qt6" "N.N or vN.N-qt6" "" "mcpelauncher" 2>&1
    )" || rc="${?}"
    assert_eq "1" "${rc}" \
        "validate_updater_version rejects invalid version with pkg label"
    assert_contains "${output}" \
        "Error: Invalid version format for mcpelauncher: badver " \
        "validate_updater_version includes pkg label on invalid error"
    assert_contains "${output}" "expected N.N or vN.N-qt6;" \
        "validate_updater_version includes custom format hint"
}

test_library_include_guards() {
    local out

    out="$(
        bash -c '
            set -euo pipefail
            script_dir="${1}"
            source "${script_dir}/lib-net.sh"
            source "${script_dir}/lib-pr-branch.sh"
            source "${script_dir}/ebuild-common.sh"
            source "${script_dir}/lib-gpg.sh"

            net_curl() { printf "stub-net"; }
            _pr_branch_normalize() { printf "stub-pr"; }
            extract_version() { printf "stub-ec"; }
            gpg_cleanup_homedir() { printf "stub-gpg"; }

            source "${script_dir}/lib-net.sh"
            source "${script_dir}/lib-pr-branch.sh"
            source "${script_dir}/ebuild-common.sh"
            source "${script_dir}/lib-gpg.sh"

            printf "%s|%s|%s|%s|%s|%s|%s|%s\n" \
                "${_LIB_NET_LOADED}" \
                "${_LIB_PR_BRANCH_LOADED}" \
                "${_EBUILD_COMMON_LOADED}" \
                "${_LIB_GPG_LOADED}" \
                "$(net_curl)" \
                "$(_pr_branch_normalize)" \
                "$(extract_version)" \
                "$(gpg_cleanup_homedir)"
        ' _ "${SCRIPT_DIR}"
    )"
    assert_eq "1|1|1|1|stub-net|stub-pr|stub-ec|stub-gpg" "${out}" \
        "re-sourcing shared libraries is idempotent and keeps stubs"
}

test_updater_tmp_dir_helper() {
    local state_out
    local created_dir
    local dirs_out
    local first_dir
    local second_dir

    state_out="$(
        bash -c '
            source "${1}/ebuild-common.sh"
            printf "tmp=%s|trap=%s\n" "${UPDATER_TMP_DIR}" "$(trap -p EXIT)"
        ' _ "${SCRIPT_DIR}"
    )"
    assert_eq "tmp=|trap=" "${state_out}" \
        "sourcing ebuild-common.sh does not create tmp dir or EXIT trap"

    created_dir="$(
        bash -c '
            set -euo pipefail
            source "${1}/ebuild-common.sh"
            create_updater_tmp_dir
            test -d "${UPDATER_TMP_DIR}"
            : > "${UPDATER_TMP_DIR}/probe"
            printf "%s\n" "${UPDATER_TMP_DIR}"
        ' _ "${SCRIPT_DIR}"
    )"
    if [[ -z "${created_dir}" ]]; then
        fail "create_updater_tmp_dir did not set UPDATER_TMP_DIR"
    fi
    if [[ -e "${created_dir}" ]]; then
        fail "create_updater_tmp_dir did not clean up dir on EXIT"
    fi

    dirs_out="$(
        bash -c '
            set -euo pipefail
            source "${1}/ebuild-common.sh"
            create_updater_tmp_dir
            first="${UPDATER_TMP_DIR}"
            create_updater_tmp_dir
            second="${UPDATER_TMP_DIR}"
            if [[ -e "${first}" ]]; then
                exit 1
            fi
            test -d "${second}"
            printf "%s\n%s\n" "${first}" "${second}"
        ' _ "${SCRIPT_DIR}"
    )"
    first_dir="$(printf '%s\n' "${dirs_out}" | sed --silent '1p')"
    second_dir="$(printf '%s\n' "${dirs_out}" | sed --silent '2p')"
    if [[ -z "${first_dir}" || -z "${second_dir}" ||
        "${first_dir}" == "${second_dir}" ]]; then
        fail "repeated create_updater_tmp_dir should create distinct dirs"
    fi
    if [[ -e "${first_dir}" || -e "${second_dir}" ]]; then
        fail "repeated create_updater_tmp_dir left temp directory behind"
    fi

    (
        set -euo pipefail
        create_updater_tmp_dir
        local manual_dir="${UPDATER_TMP_DIR}"
        test -d "${manual_dir}"
        cleanup_updater_tmp_dir
        test -z "${UPDATER_TMP_DIR}"
        test ! -e "${manual_dir}"
        cleanup_updater_tmp_dir
    )
}

test_ebuild_is_up_to_date
test_library_include_guards
test_updater_tmp_dir_helper
test_parse_updater_args
test_validate_updater_version
test_latest_git_tag
test_find_template_ebuild
test_package_is_up_to_date
test_commit_staged_ebuild
test_resolve_tag_commit
test_rewrite_ebuild_var
test_pin_egit_commit
test_local_dist_manifest_entry
test_dist_manifest_entry
test_widevine_manifest_entry
test_extract_version
test_select_latest_ebuild
test_net_curl_flags_and_http_rejection
test_net_git_ls_remote_retry
test_net_git_and_net_gh
test_net_go
test_net_retry
echo "All ebuild-common tests passed."
