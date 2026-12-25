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
_GITHUB_PR_PERM_ERROR_RC=75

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

render_pr_changed_files() {
    local target_dir="${1}"
    local base_branch="${2}"
    local diff_out="${3}"
    local change_type file_path

    printf 'Automated package update for `%s` targeting `%s`.\n\n' \
        "${target_dir}" "${base_branch}"
    printf '### Changed Files\n\n'
    while IFS=$'\t' read -r change_type file_path; do
        [[ -z "${file_path}" ]] && continue
        printf -- '- `%s` `%s`\n' "${change_type}" "${file_path}"
    done <<< "${diff_out}"
}

render_pr_manifest_section() {
    local target_dir="${1}"
    local diff_out="${2}"
    local max_lines="${3:-${_GITHUB_PR_MANIFEST_INLINE_MAX_LINES}}"
    local max_bytes="${4:-${_GITHUB_PR_MANIFEST_INLINE_MAX_BYTES}}"
    local manifest_path="${target_dir}/Manifest"
    local change_type file_path
    local manifest_changed=0
    local manifest_lines=0
    local manifest_entries=0
    local manifest_bytes=0

    while IFS=$'\t' read -r change_type file_path; do
        [[ -z "${file_path}" ]] && continue
        if [[ "${file_path}" == "${manifest_path}" && \
            "${change_type}" != "D" ]]; then
            manifest_changed=1
            break
        fi
    done <<< "${diff_out}"

    if (( manifest_changed == 0 )) || [[ ! -f "${manifest_path}" ]]; then
        return 1
    fi

    manifest_lines="$(wc -l < "${manifest_path}" | tr -d '[:space:]')"
    manifest_bytes="$(wc -c < "${manifest_path}" | tr -d '[:space:]')"
    manifest_entries="$(
        awk 'NF { count++ } END { print count + 0 }' "${manifest_path}"
    )"

    printf '\n### Manifest Checksums\n\n'
    if (( manifest_lines <= max_lines && manifest_bytes <= max_bytes )); then
        printf '```\n'
        cat "${manifest_path}"
        printf '```\n'
    else
        printf 'Manifest has %s entries (%s bytes), ' \
            "${manifest_entries}" "${manifest_bytes}"
        printf 'exceeding the inline PR body limit.\n'
        printf 'Review the full `%s` in the PR diff.\n' "${manifest_path}"
    fi
    return 0
}

