#!/usr/bin/env bash
# Step handlers for .github/workflows/reusable-package-update.yml.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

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
  GITHUB_EVENT_NAME   Exports PR_BRANCH=auto-update/<pkg> when set to schedule
                      (run-update)
  GITHUB_OUTPUT       File path for workflow outputs (validate-target,
                      check-changes)
  RELEASE_ASSETS_DIR  Optional directory for staged deps tarball and
                      release.env (check-changes, publish-release)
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
        exit 1
    fi
    if [[ ! -d "${target}" ]]; then
        echo "Error: Target directory does not exist: ${target}" >&2
        exit 1
    fi
    if [[ -z "${GITHUB_OUTPUT:-}" ]]; then
        echo "Error: GITHUB_OUTPUT is required." >&2
        exit 1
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
        exit 1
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
        exit 1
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
        exit 1
    fi
    if [[ -z "${artifact_dir}" ]]; then
        echo "Error: ARTIFACT_DIR is required." >&2
        exit 1
    fi
    if [[ ! -d "${artifact_dir}" ]]; then
        echo "Error: Artifact directory missing: ${artifact_dir}" >&2
        exit 1
    fi
    # Both find ... -print -quit checks avoid SIGPIPE under set -euo pipefail
    # when many entries or symlinks would fill a find | grep --quiet pipe.
    if [[ -z "$(find "${artifact_dir}" -mindepth 1 -maxdepth 1 \
        -print -quit)" ]]; then
        echo "Error: Artifact directory is empty: ${artifact_dir}" >&2
        exit 1
    fi
    symlink_path="$(find "${artifact_dir}" -type l -print -quit)"
    if [[ -n "${symlink_path}" ]]; then
        printf 'Error: Refusing symlink in package artifact: %s\n' \
            "${symlink_path}" >&2
        exit 1
    fi
    # Precondition: callers must run cmd_validate_target first so target
    # matches category/package, preventing path traversal or root deletion.
    rm --force --recursive -- "${target}"
    mkdir --parents -- "${target}"
    cp --archive -- "${artifact_dir}/." "${target}/"
}

cmd_publish_release() {
    local release_dir="${RELEASE_ASSETS_DIR:-}"
    local target="${TARGET:-}"
    target="${target%/}"
    local symlink_path=""
    local meta_file=""
    local line="" key="" val=""
    local tag="" asset="" asset_path=""
    local tag_re='^deps/[A-Za-z0-9._-]+-[0-9][A-Za-z0-9._-]*$'
    local asset_re='^[A-Za-z0-9._-]+-deps\.tar\.xz$'
    local assets_json="" status="" local_sha=""

    if [[ -z "${target}" ]]; then
        echo "Error: TARGET is required." >&2
        exit 1
    fi
    if [[ -z "${release_dir}" ]]; then
        echo "Error: RELEASE_ASSETS_DIR is required." >&2
        exit 1
    fi
    if [[ ! -d "${release_dir}" ]]; then
        echo "Error: Release assets directory missing: ${release_dir}" >&2
        exit 1
    fi
    symlink_path="$(find "${release_dir}" -type l -print -quit)"
    if [[ -n "${symlink_path}" ]]; then
        printf 'Error: Refusing symlink in release assets: %s\n' \
            "${symlink_path}" >&2
        exit 1
    fi

    meta_file="${release_dir}/release.env"
    if [[ ! -f "${meta_file}" ]]; then
        echo "Error: Missing release metadata file: ${meta_file}" >&2
        exit 1
    fi

    while IFS= read -r line || [[ -n "${line}" ]]; do
        [[ -z "${line}" ]] && continue
        if [[ "${line}" != *=* ]]; then
            printf 'Error: Invalid release.env line: %s\n' "${line}" >&2
            exit 1
        fi
        key="${line%%=*}"
        val="${line#*=}"
        case "${key}" in
            tag)
                if [[ -n "${tag}" ]]; then
                    echo "Error: Duplicate tag in release.env." >&2
                    exit 1
                fi
                tag="${val}"
                ;;
            asset)
                if [[ -n "${asset}" ]]; then
                    echo "Error: Duplicate asset in release.env." >&2
                    exit 1
                fi
                asset="${val}"
                ;;
            *)
                printf 'Error: Unknown key in release.env: %s\n' "${key}" >&2
                exit 1
                ;;
        esac
    done < "${meta_file}"

    if [[ ! "${tag}" =~ ${tag_re} || "${tag}" == *..* ]]; then
        printf 'Error: Invalid release tag: %s\n' "${tag}" >&2
        exit 1
    fi
    if [[ ! "${asset}" =~ ${asset_re} || "${asset}" == *..* ]]; then
        printf 'Error: Invalid release asset name: %s\n' "${asset}" >&2
        exit 1
    fi
    asset_path="${release_dir}/${asset}"
    if [[ ! -f "${asset_path}" || -L "${asset_path}" ]]; then
        printf 'Error: Release asset file missing: %s\n' "${asset_path}" >&2
        exit 1
    fi

    if ! assets_json="$(gh release view "${tag}" --json assets 2>/dev/null)"
    then
        echo "Creating release ${tag} with asset ${asset}..."
        gh release create "${tag}" \
            --notes "Go module dependency cache for ${tag#deps/}" \
            --title "${tag}" \
            "${asset_path}"
        return 0
    fi

    local_sha="$(sha256sum "${asset_path}" | awk '{print $1}')"
    status="$(
        python3 - "${asset}" "${local_sha}" "${assets_json}" << 'EOF'
import json
import sys

name, local_sha, raw = sys.argv[1], sys.argv[2], sys.argv[3]
data = json.loads(raw)
for entry in data.get("assets", []):
    if entry.get("name") == name:
        digest = entry.get("digest") or ""
        if digest.startswith("sha256:") and digest[7:] != local_sha:
            print("mismatch")
        else:
            print("exists")
        sys.exit(0)
print("missing")
EOF
    )"
    case "${status}" in
        exists)
            printf 'Release %s already contains %s; skipping upload.\n' \
                "${tag}" "${asset}"
            ;;
        missing)
            printf 'Uploading %s to existing release %s...\n' \
                "${asset}" "${tag}"
            gh release upload "${tag}" "${asset_path}"
            ;;
        mismatch)
            printf 'Error: Release %s already has %s with different ' \
                "${tag}" "${asset}" >&2
            echo "sha256 digest." >&2
            exit 1
            ;;
        *)
            printf 'Error: Unexpected release asset check status: %s\n' \
                "${status}" >&2
            exit 1
            ;;
    esac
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
        exit 1
    fi

    # shellcheck source=.scripts/ebuild-common.sh
    source "${SCRIPT_DIR}/ebuild-common.sh"

    if [[ -n "${COMMIT_MESSAGE:-}" ]]; then
        commit_msg="${COMMIT_MESSAGE}"
    else
        if ! latest_ebuild="$(
            select_latest_ebuild "${target}" "${pkg}"
        )"; then
            echo "Error: No ebuild found in ${target}." >&2
            exit 1
        fi
        version="$(extract_version "${target}" "${latest_ebuild}")"
        commit_msg="${target}: update to ${version}"
    fi
    "${SCRIPT_DIR}/github-pr.sh" \
        --branch "auto-update/${pkg}" \
        --message "${commit_msg}" \
        --target "${target}"
}

main() {
    if (( $# != 1 )); then
        echo "Error: Expected exactly one subcommand." >&2
        usage >&2
        exit 1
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
            exit 1
            ;;
    esac
}

if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    main "$@"
fi
