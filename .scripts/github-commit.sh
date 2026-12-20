#!/usr/bin/env bash
# Create a GitHub-signed commit via the GraphQL API.

set -euo pipefail

ALLOW_VERIFIED_MAIN=0

usage() {
    cat << 'EOF'
Usage: github-commit.sh [options] [target_dir] [commit_msg]

Create a GitHub-signed commit via the GraphQL API.

Options:
  --help, -h           Show this help message
  --verified-upstream  Allow direct commits to the main branch

Arguments:
  target_dir  Package directory to commit (default: www-client/google-chrome)
  commit_msg  Commit headline
              (default: www-client/google-chrome: update from gentoo-mirror)
EOF
}

while (( ${#} > 0 )); do
    case "${1}" in
        -h|--help)
            usage
            exit 0
            ;;
        --verified-upstream)
            ALLOW_VERIFIED_MAIN=1
            shift
            ;;
        --)
            shift
            break
            ;;
        -*)
            echo "Error: Unknown option: ${1}" >&2
            usage >&2
            exit 1
            ;;
        *)
            break
            ;;
    esac
done

TARGET_DIR="${1:-www-client/google-chrome}"
COMMIT_MSG="${2:-www-client/google-chrome: update from gentoo-mirror}"

BRANCH="${GITHUB_REF_NAME:-$(git branch --show-current)}"
if [[ "${BRANCH}" == "main" ]] && (( ALLOW_VERIFIED_MAIN != 1 )); then
    echo "Error: Direct commits to main require --verified-upstream." >&2
    exit 1
fi

# Check for modified, added, or deleted files in target directory
if [[ -z "$(git status --porcelain -- "${TARGET_DIR}")" ]]; then
    echo "No changes in ${TARGET_DIR}."
    exit 0
fi

REPO="${GITHUB_REPOSITORY:-$(gh repo view --json nameWithOwner \
    --jq .nameWithOwner 2>/dev/null || true)}"
HEAD_OID="$(git rev-parse HEAD)"

if [[ -z "${REPO}" || -z "${BRANCH}" || -z "${HEAD_OID}" ]]; then
    echo "Error: Missing repository, branch, or HEAD OID context." >&2
    exit 1
fi

tmp_dir="$(mktemp --directory)"
trap 'rm --force --recursive "${tmp_dir}"' EXIT
additions_file="${tmp_dir}/additions.jsonl"
deletions_file="${tmp_dir}/deletions.jsonl"
: > "${additions_file}"
: > "${deletions_file}"

while IFS= read -d '' -r entry; do
    [[ -z "${entry}" ]] && continue
    status="${entry:0:2}"
    file="${entry:3}"

    if [[ "${status:0:1}" == "R" || "${status:0:1}" == "C" ]]; then
        IFS= read -d '' -r orig_file || true
        if [[ "${status:0:1}" == "R" && -n "${orig_file}" ]]; then
            jq \
                --arg path "${orig_file}" \
                --compact-output \
                --null-input \
                '{path: $path}' \
                >> "${deletions_file}"
        fi
    fi

    if [[ "${status}" == *D* || ! -e "${file}" ]]; then
        jq \
            --arg path "${file}" \
            --compact-output \
            --null-input \
            '{path: $path}' \
            >> "${deletions_file}"
    else
        base64 --wrap=0 -- "${file}" |
            jq \
                --arg path "${file}" \
                --compact-output \
                --raw-input \
                --slurp \
                '{path: $path, contents: .}' \
                >> "${additions_file}"
    fi
done < <(git status --null --porcelain -- "${TARGET_DIR}")

query='mutation($input: CreateCommitOnBranchInput!) { '
query+='createCommitOnBranch(input: $input) { commit { oid } } }'

echo "Creating GitHub-signed commit on ${REPO}@${BRANCH}..."
jq \
    --arg branch "${BRANCH}" \
    --arg head_oid "${HEAD_OID}" \
    --arg headline "${COMMIT_MSG}" \
    --arg query "${query}" \
    --arg repo "${REPO}" \
    --compact-output \
    --null-input \
    --slurpfile additions "${additions_file}" \
    --slurpfile deletions "${deletions_file}" \
    '{
        query: $query,
        variables: {
            input: {
                branch: {
                    repositoryNameWithOwner: $repo,
                    branchName: $branch
                },
                message: {
                    headline: $headline
                },
                expectedHeadOid: $head_oid,
                fileChanges: {
                    additions: $additions,
                    deletions: $deletions
                }
            }
        }
    }' | gh api graphql --input -
echo "Pushed signed commit."
