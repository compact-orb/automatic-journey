#!/usr/bin/env bash
# Idempotently publish a staged dependency tarball to a GitHub Release.

_PUBLISH_RELEASE_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

usage() {
    cat << 'EOF'
Usage: publish-release.sh [options]

Idempotently publish a staged dependency tarball from RELEASE_ASSETS_DIR to a
GitHub Release for TARGET.

Options:
  --help, -h  Show this help message

Environment:
  GH_TOKEN            GitHub token for gh CLI auth
  GITHUB_REPOSITORY   Optional owner/repo for release API lookup
                      (default: {owner}/{repo})
  NET_GH_RETRIES      Retry attempts for gh operations (default: 4)
  NET_GH_TIMEOUT      Timeout in seconds for gh create/upload (default: 300)
  RELEASE_ASSETS_DIR  Directory containing release.env and staged deps tarball
  TARGET              Package directory as category/package
EOF
}

_parse_release_env() {
    local meta_file="${1}"
    local -n _out_tag="${2}"
    local -n _out_asset="${3}"
    local line="" key="" val=""

    _out_tag=""
    _out_asset=""
    while IFS= read -r line || [[ -n "${line}" ]]; do
        [[ -z "${line}" ]] && continue
        if [[ "${line}" != *=* ]]; then
            printf 'Error: Invalid release.env line: %s\n' "${line}" >&2
            return 1
        fi
        key="${line%%=*}"
        val="${line#*=}"
        case "${key}" in
            tag)
                if [[ -n "${_out_tag}" ]]; then
                    echo "Error: Duplicate tag in release.env." >&2
                    return 1
                fi
                _out_tag="${val}"
                ;;
            asset)
                if [[ -n "${_out_asset}" ]]; then
                    echo "Error: Duplicate asset in release.env." >&2
                    return 1
                fi
                _out_asset="${val}"
                ;;
            *)
                printf 'Error: Unknown key in release.env: %s\n' "${key}" >&2
                return 1
                ;;
        esac
    done < "${meta_file}"
}

_validate_release_meta() {
    local target="${1}"
    local tag="${2}"
    local asset="${3}"
    local pkg="${target##*/}"
    local tag_re='^deps/[A-Za-z0-9._-]+-[0-9][A-Za-z0-9._-]*$'
    local asset_re='^[A-Za-z0-9._-]+-deps\.tar\.xz$'
    local expected_prefix="deps/${pkg}-"
    local expected_asset=""

    if [[ -z "${tag}" ]]; then
        printf 'Error: Missing release tag in release.env ' >&2
        printf '(expected deps/<name>-<version>).\n' >&2
        return 1
    fi
    if [[ ! "${tag}" =~ ${tag_re} || "${tag}" == *..* ]]; then
        printf 'Error: Invalid release tag: %s ' "${tag}" >&2
        printf '(expected deps/<name>-<version>).\n' >&2
        return 1
    fi
    if [[ "${tag}" != "${expected_prefix}"* ||
        ! "${tag#"${expected_prefix}"}" =~ ^[0-9][A-Za-z0-9._-]*$ ]]; then
        printf 'Error: Release tag %s does not match target %s ' \
            "${tag}" "${target}" >&2
        printf '(expected deps/%s-<version>).\n' "${pkg}" >&2
        return 1
    fi

    if [[ -z "${asset}" ]]; then
        printf 'Error: Missing release asset name in release.env ' >&2
        printf '(expected <name>-deps.tar.xz).\n' >&2
        return 1
    fi
    if [[ ! "${asset}" =~ ${asset_re} || "${asset}" == *..* ]]; then
        printf 'Error: Invalid release asset name: %s ' "${asset}" >&2
        printf '(expected <name>-deps.tar.xz).\n' >&2
        return 1
    fi
    expected_asset="${tag#deps/}-deps.tar.xz"
    if [[ "${asset}" != "${expected_asset}" ]]; then
        printf 'Error: Release asset %s does not match tag %s ' \
            "${asset}" "${tag}" >&2
        printf '(expected %s).\n' "${expected_asset}" >&2
        return 1
    fi
}

_release_lookup_attempt() {
    local endpoint="${1}"
    local out_file="${2}"
    local err_file="${3}"
    local rc=0
    local err_text=""

    : > "${out_file}"
    : > "${err_file}"
    net_gh_once api "${endpoint}" >"${out_file}" 2>"${err_file}" || rc="${?}"
    if (( rc == 0 )); then
        return 0
    fi

    err_text="$(cat "${err_file}")"
    # Exit 75 is a local sentinel for a missing release (stops retries);
    # remap any genuine gh exit 75 to 1 so transient errors still retry.
    if [[ "${err_text}" == *"HTTP 404"* ||
        "${err_text}" == *"release not found"* ]]; then
        return 75
    fi
    if (( rc == 75 )); then
        return 1
    fi
    return "${rc}"
}

