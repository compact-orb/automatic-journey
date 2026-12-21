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

test_pin_egit_commit() {
    local sha="2222222222222222222222222222222222222222"
    local good_ebuild="${TMP_DIR}/good.ebuild"
    local bad_ebuild="${TMP_DIR}/bad.ebuild"

    printf 'EAPI=8\nEGIT_COMMIT="0000000000000000000000000000000000000000"\n' \
        > "${good_ebuild}"
    pin_egit_commit "${good_ebuild}" "${sha}"
    assert_contains "$(cat "${good_ebuild}")" "EGIT_COMMIT=\"${sha}\"" \
        "pin_egit_commit updates EGIT_COMMIT"

    printf 'EAPI=8\n' > "${bad_ebuild}"
    if pin_egit_commit "${bad_ebuild}" "${sha}" >/dev/null 2>&1; then
        fail "pin_egit_commit should fail when EGIT_COMMIT is absent"
    fi
    if [[ -e "${bad_ebuild}" ]]; then
        fail "pin_egit_commit should remove unpinned ebuild on error"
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

    mkdir --parents "${bin_dir}"
    cat << EOF > "${bin_dir}/git"
#!/usr/bin/env bash
printf 'prompt=%s|limit=%s|time=%s\n' \
    "\${GIT_TERMINAL_PROMPT:-}" "\${GIT_HTTP_LOW_SPEED_LIMIT:-}" \
    "\${GIT_HTTP_LOW_SPEED_TIME:-}" >> "${env_log}"
count=0
if [[ -f "${state_file}" ]]; then
    count="\$(cat "${state_file}")"
fi
count=\$(( count + 1 ))
printf '%s\n' "\${count}" > "${state_file}"
if (( count < 2 )); then
    exit 128
fi
printf 'deadbeef\trefs/heads/main\n'
EOF
    chmod +x "${bin_dir}/git"

    out="$(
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

    mkdir --parents "${bin_dir}"
    cat << EOF > "${bin_dir}/git"
#!/usr/bin/env bash
printf 'prompt=%s|limit=%s|time=%s|args=%s\n' \
    "\${GIT_TERMINAL_PROMPT:-}" "\${GIT_HTTP_LOW_SPEED_LIMIT:-}" \
    "\${GIT_HTTP_LOW_SPEED_TIME:-}" "\${*}" > "${git_env_log}"
EOF
    chmod +x "${bin_dir}/git"

    PATH="${bin_dir}:${PATH}" net_git status --short
    assert_eq "prompt=0|limit=1000|time=30|args=status --short" \
        "$(cat "${git_env_log}")" "net_git sets default low-speed limits"

    GIT_HTTP_LOW_SPEED_LIMIT=2048 \
    GIT_HTTP_LOW_SPEED_TIME=45 \
    PATH="${bin_dir}:${PATH}" \
        net_git fetch origin
    assert_eq "prompt=0|limit=2048|time=45|args=fetch origin" \
        "$(cat "${git_env_log}")" "net_git honors custom low-speed limits"

    cat << EOF > "${bin_dir}/gh"
#!/usr/bin/env bash
set -euo pipefail
count=0
if [[ -f "${gh_state}" ]]; then
    count="\$(cat "${gh_state}")"
fi
count=\$(( count + 1 ))
printf '%s\n' "\${count}" > "${gh_state}"
if [[ "\${MOCK_GH_MODE:-}" == "hang" ]]; then
    sleep 5
    exit 0
fi
if (( count < 2 )); then
    exit 1
fi
printf 'gh-ok-%d\n' "\${count}"
EOF
    chmod +x "${bin_dir}/gh"

    rm --force "${gh_state}"
    out="$(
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
    MOCK_GH_MODE="hang" \
    NET_GH_RETRIES=1 \
    NET_GH_TIMEOUT=1 \
    NET_RETRY_DELAY=0 \
    PATH="${bin_dir}:${PATH}" \
        net_gh api repos/example/repo >/dev/null 2>&1 || rc="${?}"
    assert_eq "124" "${rc}" "net_gh enforces per-attempt timeout"
}

