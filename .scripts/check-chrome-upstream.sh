#!/usr/bin/env bash
# Check whether upstream Gentoo google-chrome ebuilds or Widevine changed.

_CHECK_CHROME_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

if ! declare -F widevine_manifest_entry >/dev/null 2>&1; then
    # shellcheck source=.scripts/ebuild-common.sh
    source "${_CHECK_CHROME_DIR}/ebuild-common.sh"
fi
if ! declare -F net_retry >/dev/null 2>&1; then
    # shellcheck source=.scripts/lib-net.sh
    source "${_CHECK_CHROME_DIR}/lib-net.sh"
fi
if ! declare -F pr_branch_list_ebuilds >/dev/null 2>&1; then
    if [[ -z "${_LIB_NET_LOADED:-}" ]]; then
        # Preserve caller-provided net_retry stubs when lib-pr-branch.sh
        # transitively sources lib-net.sh.
        # shellcheck disable=SC2034
        _LIB_NET_LOADED=1
        # shellcheck source=.scripts/lib-pr-branch.sh
        source "${_CHECK_CHROME_DIR}/lib-pr-branch.sh"
        unset _LIB_NET_LOADED
    else
        # shellcheck source=.scripts/lib-pr-branch.sh
        source "${_CHECK_CHROME_DIR}/lib-pr-branch.sh"
    fi
fi

usage() {
    cat << 'EOF'
Usage: check-chrome-upstream.sh [options]

Check whether upstream Gentoo google-chrome ebuilds or Widevine checksums
differ from the local overlay or the configured open PR branch, and emit
should_update=true|false to GITHUB_OUTPUT (or stdout if unset). Upstream
API checks run only when GITHUB_EVENT_NAME=schedule.

Options:
  --help, -h  Show this help message

Environment:
  GH_TOKEN           GitHub token for HTTPS Git fetch and gh CLI auth
  GITHUB_EVENT_NAME  Trigger event name; upstream checks run only for
                     schedule (default: local)
  GITHUB_OUTPUT      File path to append should_update=<value> (default:
                     stdout)
  GITHUB_REPOSITORY  Target owner/repo for open PR lookup
                     (fallback: gh repo view)
  GITHUB_SERVER_URL  GitHub server base URL (default: https://github.com)
  PR_BRANCH          Open PR branch to compare against when local differs
                     (default: auto-update/google-chrome)
  WIDEVINE_URL       Widevine binary URL to verify against Manifest
                     (default: DEFAULT_WV_URL in .scripts/ebuild-common.sh)
EOF
}

emit_should_update() {
    local value="${1}"

    if [[ -n "${GITHUB_OUTPUT:-}" ]]; then
        printf 'should_update=%s\n' "${value}" >> "${GITHUB_OUTPUT}"
    else
        printf 'should_update=%s\n' "${value}"
    fi
}

widevine_is_up_to_date() {
    local recorded_line="${1}"
    local widevine_url="${WIDEVINE_URL:-${DEFAULT_WV_URL:-}}"
    local current_line=""

    if [[ -z "${recorded_line}" ]]; then
        return 2
    fi

    if [[ "${widevine_url}" != https://* ]]; then
        printf 'Warning: WIDEVINE_URL must use https://: %s; ' \
            "${widevine_url}" >&2
        printf 'falling back to full sync.\n' >&2
        return 3
    fi

    if ! current_line="$(
        tmp_dir="$(mktemp --directory)" || exit 3
        trap 'rm --force --recursive "${tmp_dir}"' EXIT
        widevine_manifest_entry "${widevine_url}" \
            "${tmp_dir}/libwidevinecdm.so"
    )"; then
        printf 'Warning: Failed to fetch %s; ' "${widevine_url}" >&2
        printf 'falling back to full sync.\n' >&2
        return 3
    fi

    if [[ "${current_line}" == "${recorded_line}" ]]; then
        return 0
    fi
    return 1
}

_log_widevine_status() {
    local branch_label="${1}"
    local local_prefix="${2}"
    local branch_prefix="${3}"
    local suffix="${4}"

    if [[ -n "${branch_label}" ]]; then
        printf '%s %s; %s\n' "${branch_prefix}" "${branch_label}" "${suffix}"
    else
        printf '%s; %s\n' "${local_prefix}" "${suffix}"
    fi
}

check_widevine_manifest() {
    local manifest_content="${1}"
    local branch_label="${2:-}"
    local wv_line=""
    local wv_rc=0

    if [[ -n "${manifest_content}" ]]; then
        wv_line="$(
            printf '%s\n' "${manifest_content}" |
                grep --extended-regexp \
                    '^DIST libwidevinecdm-[0-9a-f]{16}\.so ' |
                head --lines=1 || true
        )"
    fi

    widevine_is_up_to_date "${wv_line}" || wv_rc="${?}"
    case "${wv_rc}" in
        0)
            _log_widevine_status "${branch_label}" \
                "Chrome ebuilds and Widevine are up to date" \
                "Chrome ebuilds and Widevine are already up to date on" \
                "skipping clone and update."
            emit_should_update "false"
            ;;
        1)
            _log_widevine_status "${branch_label}" \
                "Widevine checksum changed" \
                "Widevine checksum changed relative to" \
                "proceeding with full sync."
            emit_should_update "true"
            ;;
        2)
            _log_widevine_status "${branch_label}" \
                "Widevine Manifest entry missing" \
                "Widevine Manifest entry missing on" \
                "proceeding with full sync."
            emit_should_update "true"
            ;;
        *)
            _log_widevine_status "${branch_label}" \
                "Widevine check failed" \
                "Widevine check failed relative to" \
                "falling back to full sync."
            emit_should_update "true"
            ;;
    esac
}

