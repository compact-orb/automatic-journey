# shellcheck shell=bash
# Shared network retry helpers for overlay updater scripts.

if [[ -n "${_LIB_NET_LOADED:-}" ]]; then
    return 0
fi
_LIB_NET_LOADED=1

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
# (e.g., with `|| return`). Set NET_RETRY_STOP_RC to an exit code that should
# abort retries immediately on permanent errors.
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
    local stop_rc="${NET_RETRY_STOP_RC:-}"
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
        if [[ -n "${stop_rc}" && "${rc}" == "${stop_rc}" ]]; then
            return "${rc}"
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

# Run a single gh invocation bounded by NET_GH_TIMEOUT (0 disables timeout).
net_gh_once() {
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
        net_retry net_gh_once "${@}"
}

# Run a single go invocation bounded by NET_GO_TIMEOUT (0 disables timeout).
net_go_once() {
    local timeout_sec="${NET_GO_TIMEOUT:-300}"

    if (( timeout_sec > 0 )) && command -v timeout >/dev/null 2>&1; then
        timeout "${timeout_sec}" go "${@}"
    else
        go "${@}"
    fi
}

net_go() {
    local label="go"
    if (( ${#} > 0 )) && [[ "${1}" != -* && "${1}" != *://* ]]; then
        label+=" ${1}"
    fi

    NET_RETRY_ATTEMPTS="${NET_GO_RETRIES:-4}" \
    NET_RETRY_LABEL="${label}" \
        net_retry net_go_once "${@}"
}

net_git_ls_remote() {
    NET_RETRY_LABEL="git ls-remote" \
        net_retry net_git ls-remote "${@}"
}
