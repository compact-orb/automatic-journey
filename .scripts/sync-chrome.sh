#!/usr/bin/env bash
# End-to-end Chrome updater entry script for reusable-package-update.yml.

_SYNC_CHROME_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
_SYNC_CHROME_REPO_ROOT="$(cd "${_SYNC_CHROME_DIR}/.." && pwd)"

# shellcheck source=.scripts/lib-net.sh
source "${_SYNC_CHROME_DIR}/lib-net.sh"
# shellcheck source=.scripts/lib-gpg.sh
source "${_SYNC_CHROME_DIR}/lib-gpg.sh"

_SYNC_CHROME_DEFAULT_URL="https://github.com/gentoo-mirror/gentoo.git"
_SYNC_CHROME_OUT_FILE=""
_SYNC_CHROME_GPG_DIR=""
_SYNC_CHROME_MIRROR_TMP_DIR=""

_cleanup_sync_chrome_tmp() {
    if [[ -n "${_SYNC_CHROME_OUT_FILE:-}" ]]; then
        rm --force "${_SYNC_CHROME_OUT_FILE}"
    fi
    if [[ -n "${_SYNC_CHROME_GPG_DIR:-}" ]]; then
        gpg_cleanup_homedir "${_SYNC_CHROME_GPG_DIR}"
        _SYNC_CHROME_GPG_DIR=""
    fi
    if [[ -n "${_SYNC_CHROME_MIRROR_TMP_DIR:-}" ]]; then
        rm --force --recursive -- "${_SYNC_CHROME_MIRROR_TMP_DIR}"
        _SYNC_CHROME_MIRROR_TMP_DIR=""
    fi
}

usage() {
    cat << 'EOF'
Usage: sync-chrome.sh [options]

Check upstream Gentoo google-chrome ebuilds, clone and PGP-verify
gentoo-mirror/gentoo using an isolated GnuPG keyring with pinned Gentoo
release keys, extract the verified Chrome tree, and run update-chrome.sh.

Options:
  --help, -h  Show this help message

Environment:
  CHROME_MIRROR_DIR  Local mirror clone directory
                     (default: private 0700 temp directory under TMPDIR)
  GENTOO_MIRROR_URL  Gentoo mirror Git URL
                     (default: https://github.com/gentoo-mirror/gentoo.git)
  GH_TOKEN           Forwarded to check-chrome-upstream.sh and
                     fetch-chrome-tree.sh
  GITHUB_EVENT_NAME  Forwarded to check-chrome-upstream.sh
  GITHUB_REPOSITORY  Forwarded to check-chrome-upstream.sh
  GITHUB_SERVER_URL  Forwarded to check-chrome-upstream.sh
  PR_BRANCH          Forwarded to check-chrome-upstream.sh
  WIDEVINE_URL       Forwarded to check-chrome-upstream.sh and
                     update-chrome.sh
EOF
}

clone_gentoo_mirror() {
    local mirror_dir="${1:-}"
    local repo_url="${2:-${GENTOO_MIRROR_URL:-${_SYNC_CHROME_DEFAULT_URL}}}"

    if [[ -z "${mirror_dir}" ]]; then
        echo "Error: clone_gentoo_mirror requires a mirror_dir." >&2
        return 1
    fi
    rm --force --recursive -- "${mirror_dir}" || return
    net_git clone \
        --depth=1 \
        --filter=tree:0 \
        --no-checkout \
        "${repo_url}" \
        "${mirror_dir}"
}

should_update_chrome() {
    local check_output="${1}"
    local check_rc=0
    local line
    local value=""

    GITHUB_OUTPUT="${check_output}" \
        "${_SYNC_CHROME_DIR}/check-chrome-upstream.sh" || check_rc="${?}"
    if (( check_rc != 0 )); then
        printf 'Error: check-chrome-upstream.sh failed (exit %d).\n' \
            "${check_rc}" >&2
        return 2
    fi

    while IFS= read -r line || [[ -n "${line}" ]]; do
        if [[ "${line}" == should_update=* ]]; then
            value="${line#should_update=}"
        fi
    done < "${check_output}"

    case "${value}" in
        true)
            return 0
            ;;
        false)
            return 1
            ;;
        *)
            printf 'Error: invalid should_update value from ' >&2
            printf 'check-chrome-upstream.sh: %q\n' "${value}" >&2
            return 2
            ;;
    esac
}

main() {
    set -euo pipefail

    while (( ${#} > 0 )); do
        case "${1}" in
            -h|--help)
                usage
                return 0
                ;;
            *)
                echo "Error: Unknown argument: ${1}" >&2
                usage >&2
                return 1
                ;;
        esac
    done

    local mirror_dir="${CHROME_MIRROR_DIR:-}"
    local repo_url="${GENTOO_MIRROR_URL:-${_SYNC_CHROME_DEFAULT_URL}}"
    local key_file="${_SYNC_CHROME_REPO_ROOT}/.github/keys/gentoo-release.asc"

    cd "${_SYNC_CHROME_REPO_ROOT}"

    _SYNC_CHROME_OUT_FILE=""
    _SYNC_CHROME_GPG_DIR=""
    _SYNC_CHROME_MIRROR_TMP_DIR=""
    _SYNC_CHROME_OUT_FILE="$(mktemp)"
    trap _cleanup_sync_chrome_tmp EXIT

    local check_rc=0
    should_update_chrome "${_SYNC_CHROME_OUT_FILE}" || check_rc="${?}"
    case "${check_rc}" in
        0)
            ;;
        1)
            return 0
            ;;
        *)
            return "${check_rc}"
            ;;
    esac

    if [[ -z "${mirror_dir}" ]]; then
        _SYNC_CHROME_MIRROR_TMP_DIR="$(mktemp --directory)"
        mirror_dir="${_SYNC_CHROME_MIRROR_TMP_DIR}/gentoo-mirror"
    fi

    NET_RETRY_LABEL="git clone" \
        net_retry clone_gentoo_mirror "${mirror_dir}" "${repo_url}"
    gpg_verify_pinned_commit \
        "${mirror_dir}" "HEAD" "${key_file}" _SYNC_CHROME_GPG_DIR
    "${_SYNC_CHROME_DIR}/fetch-chrome-tree.sh" "${mirror_dir}"
    local -a update_args=(
        "${mirror_dir}/www-client/google-chrome"
        "${_SYNC_CHROME_REPO_ROOT}/www-client/google-chrome"
    )
    if [[ -n "${WIDEVINE_URL:-}" ]]; then
        update_args+=("${WIDEVINE_URL}")
    fi
    "${_SYNC_CHROME_DIR}/update-chrome.sh" "${update_args[@]}"
}

if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    main "${@}"
fi
