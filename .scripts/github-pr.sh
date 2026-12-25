#!/usr/bin/env bash
# Push package update changes to a dedicated branch and open or update a PR.

_GITHUB_PR_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

if ! declare -F net_retry >/dev/null 2>&1; then
    # shellcheck source=.scripts/lib-net.sh
    source "${_GITHUB_PR_DIR}/lib-net.sh"
fi
if ! declare -F pr_branch_fetch >/dev/null 2>&1; then
    # shellcheck source=.scripts/lib-pr-branch.sh
    source "${_GITHUB_PR_DIR}/lib-pr-branch.sh"
fi

_GITHUB_PR_AUTHOR_NAME="github-actions[bot]"
_GITHUB_PR_AUTHOR_EMAIL="41898282+github-actions[bot]@users.noreply.github.com"
_GITHUB_PR_BODY_MAX_CHARS=60000
_GITHUB_PR_MANIFEST_INLINE_MAX_LINES=50
_GITHUB_PR_MANIFEST_INLINE_MAX_BYTES=16384

_GITHUB_PR_BASE_BRANCH=""
_GITHUB_PR_BRANCH=""
_GITHUB_PR_COMMIT_MSG=""
_GITHUB_PR_TARGET_DIR=""
_GITHUB_PR_REPO=""
_GITHUB_PR_BASE_OID=""
_GITHUB_PR_TREE_OID=""
_GITHUB_PR_CONFLICT_PR=""
_GITHUB_PR_TMP_INDEX=""
_GITHUB_PR_TMP_BODY=""

_cleanup_github_pr_tmp() {
    if [[ -n "${_GITHUB_PR_TMP_INDEX:-}" ]]; then
        rm --force "${_GITHUB_PR_TMP_INDEX}"
        _GITHUB_PR_TMP_INDEX=""
    fi
    if [[ -n "${_GITHUB_PR_TMP_BODY:-}" ]]; then
        rm --force "${_GITHUB_PR_TMP_BODY}"
        _GITHUB_PR_TMP_BODY=""
    fi
}

