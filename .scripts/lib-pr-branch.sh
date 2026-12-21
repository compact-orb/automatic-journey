# shellcheck shell=bash
# Shared helpers for remote PR branch checks and ephemeral GH_TOKEN Git auth.

if ! declare -F net_git >/dev/null 2>&1 ||
    ! declare -F net_gh >/dev/null 2>&1 ||
    ! declare -F net_retry >/dev/null 2>&1; then
    # shellcheck source=.scripts/lib-net.sh
    source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib-net.sh"
fi

_pr_branch_normalize() {
    local branch="${1}"

    branch="${branch#refs/heads/}"
    branch="${branch#origin/}"
    printf '%s\n' "${branch}"
}

# Force LC_ALL=C so Git emits English diagnostics; _pr_branch_fetch_attempt
# matches the English stderr substring "couldn't find remote ref" to detect
# missing remote branches without retrying.
pr_branch_git() {
    if [[ -n "${GH_TOKEN:-}" ]]; then
        local server_url="${GITHUB_SERVER_URL:-https://github.com}"
        server_url="${server_url%/}"
        local basic_auth
        basic_auth="$(
            printf 'x-access-token:%s' "${GH_TOKEN}" | base64 --wrap=0
        )" || return
        LC_ALL=C \
        GIT_CONFIG_COUNT=1 \
        GIT_CONFIG_KEY_0="http.${server_url}/.extraheader" \
        GIT_CONFIG_VALUE_0="AUTHORIZATION: basic ${basic_auth}" \
            net_git "${@}"
    else
        LC_ALL=C net_git "${@}"
    fi
}

_pr_branch_resolve_repo() {
    local repo_root="${1:-.}"
    local repo="${GITHUB_REPOSITORY:-}"
    local err_file=""
    local repo_err=""
    local rc=0

    if [[ -n "${repo}" ]]; then
        printf '%s\n' "${repo}"
        return 0
    fi

    err_file="$(mktemp)"
    repo="$(
        {
            cd "${repo_root}" &&
                net_gh repo view --jq .nameWithOwner --json nameWithOwner
        } 2>"${err_file}"
    )" || rc="${?}"

    if (( rc != 0 )); then
        repo_err="$(cat "${err_file}")"
        rm --force "${err_file}"
        if [[ -n "${repo_err}" ]]; then
            printf '%s\n' "${repo_err}" >&2
        fi
        printf 'Warning: failed to resolve repository via gh ' >&2
        printf '(exit %d).\n' "${rc}" >&2
        return 1
    fi
    rm --force "${err_file}"
    if [[ -n "${repo}" ]]; then
        printf '%s\n' "${repo}"
        return 0
    fi

    return 1
}

pr_branch_find_open_pr() {
    local repo="${1:-}"
    local raw_branch="${2:-}"
    local raw_base="${3:-${GITHUB_REF_NAME:-main}}"
    local pr_branch
    local base_branch

    pr_branch="$(_pr_branch_normalize "${raw_branch}")"
    base_branch="$(_pr_branch_normalize "${raw_base}")"
    if [[ -z "${repo}" || -z "${pr_branch}" || -z "${base_branch}" ]]; then
        return 1
    fi

    net_gh pr list \
        --base "${base_branch}" \
        --head "${pr_branch}" \
        --jq '.[0].number // empty' \
        --json number \
        --limit 1 \
        --repo "${repo}" \
        --state open
}

pr_branch_has_open_pr() {
    local repo_root="${1}"
    local raw_branch="${2}"
    local base_branch="${3:-${GITHUB_REF_NAME:-main}}"
    local pr_branch
    local repo
    local pr_out
    local err_file
    local pr_err=""
    local rc=0

    pr_branch="$(_pr_branch_normalize "${raw_branch}")"
    if [[ -z "${pr_branch}" ]]; then
        return 1
    fi

    if ! command -v gh >/dev/null 2>&1; then
        printf 'Warning: gh CLI unavailable to check open PR for %s; ' \
            "${pr_branch}" >&2
        printf 'falling back to main-only check.\n' >&2
        return 1
    fi

    if ! repo="$(_pr_branch_resolve_repo "${repo_root}")"; then
        printf 'Warning: repository context unavailable for %s; ' \
            "${pr_branch}" >&2
        printf 'falling back to main-only check.\n' >&2
        return 1
    fi

    err_file="$(mktemp)"
    pr_out="$(
        pr_branch_find_open_pr "${repo}" "${pr_branch}" "${base_branch}" \
            2>"${err_file}"
    )" || rc="${?}"

    if (( rc != 0 )); then
        pr_err="$(cat "${err_file}")"
        rm --force "${err_file}"
        if [[ -n "${pr_err}" ]]; then
            printf '%s\n' "${pr_err}" >&2
        fi
        printf 'Warning: failed to query open PR for %s (exit %d); ' \
            "${pr_branch}" "${rc}" >&2
        printf 'falling back to main-only check.\n' >&2
        return 1
    fi
    rm --force "${err_file}"

    if [[ "${pr_out}" =~ ^[0-9]+$ ]]; then
        return 0
    fi

    return 1
}

