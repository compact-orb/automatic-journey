#!/usr/bin/env bash
# Step handlers for .github/workflows/reusable-package-update.yml.

_REUSABLE_PKG_UPDATE_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

usage() {
    cat << 'EOF'
Usage: reusable-package-update.sh <subcommand>

Subcommands:
  validate-target   Validate TARGET and emit artifact-name/path outputs
  run-update        Run SCRIPT for TARGET (optional SCRIPT_ARG; exports
                    PR_BRANCH when GITHUB_EVENT_NAME=schedule)
  check-changes     Detect git changes under TARGET and emit has-changes
                    (plus has-release-assets when RELEASE_ASSETS_DIR is set)
  restore-artifact  Safely restore ARTIFACT_DIR into TARGET
  publish-release   Idempotently publish staged deps asset from
                    RELEASE_ASSETS_DIR
  open-pr           Determine commit message and invoke github-pr.sh

Options:
  --help, -h  Show this help message

Environment:
  ARTIFACT_DIR        Package artifact directory (restore-artifact)
  COMMIT_MESSAGE      Optional commit/PR message override (open-pr)
  GH_TOKEN            GitHub token for gh CLI auth (run-update,
                      publish-release, open-pr)
  GITHUB_EVENT_NAME   Exports PR_BRANCH=auto-update/<pkg> when set to schedule
                      (run-update)
  GITHUB_OUTPUT       File path for workflow outputs (validate-target,
                      check-changes)
  GITHUB_REPOSITORY   Optional owner/repo for release API lookup
                      (publish-release; default: {owner}/{repo})
  RELEASE_ASSETS_DIR  Directory for staged deps tarball and release.env
                      (required for publish-release; optional for
                      run-update, check-changes)
  SCRIPT              Updater script path to execute (run-update)
  SCRIPT_ARG          Optional argument passed to SCRIPT (run-update)
  TARGET              Package directory as category/package (all subcommands)
EOF
}

cmd_validate_target() {
    local raw_target="${TARGET:-}"
    local target="${raw_target%/}"
    local pattern='^[A-Za-z0-9][A-Za-z0-9._-]*/[A-Za-z0-9][A-Za-z0-9._-]*$'

    if [[ ! "${target}" =~ ${pattern} ]]; then
        printf 'Error: Invalid target directory: %s ' "${raw_target}" >&2
        printf '(expected category/package).\n' >&2
        return 1
    fi
    if [[ ! -d "${target}" ]]; then
        echo "Error: Target directory does not exist: ${target}" >&2
        return 1
    fi
    if [[ -z "${GITHUB_OUTPUT:-}" ]]; then
        echo "Error: GITHUB_OUTPUT is required." >&2
        return 1
    fi
    echo "artifact-name=package-update-${target//\//-}" >> "${GITHUB_OUTPUT}"
    echo "path=${target}" >> "${GITHUB_OUTPUT}"
}

cmd_run_update() {
    local target="${TARGET:-}"
    target="${target%/}"
    local script="${SCRIPT:-}"
    local script_arg="${SCRIPT_ARG:-}"
    local pkg="${target##*/}"

    if [[ -z "${target}" || -z "${script}" ]]; then
        echo "Error: TARGET and SCRIPT are required." >&2
        return 1
    fi
    if [[ "${GITHUB_EVENT_NAME:-}" == "schedule" ]]; then
        export PR_BRANCH="auto-update/${pkg}"
    fi
    if [[ -n "${script_arg}" ]]; then
        "${script}" "${script_arg}"
    else
        "${script}"
    fi
}

cmd_check_changes() {
    local target="${TARGET:-}"
    target="${target%/}"
    local release_dir="${RELEASE_ASSETS_DIR:-}"
    local status_output

    if [[ -z "${target}" || -z "${GITHUB_OUTPUT:-}" ]]; then
        echo "Error: TARGET and GITHUB_OUTPUT are required." >&2
        return 1
    fi
    status_output="$(git status --porcelain -- "${target}")"
    if [[ -n "${status_output}" ]]; then
        echo "Changes detected in ${target}."
        echo "has-changes=true" >> "${GITHUB_OUTPUT}"
        if [[ -n "${release_dir}" ]]; then
            if [[ -f "${release_dir}/release.env" &&
                ! -L "${release_dir}/release.env" ]]; then
                echo "has-release-assets=true" >> "${GITHUB_OUTPUT}"
            else
                echo "has-release-assets=false" >> "${GITHUB_OUTPUT}"
            fi
        fi
    else
        echo "No changes in ${target}; skipping validation and PR."
        echo "has-changes=false" >> "${GITHUB_OUTPUT}"
        if [[ -n "${release_dir}" ]]; then
            echo "has-release-assets=false" >> "${GITHUB_OUTPUT}"
        fi
    fi
}

