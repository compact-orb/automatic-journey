#!/usr/bin/env bash
# Fetch and cryptographically verify upstream Gentoo google-chrome tree.

_FETCH_CHROME_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
_FETCH_CHROME_REPO_ROOT="$(cd "${_FETCH_CHROME_DIR}/.." && pwd)"
_FETCH_CHROME_KEY_FILE="${_FETCH_CHROME_REPO_ROOT}/.github/keys"
_FETCH_CHROME_KEY_FILE+="/gentoo-release.asc"

if ! declare -F net_retry >/dev/null 2>&1; then
    # shellcheck source=.scripts/lib-net.sh
    source "${_FETCH_CHROME_DIR}/lib-net.sh"
fi
if ! declare -F gpg_verify_pinned_commit >/dev/null 2>&1; then
    # shellcheck source=.scripts/lib-gpg.sh
    source "${_FETCH_CHROME_DIR}/lib-gpg.sh"
fi

_FETCH_CHROME_DEFAULT_MIRROR_DIR="/tmp/gentoo-mirror"
_FETCH_CHROME_DEFAULT_REPO_URL="https://github.com/gentoo-mirror/gentoo.git"
_FETCH_CHROME_MIRROR_DIR=""
_FETCH_CHROME_MIRROR_PARENT=""
_FETCH_CHROME_REPO_URL=""
_FETCH_CHROME_VERIFY_GIT=""
_FETCH_CHROME_GPG_DIR=""
_FETCH_CHROME_TREE_OID=""

usage() {
    cat << 'EOF'
Usage: fetch-chrome-tree.sh [options] [mirror_dir]

Resolve and verify the www-client/google-chrome git tree OID from a signed
gentoo-mirror/gentoo commit using git mktree hash verification, then extract
the tree into mirror_dir/www-client/google-chrome.

Options:
  --help, -h  Show this help message

Arguments:
  mirror_dir  Path to cloned gentoo-mirror repo (default: /tmp/gentoo-mirror)

Environment:
  GENTOO_MIRROR_URL  Fallback clone URL
                     (default: https://github.com/gentoo-mirror/gentoo.git)
  GH_TOKEN           GitHub token for gh CLI GitHub API requests
EOF
}

_fallback_sparse_clone_attempt() {
    cd "${_FETCH_CHROME_MIRROR_PARENT}" || return
    rm --force --recursive -- "${_FETCH_CHROME_MIRROR_DIR}" || return
    net_git clone \
        --depth=1 \
        --filter=blob:none \
        --no-checkout \
        --sparse \
        "${_FETCH_CHROME_REPO_URL}" \
        "${_FETCH_CHROME_MIRROR_DIR}" || return
    cd "${_FETCH_CHROME_MIRROR_DIR}" || return
    git sparse-checkout set www-client/google-chrome || return
    net_git checkout || return
}

_cleanup_fetch_chrome_tmp() {
    if [[ -n "${_FETCH_CHROME_VERIFY_GIT:-}" ]]; then
        rm --force --recursive -- "${_FETCH_CHROME_VERIFY_GIT}"
        _FETCH_CHROME_VERIFY_GIT=""
    fi
    if [[ -n "${_FETCH_CHROME_GPG_DIR:-}" ]]; then
        gpg_cleanup_homedir "${_FETCH_CHROME_GPG_DIR}"
        _FETCH_CHROME_GPG_DIR=""
    fi
}

fallback_sparse_clone() {
    local reason="${1:-GitHub API request failed}"

    printf 'Warning: %s; ' "${reason}" >&2
    printf 'falling back to sparse-checkout clone.\n' >&2
    NET_RETRY_LABEL="git sparse-clone" \
        net_retry _fallback_sparse_clone_attempt
    if ! gpg_verify_pinned_commit \
        "${_FETCH_CHROME_MIRROR_DIR}" \
        "HEAD" \
        "${_FETCH_CHROME_KEY_FILE}" \
        _FETCH_CHROME_GPG_DIR; then
        rm --force --recursive -- \
            "${_FETCH_CHROME_MIRROR_DIR}/www-client/google-chrome"
        return 1
    fi
}

# Exit 2 on transient GitHub API errors so callers can fall back to
# fallback_sparse_clone (which re-verifies HEAD via gpg_verify_pinned_commit
# with an isolated GNUPGHOME and pinned key file).
# Exit 1 fails closed on truncated/malformed JSON, git mktree hash
# mismatches, or missing child trees so integrity errors never fall back.
resolve_verified_child_tree() {
    local parent_oid="${1}"
    local child_name="${2}"
    local verify_git="${3:-${_FETCH_CHROME_VERIFY_GIT:-}}"
    local tree_json computed_oid child_oid
    local jq_mktree jq_child

    if ! tree_json="$(
        net_gh api "repos/gentoo-mirror/gentoo/git/trees/${parent_oid}"
    )"; then
        return 2
    fi

    if ! printf '%s' "${tree_json}" | jq --exit-status \
        '.truncated == false and (.tree | type == "array")' \
        >/dev/null; then
        printf 'Error: Tree %s response is truncated or malformed.\n' \
            "${parent_oid}" >&2
        return 1
    fi

    jq_mktree='.tree[] | "\(.mode) \(.type) \(.sha)\t\(.path)\u0000"'
    computed_oid="$(
        printf '%s' "${tree_json}" |
            jq --join-output "${jq_mktree}" |
            GIT_DIR="${verify_git}" git mktree --missing -z
    )"
    if [[ "${computed_oid}" != "${parent_oid}" ]]; then
        printf 'Error: Tree hash mismatch for %s (got %s).\n' \
            "${parent_oid}" "${computed_oid}" >&2
        return 1
    fi

    jq_child='.tree[] | select(.path == $name and .type == "tree") | .sha'
    child_oid="$(
        printf '%s' "${tree_json}" |
            jq --arg name "${child_name}" --raw-output "${jq_child}" |
            head --lines=1
    )"
    if [[ ! "${child_oid}" =~ ^[0-9a-f]{40}$ ]]; then
        printf "Error: Child tree '%s' not found in %s.\n" \
            "${child_name}" "${parent_oid}" >&2
        return 1
    fi

    printf '%s\n' "${child_oid}"
}