usage() {
    cat << 'EOF'
Usage: github-pr.sh --branch <branch> --message <msg> --target <dir> [options]

Options:
  --base <branch>    PR base branch (default: ${GITHUB_REF_NAME:-main})
  --branch <branch>  Head branch name for the pull request
  --help, -h         Show this help message
  --message <msg>    Commit message and pull request title
  --target <dir>     Package directory to stage and commit

Environment:
  GH_TOKEN           GitHub token for HTTPS Git push/fetch and gh CLI auth
  GITHUB_REF_NAME    Default PR base branch when --base is omitted
  GITHUB_REPOSITORY  Target owner/repo (fallback: gh repo view)
  GITHUB_SERVER_URL  GitHub server base URL (default: https://github.com)
  NET_GH_RETRIES     Retry attempts for gh pr create (default: 4)
EOF
}

require_option_value() {
    local option="${1}"
    local arg_count="${2}"
    local value="${3:-}"

    if (( arg_count < 2 )) || [[ -z "${value}" ]]; then
        printf 'Error: Option %s requires a value.\n' "${option}" >&2
        usage >&2
        return 1
    fi
}

build_pr_body() {
    local target_dir="${1:-${_GITHUB_PR_TARGET_DIR:-}}"
    local base_branch="${2:-${_GITHUB_PR_BASE_BRANCH:-}}"
    local base_oid="${3:-${_GITHUB_PR_BASE_OID:-}}"
    local tree_oid="${4:-${_GITHUB_PR_TREE_OID:-}}"
    local max_lines="${_GITHUB_PR_MANIFEST_INLINE_MAX_LINES}"
    local max_bytes="${_GITHUB_PR_MANIFEST_INLINE_MAX_BYTES}"
    max_lines="${MANIFEST_INLINE_MAX_LINES:-${max_lines}}"
    max_bytes="${MANIFEST_INLINE_MAX_BYTES:-${max_bytes}}"
    local diff_out
    local change_type file_path
    local manifest_changed=0

    diff_out="$(
        git diff --name-status --no-renames \
            "${base_oid}" "${tree_oid}" -- "${target_dir}"
    )" || return 1

    printf 'Automated package update for `%s` targeting `%s`.\n\n' \
        "${target_dir}" "${base_branch}"
    printf '### Changed Files\n\n'
    while IFS=$'\t' read -r change_type file_path; do
        [[ -z "${file_path}" ]] && continue
        printf -- '- `%s` `%s`\n' "${change_type}" "${file_path}"
        if [[ "${file_path}" == "${target_dir}/Manifest" && \
            "${change_type}" != "D" ]]; then
            manifest_changed=1
        fi
    done <<< "${diff_out}"

    if (( manifest_changed == 1 )) && [[ -f "${target_dir}/Manifest" ]]; then
        local manifest_path="${target_dir}/Manifest"
        local manifest_lines=0
        local manifest_entries=0
        local manifest_bytes=0

        manifest_lines="$(wc -l < "${manifest_path}" | tr -d '[:space:]')"
        manifest_bytes="$(wc -c < "${manifest_path}" | tr -d '[:space:]')"
        manifest_entries="$(
            awk 'NF { count++ } END { print count + 0 }' "${manifest_path}"
        )"

        printf '\n### Manifest Checksums\n\n'
        if (( manifest_lines <= max_lines &&
            manifest_bytes <= max_bytes )); then
            printf '```\n'
            cat "${manifest_path}"
            printf '```\n'
        else
            printf 'Manifest has %s entries (%s bytes), ' \
                "${manifest_entries}" "${manifest_bytes}"
            printf 'exceeding the inline PR body limit.\n'
            printf 'Review the full `%s` in the PR diff.\n' "${manifest_path}"
        fi
    else
        manifest_changed=0
    fi

    local ebuild
    local egit_repo=""
    local egit_commit=""
    local has_egit_commit=0
    for ebuild in "${target_dir}"/*.ebuild; do
        [[ -f "${ebuild}" ]] || continue
        egit_repo="$(awk -F'"' '/^EGIT_REPO_URI="/ { print $2; exit }' \
            "${ebuild}")"
        egit_commit="$(awk -F'"' '/^EGIT_COMMIT="/ { print $2; exit }' \
            "${ebuild}")"
        if [[ -n "${egit_commit}" ]]; then
            has_egit_commit=1
            printf '\n### Pinned Upstream Commit\n\n'
            if [[ -n "${egit_repo}" ]]; then
                printf -- '- Repository: `%s`\n' "${egit_repo}"
            fi
            printf -- '- Commit: `%s`\n' "${egit_commit}"
            break
        fi
    done

    if (( manifest_changed == 1 && has_egit_commit == 1 )); then
        printf '\nReview the upstream release diff, pinned commit, and '
        printf 'checksums before merging into `%s`.\n' "${base_branch}"
    elif (( manifest_changed == 1 )); then
        printf '\nReview the upstream release diff and checksums before '
        printf 'merging into `%s`.\n' "${base_branch}"
    elif (( has_egit_commit == 1 )); then
        printf '\nReview the upstream release diff and pinned commit '
        printf 'before merging into `%s`.\n' "${base_branch}"
    else
        printf '\nReview the upstream release diff before '
        printf 'merging into `%s`.\n' "${base_branch}"
    fi
}

write_pr_body() {
    local out_file="${1}"
    local max_chars="${PR_BODY_MAX_CHARS:-${_GITHUB_PR_BODY_MAX_CHARS}}"
    local body=""
    local notice=""
    local keep_chars=0

    body="$(
        build_pr_body \
            "${_GITHUB_PR_TARGET_DIR}" \
            "${_GITHUB_PR_BASE_BRANCH}" \
            "${_GITHUB_PR_BASE_OID}" \
            "${_GITHUB_PR_TREE_OID}"
    )" || return 1
    if (( ${#body} > max_chars )); then
        notice=$'\n\n...(truncated to fit GitHub PR body limit; '
        notice+='see PR diff for full details)'
        keep_chars=$(( max_chars - ${#notice} ))
        body="${body:0:keep_chars}${notice}"
    fi
    printf '%s\n' "${body}" > "${out_file}"
}

is_pr_permission_error() {
    case "${1}" in
        *"not permitted to create or approve pull requests"* | \
        *"HTTP 403"* | \
        *"Resource not accessible by integration"*)
            return 0
            ;;
        *)
            return 1
            ;;
    esac
}

create_pr_attempt() {
    local create_out=""
    local rc=0
    local existing_pr=""

    if create_out="$(
        net_gh_once pr create \
            --base "${_GITHUB_PR_BASE_BRANCH}" \
            --body-file "${_GITHUB_PR_TMP_BODY}" \
            --head "${_GITHUB_PR_BRANCH}" \
            --repo "${_GITHUB_PR_REPO}" \
            --title "${_GITHUB_PR_COMMIT_MSG}" 2>&1
    )"; then
        if [[ -n "${create_out}" ]]; then
            printf '%s\n' "${create_out}"
        fi
        return 0
    else
        rc="${?}"
    fi

    if [[ "${create_out}" == *"already exists"* ]]; then
        existing_pr="$(
            NET_GH_RETRIES=1 \
                pr_branch_find_open_pr \
                    "${_GITHUB_PR_REPO}" \
                    "${_GITHUB_PR_BRANCH}" \
                    "${_GITHUB_PR_BASE_BRANCH}" || true
        )"
        if [[ -n "${existing_pr}" ]]; then
            _GITHUB_PR_CONFLICT_PR="${existing_pr}"
            return 0
        fi
    fi

    if is_pr_permission_error "${create_out}"; then
        printf '%s\n' "${create_out}" >&2
        printf 'Error: PR creation failed due to repository permissions. ' >&2
        printf 'Enable "Allow GitHub Actions to create and approve pull ' >&2
        printf 'requests" in repository Actions settings.\n' >&2
        # Exit directly instead of returning to abort the net_retry loop
        # on permanent permission errors.
        exit "${rc}"
    fi

    if [[ -n "${create_out}" ]]; then
        printf '%s\n' "${create_out}" >&2
    fi
    return "${rc}"
}

main() {
    set -euo pipefail

    _GITHUB_PR_BASE_BRANCH="${GITHUB_REF_NAME:-main}"
    _GITHUB_PR_BRANCH=""
    _GITHUB_PR_COMMIT_MSG=""
    _GITHUB_PR_TARGET_DIR=""
    _GITHUB_PR_REPO=""
    _GITHUB_PR_BASE_OID=""
    _GITHUB_PR_TREE_OID=""
    _GITHUB_PR_CONFLICT_PR=""
    _GITHUB_PR_TMP_INDEX=""
    _GITHUB_PR_TMP_BODY=""

    while (( ${#} > 0 )); do
        case "${1}" in
            --base)
                require_option_value "${1}" "${#}" "${2:-}" || return 1
                _GITHUB_PR_BASE_BRANCH="${2}"
                shift 2
                ;;
            --branch)
                require_option_value "${1}" "${#}" "${2:-}" || return 1
                _GITHUB_PR_BRANCH="${2}"
                shift 2
                ;;
            -h|--help)
                usage
                return 0
                ;;
            --message)
                require_option_value "${1}" "${#}" "${2:-}" || return 1
                _GITHUB_PR_COMMIT_MSG="${2}"
                shift 2
                ;;
            --target)
                require_option_value "${1}" "${#}" "${2:-}" || return 1
                _GITHUB_PR_TARGET_DIR="${2%/}"
                shift 2
                ;;
            *)
                printf 'Error: Unknown option: %s\n' "${1}" >&2
                usage >&2
                return 1
                ;;
        esac
    done

    _GITHUB_PR_BRANCH="$(_pr_branch_normalize "${_GITHUB_PR_BRANCH}")"
    _GITHUB_PR_BASE_BRANCH="$(
        _pr_branch_normalize "${_GITHUB_PR_BASE_BRANCH}"
    )"

    if [[ -z "${_GITHUB_PR_BRANCH}" || -z "${_GITHUB_PR_COMMIT_MSG}" ||
        -z "${_GITHUB_PR_TARGET_DIR}" ]]; then
        printf 'Error: --branch, --message, and --target are required.\n' >&2
        usage >&2
        return 1
    fi

    if [[ -z "${_GITHUB_PR_BASE_BRANCH}" ]]; then
        printf 'Error: --base must specify a non-empty branch name.\n' >&2
        usage >&2
        return 1
    fi

    if [[ "${_GITHUB_PR_BRANCH}" == "main" ||
        "${_GITHUB_PR_BRANCH}" == "${_GITHUB_PR_BASE_BRANCH}" ]]; then
        printf 'Error: Refusing to use protected branch %s as PR head.\n' \
            "${_GITHUB_PR_BRANCH}" >&2
        return 1
    fi

    local status_output
    status_output="$(git status --porcelain -- "${_GITHUB_PR_TARGET_DIR}")"
    if [[ -z "${status_output}" ]]; then
        printf 'No changes in %s.\n' "${_GITHUB_PR_TARGET_DIR}"
        return 0
    fi

    _GITHUB_PR_REPO="$(_pr_branch_resolve_repo "." || true)"
    _GITHUB_PR_BASE_OID="$(git rev-parse HEAD)"

    if [[ -z "${_GITHUB_PR_REPO}" || -z "${_GITHUB_PR_BASE_OID}" ]]; then
        printf 'Error: Missing repository or HEAD OID context. ' >&2
        printf 'Set GITHUB_REPOSITORY, run gh auth login, ' >&2
        printf 'or verify HEAD.\n' >&2
        return 1
    fi

    _GITHUB_PR_TMP_INDEX="$(mktemp)"
    _GITHUB_PR_TMP_BODY="$(mktemp)"
    trap _cleanup_github_pr_tmp EXIT

    GIT_INDEX_FILE="${_GITHUB_PR_TMP_INDEX}" \
        git read-tree "${_GITHUB_PR_BASE_OID}"
    GIT_INDEX_FILE="${_GITHUB_PR_TMP_INDEX}" \
        git add --all -- "${_GITHUB_PR_TARGET_DIR}"
    _GITHUB_PR_TREE_OID="$(
        GIT_INDEX_FILE="${_GITHUB_PR_TMP_INDEX}" git write-tree
    )"

    local remote_ref="refs/remotes/origin/${_GITHUB_PR_BRANCH}"
    local remote_branch_exists=0
    pr_branch_fetch --no-blob-filter --no-open-pr-check --strict \
        "." "${_GITHUB_PR_BRANCH}"
    if [[ "${PR_BRANCH_FETCH_STATUS:-}" == "fetched" ]]; then
        remote_branch_exists=1
    fi

    local tree_unchanged=0
    local remote_tree
    if (( remote_branch_exists == 1 )); then
        remote_tree="$(git rev-parse "${remote_ref}^{tree}")"
        if [[ "${remote_tree}" == "${_GITHUB_PR_TREE_OID}" ]]; then
            tree_unchanged=1
        fi
    fi

    local commit_oid
    if (( tree_unchanged == 0 )); then
        commit_oid="$(
            GIT_AUTHOR_NAME="${_GITHUB_PR_AUTHOR_NAME}" \
            GIT_AUTHOR_EMAIL="${_GITHUB_PR_AUTHOR_EMAIL}" \
            GIT_COMMITTER_NAME="${_GITHUB_PR_AUTHOR_NAME}" \
            GIT_COMMITTER_EMAIL="${_GITHUB_PR_AUTHOR_EMAIL}" \
            git commit-tree \
                -m "${_GITHUB_PR_COMMIT_MSG}" \
                -p "${_GITHUB_PR_BASE_OID}" \
                "${_GITHUB_PR_TREE_OID}"
        )"
        printf 'Pushing update branch %s to %s...\n' \
            "${_GITHUB_PR_BRANCH}" "${_GITHUB_PR_REPO}"
        net_retry pr_branch_git push --force origin \
            "${commit_oid}:refs/heads/${_GITHUB_PR_BRANCH}"
    else
        printf 'Remote branch %s already matches generated tree.\n' \
            "${_GITHUB_PR_BRANCH}"
    fi

    write_pr_body "${_GITHUB_PR_TMP_BODY}"

    local existing_pr
    existing_pr="$(
        pr_branch_find_open_pr \
            "${_GITHUB_PR_REPO}" \
            "${_GITHUB_PR_BRANCH}" \
            "${_GITHUB_PR_BASE_BRANCH}"
    )"

    if [[ -n "${existing_pr}" ]]; then
        if (( tree_unchanged == 1 )); then
            printf 'Existing PR #%s on %s is already up to date.\n' \
                "${existing_pr}" "${_GITHUB_PR_REPO}"
        else
            printf 'Updating existing PR #%s on %s.\n' \
                "${existing_pr}" "${_GITHUB_PR_REPO}"
            net_gh pr edit "${existing_pr}" \
                --body-file "${_GITHUB_PR_TMP_BODY}" \
                --repo "${_GITHUB_PR_REPO}" \
                --title "${_GITHUB_PR_COMMIT_MSG}"
        fi
    else
        _GITHUB_PR_CONFLICT_PR=""
        printf 'Opening new PR on %s (%s -> %s).\n' \
            "${_GITHUB_PR_REPO}" \
            "${_GITHUB_PR_BRANCH}" \
            "${_GITHUB_PR_BASE_BRANCH}"
        NET_RETRY_ATTEMPTS="${NET_GH_RETRIES:-4}" \
        NET_RETRY_LABEL="gh pr create" \
            net_retry create_pr_attempt
        if [[ -n "${_GITHUB_PR_CONFLICT_PR}" ]]; then
            printf 'Updating existing PR #%s on %s.\n' \
                "${_GITHUB_PR_CONFLICT_PR}" "${_GITHUB_PR_REPO}"
            net_gh pr edit "${_GITHUB_PR_CONFLICT_PR}" \
                --body-file "${_GITHUB_PR_TMP_BODY}" \
                --repo "${_GITHUB_PR_REPO}" \
                --title "${_GITHUB_PR_COMMIT_MSG}"
        fi
    fi
}

if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    main "${@}"
fi