test_select_latest_ebuild() {
    local d_num="${TMP_DIR}/sel-num"
    local d_rev="${TMP_DIR}/sel-rev"
    local d_suf="${TMP_DIR}/sel-suf"
    local d_live="${TMP_DIR}/sel-live"
    local d_only_live="${TMP_DIR}/sel-only-live"
    local d_pfx="${TMP_DIR}/sel-pfx"
    local d_empty="${TMP_DIR}/sel-empty"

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
}

test_net_git_retry() {
    local bin_dir="${TMP_DIR}/bin-net-git-retry"
    local state_file="${TMP_DIR}/git-retry-attempts"
    local stdin_log="${TMP_DIR}/git-stdin.log"
    local out rc=0

    mkdir --parents "${bin_dir}"
    cat << EOF > "${bin_dir}/git"
#!/usr/bin/env bash
set -euo pipefail
count=0
if [[ -f "${state_file}" ]]; then
    count="\$(cat "${state_file}")"
fi
count=\$(( count + 1 ))
printf '%s\n' "\${count}" > "${state_file}"

if [[ "\${MOCK_GIT_MODE:-}" == "hang" ]]; then
    sleep 5
    exit 0
fi

if [[ "\${MOCK_GIT_MODE:-}" == "always-fail" ]]; then
    exit 128
fi

if [[ "\${*}" == *"--stdin"* ]]; then
    stdin_val="\$(cat)"
    printf '%d:%s\n' "\${count}" "\${stdin_val}" >> "${stdin_log}"
fi

if (( count < 3 )); then
    exit 128
fi
printf 'ok-on-attempt-%d\n' "\${count}"
EOF
    chmod +x "${bin_dir}/git"

    # 1. Retries transient failure and replays --stdin across attempts
    rm --force "${state_file}" "${stdin_log}"
    out="$(
        printf 'deadbeef\n' |
            NET_GIT_RETRIES=3 \
            NET_GIT_TIMEOUT=5 \
            NET_RETRY_DELAY=0 \
            PATH="${bin_dir}:${PATH}" \
                net_git_retry fetch --stdin origin 2>/dev/null
    )"
    assert_eq "ok-on-attempt-3" "${out}" \
        "net_git_retry succeeds on third attempt"
    assert_eq "3" "$(cat "${state_file}")" \
        "net_git_retry runs three attempts"
    assert_eq "$(printf '1:deadbeef\n2:deadbeef\n3:deadbeef')" \
        "$(cat "${stdin_log}")" \
        "net_git_retry replays stdin on every retry"

    # 2. Returns non-zero after exhausting bounded retries
    rm --force "${state_file}"
    rc=0
    MOCK_GIT_MODE="always-fail" \
    NET_GIT_RETRIES=2 \
    NET_GIT_TIMEOUT=5 \
    NET_RETRY_DELAY=0 \
    PATH="${bin_dir}:${PATH}" \
        net_git_retry clone https://example.invalid/repo.git /tmp/none \
        >/dev/null 2>&1 || rc="${?}"
    assert_eq "128" "${rc}" "net_git_retry returns last exit code"
    assert_eq "2" "$(cat "${state_file}")" \
        "net_git_retry stops after NET_GIT_RETRIES attempts"

    # 3. Enforces per-attempt timeout
    rm --force "${state_file}"
    rc=0
    MOCK_GIT_MODE="hang" \
    NET_GIT_RETRIES=1 \
    NET_GIT_TIMEOUT=1 \
    NET_RETRY_DELAY=0 \
    PATH="${bin_dir}:${PATH}" \
        net_git_retry fetch origin >/dev/null 2>&1 || rc="${?}"
    assert_eq "124" "${rc}" "net_git_retry enforces per-attempt timeout"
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

test_ebuild_is_up_to_date
test_parse_updater_args
test_latest_git_tag
test_find_template_ebuild
test_package_is_up_to_date
test_commit_staged_ebuild
test_resolve_tag_commit
test_pin_egit_commit
test_dist_manifest_entry
test_extract_version
test_select_latest_ebuild
test_net_curl_flags_and_http_rejection
test_net_git_ls_remote_retry
test_net_git_and_net_gh
test_net_retry
test_net_git_retry
echo "All ebuild-common tests passed."