_pr_branch_parse_fetch_args() {
    _PR_FETCH_CHECK_OPEN_PR=1
    _PR_FETCH_STRICT=0
    _PR_FETCH_USE_BLOB_FILTER=1

    while (( ${#} > 0 )); do
        case "${1}" in
            --no-blob-filter)
                _PR_FETCH_USE_BLOB_FILTER=0
                shift
                ;;
            --no-open-pr-check)
                _PR_FETCH_CHECK_OPEN_PR=0
                shift
                ;;
            --strict)
                _PR_FETCH_STRICT=1
                shift
                ;;
            *)
                break
                ;;
        esac
    done

    _PR_FETCH_REPO_ROOT="${1:-}"
    _PR_FETCH_RAW_BRANCH="${2:-}"
}

_pr_branch_validate_origin() {
    local repo_root="${1}"
    local pr_branch="${2}"
    local strict="${3}"
    local -a git_dir_args=()

    if [[ -n "${repo_root}" && "${repo_root}" != "." ]]; then
        git_dir_args=(-C "${repo_root}")
    fi

    if git "${git_dir_args[@]}" rev-parse --is-inside-work-tree \
        >/dev/null 2>&1 &&
        git "${git_dir_args[@]}" remote get-url origin >/dev/null 2>&1; then
        return 0
    fi

    if (( strict == 1 )); then
        printf 'Error: origin remote unavailable for %s.\n' \
            "${pr_branch}" >&2
    else
        printf 'Warning: origin remote unavailable for %s; ' \
            "${pr_branch}" >&2
        printf 'falling back to main-only check.\n' >&2
    fi
    return 1
}

_pr_branch_fetch_attempt() {
    local rc=0

    _PR_BRANCH_FETCH_ERR="$(
        pr_branch_git "${@}" 2>&1
    )" || rc="${?}"

    if (( rc == 0 )); then
        return 0
    fi

    # Exit 75 is a local sentinel for a missing remote branch (stops retries);
    # remap any genuine git fetch exit 75 to 1 so transient errors still retry.
    if [[ "${_PR_BRANCH_FETCH_ERR}" == *"couldn't find remote ref"* ]]; then
        # shellcheck disable=SC2034
        PR_BRANCH_FETCH_STATUS="missing"
        return 75
    fi

    if (( rc == 75 )); then
        return 1
    fi
    return "${rc}"
}

_pr_branch_fetch_with_retry() {
    local repo_root="${1}"
    local pr_branch="${2}"
    local strict="${3}"
    local use_blob_filter="${4}"
    local remote_ref="refs/remotes/origin/${pr_branch}"
    local _PR_BRANCH_FETCH_ERR=""
    local rc=0
    local -a git_dir_args=()
    local -a fetch_args=(--depth=1 --no-tags --quiet)

    if [[ -n "${repo_root}" && "${repo_root}" != "." ]]; then
        git_dir_args=(-C "${repo_root}")
    fi
    if (( use_blob_filter == 1 )); then
        fetch_args=(--depth=1 --filter=blob:none --no-tags --quiet)
    fi

    # Stop retrying immediately when _pr_branch_fetch_attempt returns
    # sentinel 75 (remote branch does not exist).
    if NET_RETRY_ATTEMPTS="${NET_GIT_RETRIES:-4}" \
        NET_RETRY_LABEL="git fetch origin/${pr_branch}" \
        NET_RETRY_STOP_RC=75 \
        net_retry _pr_branch_fetch_attempt \
            "${git_dir_args[@]}" fetch "${fetch_args[@]}" origin \
            "+refs/heads/${pr_branch}:${remote_ref}"; then
        # shellcheck disable=SC2034
        PR_BRANCH_FETCH_STATUS="fetched"
        return 0
    else
        rc="${?}"
    fi

    if [[ "${PR_BRANCH_FETCH_STATUS}" == "missing" ]]; then
        if (( strict == 1 )); then
            return 0
        fi
        return 1
    fi

    if [[ -n "${_PR_BRANCH_FETCH_ERR}" ]]; then
        printf '%s\n' "${_PR_BRANCH_FETCH_ERR}" >&2
    fi
    if (( strict == 1 )); then
        printf 'Error: failed to fetch origin/%s (exit %d).\n' \
            "${pr_branch}" "${rc}" >&2
        return "${rc}"
    fi

    printf 'Warning: failed to fetch origin/%s (exit %d); ' \
        "${pr_branch}" "${rc}" >&2
    printf 'falling back to main-only check.\n' >&2
    return 1
}

