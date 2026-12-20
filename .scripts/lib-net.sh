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

net_retry() {
    if (( ${#} == 0 )); then
        return 1
    fi

    local cmd_label="${1}"
    if (( ${#} > 1 )) && [[ "${2}" != -* && "${2}" != *://* ]]; then
        cmd_label+=" ${2}"
    fi

    local attempt=1
    local max_attempts="${NET_GIT_RETRIES:-4}"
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

net_git_ls_remote() {
    net_retry git ls-remote "${@}"
}
