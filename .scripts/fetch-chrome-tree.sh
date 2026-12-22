#!/usr/bin/env bash
# Fetch and cryptographically verify upstream Gentoo google-chrome tree.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
KEY_FILE="${REPO_ROOT}/.github/keys/gentoo-release.asc"

# shellcheck source=.scripts/lib-net.sh
source "${SCRIPT_DIR}/lib-net.sh"
# shellcheck source=.scripts/lib-gpg.sh
source "${SCRIPT_DIR}/lib-gpg.sh"

DEFAULT_MIRROR_DIR="/tmp/gentoo-mirror"
DEFAULT_REPO_URL="https://github.com/gentoo-mirror/gentoo.git"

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

POSITIONAL_ARGS=()
while (( ${#} > 0 )); do
    case "${1}" in
        -h|--help)
            usage
            exit 0
            ;;
        --)
            shift
            POSITIONAL_ARGS+=("${@}")
            break
            ;;
        -*)
            echo "Error: Unknown option: ${1}" >&2
            usage >&2
            exit 1
            ;;
        *)
            POSITIONAL_ARGS+=("${1}")
            shift
            ;;
    esac
done

MIRROR_DIR="${POSITIONAL_ARGS[0]:-${DEFAULT_MIRROR_DIR}}"
if [[ ! -d "${MIRROR_DIR}" ]]; then
    printf 'Error: Mirror directory does not exist: %s\n' \
        "${MIRROR_DIR}" >&2
    exit 1
fi
MIRROR_DIR="$(cd "${MIRROR_DIR}" && pwd)"
MIRROR_PARENT="$(dirname "${MIRROR_DIR}")"
REPO_URL="${GENTOO_MIRROR_URL:-${DEFAULT_REPO_URL}}"

_fallback_sparse_clone_attempt() {
    cd "${MIRROR_PARENT}" || return
    rm --force --recursive -- "${MIRROR_DIR}" || return
    net_git clone \
        --depth=1 \
        --filter=blob:none \
        --no-checkout \
        --sparse \
        "${REPO_URL}" \
        "${MIRROR_DIR}" || return
    cd "${MIRROR_DIR}" || return
    git sparse-checkout set www-client/google-chrome || return
    net_git checkout || return
}

_FETCH_CHROME_VERIFY_GIT=""
_FETCH_CHROME_GPG_DIR=""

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
        "${MIRROR_DIR}" "HEAD" "${KEY_FILE}" _FETCH_CHROME_GPG_DIR; then
        rm --force --recursive -- "${MIRROR_DIR}/www-client/google-chrome"
        return 1
    fi
}

_FETCH_CHROME_VERIFY_GIT="$(mktemp --directory)"
verify_git="${_FETCH_CHROME_VERIFY_GIT}"
trap _cleanup_fetch_chrome_tmp EXIT
git init --bare --quiet "${verify_git}"

# Exit 2 on transient GitHub API errors so callers can fall back to
# fallback_sparse_clone (which re-verifies HEAD via gpg_verify_pinned_commit
# with an isolated GNUPGHOME and pinned key file).
# Exit 1 fails closed on truncated/malformed JSON, git mktree hash
# mismatches, or missing child trees so integrity errors never fall back.
resolve_verified_child_tree() {
    local parent_oid="${1}"
    local child_name="${2}"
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

cd "${MIRROR_DIR}"

root_tree="$(git cat-file -p HEAD | awk '$1 == "tree" { print $2; exit }')"
if [[ ! "${root_tree}" =~ ^[0-9a-f]{40}$ ]]; then
    echo "Error: Failed to read root tree OID from HEAD." >&2
    exit 1
fi

rc=0
www_client_tree="$(
    resolve_verified_child_tree "${root_tree}" "www-client"
)" || rc="${?}"
if (( rc == 2 )); then
    fallback_sparse_clone
    exit 0
elif (( rc != 0 )); then
    exit "${rc}"
fi

rc=0
chrome_tree="$(
    resolve_verified_child_tree "${www_client_tree}" "google-chrome"
)" || rc="${?}"
if (( rc == 2 )); then
    fallback_sparse_clone
    exit 0
elif (( rc != 0 )); then
    exit "${rc}"
fi

# Fetch the verified tree OID directly into the partial mirror clone:
# GIT_NO_LAZY_FETCH=1 disables implicit promisor fetches,
# fetch.negotiationAlgorithm=noop skips ref negotiation for a raw OID,
# and --no-filter ensures all tree objects and blobs are downloaded.
_fetch_chrome_tree_oid() {
    printf '%s\n' "${chrome_tree}" |
        GIT_NO_LAZY_FETCH=1 net_git \
            -c fetch.negotiationAlgorithm=noop fetch \
            --no-filter \
            --no-tags \
            --no-write-fetch-head \
            --stdin \
            origin
}

if ! NET_RETRY_LABEL="git fetch" net_retry _fetch_chrome_tree_oid; then
    fallback_sparse_clone "Tree OID fetch failed"
    exit 0
fi

mkdir --parents www-client/google-chrome
GIT_NO_LAZY_FETCH=1 git archive "${chrome_tree}" |
    tar -x -C www-client/google-chrome
