#!/usr/bin/env bash
# Check whether upstream Gentoo google-chrome ebuilds changed.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# shellcheck source=.scripts/ebuild-common.sh
source "${SCRIPT_DIR}/ebuild-common.sh"
# shellcheck source=.scripts/lib-net.sh
source "${SCRIPT_DIR}/lib-net.sh"

WIDEVINE_URL="${WIDEVINE_URL:-${DEFAULT_WV_URL}}"

usage() {
    cat << 'EOF'
Usage: check-chrome-upstream.sh [options]

Check whether upstream Gentoo google-chrome ebuilds differ from the local
overlay or the open auto-update/google-chrome PR branch, and emit
should_update=true|false to GITHUB_OUTPUT (or stdout if unset).
Upstream API checks run only when GITHUB_EVENT_NAME=schedule.

Options:
  --help, -h  Show this help message
EOF
}

while (( ${#} > 0 )); do
    case "${1}" in
        -h|--help)
            usage
            exit 0
            ;;
        *)
            echo "Error: Unknown argument: ${1}" >&2
            usage >&2
            exit 1
            ;;
    esac
done

emit_should_update() {
    local value="${1}"

    if [[ -n "${GITHUB_OUTPUT:-}" ]]; then
        printf 'should_update=%s\n' "${value}" >> "${GITHUB_OUTPUT}"
    else
        printf 'should_update=%s\n' "${value}"
    fi
}

event_name="${GITHUB_EVENT_NAME:-local}"
if [[ "${event_name}" != "schedule" ]]; then
    echo "Manual run (${event_name}); proceeding with full sync."
    emit_should_update "true"
    exit 0
fi

jq_filter='.[] | select(.type == "file" and '
jq_filter+='(.name | test("^google-chrome-.*\\.ebuild$"))) | .name'

if ! upstream_raw="$(
    net_gh api \
        --jq "${jq_filter}" \
        repos/gentoo-mirror/gentoo/contents/www-client/google-chrome
)"; then
    echo "Warning: GitHub API request failed; falling back to full sync." >&2
    emit_should_update "true"
    exit 0
fi

if [[ -z "${upstream_raw}" ]]; then
    printf 'Warning: No upstream google-chrome ebuilds returned by ' >&2
    printf 'GitHub API; falling back to full sync.\n' >&2
    emit_should_update "true"
    exit 0
fi

upstream_ebuilds="$(printf '%s\n' "${upstream_raw}" | LC_ALL=C sort)"
local_ebuilds="$(
    shopt -s nullglob
    for f in www-client/google-chrome/google-chrome-*.ebuild; do
        basename "${f}"
    done | LC_ALL=C sort
)"

widevine_is_up_to_date() {
    local recorded_line="${1}"
    local tmp_dir=""
    local current_line=""

    if [[ -z "${recorded_line}" ]]; then
        return 2
    fi

    if [[ "${WIDEVINE_URL}" != https://* ]]; then
        printf 'Warning: WIDEVINE_URL must use https://; ' >&2
        printf 'falling back to full sync.\n' >&2
        return 3
    fi

    tmp_dir="$(mktemp --directory)" || return 3
    if ! current_line="$(
        dist_manifest_entry "${WIDEVINE_URL}" \
            "${tmp_dir}/libwidevinecdm.so" \
            "libwidevinecdm.so"
    )"; then
        rm --force --recursive "${tmp_dir}"
        printf 'Warning: Failed to fetch %s; ' "${WIDEVINE_URL}" >&2
        printf 'falling back to full sync.\n' >&2
        return 3
    fi
    rm --force --recursive "${tmp_dir}"

    if [[ "${current_line}" == "${recorded_line}" ]]; then
        return 0
    fi
    return 1
}

if [[ "${upstream_ebuilds}" == "${local_ebuilds}" ]]; then
    local_wv_line=""
    if [[ -f "www-client/google-chrome/Manifest" ]]; then
        local_wv_line="$(
            grep --extended-regexp '^DIST libwidevinecdm\.so ' \
                "www-client/google-chrome/Manifest" |
                head --lines=1 || true
        )"
    fi
    wv_rc=0
    widevine_is_up_to_date "${local_wv_line}" || wv_rc="${?}"
    case "${wv_rc}" in
        0)
            printf 'Chrome ebuilds and Widevine are up to date; '
            printf 'skipping clone and update.\n'
            emit_should_update "false"
            ;;
        1)
            echo "Widevine checksum changed; proceeding with full sync."
            emit_should_update "true"
            ;;
        2)
            printf 'Widevine Manifest entry missing; '
            printf 'proceeding with full sync.\n'
            emit_should_update "true"
            ;;
        *)
            printf 'Widevine check failed; falling back to full sync.\n'
            emit_should_update "true"
            ;;
    esac
else
    # shellcheck source=.scripts/lib-pr-branch.sh
    source "${SCRIPT_DIR}/lib-pr-branch.sh"
    pr_ebuilds="$(
        pr_branch_list_ebuilds \
            "." \
            "auto-update/google-chrome" \
            "www-client/google-chrome" \
            "google-chrome" || true
    )"
    if [[ -n "${pr_ebuilds}" && "${upstream_ebuilds}" == "${pr_ebuilds}" ]];
    then
        pr_ref="refs/remotes/origin/auto-update/google-chrome"
        show_err_file="$(mktemp)"
        show_rc=0
        pr_manifest="$(
            pr_branch_git show \
                "${pr_ref}:www-client/google-chrome/Manifest" \
                2>"${show_err_file}"
        )" || show_rc="${?}"
        if (( show_rc != 0 )); then
            show_err="$(cat "${show_err_file}")"
            rm --force "${show_err_file}"
            if [[ -n "${show_err}" ]]; then
                printf '%s\n' "${show_err}" >&2
            fi
            printf 'Warning: failed to read Manifest on ' >&2
            printf 'origin/auto-update/google-chrome (exit %d); ' \
                "${show_rc}" >&2
            printf 'falling back to full sync.\n' >&2
            emit_should_update "true"
        else
            rm --force "${show_err_file}"
            pr_wv_line="$(
                printf '%s\n' "${pr_manifest}" |
                    grep --extended-regexp '^DIST libwidevinecdm\.so ' |
                    head --lines=1 || true
            )"
            wv_rc=0
            widevine_is_up_to_date "${pr_wv_line}" || wv_rc="${?}"
            case "${wv_rc}" in
                0)
                    printf 'Chrome ebuilds and Widevine are already up to '
                    printf 'date on origin/auto-update/google-chrome; '
                    printf 'skipping clone and update.\n'
                    emit_should_update "false"
                    ;;
                1)
                    printf 'Widevine checksum changed relative to '
                    printf 'origin/auto-update/google-chrome; '
                    printf 'proceeding with full sync.\n'
                    emit_should_update "true"
                    ;;
                2)
                    printf 'Widevine Manifest entry missing on '
                    printf 'origin/auto-update/google-chrome; '
                    printf 'proceeding with full sync.\n'
                    emit_should_update "true"
                    ;;
                *)
                    printf 'Widevine check failed relative to '
                    printf 'origin/auto-update/google-chrome; '
                    printf 'falling back to full sync.\n'
                    emit_should_update "true"
                    ;;
            esac
        fi
    else
        echo "Upstream Chrome ebuild list changed; proceeding with full sync."
        emit_should_update "true"
    fi
fi
