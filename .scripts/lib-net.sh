# shellcheck shell=bash
# Shared network retry helpers for overlay updater scripts.

net_curl() {
    curl \
        --connect-timeout "${NET_CONNECT_TIMEOUT:-15}" \
        --fail \
        --max-time "${NET_MAX_TIME:-120}" \
        --proto '=https' \
        --proto-redir '=https' \
        --retry "${NET_CURL_RETRIES:-4}" \
        --retry-all-errors \
        --retry-delay "${NET_RETRY_DELAY:-2}" \
        --show-error \
        --silent \
        --tlsv1.2 \
        "${@}"
}

# Note: net_retry executes its target inside an `if` condition, which disables
# Bash `set -e` (errexit) across the body of shell functions. Multi-command
# functions passed to net_retry must check intermediate errors explicitly
# (e.g., with `|| return`).
net_retry() {
    if (( ${#} == 0 )); then
        return 1
    fi

    local cmd_label="${NET_RETRY_LABEL:-${1}}"
    if [[ -z "${NET_RETRY_LABEL:-}" ]] &&
        (( ${#} > 1 )) && [[ "${2}" != -* && "${2}" != *://* ]]; then
        cmd_label+=" ${2}"
    fi

    local attempt=1
    local max_attempts="${NET_RETRY_ATTEMPTS:-${NET_GIT_RETRIES:-4}}"
    local delay="${NET_RETRY_DELAY:-2}"
    local rc=0

    if (( max_attempts < 1 )); then
        max_attempts=1
    fi

    while (( attempt <= max_attempts )); do
        rc=0
        if "${@}"; then
            return 0
        else
            rc="${?}"
        fi
        if (( attempt < max_attempts )); then
            printf 'Warning: %s failed (attempt %d/%d, exit %d); ' \
                "${cmd_label}" "${attempt}" "${max_attempts}" "${rc}" >&2
            printf 'retrying in %ds...\n' "${delay}" >&2
            if (( delay > 0 )); then
                sleep "${delay}"
            fi
            delay=$(( delay * 2 ))
        fi
        attempt=$(( attempt + 1 ))
    done

    return "${rc}"
}

net_git() {
    GIT_TERMINAL_PROMPT=0 \
    GIT_HTTP_LOW_SPEED_LIMIT="${GIT_HTTP_LOW_SPEED_LIMIT:-1000}" \
    GIT_HTTP_LOW_SPEED_TIME="${GIT_HTTP_LOW_SPEED_TIME:-30}" \
        git "${@}"
}

_net_gh_once() {
    local timeout_sec="${NET_GH_TIMEOUT:-60}"

    if (( timeout_sec > 0 )) && command -v timeout >/dev/null 2>&1; then
        timeout "${timeout_sec}" gh "${@}"
    else
        gh "${@}"
    fi
}

net_gh() {
    local label="gh"
    if (( ${#} > 0 )) && [[ "${1}" != -* && "${1}" != *://* ]]; then
        label+=" ${1}"
    fi

    NET_RETRY_ATTEMPTS="${NET_GH_RETRIES:-4}" \
    NET_RETRY_LABEL="${label}" \
        net_retry _net_gh_once "${@}"
}

net_git_retry() {
    local attempt=1
    local max_attempts="${NET_GIT_RETRIES:-4}"
    local delay="${NET_RETRY_DELAY:-2}"
    local timeout_sec="${NET_GIT_TIMEOUT:-120}"
    local low_speed_limit="${GIT_HTTP_LOW_SPEED_LIMIT:-1000}"
    local low_speed_time="${GIT_HTTP_LOW_SPEED_TIME:-30}"
    local has_stdin=0
    local stdin_file=""
    local arg
    local rc=0

    if (( max_attempts < 1 )); then
        max_attempts=1
    fi

    for arg in "${@}"; do
        if [[ "${arg}" == "--stdin" ]]; then
            has_stdin=1
            break
        fi
    done

    if (( has_stdin == 1 )); then
        stdin_file="$(mktemp)"
        cat > "${stdin_file}"
    fi

    while (( attempt <= max_attempts )); do
        rc=0
        if (( has_stdin == 1 )); then
            if (( timeout_sec > 0 )) && command -v timeout >/dev/null 2>&1
            then
                GIT_TERMINAL_PROMPT=0 \
                GIT_HTTP_LOW_SPEED_LIMIT="${low_speed_limit}" \
                GIT_HTTP_LOW_SPEED_TIME="${low_speed_time}" \
                    timeout "${timeout_sec}" git "${@}" < "${stdin_file}" ||
                    rc="${?}"
            else
                net_git "${@}" < "${stdin_file}" || rc="${?}"
            fi
        else
            if (( timeout_sec > 0 )) && command -v timeout >/dev/null 2>&1
            then
                GIT_TERMINAL_PROMPT=0 \
                GIT_HTTP_LOW_SPEED_LIMIT="${low_speed_limit}" \
                GIT_HTTP_LOW_SPEED_TIME="${low_speed_time}" \
                    timeout "${timeout_sec}" git "${@}" || rc="${?}"
            else
                net_git "${@}" || rc="${?}"
            fi
        fi

        if (( rc == 0 )); then
            if [[ -n "${stdin_file}" ]]; then
                rm --force "${stdin_file}"
            fi
            return 0
        fi

        if (( attempt < max_attempts )); then
            printf 'Warning: git %s failed (attempt %d/%d, exit %d); ' \
                "${1:-}" "${attempt}" "${max_attempts}" "${rc}" >&2
            printf 'retrying in %ds...\n' "${delay}" >&2
            if (( delay > 0 )); then
                sleep "${delay}"
            fi
            delay=$(( delay * 2 ))
        fi
        attempt=$(( attempt + 1 ))
    done

    if [[ -n "${stdin_file}" ]]; then
        rm --force "${stdin_file}"
    fi
    return "${rc}"
}

net_git_ls_remote() {
    NET_RETRY_LABEL="git ls-remote" \
        net_retry net_git ls-remote "${@}"
}
