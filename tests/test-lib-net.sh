#!/usr/bin/env bash
# Offline unit tests for lib-net.sh network and retry helpers.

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
# shellcheck source=.scripts/lib-net.sh
source "${SCRIPT_DIR}/lib-net.sh"

TMP_DIR="$(mktemp --directory)"
trap 'rm --force --recursive "${TMP_DIR}"' EXIT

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

install_flaky_retry_cmd() {
    local bin_dir="${1}"
    local state_file="${2}"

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
}

test_net_retry_command() {
    local bin_dir="${TMP_DIR}/bin-net-retry-cmd"
    local state_file="${TMP_DIR}/net-retry-cmd-attempts"
    local out=""
    local rc=0

    install_flaky_retry_cmd "${bin_dir}" "${state_file}"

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
}

test_net_retry_shell_function() {
    local fn_state="${TMP_DIR}/net-retry-fn-attempts"
    local fn_after="${TMP_DIR}/net-retry-fn-after"
    local out=""
    local rc=0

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

test_net_retry_stop_rc() {
    local bin_dir="${TMP_DIR}/bin-net-retry-stop"
    local state_file="${TMP_DIR}/net-retry-stop-attempts"
    local stop_err=""
    local out=""
    local rc=0

    install_flaky_retry_cmd "${bin_dir}" "${state_file}"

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

test_net_curl_flags_and_http_rejection
test_net_git_ls_remote_retry
test_net_git_and_net_gh
test_net_go
test_net_retry_command
test_net_retry_shell_function
test_net_retry_stop_rc
echo "All lib-net tests passed."
