#!/usr/bin/env bash
# Push package update changes to a dedicated branch and open or update a PR.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# shellcheck source=.scripts/lib-net.sh
source "${SCRIPT_DIR}/lib-net.sh"
# shellcheck source=.scripts/lib-pr-branch.sh
source "${SCRIPT_DIR}/lib-pr-branch.sh"

BASE_BRANCH="${GITHUB_REF_NAME:-main}"
PR_BRANCH=""
COMMIT_MSG=""
TARGET_DIR=""
AUTHOR_NAME="github-actions[bot]"
AUTHOR_EMAIL="41898282+github-actions[bot]@users.noreply.github.com"

usage() {
    cat << 'EOF'
Usage: github-pr.sh --branch <branch> --message <msg> --target <dir> [options]

Options:
  --base <branch>    PR base branch (default: ${GITHUB_REF_NAME:-main})
  --branch <branch>  Head branch name for the pull request
  --help             Show this help message
  --message <msg>    Commit message and pull request title
  --target <dir>     Package directory to stage and commit
EOF
}

require_option_value() {
    local option="${1}"
    local arg_count="${2}"
    local value="${3:-}"

    if (( arg_count < 2 )) || [[ -z "${value}" ]]; then
        printf 'Error: Option %s requires a value.\n' "${option}" >&2
        usage >&2
        exit 1
    fi
}

while (( ${#} > 0 )); do
    case "${1}" in
        --base)
            require_option_value "${1}" "${#}" "${2:-}"
            BASE_BRANCH="${2}"
            shift 2
            ;;
        --branch)
            require_option_value "${1}" "${#}" "${2:-}"
            PR_BRANCH="${2}"
            shift 2
            ;;
        --help)
            usage
            exit 0
            ;;
        --message)
            require_option_value "${1}" "${#}" "${2:-}"
            COMMIT_MSG="${2}"
            shift 2
            ;;
        --target)
            require_option_value "${1}" "${#}" "${2:-}"
            TARGET_DIR="${2%/}"
            shift 2
            ;;
        *)
            printf 'Error: Unknown option: %s\n' "${1}" >&2
            usage >&2
            exit 1
            ;;
    esac
done

PR_BRANCH="$(_pr_branch_normalize "${PR_BRANCH}")"
BASE_BRANCH="$(_pr_branch_normalize "${BASE_BRANCH}")"

if [[ -z "${PR_BRANCH}" || -z "${COMMIT_MSG}" || -z "${TARGET_DIR}" ]]; then
    printf 'Error: --branch, --message, and --target are required.\n' >&2
    usage >&2
    exit 1
fi

if [[ -z "${BASE_BRANCH}" ]]; then
    printf 'Error: --base must specify a non-empty branch name.\n' >&2
    usage >&2
    exit 1
fi

if [[ "${PR_BRANCH}" == "main" || "${PR_BRANCH}" == "${BASE_BRANCH}" ]]; then
    printf 'Error: Refusing to use protected branch %s as PR head.\n' \
        "${PR_BRANCH}" >&2
    exit 1
fi

status_output="$(git status --porcelain -- "${TARGET_DIR}")"
if [[ -z "${status_output}" ]]; then
    printf 'No changes in %s.\n' "${TARGET_DIR}"
    exit 0
fi

REPO="$(_pr_branch_resolve_repo "." || true)"
BASE_OID="$(git rev-parse HEAD)"

if [[ -z "${REPO}" || -z "${BASE_OID}" ]]; then
    printf 'Error: Missing repository or HEAD OID context. ' >&2
    printf 'Set GITHUB_REPOSITORY, run gh auth login, ' >&2
    printf 'or verify HEAD.\n' >&2
    exit 1
fi

tmp_index="$(mktemp)"
cleanup() {
    rm --force "${tmp_index}"
}
trap cleanup EXIT

GIT_INDEX_FILE="${tmp_index}" git read-tree "${BASE_OID}"
GIT_INDEX_FILE="${tmp_index}" git add --all -- "${TARGET_DIR}"
TREE_OID="$(GIT_INDEX_FILE="${tmp_index}" git write-tree)"

remote_ref="refs/remotes/origin/${PR_BRANCH}"
remote_branch_exists=0
pr_branch_fetch --no-blob-filter --no-open-pr-check --strict "." "${PR_BRANCH}"
if [[ "${PR_BRANCH_FETCH_STATUS:-}" == "fetched" ]]; then
    remote_branch_exists=1
fi

tree_unchanged=0
if (( remote_branch_exists == 1 )); then
    remote_tree="$(git rev-parse "${remote_ref}^{tree}")"
    if [[ "${remote_tree}" == "${TREE_OID}" ]]; then
        tree_unchanged=1
    fi
fi

created_remote_branch=0
if (( tree_unchanged == 0 )); then
    COMMIT_OID="$(
        GIT_AUTHOR_NAME="${AUTHOR_NAME}" \
        GIT_AUTHOR_EMAIL="${AUTHOR_EMAIL}" \
        GIT_COMMITTER_NAME="${AUTHOR_NAME}" \
        GIT_COMMITTER_EMAIL="${AUTHOR_EMAIL}" \
        git commit-tree \
            -m "${COMMIT_MSG}" \
            -p "${BASE_OID}" \
            "${TREE_OID}"
    )"
    printf 'Pushing update branch %s to %s...\n' "${PR_BRANCH}" "${REPO}"
    net_retry pr_branch_git push --force origin \
        "${COMMIT_OID}:refs/heads/${PR_BRANCH}"
    if (( remote_branch_exists == 0 )); then
        created_remote_branch=1
    fi
