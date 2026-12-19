#!/usr/bin/env bash
# Push package update changes to a dedicated branch and open or update a PR.

set -euo pipefail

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
  --base <branch>    Base branch for the pull request (default: main)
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

if [[ -z "${PR_BRANCH}" || -z "${COMMIT_MSG}" || -z "${TARGET_DIR}" ]]; then
    printf 'Error: --branch, --message, and --target are required.\n' >&2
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

REPO="${GITHUB_REPOSITORY:-$(gh repo view --jq .nameWithOwner \
    --json nameWithOwner 2>/dev/null || true)}"
BASE_OID="$(git rev-parse HEAD)"

if [[ -z "${REPO}" || -z "${BASE_OID}" ]]; then
    printf 'Error: Missing repository or HEAD OID context.\n' >&2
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

run_git_remote() {
    if [[ -n "${GH_TOKEN:-}" ]]; then
        local server_url="${GITHUB_SERVER_URL:-https://github.com}"
        server_url="${server_url%/}"
        local basic_auth
        basic_auth="$(
            printf 'x-access-token:%s' "${GH_TOKEN}" | base64 --wrap=0
        )"
        GIT_TERMINAL_PROMPT=0 \
        GIT_CONFIG_COUNT=1 \
        GIT_CONFIG_KEY_0="http.${server_url}/.extraheader" \
        GIT_CONFIG_VALUE_0="AUTHORIZATION: basic ${basic_auth}" \
            git "${@}"
    else
        GIT_TERMINAL_PROMPT=0 git "${@}"
    fi
}

remote_ref="refs/remotes/origin/${PR_BRANCH}"
run_git_remote fetch --depth=1 --no-tags --quiet origin \
    "refs/heads/${PR_BRANCH}:${remote_ref}" 2>/dev/null || true

tree_unchanged=0
if git rev-parse --quiet --verify "${remote_ref}" >/dev/null 2>&1; then
    remote_tree="$(git rev-parse "${remote_ref}^{tree}")"
    if [[ "${remote_tree}" == "${TREE_OID}" ]]; then
        tree_unchanged=1
    fi
fi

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
    run_git_remote push --force origin "${COMMIT_OID}:refs/heads/${PR_BRANCH}"
else
    printf 'Remote branch %s already matches generated tree.\n' "${PR_BRANCH}"
fi

build_pr_body() {
    printf 'Automated package update for `%s` targeting `%s`.\n\n' \
        "${TARGET_DIR}" "${BASE_BRANCH}"
    printf '### Changed Files\n\n'
    while IFS=$'\t' read -r change_type file_path; do
        [[ -z "${file_path}" ]] && continue
        printf -- '- `%s` `%s`\n' "${change_type}" "${file_path}"
    done < <(git diff --name-status --no-renames \
        "${BASE_OID}" "${TREE_OID}" -- "${TARGET_DIR}")

    if [[ -f "${TARGET_DIR}/Manifest" ]]; then
        printf '\n### Manifest Checksums\n\n```\n'
        cat "${TARGET_DIR}/Manifest"
        printf '```\n'
    fi

    local ebuild
    local egit_repo=""
    local egit_commit=""
    for ebuild in "${TARGET_DIR}"/*.ebuild; do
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
            break
        fi
    done

    printf '\nReview the upstream release diff and checksums before '
    printf 'merging into `%s`.\n' "${BASE_BRANCH}"
}

PR_BODY="$(build_pr_body)"

EXISTING_PR="$(gh pr list \
    --base "${BASE_BRANCH}" \
    --head "${PR_BRANCH}" \
    --jq '.[0].number // empty' \
    --json number \
    --repo "${REPO}" \
    --state open)"

if [[ -n "${EXISTING_PR}" ]]; then
    if (( tree_unchanged == 1 )); then
        printf 'Existing PR #%s on %s is already up to date.\n' \
            "${EXISTING_PR}" "${REPO}"
    else
        printf 'Updating existing PR #%s on %s.\n' "${EXISTING_PR}" "${REPO}"
        gh pr edit "${EXISTING_PR}" \
            --body "${PR_BODY}" \
            --repo "${REPO}" \
            --title "${COMMIT_MSG}"
    fi
else
    printf 'Opening new PR on %s (%s -> %s).\n' \
        "${REPO}" "${PR_BRANCH}" "${BASE_BRANCH}"
    gh pr create \
        --base "${BASE_BRANCH}" \
        --body "${PR_BODY}" \
        --head "${PR_BRANCH}" \
        --repo "${REPO}" \
        --title "${COMMIT_MSG}"
fi