_fetch_release_json() {
    local tag="${1}"
    local attempts="${2:-${NET_GH_RETRIES:-4}}"
    local repo="{owner}/{repo}"
    if [[ -n "${GITHUB_REPOSITORY:-}" ]]; then
        repo="${GITHUB_REPOSITORY}"
    fi
    local endpoint="repos/${repo}/releases/tags/${tag}"

    (
        tmp_dir="$(mktemp --directory)"
        trap 'rm --force --recursive -- "${tmp_dir}"' EXIT
        out_file="${tmp_dir}/stdout"
        err_file="${tmp_dir}/stderr"
        rc=0

        if NET_RETRY_ATTEMPTS="${attempts}" \
            NET_RETRY_LABEL="gh api ${endpoint}" \
            NET_RETRY_STOP_RC=75 \
            net_retry _release_lookup_attempt \
                "${endpoint}" "${out_file}" "${err_file}"; then
            cat "${out_file}"
            exit 0
        else
            rc="${?}"
        fi

        if (( rc == 75 )); then
            exit 75
        fi
        if [[ -s "${err_file}" ]]; then
            cat "${err_file}" >&2
        fi
        printf 'Error: Failed to query release %s (exit %d).\n' \
            "${tag}" "${rc}" >&2
        exit 1
    )
}

_check_release_asset_digest() {
    local asset="${1}"
    local local_sha="${2}"
    local release_json="${3}"

    python3 -B "${_PUBLISH_RELEASE_DIR}/release_asset_digest.py" -- \
        "${asset}" "${local_sha}" "${release_json}"
}

_release_create_attempt() {
    local tag="${1}"
    local -n _out_release_json="${2}"
    local rc=0
    local lookup_rc=0
    local fetched=""

    if NET_GH_TIMEOUT="${NET_GH_TIMEOUT:-300}" \
        net_gh_once release create "${tag}" \
            --notes "Go module dependency cache for ${tag#deps/}" \
            --title "${tag}"; then
        _out_release_json='{"assets":[]}'
        return 0
    else
        rc="${?}"
    fi

    fetched="$(_fetch_release_json "${tag}" 1)" || lookup_rc="${?}"
    if (( lookup_rc == 0 )); then
        _out_release_json="${fetched}"
        return 0
    fi
    return "${rc}"
}

_upload_release_asset() {
    local tag="${1}"
    local asset="${2}"
    local asset_path="${3}"
    local rc=0

    printf 'Uploading %s to release %s...\n' "${asset}" "${tag}"
    NET_GH_TIMEOUT="${NET_GH_TIMEOUT:-300}" \
        net_gh_once release upload "${tag}" "${asset_path}" || rc="${?}"
    # Exit 76 is the local non-retryable sentinel for net_retry;
    # remap any genuine gh exit 76 to 1 so transient errors still retry.
    if (( rc == 76 )); then
        return 1
    fi
    return "${rc}"
}

_sync_release_asset_attempt() {
    local tag="${1}"
    local asset="${2}"
    local asset_path="${3}"
    local local_sha="${4}"
    local repo="${5}"
    local -n _ref_release_json="${6}"
    local -n _ref_need_refetch="${7}"
    local check_out="" status="" detail="" rc=0

    if (( _ref_need_refetch )); then
        _ref_release_json="$(_fetch_release_json "${tag}" 1)" || return 1
    fi
    _ref_need_refetch=1

    if ! check_out="$(_check_release_asset_digest \
        "${asset}" "${local_sha}" "${_ref_release_json}" 2>/dev/null)"; then
        printf 'Error: Invalid release API response for %s.\n' "${tag}" >&2
        return 76
    fi
    IFS=' ' read -r status detail <<< "${check_out}"
    case "${status}" in
        exists)
            printf 'Release %s already contains %s; skipping upload.\n' \
                "${tag}" "${asset}"
            return 0
            ;;
        starter)
            printf 'Deleting starter asset %s (id %s) on %s...\n' \
                "${asset}" "${detail}" "${tag}"
            net_gh_once api --method DELETE \
                "repos/${repo}/releases/assets/${detail}" || rc="${?}"
            if (( rc != 0 )); then
                if (( rc == 76 )); then
                    return 1
                fi
                return "${rc}"
            fi
            _upload_release_asset "${tag}" "${asset}" "${asset_path}"
            ;;
        missing)
            _upload_release_asset "${tag}" "${asset}" "${asset_path}"
            ;;
        mismatch)
            printf 'Error: Release %s already has %s with different ' \
                "${tag}" "${asset}" >&2
            printf 'sha256 digest (local: %s, remote: %s).\n' \
                "${local_sha}" "${detail}" >&2
            return 76
            ;;
        missing-digest)
            printf 'Error: Release %s asset %s is missing a sha256 ' \
                "${tag}" "${asset}" >&2
            echo "digest." >&2
            return 76
            ;;
        *)
            printf 'Error: Unexpected release asset check status: %s\n' \
                "${status}" >&2
            return 76
            ;;
    esac
}

