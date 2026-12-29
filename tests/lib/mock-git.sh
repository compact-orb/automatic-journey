# shellcheck shell=bash
# Shared parameterized git mock for offline shell test suites.

install_mock_git() {
    local bin_dir="${1}"
    local real_git="${2:-$(command -v git)}"

    mkdir --parents "${bin_dir}"
    cat << EOF > "${bin_dir}/git"
#!/usr/bin/env bash
set -euo pipefail
REAL_GIT="${real_git}"
EOF
    cat << 'EOF' >> "${bin_dir}/git"

_bump_count() {
    local file="${1}"
    local val=0
    if [[ -f "${file}" ]]; then
        val="$(cat "${file}")"
    fi
    val=$(( val + 1 ))
    printf '%s\n' "${val}" > "${file}"
    printf '%s\n' "${val}"
}

_csv_has() {
    local csv="${1}"
    local needle="${2}"
    [[ -n "${csv}" && ",${csv}," == *",${needle},"* ]]
}

sub=""
has_stdin=0
skip_next=0
for arg in "${@}"; do
    if [[ "${arg}" == "--stdin" ]]; then
        has_stdin=1
    fi
    if (( skip_next == 1 )); then
        skip_next=0
        continue
    fi
    if [[ -z "${sub}" ]]; then
        case "${arg}" in
            -C|-c|--git-dir|--work-tree)
                skip_next=1
                ;;
            -*)
                ;;
            *)
                sub="${arg}"
                ;;
        esac
    fi
done

if [[ -n "${MOCK_GIT_LOG:-}" ]]; then
    printf '%s\n' "${*}" >> "${MOCK_GIT_LOG}"
fi

all_count=0
sub_count=0
stdin_count=0
if [[ -n "${MOCK_GIT_STATE_DIR:-}" ]]; then
    mkdir --parents "${MOCK_GIT_STATE_DIR}"
    all_count="$(_bump_count "${MOCK_GIT_STATE_DIR}/all")"
    if [[ -n "${sub}" ]]; then
        sub_count="$(_bump_count "${MOCK_GIT_STATE_DIR}/${sub}")"
    fi
    if [[ "${sub}" == "fetch" && "${has_stdin}" == "1" ]]; then
        stdin_count="$(_bump_count "${MOCK_GIT_STATE_DIR}/fetch_stdin")"
    fi
fi
if [[ -n "${MOCK_GIT_COUNT_FILE:-}" ]]; then
    all_count="$(_bump_count "${MOCK_GIT_COUNT_FILE}")"
fi

if [[ -n "${MOCK_GIT_ENV_LOG:-}" ]]; then
    log_env=0
    if [[ -z "${MOCK_GIT_ENV_SUBS:-}" ]] ||
        _csv_has "${MOCK_GIT_ENV_SUBS}" "${sub}" ||
        ( [[ "${sub}" == "fetch" && "${has_stdin}" == "1" ]] &&
            _csv_has "${MOCK_GIT_ENV_SUBS}" "fetch_stdin" ); then
        log_env=1
    fi
    if (( log_env == 1 )); then
        env_line="sub=${sub}|lc=${LC_ALL:-}"
        env_line+="|prompt=${GIT_TERMINAL_PROMPT:-}"
        env_line+="|limit=${GIT_HTTP_LOW_SPEED_LIMIT:-}"
        env_line+="|time=${GIT_HTTP_LOW_SPEED_TIME:-}"
        env_line+="|count=${GIT_CONFIG_COUNT:-}"
        env_line+="|key=${GIT_CONFIG_KEY_0:-}"
        env_line+="|val=${GIT_CONFIG_VALUE_0:-}"
        env_line+="|args=${*}"
        if [[ "${MOCK_GIT_ENV_OVERWRITE:-0}" == "1" ]]; then
            printf '%s\n' "${env_line}" > "${MOCK_GIT_ENV_LOG}"
        else
            printf '%s\n' "${env_line}" >> "${MOCK_GIT_ENV_LOG}"
        fi
    fi
fi

if [[ -n "${MOCK_GIT_SUB_LOG:-}" ]] &&
    _csv_has "${MOCK_GIT_SUB_LOG_SUBS:-verify-commit,clone}" "${sub}"; then
    printf '%s %s\n' "${sub}" "${*}" >> "${MOCK_GIT_SUB_LOG}"
fi

if [[ "${MOCK_GIT_MODE:-}" == "hang" ]]; then
    sleep 5
    exit 0
fi
if [[ "${MOCK_GIT_MODE:-}" == "always-fail" ]]; then
    exit "${MOCK_GIT_FAIL_RC:-128}"
fi

