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

_FETCH_CHROME_DEFAULT_REPO_URL="https://github.com/gentoo-mirror/gentoo.git"
_FETCH_CHROME_VERIFY_GIT=""
_FETCH_CHROME_GPG_DIR=""
_FETCH_CHROME_STAGE_DIR=""

usage() {
    cat << 'EOF'
Usage: fetch-chrome-tree.sh [options] <mirror_dir>

Resolve and verify the www-client/google-chrome git tree OID from a signed
gentoo-mirror/gentoo commit using git mktree hash verification, then extract
the tree into mirror_dir/www-client/google-chrome.

Options:
  --help, -h  Show this help message

Arguments:
  mirror_dir  Path to cloned gentoo-mirror repo (required)

Environment:
  GENTOO_MIRROR_URL  Fallback clone URL
                     (default: https://github.com/gentoo-mirror/gentoo.git)
  GH_TOKEN           GitHub token for gh CLI GitHub API requests
EOF
}

parse_args() {
    local -a positional_args=()

    SHOW_HELP=0
    MIRROR_ARG=""
    while (( ${#} > 0 )); do
        case "${1}" in
            -h|--help)
                SHOW_HELP=1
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

    MIRROR_ARG="${positional_args[0]:-}"
    if [[ -z "${MIRROR_ARG}" ]]; then
        echo "Error: Missing required argument: mirror_dir" >&2
        usage >&2
        return 1
    fi
}

_fallback_sparse_clone_attempt() {
    local stage_repo="${1}"
    local repo_url="${2}"

    (
        rm --force --recursive -- "${stage_repo}" || exit
        net_git clone \
            --depth=1 \
            --filter=blob:none \
            --no-checkout \
            --sparse \
            "${repo_url}" \
            "${stage_repo}" || exit
        cd "${stage_repo}" || exit
        git sparse-checkout set www-client/google-chrome || exit
        net_git checkout || exit
    )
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
    if [[ -n "${_FETCH_CHROME_STAGE_DIR:-}" ]]; then
        rm --force --recursive -- "${_FETCH_CHROME_STAGE_DIR}"
        _FETCH_CHROME_STAGE_DIR=""
    fi
}

fallback_sparse_clone() {
    local mirror_dir="${1}"
    local repo_url="${2}"
    local reason="${3:-GitHub API request failed}"
    local key_file="${4:-${_FETCH_CHROME_KEY_FILE}}"
    local gpg_track_var="${5-_FETCH_CHROME_GPG_DIR}"
    local stage_root=""
    local stage_repo=""
    local target_chrome="${mirror_dir}/www-client/google-chrome"
    local rc=0

    printf 'Warning: %s; ' "${reason}" >&2
    printf 'falling back to sparse-checkout clone.\n' >&2
    stage_root="$(mktemp --directory)" || return
    _FETCH_CHROME_STAGE_DIR="${stage_root}"
    stage_repo="${stage_root}/mirror"

    rc=0
    NET_RETRY_LABEL="git sparse-clone" \
        net_retry _fallback_sparse_clone_attempt \
            "${stage_repo}" "${repo_url}" || rc="${?}"
    if (( rc != 0 )); then
        rm --force --recursive -- "${stage_root}"
        _FETCH_CHROME_STAGE_DIR=""
        return "${rc}"
    fi
    if ! gpg_verify_pinned_commit \
        "${stage_repo}" \
        "HEAD" \
        "${key_file}" \
        "${gpg_track_var}"; then
        rm --force --recursive -- "${stage_root}" "${target_chrome}"
        _FETCH_CHROME_STAGE_DIR=""
        return 1
    fi

    if ! mkdir --parents "${mirror_dir}/www-client" ||
        ! rm --force --recursive -- "${target_chrome}" ||
        ! cp --archive \
            "${stage_repo}/www-client/google-chrome" \
            "${target_chrome}"; then
        rm --force --recursive -- "${stage_root}" "${target_chrome}"
        _FETCH_CHROME_STAGE_DIR=""
        return 1
    fi
    rm --force --recursive -- "${stage_root}"
    _FETCH_CHROME_STAGE_DIR=""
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

# Walk root_tree -> www-client -> google-chrome via verified GitHub trees.
# Propagates exit 2 on transient API errors and exit 1 on integrity failures.
resolve_chrome_tree_oid() {
    local root_tree="${1}"
    local verify_git="${2:-${_FETCH_CHROME_VERIFY_GIT:-}}"
    local current_oid="${root_tree}"
    local child_name
    local rc=0

    for child_name in www-client google-chrome; do
        rc=0
        current_oid="$(
            resolve_verified_child_tree \
                "${current_oid}" "${child_name}" "${verify_git}"
        )" || rc="${?}"
        if (( rc != 0 )); then
            return "${rc}"
        fi
    done

    printf '%s\n' "${current_oid}"
}

# Fetch the verified tree OID directly into the partial mirror clone:
# GIT_NO_LAZY_FETCH=1 disables implicit promisor fetches,
# fetch.negotiationAlgorithm=noop skips ref negotiation for a raw OID,
# and --no-filter ensures all tree objects and blobs are downloaded.
_fetch_chrome_tree_oid() {
    local tree_oid="${1}"
    local mirror_dir="${2:-.}"

    printf '%s\n' "${tree_oid}" |
        GIT_NO_LAZY_FETCH=1 net_git \
            -C "${mirror_dir}" \
            -c fetch.negotiationAlgorithm=noop fetch \
            --no-filter \
            --no-tags \
            --no-write-fetch-head \
            --stdin \
            origin
}

main() {
    set -euo pipefail

    _FETCH_CHROME_VERIFY_GIT=""
    _FETCH_CHROME_GPG_DIR=""
    _FETCH_CHROME_STAGE_DIR=""

    local SHOW_HELP=0
    local MIRROR_ARG=""
    parse_args "${@}" || return "${?}"
    if (( SHOW_HELP == 1 )); then
        usage
        return 0
    fi

    if [[ ! -d "${MIRROR_ARG}" ]]; then
        printf 'Error: Mirror directory does not exist: %s\n' \
            "${MIRROR_ARG}" >&2
        return 1
    fi

    local mirror_dir repo_url root_tree tree_oid
    mirror_dir="$(cd "${MIRROR_ARG}" && pwd)"
    repo_url="${GENTOO_MIRROR_URL:-${_FETCH_CHROME_DEFAULT_REPO_URL}}"

    _FETCH_CHROME_VERIFY_GIT="$(mktemp --directory)"
    trap _cleanup_fetch_chrome_tmp EXIT
    git init --bare --quiet "${_FETCH_CHROME_VERIFY_GIT}"

    root_tree="$(
        git -C "${mirror_dir}" cat-file -p HEAD |
            awk '$1 == "tree" { print $2; exit }'
    )"
    if [[ ! "${root_tree}" =~ ^[0-9a-f]{40}$ ]]; then
        echo "Error: Failed to read root tree OID from HEAD." >&2
        return 1
    fi

    local rc=0
    tree_oid="$(
        resolve_chrome_tree_oid \
            "${root_tree}" "${_FETCH_CHROME_VERIFY_GIT}"
    )" || rc="${?}"
    if (( rc == 2 )); then
        fallback_sparse_clone "${mirror_dir}" "${repo_url}"
        return 0
    elif (( rc != 0 )); then
        return "${rc}"
    fi

    if ! NET_RETRY_LABEL="git fetch" \
        net_retry _fetch_chrome_tree_oid "${tree_oid}" "${mirror_dir}"; then
        fallback_sparse_clone \
            "${mirror_dir}" "${repo_url}" "Tree OID fetch failed"
        return 0
    fi

    local extract_dir="${mirror_dir}/www-client/google-chrome"
    mkdir --parents "${extract_dir}"
    GIT_NO_LAZY_FETCH=1 git -C "${mirror_dir}" archive "${tree_oid}" |
        tar -x -C "${extract_dir}"
}

if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    main "${@}"
fi