cmd_restore_artifact() {
    local artifact_dir="${ARTIFACT_DIR:-}"
    local symlink_path=""
    local target="${TARGET:-}"
    target="${target%/}"

    if [[ -z "${target}" ]]; then
        echo "Error: TARGET is required." >&2
        return 1
    fi
    if [[ -z "${artifact_dir}" ]]; then
        echo "Error: ARTIFACT_DIR is required." >&2
        return 1
    fi
    if [[ ! -d "${artifact_dir}" ]]; then
        echo "Error: Artifact directory missing: ${artifact_dir}" >&2
        return 1
    fi
    # Both find ... -print -quit checks avoid SIGPIPE under set -euo pipefail
    # when many entries or symlinks would fill a find | grep --quiet pipe.
    if [[ -z "$(find "${artifact_dir}" -mindepth 1 -maxdepth 1 \
        -print -quit)" ]]; then
        echo "Error: Artifact directory is empty: ${artifact_dir}" >&2
        return 1
    fi
    symlink_path="$(find "${artifact_dir}" -type l -print -quit)"
    if [[ -n "${symlink_path}" ]]; then
        printf 'Error: Refusing symlink in package artifact: %s\n' \
            "${symlink_path}" >&2
        return 1
    fi
    # Precondition: callers must run cmd_validate_target first so target
    # matches category/package, preventing path traversal or root deletion.
    rm --force --recursive -- "${target}" || return 1
    mkdir --parents -- "${target}" || return 1
    cp --archive -- "${artifact_dir}/." "${target}/" || return 1
}

_parse_release_env() {
    local meta_file="${1}"
    local line="" key="" val=""

    _RELEASE_TAG=""
    _RELEASE_ASSET=""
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
                if [[ -n "${_RELEASE_TAG}" ]]; then
                    echo "Error: Duplicate tag in release.env." >&2
                    return 1
                fi
                _RELEASE_TAG="${val}"
                ;;
            asset)
                if [[ -n "${_RELEASE_ASSET}" ]]; then
                    echo "Error: Duplicate asset in release.env." >&2
                    return 1
                fi
                _RELEASE_ASSET="${val}"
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

    python3 - "${asset}" "${local_sha}" "${release_json}" << 'EOF'
import json
import sys

name, local_sha, raw = sys.argv[1], sys.argv[2], sys.argv[3]
if not raw.strip():
    sys.exit(1)
try:
    data = json.loads(raw)
except json.JSONDecodeError:
    sys.exit(1)
if not isinstance(data, dict):
    sys.exit(1)
assets = data.get("assets")
if not isinstance(assets, list):
    sys.exit(1)

for entry in assets:
    if not isinstance(entry, dict):
        continue
    if entry.get("name") == name:
        if entry.get("state") == "starter":
            asset_id = entry.get("id")
            if (
                isinstance(asset_id, bool)
                or not isinstance(asset_id, int)
                or asset_id <= 0
            ):
                sys.exit(1)
            print(f"starter {asset_id}")
            sys.exit(0)
        digest = entry.get("digest")
        if not isinstance(digest, str) or not digest.startswith("sha256:"):
            print("missing-digest")
            sys.exit(0)
        remote_sha = digest[7:]
        if not remote_sha:
            print("missing-digest")
        elif remote_sha.lower() != local_sha.lower():
            print(f"mismatch {remote_sha}")
        else:
            print("exists")
        sys.exit(0)
print("missing")
EOF
}

_release_create_attempt() {
    local tag="${1}"
    local rc=0
    local lookup_rc=0
    local fetched=""

    if NET_GH_TIMEOUT="${NET_GH_TIMEOUT:-300}" \
        net_gh_once release create "${tag}" \
            --notes "Go module dependency cache for ${tag#deps/}" \
            --title "${tag}"; then
        _CREATED_RELEASE_JSON='{"assets":[]}'
        return 0
    else
        rc="${?}"
    fi

    fetched="$(_fetch_release_json "${tag}" 1)" || lookup_rc="${?}"
    if (( lookup_rc == 0 )); then
        _CREATED_RELEASE_JSON="${fetched}"
        return 0
    fi
    return "${rc}"
}