if [[ -n "${MOCK_GIT_STDIN_LOG:-}" && "${has_stdin}" == "1" ]]; then
    stdin_val="$(cat)"
    printf '%d:%s\n' "${all_count}" "${stdin_val}" >> "${MOCK_GIT_STDIN_LOG}"
fi

if [[ -n "${MOCK_GIT_FAIL_BELOW:-}" ]]; then
    if (( all_count < MOCK_GIT_FAIL_BELOW )); then
        exit "${MOCK_GIT_FAIL_RC:-128}"
    fi
    if [[ -n "${MOCK_GIT_OK_TEMPLATE:-}" ]]; then
        # shellcheck disable=SC2059
        printf "${MOCK_GIT_OK_TEMPLATE}\n" "${all_count}"
        exit 0
    fi
    if [[ -n "${MOCK_GIT_STDOUT:-}" ]]; then
        printf '%b' "${MOCK_GIT_STDOUT}"
        exit 0
    fi
fi

if [[ "${sub}" == "verify-commit" &&
    "${MOCK_GIT_VERIFY_COMMIT_OK:-0}" == "1" ]]; then
    if [[ -n "${MOCK_GIT_VERIFY_COMMIT_OUT:-}" ]]; then
        printf '%b' "${MOCK_GIT_VERIFY_COMMIT_OUT}"
    fi
    exit 0
fi

if [[ "${sub}" == "ls-remote" && -n "${MOCK_GIT_LS_REMOTE_OUT:-}" ]]; then
    if [[ -n "${MOCK_GIT_LS_REMOTE_LOG:-}" ]]; then
        printf '%s\n' "${*}" >> "${MOCK_GIT_LS_REMOTE_LOG}"
    fi
    printf '%b' "${MOCK_GIT_LS_REMOTE_OUT}"
    exit 0
fi

if _csv_has "${MOCK_GIT_FAIL_SUBS:-}" "${sub}" ||
    ( [[ "${sub}" == "fetch" && "${has_stdin}" == "1" ]] &&
        _csv_has "${MOCK_GIT_FAIL_SUBS:-}" "fetch_stdin" ); then
    if [[ -n "${MOCK_GIT_SUB_LOG:-}" && "${sub}" == "fetch" &&
        "${has_stdin}" == "1" ]]; then
        printf 'fetch-fail %s\n' "${*}" >> "${MOCK_GIT_SUB_LOG}"
    fi
    if [[ -n "${MOCK_GIT_FAIL_MSG:-}" ]]; then
        printf '%s\n' "${MOCK_GIT_FAIL_MSG}" >&2
    fi
    exit "${MOCK_GIT_FAIL_RC:-128}"
fi

if [[ "${sub}" == "fetch" && "${has_stdin}" == "1" ]] &&
    _csv_has "${MOCK_GIT_FAIL_ONCE_SUBS:-}" "fetch_stdin"; then
    if (( stdin_count == 1 )); then
        cat >/dev/null
        if [[ -n "${MOCK_GIT_FAIL_MSG:-}" ]]; then
            printf '%s\n' "${MOCK_GIT_FAIL_MSG}" >&2
        fi
        exit "${MOCK_GIT_FAIL_RC:-128}"
    fi
elif [[ "${sub}" == "clone" ]] &&
    _csv_has "${MOCK_GIT_FAIL_ONCE_SUBS:-}" "clone"; then
    partial_dir="${MOCK_GIT_CLONE_PARTIAL_DIR:-}"
    if [[ -z "${partial_dir}" &&
        "${MOCK_GIT_CLONE_PARTIAL_TARGET:-0}" == "1" ]]; then
        partial_dir="${*: -1}"
    fi
    if (( sub_count == 1 )); then
        if [[ -n "${partial_dir}" ]]; then
            mkdir --parents "${partial_dir}"
            printf 'partial\n' > "${partial_dir}/partial.tmp"
        fi
        exit "${MOCK_GIT_FAIL_RC:-128}"
    fi
    if [[ -n "${partial_dir}" && -e "${partial_dir}" ]]; then
        printf 'Error: partial mirror dir was not cleaned\n' >&2
        exit 99
    fi
elif _csv_has "${MOCK_GIT_FAIL_ONCE_SUBS:-}" "${sub}"; then
    if (( sub_count == 1 )); then
        if [[ -n "${MOCK_GIT_FAIL_MSG:-}" ]]; then
            printf '%s\n' "${MOCK_GIT_FAIL_MSG}" >&2
        fi
        exit "${MOCK_GIT_FAIL_RC:-128}"
    fi
fi

if _csv_has "${MOCK_GIT_EMPTY_SUBS:-}" "${sub}"; then
    exit 0
fi

if [[ "${MOCK_GIT_NO_EXEC:-0}" == "1" ]]; then
    exit 0
fi

exec "${REAL_GIT}" "${@}"
EOF
    chmod +x "${bin_dir}/git"
}