_sync_existing_release_asset() {
    local tag="${1}"
    local asset="${2}"
    local asset_path="${3}"
    local release_json="${4}"
    local local_sha=""
    local repo="{owner}/{repo}"
    if [[ -n "${GITHUB_REPOSITORY:-}" ]]; then
        repo="${GITHUB_REPOSITORY}"
    fi
    # shellcheck disable=SC2034
    local sync_json="${release_json}"
    # shellcheck disable=SC2034
    local need_refetch=0

    local_sha="$(sha256sum "${asset_path}" | awk '{print $1}')" || return 1
    if ! NET_RETRY_ATTEMPTS="${NET_GH_RETRIES:-4}" \
        NET_RETRY_LABEL="gh release upload" \
        NET_RETRY_STOP_RC=76 \
        net_retry _sync_release_asset_attempt \
            "${tag}" "${asset}" "${asset_path}" "${local_sha}" "${repo}" \
            sync_json need_refetch; then
        return 1
    fi
}

publish_release() {
    local release_dir="${RELEASE_ASSETS_DIR:-}"
    local target="${TARGET:-}"
    target="${target%/}"
    local symlink_path=""
    local meta_file=""
    local tag="" asset="" asset_path=""
    local release_json="" rc=0

    if [[ -z "${target}" ]]; then
        echo "Error: TARGET is required." >&2
        return 1
    fi
    if [[ -z "${release_dir}" ]]; then
        echo "Error: RELEASE_ASSETS_DIR is required." >&2
        return 1
    fi
    if [[ ! -d "${release_dir}" ]]; then
        echo "Error: Release assets directory missing: ${release_dir}" >&2
        return 1
    fi
    symlink_path="$(find "${release_dir}" -type l -print -quit)"
    if [[ -n "${symlink_path}" ]]; then
        printf 'Error: Refusing symlink in release assets: %s\n' \
            "${symlink_path}" >&2
        return 1
    fi

    meta_file="${release_dir}/release.env"
    if [[ ! -f "${meta_file}" ]]; then
        echo "Error: Missing release metadata file: ${meta_file}" >&2
        return 1
    fi

    _parse_release_env "${meta_file}" tag asset || return 1
    _validate_release_meta "${target}" "${tag}" "${asset}" || return 1

    asset_path="${release_dir}/${asset}"
    if [[ ! -f "${asset_path}" || -L "${asset_path}" ]]; then
        printf 'Error: Release asset file missing: %s\n' "${asset_path}" >&2
        return 1
    fi

    if ! declare -F net_retry >/dev/null 2>&1; then
        # shellcheck source=.scripts/lib-net.sh
        source "${_PUBLISH_RELEASE_DIR}/lib-net.sh"
    fi

    release_json="$(_fetch_release_json "${tag}")" || rc="${?}"
    if (( rc == 75 )); then
        echo "Creating release ${tag}..."
        if ! NET_RETRY_ATTEMPTS="${NET_GH_RETRIES:-4}" \
            NET_RETRY_LABEL="gh release create" \
            net_retry _release_create_attempt "${tag}" release_json; then
            return 1
        fi
    elif (( rc != 0 )); then
        return 1
    fi

    _sync_existing_release_asset \
        "${tag}" "${asset}" "${asset_path}" "${release_json}" || return 1
}

main() {
    set -euo pipefail

    if (( $# == 1 )) && [[ "${1}" == "-h" || "${1}" == "--help" ]]; then
        usage
        return 0
    fi
    if (( $# > 0 )); then
        printf 'Error: Unexpected argument: %s\n' "${1}" >&2
        usage >&2
        return 1
    fi
    publish_release
}

if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    main "$@"
fi