render_pr_egit_section() {
    local target_dir="${1}"
    local ebuild
    local egit_repo=""
    local egit_commit=""

    for ebuild in "${target_dir}"/*.ebuild; do
        [[ -f "${ebuild}" ]] || continue
        egit_repo="$(awk -F'"' '/^EGIT_REPO_URI="/ { print $2; exit }' \
            "${ebuild}")"
        egit_commit="$(awk -F'"' '/^EGIT_COMMIT="/ { print $2; exit }' \
            "${ebuild}")"
        if [[ -n "${egit_commit}" ]]; then
            printf '\n### Pinned Upstream Commit\n\n'
            if [[ -n "${egit_repo}" ]]; then
                printf -- '- Repository: `%s`\n' "${egit_repo}"
            fi
            printf -- '- Commit: `%s`\n' "${egit_commit}"
            return 0
        fi
    done
    return 1
}

render_pr_review_footer() {
    local base_branch="${1}"
    local has_manifest="${2:-0}"
    local has_egit_commit="${3:-0}"

    if (( has_manifest == 1 && has_egit_commit == 1 )); then
        printf '\nReview the upstream release diff, pinned commit, and '
        printf 'checksums before merging into `%s`.\n' "${base_branch}"
    elif (( has_manifest == 1 )); then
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

build_pr_body() {
    local target_dir="${1:-}"
    local base_branch="${2:-}"
    local base_oid="${3:-}"
    local tree_oid="${4:-}"
    local max_lines="${_GITHUB_PR_MANIFEST_INLINE_MAX_LINES}"
    local max_bytes="${_GITHUB_PR_MANIFEST_INLINE_MAX_BYTES}"
    max_lines="${MANIFEST_INLINE_MAX_LINES:-${max_lines}}"
    max_bytes="${MANIFEST_INLINE_MAX_BYTES:-${max_bytes}}"
    local diff_out
    local has_manifest=0
    local has_egit_commit=0

    diff_out="$(
        git diff --name-status --no-renames \
            "${base_oid}" "${tree_oid}" -- "${target_dir}"
    )" || return 1

    render_pr_changed_files "${target_dir}" "${base_branch}" "${diff_out}"
    if render_pr_manifest_section "${target_dir}" "${diff_out}" \
        "${max_lines}" "${max_bytes}"; then
        has_manifest=1
    fi
    if render_pr_egit_section "${target_dir}"; then
        has_egit_commit=1
    fi
    render_pr_review_footer "${base_branch}" \
        "${has_manifest}" "${has_egit_commit}"
}

write_pr_body() {
    local out_file="${1}"
    local target_dir="${2:-}"
    local base_branch="${3:-}"
    local base_oid="${4:-}"
    local tree_oid="${5:-}"
    local max_chars="${PR_BODY_MAX_CHARS:-${_GITHUB_PR_BODY_MAX_CHARS}}"
    local body=""
    local notice=""
    local keep_chars=0

    body="$(
        build_pr_body \
            "${target_dir}" \
            "${base_branch}" \
            "${base_oid}" \
            "${tree_oid}"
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
    local _repo="${1}"
    local _branch="${2}"
    local _base_branch="${3}"
    local _commit_msg="${4}"
    local _body_file="${5}"
    local _conflict_var="${6:-}"
    local _create_out=""
    local _rc=0
    local _existing_pr=""

    if _create_out="$(
        net_gh_once pr create \
            --base "${_base_branch}" \
            --body-file "${_body_file}" \
            --head "${_branch}" \
            --repo "${_repo}" \
            --title "${_commit_msg}" 2>&1
    )"; then
        if [[ -n "${_create_out}" ]]; then
            printf '%s\n' "${_create_out}"
        fi
        return 0
    else
        _rc="${?}"
    fi

    if [[ "${_create_out}" == *"already exists"* ]]; then
        _existing_pr="$(
            NET_GH_RETRIES=1 \
                pr_branch_find_open_pr \
                    "${_repo}" \
                    "${_branch}" \
                    "${_base_branch}" || true
        )"
        if [[ -n "${_existing_pr}" ]]; then
            if [[ -n "${_conflict_var}" ]]; then
                printf -v "${_conflict_var}" '%s' "${_existing_pr}"
            fi
            return 0
        fi
    fi

    if is_pr_permission_error "${_create_out}"; then
        printf '%s\n' "${_create_out}" >&2
        printf 'Error: PR creation failed due to repository permissions. ' >&2
        printf 'Enable "Allow GitHub Actions to create and approve pull ' >&2
        printf 'requests" in repository Actions settings.\n' >&2
        # Return sentinel so net_retry aborts immediately without exiting.
        return "${_GITHUB_PR_PERM_ERROR_RC}"
    fi

    if [[ -n "${_create_out}" ]]; then
        printf '%s\n' "${_create_out}" >&2
    fi
    # Remap genuine sentinel exit codes to 1 so transient errors still retry.
    if (( _rc == _GITHUB_PR_PERM_ERROR_RC )); then
        return 1
    fi
    return "${_rc}"
}

validate_pr_args() {
    local branch="${1}"
    local base_branch="${2}"
    local commit_msg="${3}"
    local target_dir="${4}"

    if [[ -z "${branch}" || -z "${commit_msg}" || -z "${target_dir}" ]]; then
        printf 'Error: --branch, --message, and --target are required.\n' >&2
        usage >&2
        return 1
    fi

    if [[ -z "${base_branch}" ]]; then
        printf 'Error: --base must specify a non-empty branch name.\n' >&2
        usage >&2
        return 1
    fi

    if [[ "${branch}" == "main" || "${branch}" == "${base_branch}" ]]; then
        printf 'Error: Refusing to use protected branch %s as PR head.\n' \
            "${branch}" >&2
        return 1
    fi
}

parse_cli_args() {
    local _base_var="${1}"
    local _branch_var="${2}"
    local _msg_var="${3}"
    local _target_var="${4}"
    local _help_var="${5}"
    shift 5

    local _base_branch="${GITHUB_REF_NAME:-main}"
    local _branch=""
    local _commit_msg=""
    local _target_dir=""

    printf -v "${_help_var}" '0'
    while (( ${#} > 0 )); do
        case "${1}" in
            --base)
                require_option_value "${1}" "${#}" "${2:-}" || return 1
                _base_branch="${2}"
                shift 2
                ;;
            --branch)
                require_option_value "${1}" "${#}" "${2:-}" || return 1
                _branch="${2}"
                shift 2
                ;;
            -h|--help)
                usage
                printf -v "${_help_var}" '1'
                return 0
                ;;
            --message)
                require_option_value "${1}" "${#}" "${2:-}" || return 1
                _commit_msg="${2}"
                shift 2
                ;;
            --target)
                require_option_value "${1}" "${#}" "${2:-}" || return 1
                _target_dir="${2%/}"
                shift 2
                ;;
            *)
                printf 'Error: Unknown option: %s\n' "${1}" >&2
                usage >&2
                return 1
                ;;
        esac
    done

    _branch="$(_pr_branch_normalize "${_branch}")"
    _base_branch="$(_pr_branch_normalize "${_base_branch}")"

    validate_pr_args \
        "${_branch}" "${_base_branch}" "${_commit_msg}" "${_target_dir}" \
        || return 1

    printf -v "${_base_var}" '%s' "${_base_branch}"
    printf -v "${_branch_var}" '%s' "${_branch}"
    printf -v "${_msg_var}" '%s' "${_commit_msg}"
    printf -v "${_target_var}" '%s' "${_target_dir}"
}

resolve_repo_context() {
    local _repo_var="${1}"
    local _base_oid_var="${2}"
    local _repo=""
    local _base_oid=""

    _repo="$(_pr_branch_resolve_repo "." || true)"
    _base_oid="$(git rev-parse HEAD)" || return

    if [[ -z "${_repo}" || -z "${_base_oid}" ]]; then
        printf 'Error: Missing repository or HEAD OID context. ' >&2
        printf 'Set GITHUB_REPOSITORY, run gh auth login, ' >&2
        printf 'or verify HEAD.\n' >&2
        return 1
    fi

    printf -v "${_repo_var}" '%s' "${_repo}"
    printf -v "${_base_oid_var}" '%s' "${_base_oid}"
}

build_target_tree() {
    local tmp_index="${1}"
    local base_oid="${2}"
    local target_dir="${3}"

    GIT_INDEX_FILE="${tmp_index}" git read-tree "${base_oid}" || return
    GIT_INDEX_FILE="${tmp_index}" git add --all -- "${target_dir}" || return
    GIT_INDEX_FILE="${tmp_index}" git write-tree
}

sync_remote_branch() {
    local _repo="${1}"
    local _branch="${2}"
    local _base_oid="${3}"
    local _tree_oid="${4}"
    local _commit_msg="${5}"
    local _tree_unchanged_var="${6}"
    local _remote_ref="refs/remotes/origin/${_branch}"
    local _remote_branch_exists=0
    local _tree_unchanged=0
    local _remote_tree=""
    local _commit_oid=""

    pr_branch_fetch --no-blob-filter --no-open-pr-check --strict \
        "." "${_branch}" || return
    if [[ "${PR_BRANCH_FETCH_STATUS:-}" == "fetched" ]]; then
        _remote_branch_exists=1
    fi

    if (( _remote_branch_exists == 1 )); then
        _remote_tree="$(git rev-parse "${_remote_ref}^{tree}")" || return
        if [[ "${_remote_tree}" == "${_tree_oid}" ]]; then
            _tree_unchanged=1
        fi
    fi

    if (( _tree_unchanged == 0 )); then
        _commit_oid="$(
            GIT_AUTHOR_NAME="${_GITHUB_PR_AUTHOR_NAME}" \
            GIT_AUTHOR_EMAIL="${_GITHUB_PR_AUTHOR_EMAIL}" \
            GIT_COMMITTER_NAME="${_GITHUB_PR_AUTHOR_NAME}" \
            GIT_COMMITTER_EMAIL="${_GITHUB_PR_AUTHOR_EMAIL}" \
            git commit-tree \
                -m "${_commit_msg}" \
                -p "${_base_oid}" \
                "${_tree_oid}"
        )" || return
        printf 'Pushing update branch %s to %s...\n' "${_branch}" "${_repo}"
        net_retry pr_branch_git push --force origin \
            "${_commit_oid}:refs/heads/${_branch}" || return
    else
        printf 'Remote branch %s already matches generated tree.\n' \
            "${_branch}"
    fi

    printf -v "${_tree_unchanged_var}" '%s' "${_tree_unchanged}"
}

upsert_pull_request() {
    local repo="${1}"
    local branch="${2}"
    local base_branch="${3}"
    local commit_msg="${4}"
    local body_file="${5}"
    local tree_unchanged="${6}"
    local existing_pr=""
    local conflict_pr=""
    local rc=0

    existing_pr="$(
        pr_branch_find_open_pr \
            "${repo}" \
            "${branch}" \
            "${base_branch}"
    )" || return

    if [[ -n "${existing_pr}" ]]; then
        if (( tree_unchanged == 1 )); then
            printf 'Existing PR #%s on %s is already up to date.\n' \
                "${existing_pr}" "${repo}"
        else
            printf 'Updating existing PR #%s on %s.\n' \
                "${existing_pr}" "${repo}"
            net_gh pr edit "${existing_pr}" \
                --body-file "${body_file}" \
                --repo "${repo}" \
                --title "${commit_msg}" || return
        fi
        return 0
    fi

    printf 'Opening new PR on %s (%s -> %s).\n' \
        "${repo}" "${branch}" "${base_branch}"
    if NET_RETRY_ATTEMPTS="${NET_GH_RETRIES:-4}" \
        NET_RETRY_LABEL="gh pr create" \
        NET_RETRY_STOP_RC="${_GITHUB_PR_PERM_ERROR_RC}" \
        net_retry create_pr_attempt \
            "${repo}" "${branch}" "${base_branch}" \
            "${commit_msg}" "${body_file}" "conflict_pr"; then
        rc=0
    else
        rc="${?}"
    fi
    if (( rc == _GITHUB_PR_PERM_ERROR_RC )); then
        return 1
    fi
    if (( rc != 0 )); then
        return "${rc}"
    fi

    if [[ -n "${conflict_pr}" ]]; then
        printf 'Updating existing PR #%s on %s.\n' \
            "${conflict_pr}" "${repo}"
        net_gh pr edit "${conflict_pr}" \
            --body-file "${body_file}" \
            --repo "${repo}" \
            --title "${commit_msg}" || return
    fi
}

main() {
    set -euo pipefail

    local base_branch=""
    local branch=""
    local commit_msg=""
    local target_dir=""
    local show_help=0
    local repo=""
    local base_oid=""
    local tree_oid=""
    local tree_unchanged=0
    local status_output=""

    _GITHUB_PR_TMP_INDEX=""
    _GITHUB_PR_TMP_BODY=""

    parse_cli_args \
        base_branch branch commit_msg target_dir show_help "${@}"
    if (( show_help == 1 )); then
        return 0
    fi

    status_output="$(git status --porcelain -- "${target_dir}")"
    if [[ -z "${status_output}" ]]; then
        printf 'No changes in %s.\n' "${target_dir}"
        return 0
    fi

    resolve_repo_context repo base_oid

    _GITHUB_PR_TMP_INDEX="$(mktemp)"
    _GITHUB_PR_TMP_BODY="$(mktemp)"
    trap _cleanup_github_pr_tmp EXIT

    tree_oid="$(
        build_target_tree \
            "${_GITHUB_PR_TMP_INDEX}" "${base_oid}" "${target_dir}"
    )"
    sync_remote_branch \
        "${repo}" "${branch}" "${base_oid}" "${tree_oid}" \
        "${commit_msg}" tree_unchanged
    write_pr_body \
        "${_GITHUB_PR_TMP_BODY}" "${target_dir}" "${base_branch}" \
        "${base_oid}" "${tree_oid}"
    upsert_pull_request \
        "${repo}" "${branch}" "${base_branch}" "${commit_msg}" \
        "${_GITHUB_PR_TMP_BODY}" "${tree_unchanged}"
}

if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    main "${@}"
fi
