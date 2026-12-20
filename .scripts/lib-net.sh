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

net_git_retry() {
    local attempt=1
    local max_attempts="${NET_GIT_RETRIES:-4}"
    local delay="${NET_RETRY_DELAY:-2}"
    local timeout_sec="${NET_GIT_TIMEOUT:-120}"
    local has_stdin=0
    local stdin_file=""
    local arg
    local rc=0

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
            if (( timeout_sec > 0 )); then
                timeout "${timeout_sec}" git "${@}" < "${stdin_file}" ||
                    rc="${?}"
            else
                git "${@}" < "${stdin_file}" || rc="${?}"
            fi
        else
            if (( timeout_sec > 0 )); then
                timeout "${timeout_sec}" git "${@}" || rc="${?}"
            else
                git "${@}" || rc="${?}"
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
    net_git_retry ls-remote "${@}"
}
