#!/usr/bin/env bash
# Create a GitHub-signed commit via the GraphQL API.

set -euo pipefail

TARGET_DIR="${1:-www-client/google-chrome}"
COMMIT_MSG="${2:-www-client/google-chrome: update from gentoo-mirror}"

# Check for modified, added, or deleted files in target directory
if [[ -z "$(git status --porcelain -- "${TARGET_DIR}")" ]]; then
    echo "No changes in ${TARGET_DIR}."
    exit 0
fi

REPO="${GITHUB_REPOSITORY:-$(gh repo view --json nameWithOwner \
    --jq .nameWithOwner 2>/dev/null || true)}"
BRANCH="${GITHUB_REF_NAME:-$(git branch --show-current)}"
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