else
    printf 'Remote branch %s already matches generated tree.\n' "${PR_BRANCH}"
fi

build_pr_body() {
    local diff_out
    local change_type file_path
    local manifest_changed=0

    diff_out="$(
        git diff --name-status --no-renames \
            "${BASE_OID}" "${TREE_OID}" -- "${TARGET_DIR}"
    )" || return 1

    printf 'Automated package update for `%s` targeting `%s`.\n\n' \
        "${TARGET_DIR}" "${BASE_BRANCH}"
    printf '### Changed Files\n\n'
    while IFS=$'\t' read -r change_type file_path; do
        [[ -z "${file_path}" ]] && continue
        printf -- '- `%s` `%s`\n' "${change_type}" "${file_path}"
        if [[ "${file_path}" == "${TARGET_DIR}/Manifest" && \
            "${change_type}" != "D" ]]; then
            manifest_changed=1
        fi
    done <<< "${diff_out}"

    if (( manifest_changed == 1 )) && [[ -f "${TARGET_DIR}/Manifest" ]]; then
        printf '\n### Manifest Checksums\n\n```\n'
        cat "${TARGET_DIR}/Manifest"
        printf '```\n'
    else
        manifest_changed=0
    fi

    local ebuild
    local egit_repo=""
    local egit_commit=""
    local has_egit_commit=0
    for ebuild in "${TARGET_DIR}"/*.ebuild; do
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
        printf 'checksums before merging into `%s`.\n' "${BASE_BRANCH}"
    elif (( manifest_changed == 1 )); then
        printf '\nReview the upstream release diff and checksums before '
        printf 'merging into `%s`.\n' "${BASE_BRANCH}"
    elif (( has_egit_commit == 1 )); then
        printf '\nReview the upstream release diff and pinned commit '
        printf 'before merging into `%s`.\n' "${BASE_BRANCH}"
    else
        printf '\nReview the upstream release diff before '
        printf 'merging into `%s`.\n' "${BASE_BRANCH}"
    fi
}

PR_BODY="$(build_pr_body)"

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

cleanup_created_remote_branch() {
    if (( created_remote_branch != 1 )); then
        return 0
    fi
    printf 'Cleaning up newly created remote branch %s on %s...\n' \
        "${PR_BRANCH}" "${REPO}" >&2
    if ! NET_RETRY_ATTEMPTS="${NET_GIT_RETRIES:-4}" \
        NET_RETRY_LABEL="git push delete" \
        net_retry pr_branch_git push origin \
            ":refs/heads/${PR_BRANCH}"; then
        printf 'Warning: failed to delete remote branch %s on %s.\n' \
            "${PR_BRANCH}" "${REPO}" >&2
        return 0
    fi
    created_remote_branch=0
}

create_pr_attempt() {
    local create_out=""
    local rc=0
    local existing_pr=""

    if create_out="$(
        net_gh_once pr create \
            --base "${BASE_BRANCH}" \
            --body "${PR_BODY}" \
            --head "${PR_BRANCH}" \
            --repo "${REPO}" \
            --title "${COMMIT_MSG}" 2>&1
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
            pr_branch_find_open_pr "${REPO}" "${PR_BRANCH}" "${BASE_BRANCH}" ||
                true
        )"
        if [[ -n "${existing_pr}" ]]; then
            printf 'Updating existing PR #%s on %s.\n' \
                "${existing_pr}" "${REPO}"
            net_gh pr edit "${existing_pr}" \
                --body "${PR_BODY}" \
                --repo "${REPO}" \
                --title "${COMMIT_MSG}"
            return "${?}"
        fi
    fi

    if is_pr_permission_error "${create_out}"; then
        printf '%s\n' "${create_out}" >&2
        cleanup_created_remote_branch
        printf 'Error: PR creation failed due to repository permissions. ' >&2
        printf 'Configure repository secrets PR_APP_ID and ' >&2
        printf 'PR_APP_PRIVATE_KEY for a GitHub App with Contents ' >&2
        printf '(read/write) and Pull requests (read/write) ' >&2
        printf 'permissions, or enable "Allow GitHub Actions to ' >&2
        printf 'create and approve pull requests" in repository ' >&2
        printf 'Actions settings.\n' >&2
        # Exit directly instead of returning to abort the net_retry loop
        # on permanent permission errors.
        exit "${rc}"
    fi

    if [[ -n "${create_out}" ]]; then
        printf '%s\n' "${create_out}" >&2
    fi
    return "${rc}"
}

EXISTING_PR="$(
    pr_branch_find_open_pr "${REPO}" "${PR_BRANCH}" "${BASE_BRANCH}"
)"

if [[ -n "${EXISTING_PR}" ]]; then
    if (( tree_unchanged == 1 )); then
        printf 'Existing PR #%s on %s is already up to date.\n' \
            "${EXISTING_PR}" "${REPO}"
    else
        printf 'Updating existing PR #%s on %s.\n' "${EXISTING_PR}" "${REPO}"
        net_gh pr edit "${EXISTING_PR}" \
            --body "${PR_BODY}" \
            --repo "${REPO}" \
            --title "${COMMIT_MSG}"
    fi
else
    printf 'Opening new PR on %s (%s -> %s).\n' \
        "${REPO}" "${PR_BRANCH}" "${BASE_BRANCH}"
    NET_RETRY_ATTEMPTS="${NET_GH_RETRIES:-4}" \
    NET_RETRY_LABEL="gh pr create" \
        net_retry create_pr_attempt
fi