_sync_release_asset_attempt() {
    local tag="${1}"
    local asset="${2}"
    local asset_path="${3}"
    local local_sha="${4}"
    local repo="${5}"
    local check_out="" status="" detail="" rc=0

    if (( _SYNC_NEED_REFETCH )); then
        _SYNC_RELEASE_JSON="$(_fetch_release_json "${tag}" 1)" || return 1
    fi
    _SYNC_NEED_REFETCH=1

    if ! check_out="$(_check_release_asset_digest \
        "${asset}" "${local_sha}" "${_SYNC_RELEASE_JSON}")"; then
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
            printf 'Uploading %s to release %s...\n' "${asset}" "${tag}"
            NET_GH_TIMEOUT="${NET_GH_TIMEOUT:-300}" \
                net_gh_once release upload "${tag}" "${asset_path}" \
                || rc="${?}"
            if (( rc == 76 )); then
                return 1
            fi
            return "${rc}"
            ;;
        missing)
            printf 'Uploading %s to release %s...\n' "${asset}" "${tag}"
            NET_GH_TIMEOUT="${NET_GH_TIMEOUT:-300}" \
                net_gh_once release upload "${tag}" "${asset_path}" \
                || rc="${?}"
            if (( rc == 76 )); then
                return 1
            fi
            return "${rc}"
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
    local _SYNC_RELEASE_JSON="${release_json}"
    local _SYNC_NEED_REFETCH=0

    local_sha="$(sha256sum "${asset_path}" | awk '{print $1}')" || return 1
    if ! NET_RETRY_ATTEMPTS="${NET_GH_RETRIES:-4}" \
        NET_RETRY_LABEL="gh release upload" \
        NET_RETRY_STOP_RC=76 \
        net_retry _sync_release_asset_attempt \
            "${tag}" "${asset}" "${asset_path}" "${local_sha}" "${repo}"; then
        return 1
    fi
}

cmd_publish_release() {
    local release_dir="${RELEASE_ASSETS_DIR:-}"
    local target="${TARGET:-}"
    target="${target%/}"
    local symlink_path=""
    local meta_file=""
    local _RELEASE_TAG="" _RELEASE_ASSET=""
    local tag="" asset="" asset_path=""
    local release_json="" _CREATED_RELEASE_JSON="" rc=0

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

    _parse_release_env "${meta_file}" || return 1
    tag="${_RELEASE_TAG}"
    asset="${_RELEASE_ASSET}"
    _validate_release_meta "${target}" "${tag}" "${asset}" || return 1

    asset_path="${release_dir}/${asset}"
    if [[ ! -f "${asset_path}" || -L "${asset_path}" ]]; then
        printf 'Error: Release asset file missing: %s\n' "${asset_path}" >&2
        return 1
    fi

    if ! declare -F net_retry >/dev/null 2>&1; then
        # shellcheck source=.scripts/lib-net.sh
        source "${_REUSABLE_PKG_UPDATE_DIR}/lib-net.sh"
    fi

    release_json="$(_fetch_release_json "${tag}")" || rc="${?}"
    if (( rc == 75 )); then
        echo "Creating release ${tag}..."
        if ! NET_RETRY_ATTEMPTS="${NET_GH_RETRIES:-4}" \
            NET_RETRY_LABEL="gh release create" \
            net_retry _release_create_attempt "${tag}"; then
            return 1
        fi
        release_json="${_CREATED_RELEASE_JSON}"
    elif (( rc != 0 )); then
        return 1
    fi

    _sync_existing_release_asset \
        "${tag}" "${asset}" "${asset_path}" "${release_json}" || return 1
}

cmd_open_pr() {
    local target="${TARGET:-}"
    target="${target%/}"
    local pkg="${target##*/}"
    local commit_msg=""
    local latest_ebuild=""
    local version=""

    if [[ -z "${target}" ]]; then
        echo "Error: TARGET is required." >&2
        return 1
    fi

    if ! declare -F select_latest_ebuild >/dev/null 2>&1; then
        # shellcheck source=.scripts/ebuild-common.sh
        source "${_REUSABLE_PKG_UPDATE_DIR}/ebuild-common.sh"
    fi

    if [[ -n "${COMMIT_MESSAGE:-}" ]]; then
        commit_msg="${COMMIT_MESSAGE}"
    else
        if ! latest_ebuild="$(
            select_latest_ebuild "${target}" "${pkg}"
        )"; then
            echo "Error: No ebuild found in ${target}." >&2
            return 1
        fi
        version="$(extract_version "${target}" "${latest_ebuild}")" || return 1
        commit_msg="${target}: update to ${version}"
    fi
    "${_REUSABLE_PKG_UPDATE_DIR}/github-pr.sh" \
        --branch "auto-update/${pkg}" \
        --message "${commit_msg}" \
        --target "${target}"
}

main() {
    set -euo pipefail

    if (( $# != 1 )); then
        echo "Error: Expected exactly one subcommand." >&2
        usage >&2
        return 1
    fi

    case "${1}" in
        validate-target)
            cmd_validate_target
            ;;
        run-update)
            cmd_run_update
            ;;
        check-changes)
            cmd_check_changes
            ;;
        restore-artifact)
            cmd_restore_artifact
            ;;
        publish-release)
            cmd_publish_release
            ;;
        open-pr)
            cmd_open_pr
            ;;
        -h|--help)
            usage
            ;;
        *)
            printf 'Error: Unknown subcommand: %s\n' "${1}" >&2
            usage >&2
            return 1
            ;;
    esac
}

if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    main "$@"
fi