# Fetch the verified tree OID directly into the partial mirror clone:
# GIT_NO_LAZY_FETCH=1 disables implicit promisor fetches,
# fetch.negotiationAlgorithm=noop skips ref negotiation for a raw OID,
# and --no-filter ensures all tree objects and blobs are downloaded.
_fetch_chrome_tree_oid() {
    printf '%s\n' "${_FETCH_CHROME_TREE_OID}" |
        GIT_NO_LAZY_FETCH=1 net_git \
            -c fetch.negotiationAlgorithm=noop fetch \
            --no-filter \
            --no-tags \
            --no-write-fetch-head \
            --stdin \
            origin
}

main() {
    set -euo pipefail

    _FETCH_CHROME_MIRROR_DIR=""
    _FETCH_CHROME_MIRROR_PARENT=""
    _FETCH_CHROME_REPO_URL=""
    _FETCH_CHROME_VERIFY_GIT=""
    _FETCH_CHROME_GPG_DIR=""
    _FETCH_CHROME_TREE_OID=""

    local -a positional_args=()
    while (( ${#} > 0 )); do
        case "${1}" in
            -h|--help)
                usage
                return 0
                ;;
            --)
                shift
                positional_args+=("${@}")
                break
                ;;
            -*)
                echo "Error: Unknown option: ${1}" >&2
                usage >&2
                return 1
                ;;
            *)
                positional_args+=("${1}")
                shift
                ;;
        esac
    done

    local default_mirror="${_FETCH_CHROME_DEFAULT_MIRROR_DIR}"
    local default_url="${_FETCH_CHROME_DEFAULT_REPO_URL}"
    local mirror_arg="${positional_args[0]:-${default_mirror}}"
    if [[ ! -d "${mirror_arg}" ]]; then
        printf 'Error: Mirror directory does not exist: %s\n' \
            "${mirror_arg}" >&2
        return 1
    fi
    _FETCH_CHROME_MIRROR_DIR="$(cd "${mirror_arg}" && pwd)"
    _FETCH_CHROME_MIRROR_PARENT="$(dirname "${_FETCH_CHROME_MIRROR_DIR}")"
    _FETCH_CHROME_REPO_URL="${GENTOO_MIRROR_URL:-${default_url}}"

    _FETCH_CHROME_VERIFY_GIT="$(mktemp --directory)"
    trap _cleanup_fetch_chrome_tmp EXIT
    git init --bare --quiet "${_FETCH_CHROME_VERIFY_GIT}"

    cd "${_FETCH_CHROME_MIRROR_DIR}"

    local root_tree
    root_tree="$(git cat-file -p HEAD | awk '$1 == "tree" { print $2; exit }')"
    if [[ ! "${root_tree}" =~ ^[0-9a-f]{40}$ ]]; then
        echo "Error: Failed to read root tree OID from HEAD." >&2
        return 1
    fi

    local rc=0
    local www_client_tree
    www_client_tree="$(
        resolve_verified_child_tree \
            "${root_tree}" "www-client" "${_FETCH_CHROME_VERIFY_GIT}"
    )" || rc="${?}"
    if (( rc == 2 )); then
        fallback_sparse_clone
        return 0
    elif (( rc != 0 )); then
        return "${rc}"
    fi

    rc=0
    _FETCH_CHROME_TREE_OID="$(
        resolve_verified_child_tree \
            "${www_client_tree}" "google-chrome" "${_FETCH_CHROME_VERIFY_GIT}"
    )" || rc="${?}"
    if (( rc == 2 )); then
        fallback_sparse_clone
        return 0
    elif (( rc != 0 )); then
        return "${rc}"
    fi

    if ! NET_RETRY_LABEL="git fetch" net_retry _fetch_chrome_tree_oid; then
        fallback_sparse_clone "Tree OID fetch failed"
        return 0
    fi

    mkdir --parents www-client/google-chrome
    GIT_NO_LAZY_FETCH=1 git archive "${_FETCH_CHROME_TREE_OID}" |
        tar -x -C www-client/google-chrome
}

if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    main "${@}"
fi
