# shellcheck shell=bash
# Shared parameterized gh mock for offline shell test suites.

install_mock_gh() {
    local bin_dir="${1}"

    mkdir --parents "${bin_dir}"
    cat << 'EOF' > "${bin_dir}/gh"
#!/usr/bin/env bash
set -euo pipefail

_bump_count() {
    local file="${1}"
    local val=0
    if [[ -f "${file}" ]]; then
        val="$(cat "${file}")"
    fi
    val=$(( val + 1 ))
    printf '%s\n' "${val}" > "${file}"
    printf '%s\n' "${val}"
}

_capture_pr_body() {
    local dest="${1}"
    shift
    while (( ${#} > 0 )); do
        if [[ "${1}" == "--body" && ${#} -ge 2 ]]; then
            printf '%s\n' "${2}" > "${dest}"
            shift 2
            continue
        fi
        if [[ "${1}" == "--body-file" && ${#} -ge 2 ]]; then
            if [[ "${2}" == "-" ]]; then
                cat > "${dest}"
            else
                cat "${2}" > "${dest}"
            fi
            shift 2
            continue
        fi
        shift
    done
}

sub="${1:-}_${2:-}"
sub_key="${sub//[^A-Za-z0-9._-]/_}"
if [[ -n "${GH_LOG:-}" ]]; then
    printf '%s\n' "${*}" >> "${GH_LOG}"
fi

all_count=0
sub_count=0
if [[ -n "${MOCK_GH_STATE_DIR:-}" ]]; then
    mkdir --parents "${MOCK_GH_STATE_DIR}"
    all_count="$(_bump_count "${MOCK_GH_STATE_DIR}/all")"
    sub_count="$(_bump_count "${MOCK_GH_STATE_DIR}/${sub_key}")"
fi
if [[ -n "${MOCK_GH_COUNT_FILE:-}" ]]; then
    all_count="$(_bump_count "${MOCK_GH_COUNT_FILE}")"
fi

if [[ "${MOCK_GH_MODE:-}" == "hang" ]]; then
    sleep 5
    exit 0
fi

if [[ "${MOCK_GH_FAIL:-0}" == "1" ]]; then
    if [[ -n "${MOCK_GH_ERR_MSG:-}" ]]; then
        printf '%s\n' "${MOCK_GH_ERR_MSG}" >&2
    fi
    exit "${MOCK_GH_FAIL_RC:-1}"
fi

if [[ -n "${MOCK_GH_FAIL_BELOW:-}" ]]; then
    if (( all_count < MOCK_GH_FAIL_BELOW )); then
        exit 1
    fi
    if [[ -n "${MOCK_GH_OK_TEMPLATE:-}" ]]; then
        # shellcheck disable=SC2059
        printf "${MOCK_GH_OK_TEMPLATE}\n" "${all_count}"
        exit 0
    fi
fi

if [[ "${sub}" == "repo_view" ]]; then
    if [[ "${MOCK_GH_REPO_FAIL_ONCE:-0}" == "1" ]] &&
        (( sub_count == 1 )); then
        printf 'HTTP 502 Bad Gateway\n' >&2
        exit 1
    fi
    if [[ "${MOCK_GH_REPO_FAIL:-0}" == "1" ]]; then
        if [[ -n "${MOCK_GH_REPO_ERR:-}" ]]; then
            printf '%s\n' "${MOCK_GH_REPO_ERR}" >&2
        fi
        exit 1
    fi
    if [[ -n "${MOCK_GH_REPO:-}" ]]; then
        printf '%s\n' "${MOCK_GH_REPO}"
        exit 0
    fi
    if [[ "${MOCK_GH_REPO_EMPTY_FAIL:-0}" == "1" ]]; then
        exit 1
    fi
    exit 0
fi

if [[ "${sub}" == "pr_list" ]]; then
    if [[ "${MOCK_GH_PR_LIST_FAIL_ONCE:-0}" == "1" ]] &&
        (( sub_count == 1 )); then
        printf 'HTTP 502 Bad Gateway\n' >&2
        exit 1
    fi
    if [[ "${MOCK_GH_PR_FAIL:-0}" == "1" ]]; then
        if [[ -n "${MOCK_GH_PR_ERR:-}" ]]; then
            printf '%s\n' "${MOCK_GH_PR_ERR}" >&2
        fi
        exit 1
    fi
    if [[ -n "${MOCK_GH_OPEN_BRANCH:-}" ]]; then
        head_branch=""
        shift 2
        while (( ${#} > 0 )); do
            if [[ "${1}" == "--head" && ${#} -ge 2 ]]; then
                head_branch="${2}"
                shift 2
                continue
            fi
            shift
        done
        if [[ "${head_branch}" != "${MOCK_GH_OPEN_BRANCH}" ]]; then
            exit 0
        fi
    fi
    if [[ -n "${MOCK_GH_PR_OUT_AFTER_FIRST:-}" ]]; then
        if (( sub_count == 1 )); then
            exit 0
        fi
        printf '%s\n' "${MOCK_GH_PR_OUT_AFTER_FIRST}"
        exit 0
    fi
    if [[ -n "${MOCK_GH_PR_OUT:-}" ]]; then
        printf '%s\n' "${MOCK_GH_PR_OUT}"
    fi
    exit 0
fi

if [[ "${sub}" == "pr_create" ]]; then
    if [[ -n "${PR_BODY_FILE:-}" ]]; then
        _capture_pr_body "${PR_BODY_FILE}" "${@:3}"
    fi
    if [[ "${MOCK_GH_PR_CREATE_CONFLICT:-0}" == "1" ]]; then
        if [[ "${MOCK_GH_PR_CREATE_FAIL_ONCE:-0}" == "1" ]] &&
            (( sub_count == 1 )); then
            printf 'Post error: connection reset by peer\n' >&2
            exit 1
        fi
        printf 'a pull request for branch already exists\n' >&2
        exit 1
    fi
    if [[ "${MOCK_GH_PR_CREATE_FAIL_ONCE:-0}" == "1" ]] &&
        (( sub_count == 1 )); then
        printf 'HTTP 503 Service Unavailable\n' >&2
        exit 1
    fi
    if [[ "${MOCK_GH_PR_CREATE_FAIL:-0}" == "1" ]]; then
        err_msg="${MOCK_GH_PR_CREATE_ERR:-${GH_ERR_MSG:-}}"
        if [[ -n "${err_msg}" ]]; then
            printf '%s\n' "${err_msg}" >&2
        fi
        exit "${MOCK_GH_PR_CREATE_RC:-1}"
    fi
    exit 0
fi

if [[ "${sub}" == "pr_edit" ]]; then
    if [[ -n "${PR_BODY_FILE:-}" ]]; then
        _capture_pr_body "${PR_BODY_FILE}" "${@:3}"
    fi
    if [[ "${MOCK_GH_PR_EDIT_FAIL_ONCE:-0}" == "1" ]] &&
        (( sub_count == 1 )); then
        printf 'HTTP 502 Bad Gateway\n' >&2
        exit 1
    fi
    if [[ "${MOCK_GH_PR_EDIT_FAIL:-0}" == "1" ]]; then
        err_msg="${MOCK_GH_PR_EDIT_ERR:-HTTP 500 Internal Server Error}"
        printf '%s\n' "${err_msg}" >&2
        exit "${MOCK_GH_PR_EDIT_RC:-1}"
    fi
    exit 0
fi

if [[ "${sub}" == "release_create" ]]; then
    if [[ "${MOCK_GH_RELEASE_CREATE_FAIL:-0}" == "1" ]] || (
        [[ "${MOCK_GH_RELEASE_CREATE_FAIL_ONCE:-0}" == "1" ]] &&
        (( sub_count == 1 ))
    ); then
        if [[ -n "${MOCK_GH_STATE_DIR:-}" ]]; then
            : > "${MOCK_GH_STATE_DIR}/created"
        fi
        err_msg="${MOCK_GH_RELEASE_CREATE_ERR:-gh: release create timeout}"
        printf '%s\n' "${err_msg}" >&2
        exit "${MOCK_GH_RELEASE_CREATE_RC:-1}"
    fi
    if [[ -n "${MOCK_GH_STATE_DIR:-}" ]]; then
        : > "${MOCK_GH_STATE_DIR}/created"
    fi
    exit 0
fi

if [[ "${sub}" == "release_upload" ]]; then
    if [[ "${MOCK_GH_RELEASE_UPLOAD_FAIL:-0}" == "1" ]] || (
        [[ "${MOCK_GH_RELEASE_UPLOAD_FAIL_ONCE:-0}" == "1" ]] &&
        (( sub_count == 1 ))
    ); then
        if [[ -n "${MOCK_GH_STATE_DIR:-}" ]]; then
            : > "${MOCK_GH_STATE_DIR}/uploaded"
        fi
        err_msg="${MOCK_GH_RELEASE_UPLOAD_ERR:-gh: upload timeout}"
        printf '%s\n' "${err_msg}" >&2
        exit "${MOCK_GH_RELEASE_UPLOAD_RC:-1}"
    fi
    if [[ -n "${MOCK_GH_STATE_DIR:-}" ]]; then
        : > "${MOCK_GH_STATE_DIR}/uploaded"
    fi
    exit 0
fi

if [[ "${MOCK_GH_FAIL_COUNT:-0}" -gt 0 ]] &&
    (( all_count <= MOCK_GH_FAIL_COUNT )); then
    exit 1
fi

if [[ "${1:-}" == "api" ]]; then
    if [[ "${2:-}" == "--method" && "${3:-}" == "DELETE" ]]; then
        if [[ "${MOCK_GH_DELETE_FAIL:-0}" == "1" ]]; then
            if [[ -n "${MOCK_GH_DELETE_ERR:-}" ]]; then
                printf '%s\n' "${MOCK_GH_DELETE_ERR}" >&2
            fi
            exit "${MOCK_GH_DELETE_RC:-1}"
        fi
        exit 0
    fi
    if [[ -n "${MOCK_GH_STATE_DIR:-}" ]]; then
        if [[ -n "${MOCK_GH_API_JSON_AFTER_CREATE:-}" ]] &&
            [[ -f "${MOCK_GH_STATE_DIR}/created" ]]; then
            printf '%s\n' "${MOCK_GH_API_JSON_AFTER_CREATE}"
            exit 0
        fi
        if [[ -n "${MOCK_GH_API_JSON_AFTER_UPLOAD:-}" ]] &&
            [[ -f "${MOCK_GH_STATE_DIR}/uploaded" ]]; then
            printf '%s\n' "${MOCK_GH_API_JSON_AFTER_UPLOAD}"
            exit 0
        fi
    fi
    api_mode="${MOCK_GH_API_MODE:-}"
    if [[ -n "${MOCK_GH_STATE_DIR:-}" ]]; then
        if [[ -n "${MOCK_GH_API_MODE_AFTER_CREATE:-}" ]] &&
            [[ -f "${MOCK_GH_STATE_DIR}/created" ]]; then
            api_mode="${MOCK_GH_API_MODE_AFTER_CREATE}"
        elif [[ -n "${MOCK_GH_API_MODE_AFTER_UPLOAD:-}" ]] &&
            [[ -f "${MOCK_GH_STATE_DIR}/uploaded" ]]; then
            api_mode="${MOCK_GH_API_MODE_AFTER_UPLOAD}"
        fi
    fi
    case "${api_mode}" in
        404)
            printf 'gh: Not Found (HTTP 404)\n' >&2
            exit 1
            ;;
        500)
            printf 'gh: Internal Server Error (HTTP 500)\n' >&2
            exit 1
            ;;
        exit75)
            printf 'gh: transient transport error\n' >&2
            exit 75
            ;;
        flaky_ok)
            if (( all_count == 1 )); then
                printf 'gh: Bad Gateway (HTTP 502)\n' >&2
                exit 1
            fi
            printf '%s\n' "${MOCK_GH_API_JSON:-}"
            exit 0
            ;;
        ok)
            printf '%s\n' "${MOCK_GH_API_JSON:-}"
            exit 0
            ;;
    esac
    if [[ "${MOCK_GH_API_FAIL_ONCE:-0}" == "1" ]] &&
        (( all_count == 1 )); then
        exit 1
    fi
    if [[ -n "${MOCK_GH_API_STATIC:-}" ]]; then
        printf '%s\n' "${MOCK_GH_API_STATIC}"
        exit 0
    fi
    if [[ -n "${MOCK_GH_API_MAP_DIR:-}" ]]; then
        endpoint="${2:-}"
        key="${endpoint##*/}"
        if [[ -f "${MOCK_GH_API_MAP_DIR}/${key}" ]]; then
            cat "${MOCK_GH_API_MAP_DIR}/${key}"
            exit 0
        fi
        exit 1
    fi
fi

if [[ -n "${MOCK_GH_OUT:-}" ]]; then
    printf '%s\n' "${MOCK_GH_OUT}"
    exit 0
fi

exit "${MOCK_GH_DEFAULT_RC:-0}"
EOF
    chmod +x "${bin_dir}/gh"
}