parse_args() {
    SHOW_HELP=0
    while (( ${#} > 0 )); do
        case "${1}" in
            -h|--help)
                SHOW_HELP=1
                return 0
                ;;
            *)
                echo "Error: Unknown argument: ${1}" >&2
                usage >&2
                return 1
                ;;
        esac
    done
}

fetch_upstream_ebuilds() {
    local jq_filter='.[] | select(.type == "file" and '
    jq_filter+='(.name | test("^google-chrome-.*\\.ebuild$"))) | .name'
    local upstream_raw

    if ! upstream_raw="$(
        net_gh api \
            --jq "${jq_filter}" \
            repos/gentoo-mirror/gentoo/contents/www-client/google-chrome
    )"; then
        echo "Warning: GitHub API request failed; falling back to full sync." \
            >&2
        return 1
    fi

    if [[ -z "${upstream_raw}" ]]; then
        printf 'Warning: No upstream google-chrome ebuilds returned by ' >&2
        printf 'GitHub API; falling back to full sync.\n' >&2
        return 1
    fi

    printf '%s\n' "${upstream_raw}" | LC_ALL=C sort
}

# shellcheck disable=SC2120
list_local_ebuilds() {
    local chrome_dir="${1:-www-client/google-chrome}"

    (
        shopt -s nullglob
        local f
        for f in "${chrome_dir}"/google-chrome-*.ebuild; do
            basename "${f}"
        done
    ) | LC_ALL=C sort
}

check_pr_branch_match() {
    local upstream_ebuilds="${1}"
    local pr_branch
    pr_branch="$(
        _pr_branch_normalize "${PR_BRANCH:-auto-update/google-chrome}"
    )"
    local pr_ebuilds=""
    if [[ -n "${pr_branch}" ]]; then
        pr_ebuilds="$(
            pr_branch_list_ebuilds \
                "." \
                "${pr_branch}" \
                "www-client/google-chrome" \
                "google-chrome" || true
        )"
    fi

    if [[ -z "${pr_ebuilds}" ||
        "${upstream_ebuilds}" != "${pr_ebuilds}" ]]; then
        printf 'Upstream Chrome ebuild list changed; '
        printf 'proceeding with full sync.\n'
        emit_should_update "true"
        return 0
    fi

    local pr_ref="refs/remotes/origin/${pr_branch}"
    local show_rc=0
    local pr_manifest=""
    pr_manifest="$(
        NET_RETRY_LABEL="git show" \
            pr_branch_run_capture_stderr \
                net_retry pr_branch_git show \
                    "${pr_ref}:www-client/google-chrome/Manifest"
    )" || show_rc="${?}"
    if (( show_rc != 0 )); then
        printf 'Warning: failed to read Manifest on origin/%s ' \
            "${pr_branch}" >&2
        printf '(exit %d); falling back to full sync.\n' "${show_rc}" >&2
        emit_should_update "true"
        return 0
    fi

    check_widevine_manifest "${pr_manifest}" "origin/${pr_branch}"
}

main() {
    set -euo pipefail

    local SHOW_HELP=0
    parse_args "${@}" || return "${?}"
    if (( SHOW_HELP == 1 )); then
        usage
        return 0
    fi

    local event_name="${GITHUB_EVENT_NAME:-local}"
    if [[ "${event_name}" != "schedule" ]]; then
        echo "Manual run (${event_name}); proceeding with full sync."
        emit_should_update "true"
        return 0
    fi

    local upstream_ebuilds
    if ! upstream_ebuilds="$(fetch_upstream_ebuilds)"; then
        emit_should_update "true"
        return 0
    fi

    local local_ebuilds
    local_ebuilds="$(list_local_ebuilds)"

    if [[ "${upstream_ebuilds}" == "${local_ebuilds}" ]]; then
        local local_manifest=""
        if [[ -f "www-client/google-chrome/Manifest" ]]; then
            local_manifest="$(cat "www-client/google-chrome/Manifest")"
        fi
        check_widevine_manifest "${local_manifest}"
    else
        check_pr_branch_match "${upstream_ebuilds}"
    fi
}

if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    main "${@}"
fi