pr_branch_fetch() {
    local _PR_FETCH_CHECK_OPEN_PR
    local _PR_FETCH_STRICT
    local _PR_FETCH_USE_BLOB_FILTER
    local _PR_FETCH_REPO_ROOT
    local _PR_FETCH_RAW_BRANCH
    local pr_branch

    _pr_branch_parse_fetch_args "${@}"

    # shellcheck disable=SC2034
    PR_BRANCH_FETCH_STATUS="error"
    pr_branch="$(_pr_branch_normalize "${_PR_FETCH_RAW_BRANCH}")"
    if [[ -z "${pr_branch}" ]]; then
        return 1
    fi

    if (( _PR_FETCH_CHECK_OPEN_PR == 1 )); then
        pr_branch_has_open_pr "${_PR_FETCH_REPO_ROOT}" "${pr_branch}" ||
            return 1
    fi

    _pr_branch_validate_origin \
        "${_PR_FETCH_REPO_ROOT}" "${pr_branch}" "${_PR_FETCH_STRICT}" ||
        return 1

    _pr_branch_fetch_with_retry \
        "${_PR_FETCH_REPO_ROOT}" \
        "${pr_branch}" \
        "${_PR_FETCH_STRICT}" \
        "${_PR_FETCH_USE_BLOB_FILTER}"
}

pr_branch_list_ebuilds() {
    local repo_root="${1}"
    local raw_branch="${2}"
    local target_dir="${3#./}"
    local pkg_prefix="${4:-}"
    local pr_branch
    local remote_ref
    local path
    local name

    target_dir="${target_dir%/}"
    pr_branch="$(_pr_branch_normalize "${raw_branch}")"
    if [[ -z "${pr_branch}" || -z "${target_dir}" ]]; then
        return 1
    fi

    pr_branch_fetch "${repo_root}" "${pr_branch}" || return 1

    remote_ref="refs/remotes/origin/${pr_branch}"
    {
        while IFS= read -r path; do
            [[ -z "${path}" ]] && continue
            name="${path##*/}"
            [[ "${name}" == *.ebuild ]] || continue
            if [[ -n "${pkg_prefix}" ]] && \
                [[ "${name}" != "${pkg_prefix}"-*.ebuild ]]; then
                continue
            fi
            printf '%s\n' "${name}"
        done < <(
            git -C "${repo_root}" ls-tree --name-only \
                "${remote_ref}" -- "${target_dir}/"
        )
    } | LC_ALL=C sort
}

pr_branch_has_ebuild_version() {
    local repo_root="${1}"
    local raw_branch="${2}"
    local target_dir="${3}"
    local pkg_name="${4}"
    local target_ver="${5}"
    local ebuilds
    local exact="${pkg_name}-${target_ver}.ebuild"
    local rev_prefix="${pkg_name}-${target_ver}-r"
    local ebuild
    local rev

    ebuilds="$(
        pr_branch_list_ebuilds \
            "${repo_root}" "${raw_branch}" "${target_dir}" "${pkg_name}"
    )" || return 1

    while IFS= read -r ebuild; do
        [[ -z "${ebuild}" ]] && continue
        if [[ "${ebuild}" == "${exact}" ]]; then
            return 0
        fi
        if [[ "${ebuild}" == "${rev_prefix}"*.ebuild ]]; then
            rev="${ebuild#"${rev_prefix}"}"
            rev="${rev%.ebuild}"
            if [[ "${rev}" =~ ^[0-9]+$ ]]; then
                return 0
            fi
        fi
    done <<< "${ebuilds}"

    return 1
}
