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

net_git_ls_remote() {
    local attempt=1
    local max_attempts="${NET_GIT_RETRIES:-4}"
    local delay="${NET_RETRY_DELAY:-2}"
    local rc=0

    while (( attempt <= max_attempts )); do
        rc=0
        git ls-remote "${@}" && return 0 || rc="${?}"
        if (( attempt < max_attempts )); then
            printf 'Warning: git ls-remote failed (attempt %d/%d, exit %d); ' \
                "${attempt}" "${max_attempts}" "${rc}" >&2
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
