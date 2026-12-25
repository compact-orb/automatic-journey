#!/usr/bin/env bash
# Offline unit tests for extracted workflow and composite action scripts.

set -euo pipefail

TESTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${TESTS_DIR}/.." && pwd)"
WORKFLOW_SCRIPT="${REPO_ROOT}/.scripts/reusable-package-update.sh"
INSTALL_SCRIPT="${REPO_ROOT}/.scripts/install-validation-tools.sh"

# shellcheck source=tests/lib/assert.sh
source "${TESTS_DIR}/lib/assert.sh"

TMP_DIR="$(mktemp --directory)"
trap 'rm --force --recursive "${TMP_DIR}"' EXIT

run_under_ci_bash() {
    "${BASH}" --noprofile --norc -eo pipefail "$@"
}

test_validate_target() {
    local work="${TMP_DIR}/validate"
    local gh_out="${work}/github-output.txt"
    mkdir --parents "${work}/app-misc/demo"

    (
        cd "${work}"
        TARGET="app-misc/demo/" GITHUB_OUTPUT="${gh_out}" \
            run_under_ci_bash "${WORKFLOW_SCRIPT}" validate-target
    )
    local out_content
    out_content="$(cat "${gh_out}")"
    assert_contains "${out_content}" \
        "artifact-name=package-update-app-misc-demo" \
        "validate-target emits artifact-name"
    assert_contains "${out_content}" "path=app-misc/demo" \
        "validate-target strips trailing slash for path"

    local err_out=""
    local rc=0
    local bad_target
    for bad_target in "../escape" "single" "a/b/c" "-bad/pkg" ""; do
        err_out=""
        rc=0
        err_out="$(
            cd "${work}"
            TARGET="${bad_target}" GITHUB_OUTPUT="${gh_out}" \
                run_under_ci_bash "${WORKFLOW_SCRIPT}" validate-target 2>&1
        )" || rc="${?}"
        if (( rc == 0 )); then
            fail "validate-target should reject '${bad_target}'"
        fi
        assert_contains "${err_out}" "(expected category/package)." \
            "validate-target error for '${bad_target}'"
    done

    err_out=""
    rc=0
    err_out="$(
        cd "${work}"
        TARGET="app-misc/missing" GITHUB_OUTPUT="${gh_out}" \
            run_under_ci_bash "${WORKFLOW_SCRIPT}" validate-target 2>&1
    )" || rc="${?}"
    if (( rc == 0 )); then
        fail "validate-target should reject missing directory"
    fi
    assert_contains "${err_out}" \
        "Error: Target directory does not exist: app-misc/missing" \
        "validate-target reports missing directory"
}

test_run_update() {
    local work="${TMP_DIR}/run-update"
    local log_file="${work}/invocations.log"
    mkdir --parents "${work}"

    cat > "${work}/mock-updater.sh" << 'EOF'
#!/usr/bin/env bash
set -euo pipefail
printf 'args=%s|branch=%s|token=%s\n' \
    "$*" "${PR_BRANCH:-}" "${GH_TOKEN:-}" >> "${LOG_FILE}"
EOF
    chmod +x "${work}/mock-updater.sh"

    LOG_FILE="${log_file}" \
    GH_TOKEN="tok-1" \
    GITHUB_EVENT_NAME="schedule" \
    SCRIPT="${work}/mock-updater.sh" \
    SCRIPT_ARG="pkg-arg" \
    TARGET="games-util/mcpelauncher" \
        run_under_ci_bash "${WORKFLOW_SCRIPT}" run-update

    LOG_FILE="${log_file}" \
    GH_TOKEN="tok-2" \
    GITHUB_EVENT_NAME="workflow_dispatch" \
    SCRIPT="${work}/mock-updater.sh" \
    SCRIPT_ARG="" \
    TARGET="net-vpn/windscribe-bin/" \
        run_under_ci_bash "${WORKFLOW_SCRIPT}" run-update

    local log_content
    log_content="$(cat "${log_file}")"
    assert_contains "${log_content}" \
        "args=pkg-arg|branch=auto-update/mcpelauncher|token=tok-1" \
        "run-update sets PR_BRANCH on schedule and passes SCRIPT_ARG"
    assert_contains "${log_content}" \
        "args=|branch=|token=tok-2" \
        "run-update omits PR_BRANCH and SCRIPT_ARG on workflow_dispatch"
}

test_check_changes() {
    local work="${TMP_DIR}/check-changes"
    local gh_out="${work}/github-output.txt"
    mkdir --parents "${work}/app-misc/demo" "${work}/app-misc/other"

    (
        cd "${work}"
        git init --quiet --initial-branch=main
        git config user.name "Test"
        git config user.email "test@example.com"
        printf 'v1\n' > app-misc/demo/demo-1.0.ebuild
        printf 'v1\n' > app-misc/other/other-1.0.ebuild
        git add app-misc
        git commit --quiet --message "init"

        : > "${gh_out}"
        TARGET="app-misc/demo" GITHUB_OUTPUT="${gh_out}" \
            run_under_ci_bash "${WORKFLOW_SCRIPT}" check-changes >/dev/null
    )
    assert_eq "has-changes=false" "$(cat "${gh_out}")" \
        "check-changes reports false on clean tree"

    (
        cd "${work}"
        printf 'v2\n' > app-misc/other/other-1.0.ebuild
        : > "${gh_out}"
        TARGET="app-misc/demo" GITHUB_OUTPUT="${gh_out}" \
            run_under_ci_bash "${WORKFLOW_SCRIPT}" check-changes >/dev/null
    )
    assert_eq "has-changes=false" "$(cat "${gh_out}")" \
        "check-changes ignores changes outside target"

    (
        cd "${work}"
        printf 'v2\n' > app-misc/demo/demo-1.0.ebuild
        : > "${gh_out}"
        TARGET="app-misc/demo/" GITHUB_OUTPUT="${gh_out}" \
            run_under_ci_bash "${WORKFLOW_SCRIPT}" check-changes >/dev/null
    )
    assert_eq "has-changes=true" "$(cat "${gh_out}")" \
        "check-changes reports true when target has changes"

    local rel_dir="${work}/release-assets"
    mkdir --parents "${rel_dir}"
    (
        cd "${work}"
        : > "${gh_out}"
        RELEASE_ASSETS_DIR="${rel_dir}" TARGET="app-misc/demo" \
        GITHUB_OUTPUT="${gh_out}" \
            run_under_ci_bash "${WORKFLOW_SCRIPT}" check-changes >/dev/null
    )
    assert_contains "$(cat "${gh_out}")" "has-release-assets=false" \
        "check-changes reports false when release.env is missing"

    printf 'tag=deps/demo-2.0\nasset=demo-2.0-deps.tar.xz\n' \
        > "${rel_dir}/release.env"
    (
        cd "${work}"
        : > "${gh_out}"
        RELEASE_ASSETS_DIR="${rel_dir}" TARGET="app-misc/demo" \
        GITHUB_OUTPUT="${gh_out}" \
            run_under_ci_bash "${WORKFLOW_SCRIPT}" check-changes >/dev/null
    )
    assert_contains "$(cat "${gh_out}")" "has-release-assets=true" \
        "check-changes reports true when regular release.env exists"

    rm --force "${rel_dir}/release.env"
    printf 'tag=deps/demo-2.0\n' > "${work}/external.env"
    ln --symbolic "${work}/external.env" "${rel_dir}/release.env"
    (
        cd "${work}"
        : > "${gh_out}"
        RELEASE_ASSETS_DIR="${rel_dir}" TARGET="app-misc/demo" \
        GITHUB_OUTPUT="${gh_out}" \
            run_under_ci_bash "${WORKFLOW_SCRIPT}" check-changes >/dev/null
    )
    assert_contains "$(cat "${gh_out}")" "has-release-assets=false" \
        "check-changes rejects symlink release.env"

    rm --force "${rel_dir}/release.env"
    printf 'tag=deps/demo-2.0\n' > "${rel_dir}/release.env"
    (
        cd "${work}"
        git checkout -- app-misc/demo/demo-1.0.ebuild
        : > "${gh_out}"
        RELEASE_ASSETS_DIR="${rel_dir}" TARGET="app-misc/demo" \
        GITHUB_OUTPUT="${gh_out}" \
            run_under_ci_bash "${WORKFLOW_SCRIPT}" check-changes >/dev/null
    )
    assert_contains "$(cat "${gh_out}")" "has-changes=false" \
        "check-changes reports no changes after revert"
    assert_contains "$(cat "${gh_out}")" "has-release-assets=false" \
        "check-changes reports false release assets when no git changes"
}

test_restore_artifact_and_symlink_guard() {
    local work="${TMP_DIR}/restore"
    local target="${work}/app-misc/demo"
    local empty_art="${work}/empty-artifact"
    local sym_art="${work}/symlink-artifact"
    local valid_art="${work}/valid-artifact"
    mkdir --parents "${target}" "${empty_art}" "${sym_art}" "${valid_art}"

    printf 'original\n' > "${target}/keep.txt"
    printf 'stale\n' > "${target}/stale.txt"

    local err_out=""
    local rc=0
    err_out="$(
        ARTIFACT_DIR="" TARGET="${target}" \
            run_under_ci_bash "${WORKFLOW_SCRIPT}" restore-artifact 2>&1
    )" || rc="${?}"
    assert_eq "1" "${rc}" \
        "restore-artifact should fail when ARTIFACT_DIR is empty"
    assert_contains "${err_out}" "Error: ARTIFACT_DIR is required." \
        "restore-artifact reports required ARTIFACT_DIR when empty"

    err_out=""
    rc=0
    err_out="$(
        unset ARTIFACT_DIR
        TARGET="${target}" \
            run_under_ci_bash "${WORKFLOW_SCRIPT}" restore-artifact 2>&1
    )" || rc="${?}"
    assert_eq "1" "${rc}" \
        "restore-artifact should fail when ARTIFACT_DIR is unset"
    assert_contains "${err_out}" "Error: ARTIFACT_DIR is required." \
        "restore-artifact reports required ARTIFACT_DIR when unset"

    err_out=""
    rc=0
    err_out="$(
        ARTIFACT_DIR="${work}/missing-artifact" TARGET="${target}" \
            run_under_ci_bash "${WORKFLOW_SCRIPT}" restore-artifact 2>&1
    )" || rc="${?}"
    if (( rc == 0 )); then
        fail "restore-artifact should fail when ARTIFACT_DIR is missing"
    fi
    assert_contains "${err_out}" "Error: Artifact directory missing:" \
        "restore-artifact reports missing artifact dir"

    err_out=""
    rc=0
    err_out="$(
        ARTIFACT_DIR="${empty_art}" TARGET="${target}" \
            run_under_ci_bash "${WORKFLOW_SCRIPT}" restore-artifact 2>&1
    )" || rc="${?}"
    if (( rc == 0 )); then
        fail "restore-artifact should fail on empty ARTIFACT_DIR"
    fi
    assert_contains "${err_out}" \
        "Error: Artifact directory is empty: ${empty_art}" \
        "restore-artifact reports empty artifact dir"

    # Regression test: thousands of symlinks overflow the pipe buffer that
    # previously caused find | grep --quiet . to fail with SIGPIPE under
    # bash -eo pipefail and bypass the symlink guard.
    python3 - "${sym_art}" << 'EOF'
from pathlib import Path
import os
import sys

art = Path(sys.argv[1])
for i in range(5000):
    os.symlink("/etc/passwd", art / f"symlink-{i:05d}")
EOF

    err_out=""
    rc=0
    err_out="$(
        ARTIFACT_DIR="${sym_art}" TARGET="${target}" \
            run_under_ci_bash "${WORKFLOW_SCRIPT}" restore-artifact 2>&1
    )" || rc="${?}"
    if (( rc == 0 )); then
        fail "restore-artifact bypassed symlink guard under pipefail"
    fi
    assert_contains "${err_out}" \
        "Error: Refusing symlink in package artifact: ${sym_art}/symlink-" \
        "restore-artifact refuses artifact with 5000 symlinks"
    assert_eq "original" "$(cat "${target}/keep.txt")" \
        "symlink refusal leaves target untouched"

    printf 'updated\n' > "${valid_art}/demo-2.0.ebuild"
    ARTIFACT_DIR="${valid_art}" TARGET="${target}/" \
        run_under_ci_bash "${WORKFLOW_SCRIPT}" restore-artifact
    assert_eq "updated" "$(cat "${target}/demo-2.0.ebuild")" \
        "restore-artifact copies new artifact files"
    if [[ -e "${target}/stale.txt" ]]; then
        fail "restore-artifact did not remove stale target files"
    fi
}

test_open_pr() {
    local work="${TMP_DIR}/open-pr"
    local pr_log="${work}/github-pr.log"
    mkdir --parents "${work}/.scripts" "${work}/app-misc/demo" \
        "${work}/app-misc/empty-pkg"

    cp "${REPO_ROOT}/.scripts/reusable-package-update.sh" \
        "${REPO_ROOT}/.scripts/ebuild-common.sh" \
        "${REPO_ROOT}/.scripts/lib-net.sh" \
        "${REPO_ROOT}/.scripts/lib-pr-branch.sh" \
        "${REPO_ROOT}/.scripts/select-latest-ebuild.py" \
        "${work}/.scripts/"

    cat > "${work}/.scripts/github-pr.sh" << 'EOF'
#!/usr/bin/env bash
set -euo pipefail
printf '%s\n' "$*" >> "${PR_LOG}"
EOF
    chmod +x "${work}/.scripts/github-pr.sh"

    printf 'EAPI=8\n' > "${work}/app-misc/demo/demo-1.2.3.ebuild"
    printf 'EAPI=8\n' > "${work}/app-misc/demo/demo-1.10.0.ebuild"

    (
        cd "${work}"
        PR_LOG="${pr_log}" COMMIT_MESSAGE="custom: override msg" \
        TARGET="app-misc/demo" \
            run_under_ci_bash ./.scripts/reusable-package-update.sh open-pr
    )
    assert_contains "$(cat "${pr_log}")" \
        "--branch auto-update/demo --message custom: override msg" \
        "open-pr uses explicit COMMIT_MESSAGE"

    : > "${pr_log}"
    (
        cd "${work}"
        PR_LOG="${pr_log}" COMMIT_MESSAGE="" TARGET="app-misc/demo/" \
            run_under_ci_bash ./.scripts/reusable-package-update.sh open-pr
    )
    assert_contains "$(cat "${pr_log}")" \
        "--branch auto-update/demo --message app-misc/demo: update to 1.10.0" \
        "open-pr derives version from latest ebuild"
    assert_contains "$(cat "${pr_log}")" "--target app-misc/demo" \
        "open-pr passes normalized target to github-pr.sh"

    local err_out=""
    local rc=0
    err_out="$(
        cd "${work}"
        PR_LOG="${pr_log}" COMMIT_MESSAGE="" TARGET="app-misc/empty-pkg" \
            run_under_ci_bash ./.scripts/reusable-package-update.sh open-pr \
            2>&1
    )" || rc="${?}"
    if (( rc == 0 )); then
        fail "open-pr should fail when target has no ebuild"
    fi
    assert_contains "${err_out}" \
        "Error: No ebuild found in app-misc/empty-pkg." \
        "open-pr reports missing ebuild"
}

test_cli_usage_and_errors() {
    local help_out
    help_out="$(run_under_ci_bash "${WORKFLOW_SCRIPT}" --help)"
    assert_contains "${help_out}" "Usage: reusable-package-update.sh" \
        "reusable-package-update.sh --help prints usage"
    assert_contains "${help_out}" "Options:" \
        "reusable-package-update.sh --help includes Options section"
    assert_contains "${help_out}" "Environment:" \
        "reusable-package-update.sh --help includes Environment section"
    assert_contains "${help_out}" "Run SCRIPT for TARGET" \
        "reusable-package-update.sh --help documents TARGET for run-update"
    assert_contains "${help_out}" "GITHUB_EVENT_NAME=schedule" \
        "reusable-package-update.sh --help notes schedule PR_BRANCH export"
    assert_contains "${help_out}" "ARTIFACT_DIR" \
        "reusable-package-update.sh --help documents ARTIFACT_DIR"
    assert_contains "${help_out}" "COMMIT_MESSAGE" \
        "reusable-package-update.sh --help documents COMMIT_MESSAGE"
    assert_contains "${help_out}" "GH_TOKEN" \
        "reusable-package-update.sh --help documents GH_TOKEN"
    assert_contains "${help_out}" "GITHUB_OUTPUT" \
        "reusable-package-update.sh --help documents GITHUB_OUTPUT"
    assert_contains "${help_out}" "GITHUB_REPOSITORY" \
        "reusable-package-update.sh --help documents GITHUB_REPOSITORY"
    assert_contains "${help_out}" "required for publish-release" \
        "reusable-package-update.sh --help marks RELEASE_ASSETS_DIR required"
    assert_contains "${help_out}" "run-update, check-changes" \
        "reusable-package-update.sh --help notes optional RELEASE_ASSETS_DIR"

    local err_out=""
    local rc=0
    err_out="$(
        run_under_ci_bash "${WORKFLOW_SCRIPT}" unknown-cmd 2>&1
    )" || rc="${?}"
    if (( rc == 0 )); then
        fail "reusable-package-update.sh should reject unknown subcommand"
    fi
    assert_contains "${err_out}" "Error: Unknown subcommand: unknown-cmd" \
        "reusable-package-update.sh prints unknown subcommand error"
}

test_install_validation_tools() {
    local work="${TMP_DIR}/install-tools"
    local bin_present="${work}/bin-present"
    local bin_missing="${work}/bin-missing"
    local sudo_log="${work}/sudo.log"
    mkdir --parents "${bin_present}" "${bin_missing}"

    cat > "${bin_present}/shellcheck" << 'EOF'
#!/bin/bash
exit 0
EOF
    cat > "${bin_present}/python3" << 'EOF'
#!/bin/bash
exit 0
EOF
    cat > "${bin_present}/sudo" << 'EOF'
#!/bin/bash
printf '%s\n' "$*" >> "${SUDO_LOG}"
EOF
    chmod +x "${bin_present}/shellcheck" "${bin_present}/python3" \
        "${bin_present}/sudo"

    SUDO_LOG="${sudo_log}" PATH="${bin_present}" \
        run_under_ci_bash "${INSTALL_SCRIPT}"
    if [[ -f "${sudo_log}" ]]; then
        fail "install-validation-tools.sh ran sudo when tools were present"
    fi

    cat > "${bin_missing}/python3" << 'EOF'
#!/bin/bash
exit 1
EOF
    cat > "${bin_missing}/sudo" << 'EOF'
#!/bin/bash
printf '%s\n' "$*" >> "${SUDO_LOG}"
EOF
    chmod +x "${bin_missing}/python3" "${bin_missing}/sudo"

    local flag
    local help_out=""
    for flag in --help -h; do
        help_out="$(
            SUDO_LOG="${sudo_log}" PATH="${bin_missing}" \
                run_under_ci_bash "${INSTALL_SCRIPT}" "${flag}"
        )"
        assert_contains "${help_out}" "Usage: install-validation-tools.sh" \
            "install-validation-tools.sh ${flag} prints usage"
        assert_contains "${help_out}" "Options:" \
            "install-validation-tools.sh ${flag} prints Options section"
        if [[ -f "${sudo_log}" ]]; then
            fail "install-validation-tools.sh ${flag} ran sudo"
        fi
    done

    local err_out=""
    local rc=0
    err_out="$(
        SUDO_LOG="${sudo_log}" PATH="${bin_missing}" \
            run_under_ci_bash "${INSTALL_SCRIPT}" --unknown 2>&1
    )" || rc="${?}"
    assert_eq "1" "${rc}" "install-validation-tools.sh rejects unknown arg"
    assert_contains "${err_out}" "Error: Unknown argument: --unknown" \
        "install-validation-tools.sh reports unknown arg"
    assert_contains "${err_out}" "Usage: install-validation-tools.sh" \
        "install-validation-tools.sh prints usage on unknown arg"
    if [[ -f "${sudo_log}" ]]; then
        fail "install-validation-tools.sh --unknown ran sudo"
    fi

    err_out=""
    rc=0
    err_out="$(
        SUDO_LOG="${sudo_log}" PATH="${bin_missing}" \
            run_under_ci_bash "${INSTALL_SCRIPT}" --help --extra 2>&1
    )" || rc="${?}"
    assert_eq "1" "${rc}" "install-validation-tools.sh rejects extra args"
    assert_contains "${err_out}" "Error: Unexpected argument: --extra" \
        "install-validation-tools.sh reports unexpected extra arg"
    assert_contains "${err_out}" "Usage: install-validation-tools.sh" \
        "install-validation-tools.sh prints usage on extra arg"
    if [[ -f "${sudo_log}" ]]; then
        fail "install-validation-tools.sh --help --extra ran sudo"
    fi

    SUDO_LOG="${sudo_log}" PATH="${bin_missing}" \
        run_under_ci_bash "${INSTALL_SCRIPT}"
    local log_text
    log_text="$(cat "${sudo_log}")"
    assert_contains "${log_text}" "apt-get --option=Acquire::Retries=5" \
        "install-validation-tools.sh passes retry option to apt-get"
    assert_contains "${log_text}" "--option=DPkg::Lock::Timeout=60" \
        "install-validation-tools.sh passes lock timeout to apt-get"
    assert_contains "${log_text}" \
        "DEBIAN_FRONTEND=noninteractive apt-get install" \
        "install-validation-tools.sh runs noninteractive apt-get install"
    assert_contains "${log_text}" "python3-yaml shellcheck" \
        "install-validation-tools.sh installs python3-yaml and shellcheck"
}

_make_mock_gh() {
    local bin_dir="${1}"
    mkdir --parents "${bin_dir}"
    cat > "${bin_dir}/gh" << 'EOF'
#!/usr/bin/env bash
set -euo pipefail
printf '%s\n' "$*" >> "${GH_LOG}"

count=0
if [[ -f "${GH_COUNT_FILE}" ]]; then
    count="$(cat "${GH_COUNT_FILE}")"
fi
count=$(( count + 1 ))
printf '%d\n' "${count}" > "${GH_COUNT_FILE}"

if [[ "${1:-}" == "api" ]]; then
    if [[ "${2:-}" == "--method" && "${3:-}" == "DELETE" ]]; then
        exit 0
    fi
    if [[ -n "${GH_API_JSON_AFTER_CREATE:-}" ]] &&
        [[ -f "${GH_COUNT_FILE}.created" ]]; then
        printf '%s\n' "${GH_API_JSON_AFTER_CREATE}"
        exit 0
    fi
    if [[ -n "${GH_API_JSON_AFTER_UPLOAD:-}" ]] &&
        [[ -f "${GH_COUNT_FILE}.uploaded" ]]; then
        printf '%s\n' "${GH_API_JSON_AFTER_UPLOAD}"
        exit 0
    fi
    api_mode="${GH_API_MODE:-ok}"
    if [[ -n "${GH_API_MODE_AFTER_CREATE:-}" ]] &&
        [[ -f "${GH_COUNT_FILE}.created" ]]; then
        api_mode="${GH_API_MODE_AFTER_CREATE}"
    elif [[ -n "${GH_API_MODE_AFTER_UPLOAD:-}" ]] &&
        [[ -f "${GH_COUNT_FILE}.uploaded" ]]; then
        api_mode="${GH_API_MODE_AFTER_UPLOAD}"
    fi
    case "${api_mode}" in
        404)
            echo "gh: Not Found (HTTP 404)" >&2
            exit 1
            ;;
        500)
            echo "gh: Internal Server Error (HTTP 500)" >&2
            exit 1
            ;;
        exit75)
            echo "gh: transient transport error" >&2
            exit 75
            ;;
        flaky_ok)
            if (( count == 1 )); then
                echo "gh: Bad Gateway (HTTP 502)" >&2
                exit 1
            fi
            printf '%s\n' "${GH_API_JSON}"
            exit 0
            ;;
        ok)
            printf '%s\n' "${GH_API_JSON}"
            exit 0
            ;;
    esac
fi

if [[ "${1:-}" == "release" && "${2:-}" == "create" ]]; then
    if [[ "${GH_CREATE_FAIL_ALWAYS:-0}" == "1" ]] || (
        [[ "${GH_CREATE_FAIL_ONCE:-0}" == "1" ]] &&
        [[ ! -f "${GH_COUNT_FILE}.created" ]]
    ); then
        : > "${GH_COUNT_FILE}.created"
        echo "gh: release create timeout" >&2
        exit 1
    fi
fi

if [[ "${1:-}" == "release" && "${2:-}" == "upload" ]]; then
    if [[ "${GH_UPLOAD_FAIL_ONCE:-0}" == "1" ]] &&
        [[ ! -f "${GH_COUNT_FILE}.uploaded" ]]; then
        : > "${GH_COUNT_FILE}.uploaded"
        echo "gh: upload timeout" >&2
        exit 1
    fi
fi
exit 0
EOF
    chmod +x "${bin_dir}/gh"
}

_assert_publish_err() {
    local expected="${1}"
    local label="${2}"
    shift 2
    local err_out=""
    local rc=0

    err_out="$(
        env "$@" "${BASH}" --noprofile --norc -eo pipefail \
            "${WORKFLOW_SCRIPT}" publish-release 2>&1
    )" || rc="${?}"
    if (( rc == 0 )); then
        fail "${label} (expected non-zero exit)"
    fi
    assert_contains "${err_out}" "${expected}" "${label}"
}

_test_publish_release_validation() {
    local work="${TMP_DIR}/pub-val"
    local rel="${work}/rel"
    mkdir --parents "${rel}"

    _assert_publish_err "Error: TARGET is required." \
        "publish-release requires TARGET" \
        TARGET="" RELEASE_ASSETS_DIR="${rel}"
    _assert_publish_err "Error: RELEASE_ASSETS_DIR is required." \
        "publish-release requires RELEASE_ASSETS_DIR" \
        TARGET="app-misc/demo" RELEASE_ASSETS_DIR=""
    _assert_publish_err "Error: Release assets directory missing:" \
        "publish-release rejects missing dir" \
        TARGET="app-misc/demo" RELEASE_ASSETS_DIR="${work}/nope"
    _assert_publish_err "Error: Missing release metadata file:" \
        "publish-release rejects missing release.env" \
        TARGET="app-misc/demo" RELEASE_ASSETS_DIR="${rel}"

    ln --symbolic "/etc/hosts" "${rel}/bad-link"
    _assert_publish_err "Error: Refusing symlink in release assets:" \
        "publish-release rejects symlink in release dir" \
        TARGET="app-misc/demo" RELEASE_ASSETS_DIR="${rel}"
    rm --force "${rel}/bad-link"

    printf 'malformed\n' > "${rel}/release.env"
    _assert_publish_err "Error: Invalid release.env line: malformed" \
        "publish-release rejects line without =" \
        TARGET="app-misc/demo" RELEASE_ASSETS_DIR="${rel}"

    printf 'tag=deps/demo-1.0\ntag=deps/demo-1.1\n' > "${rel}/release.env"
    _assert_publish_err "Error: Duplicate tag in release.env." \
        "publish-release rejects duplicate tag" \
        TARGET="app-misc/demo" RELEASE_ASSETS_DIR="${rel}"

    printf 'foo=bar\n' > "${rel}/release.env"
    _assert_publish_err "Error: Unknown key in release.env: foo" \
        "publish-release rejects unknown key" \
        TARGET="app-misc/demo" RELEASE_ASSETS_DIR="${rel}"

    printf 'tag=\nasset=demo-1.0-deps.tar.xz\n' > "${rel}/release.env"
    _assert_publish_err "(expected deps/<name>-<version>)." \
        "publish-release reports missing tag with format hint" \
        TARGET="app-misc/demo" RELEASE_ASSETS_DIR="${rel}"

    printf 'tag=bad-tag\nasset=demo-1.0-deps.tar.xz\n' > "${rel}/release.env"
    _assert_publish_err \
        "Invalid release tag: bad-tag (expected deps/<name>-<version>)." \
        "publish-release reports invalid tag with format hint" \
        TARGET="app-misc/demo" RELEASE_ASSETS_DIR="${rel}"

    printf 'tag=deps/other-1.0\nasset=other-1.0-deps.tar.xz\n' \
        > "${rel}/release.env"
    _assert_publish_err \
        "does not match target app-misc/demo (expected deps/demo-<version>)." \
        "publish-release binds tag to TARGET package" \
        TARGET="app-misc/demo" RELEASE_ASSETS_DIR="${rel}"

    printf 'tag=deps/demo-1.0\nasset=\n' > "${rel}/release.env"
    _assert_publish_err "(expected <name>-deps.tar.xz)." \
        "publish-release reports missing asset with format hint" \
        TARGET="app-misc/demo" RELEASE_ASSETS_DIR="${rel}"

    printf 'tag=deps/demo-1.0\nasset=demo-2.0-deps.tar.xz\n' \
        > "${rel}/release.env"
    _assert_publish_err \
        "does not match tag deps/demo-1.0 (expected demo-1.0-deps.tar.xz)." \
        "publish-release binds asset to tag" \
        TARGET="app-misc/demo" RELEASE_ASSETS_DIR="${rel}"

    printf 'tag=deps/demo-1.0\nasset=demo-1.0-deps.tar.xz\n' \
        > "${rel}/release.env"
    _assert_publish_err "Error: Release asset file missing:" \
        "publish-release rejects missing tarball" \
        TARGET="app-misc/demo" RELEASE_ASSETS_DIR="${rel}"
}

_test_publish_release_api() {
    local work="${TMP_DIR}/pub-api"
    local bin_dir="${work}/bin"
    local rel="${work}/rel"
    local gh_log="${work}/gh.log"
    local gh_cnt="${work}/gh.count"
    mkdir --parents "${rel}"
    _make_mock_gh "${bin_dir}"

    local asset="demo-1.0-deps.tar.xz"
    printf 'payload\n' > "${rel}/${asset}"
    printf 'tag=deps/demo-1.0\nasset=%s\n' "${asset}" > "${rel}/release.env"
    local sha
    sha="$(sha256sum "${rel}/${asset}" | awk '{print $1}')"

    # 404 stops retries immediately, creates release, then uploads asset.
    : > "${gh_log}"
    rm --force "${gh_cnt}"
    PATH="${bin_dir}:${PATH}" GH_LOG="${gh_log}" GH_COUNT_FILE="${gh_cnt}" \
    GH_API_MODE="404" GITHUB_REPOSITORY="org/repo" \
    NET_GH_RETRIES=3 NET_RETRY_DELAY=0 NET_GH_TIMEOUT=0 \
    TARGET="app-misc/demo/" RELEASE_ASSETS_DIR="${rel}" \
        run_under_ci_bash "${WORKFLOW_SCRIPT}" publish-release >/dev/null
    assert_contains "$(cat "${gh_log}")" \
        "api repos/org/repo/releases/tags/deps/demo-1.0" \
        "publish-release queries REST endpoint with GITHUB_REPOSITORY"
    assert_contains "$(cat "${gh_log}")" \
        "release create deps/demo-1.0 --notes" \
        "publish-release creates release on HTTP 404"
    assert_not_contains "$(grep 'release create' "${gh_log}")" \
        "${rel}/${asset}" \
        "publish-release creates release without attaching asset"
    assert_contains "$(cat "${gh_log}")" \
        "release upload deps/demo-1.0 ${rel}/${asset}" \
        "publish-release uploads asset after creating release"
    assert_eq "3" "$(cat "${gh_cnt}")" \
        "publish-release separates create and upload after HTTP 404"

    # Failed create recovers if release already exists on re-query.
    : > "${gh_log}"
    rm --force "${gh_cnt}" "${gh_cnt}.created"
    PATH="${bin_dir}:${PATH}" GH_LOG="${gh_log}" GH_COUNT_FILE="${gh_cnt}" \
    GH_API_MODE="404" GH_CREATE_FAIL_ONCE=1 \
    GH_API_JSON_AFTER_CREATE='{"assets":[]}' \
    GITHUB_REPOSITORY="org/repo" \
    NET_GH_RETRIES=3 NET_RETRY_DELAY=0 NET_GH_TIMEOUT=0 \
    TARGET="app-misc/demo" RELEASE_ASSETS_DIR="${rel}" \
        run_under_ci_bash "${WORKFLOW_SCRIPT}" publish-release >/dev/null 2>&1
    assert_eq "1" "$(grep --count 'release create' "${gh_log}")" \
        "publish-release does not retry create once release exists"
    assert_contains "$(cat "${gh_log}")" \
        "release upload deps/demo-1.0 ${rel}/${asset}" \
        "publish-release uploads asset after create recovery"
    assert_eq "4" "$(cat "${gh_cnt}")" \
        "publish-release recovers from failed create via re-query"

    # Fallback {owner}/{repo} when GITHUB_REPOSITORY is unset.
    : > "${gh_log}"
    rm --force "${gh_cnt}"
    (
        unset GITHUB_REPOSITORY
        PATH="${bin_dir}:${PATH}" GH_LOG="${gh_log}" \
        GH_COUNT_FILE="${gh_cnt}" GH_API_MODE="404" \
        NET_GH_RETRIES=1 NET_RETRY_DELAY=0 NET_GH_TIMEOUT=0 \
        TARGET="app-misc/demo" RELEASE_ASSETS_DIR="${rel}" \
            run_under_ci_bash "${WORKFLOW_SCRIPT}" publish-release >/dev/null
    )
    assert_contains "$(cat "${gh_log}")" \
        "api repos/{owner}/{repo}/releases/tags/deps/demo-1.0" \
        "publish-release falls back to {owner}/{repo}"

    # Persistent 500 fails closed without creating a release.
    : > "${gh_log}"
    rm --force "${gh_cnt}"
    _assert_publish_err "Internal Server Error (HTTP 500)" \
        "publish-release surfaces stderr on persistent 500" \
        PATH="${bin_dir}:${PATH}" GH_LOG="${gh_log}" \
        GH_COUNT_FILE="${gh_cnt}" GH_API_MODE="500" \
        NET_GH_RETRIES=2 NET_RETRY_DELAY=0 NET_GH_TIMEOUT=0 \
        TARGET="app-misc/demo" RELEASE_ASSETS_DIR="${rel}"
    assert_not_contains "$(cat "${gh_log}")" "release create" \
        "publish-release does not create release on 500"
    assert_eq "2" "$(cat "${gh_cnt}")" \
        "publish-release retries 500 lookup up to NET_GH_RETRIES"

    # Genuine gh exit 75 without 404 is remapped and retried, not created.
    : > "${gh_log}"
    rm --force "${gh_cnt}"
    _assert_publish_err "Error: Failed to query release deps/demo-1.0" \
        "publish-release remaps non-404 exit 75" \
        PATH="${bin_dir}:${PATH}" GH_LOG="${gh_log}" \
        GH_COUNT_FILE="${gh_cnt}" GH_API_MODE="exit75" \
        NET_GH_RETRIES=2 NET_RETRY_DELAY=0 NET_GH_TIMEOUT=0 \
        TARGET="app-misc/demo" RELEASE_ASSETS_DIR="${rel}"
    assert_not_contains "$(cat "${gh_log}")" "release create" \
        "non-404 exit 75 does not trigger release create"
    assert_eq "2" "$(cat "${gh_cnt}")" \
        "non-404 exit 75 is retried"

    # Transient 502 recovers on retry and skips upload when digest matches.
    : > "${gh_log}"
    rm --force "${gh_cnt}"
    local ok_json
    ok_json="$(printf '{"assets":[{"name":"%s","digest":"sha256:%s"}]}' \
        "${asset}" "${sha}")"
    local out=""
    out="$(
        PATH="${bin_dir}:${PATH}" GH_LOG="${gh_log}" \
        GH_COUNT_FILE="${gh_cnt}" GH_API_MODE="flaky_ok" \
        GH_API_JSON="${ok_json}" NET_GH_RETRIES=2 NET_RETRY_DELAY=0 \
        NET_GH_TIMEOUT=0 TARGET="app-misc/demo" RELEASE_ASSETS_DIR="${rel}" \
            run_under_ci_bash "${WORKFLOW_SCRIPT}" publish-release 2>&1
    )"
    assert_contains "${out}" "skipping upload." \
        "publish-release skips upload when remote digest matches"
    assert_eq "2" "$(cat "${gh_cnt}")" \
        "publish-release retried transient 502 before succeeding"

    # Persistent 500 during create recovery uses linear single-attempt lookups.
    : > "${gh_log}"
    rm --force "${gh_cnt}" "${gh_cnt}.created" "${gh_cnt}.uploaded"
    _assert_publish_err "Internal Server Error (HTTP 500)" \
        "publish-release surfaces 500 during create recovery" \
        PATH="${bin_dir}:${PATH}" GH_LOG="${gh_log}" \
        GH_COUNT_FILE="${gh_cnt}" GH_API_MODE="404" \
        GH_CREATE_FAIL_ALWAYS=1 GH_API_MODE_AFTER_CREATE="500" \
        GITHUB_REPOSITORY="org/repo" \
        NET_GH_RETRIES=4 NET_RETRY_DELAY=0 NET_GH_TIMEOUT=0 \
        TARGET="app-misc/demo" RELEASE_ASSETS_DIR="${rel}"
    assert_eq "4" "$(grep --count 'release create' "${gh_log}")" \
        "publish-release retries create NET_GH_RETRIES times on failure"
    assert_eq "9" "$(cat "${gh_cnt}")" \
        "publish-release avoids nested retries during create recovery"

    # Persistent 500 during upload refetch uses linear single-attempt lookups.
    : > "${gh_log}"
    rm --force "${gh_cnt}" "${gh_cnt}.created" "${gh_cnt}.uploaded"
    _assert_publish_err "Internal Server Error (HTTP 500)" \
        "publish-release surfaces 500 during upload refetch" \
        PATH="${bin_dir}:${PATH}" GH_LOG="${gh_log}" \
        GH_COUNT_FILE="${gh_cnt}" GH_API_MODE="ok" \
        GH_API_JSON='{"assets":[]}' GH_UPLOAD_FAIL_ONCE=1 \
        GH_API_MODE_AFTER_UPLOAD="500" \
        GITHUB_REPOSITORY="org/repo" \
        NET_GH_RETRIES=4 NET_RETRY_DELAY=0 NET_GH_TIMEOUT=0 \
        TARGET="app-misc/demo" RELEASE_ASSETS_DIR="${rel}"
    assert_eq "1" "$(grep --count 'release upload' "${gh_log}")" \
        "publish-release stops uploading when refetch fails with 500"
    assert_eq "5" "$(cat "${gh_cnt}")" \
        "publish-release avoids nested retries during upload refetch"
}

_test_publish_release_digests() {
    local work="${TMP_DIR}/pub-digests"
    local bin_dir="${work}/bin"
    local rel="${work}/rel"
    local gh_log="${work}/gh.log"
    local gh_cnt="${work}/gh.count"
    mkdir --parents "${rel}"
    _make_mock_gh "${bin_dir}"

    local asset="demo-1.0-deps.tar.xz"
    printf 'payload\n' > "${rel}/${asset}"
    printf 'tag=deps/demo-1.0\nasset=%s\n' "${asset}" > "${rel}/release.env"
    local sha
    sha="$(sha256sum "${rel}/${asset}" | awk '{print $1}')"
    local other
    other="0000000000000000000000000000000000000000000000000000000000000000"

    # Digest mismatch reports both local and remote sha256 digests.
    local bad_json
    bad_json="$(printf '{"assets":[{"name":"%s","digest":"sha256:%s"}]}' \
        "${asset}" "${other}")"
    _assert_publish_err "local: ${sha}, remote: ${other}" \
        "publish-release reports local and remote digests on mismatch" \
        PATH="${bin_dir}:${PATH}" GH_LOG="${gh_log}" \
        GH_COUNT_FILE="${gh_cnt}" GH_API_MODE="ok" \
        GH_API_JSON="${bad_json}" NET_GH_RETRIES=1 NET_RETRY_DELAY=0 \
        NET_GH_TIMEOUT=0 TARGET="app-misc/demo" RELEASE_ASSETS_DIR="${rel}"

    # Existing asset missing sha256 digest fails closed.
    local no_digest_json="{\"assets\":[{\"name\":\"${asset}\"}]}"
    _assert_publish_err "is missing a sha256 digest." \
        "publish-release fails closed when remote digest is absent" \
        PATH="${bin_dir}:${PATH}" GH_LOG="${gh_log}" \
        GH_COUNT_FILE="${gh_cnt}" GH_API_MODE="ok" \
        GH_API_JSON="${no_digest_json}" NET_GH_RETRIES=1 NET_RETRY_DELAY=0 \
        NET_GH_TIMEOUT=0 TARGET="app-misc/demo" RELEASE_ASSETS_DIR="${rel}"

    # Malformed REST JSON fails closed before upload.
    _assert_publish_err \
        "Error: Invalid release API response for deps/demo-1.0." \
        "publish-release rejects malformed REST JSON" \
        PATH="${bin_dir}:${PATH}" GH_LOG="${gh_log}" \
        GH_COUNT_FILE="${gh_cnt}" GH_API_MODE="ok" \
        GH_API_JSON="not-json" NET_GH_RETRIES=1 NET_RETRY_DELAY=0 \
        NET_GH_TIMEOUT=0 TARGET="app-misc/demo" RELEASE_ASSETS_DIR="${rel}"

    # Missing asset uploads to existing release and retries transient failure.
    : > "${gh_log}"
    rm --force "${gh_cnt}" "${gh_cnt}.uploaded"
    PATH="${bin_dir}:${PATH}" GH_LOG="${gh_log}" GH_COUNT_FILE="${gh_cnt}" \
    GH_API_MODE="ok" GH_API_JSON='{"assets":[]}' GH_UPLOAD_FAIL_ONCE=1 \
    NET_GH_RETRIES=2 NET_RETRY_DELAY=0 NET_GH_TIMEOUT=0 \
    TARGET="app-misc/demo" RELEASE_ASSETS_DIR="${rel}" \
        run_under_ci_bash "${WORKFLOW_SCRIPT}" publish-release >/dev/null 2>&1
    assert_contains "$(cat "${gh_log}")" \
        "release upload deps/demo-1.0 ${rel}/${asset}" \
        "publish-release uploads missing asset to existing release"
    assert_eq "4" "$(cat "${gh_cnt}")" \
        "publish-release re-fetches release state before retrying upload"

    # Initial starter asset with null digest is deleted and re-uploaded.
    : > "${gh_log}"
    rm --force "${gh_cnt}"
    local starter_json
    starter_json="$(printf \
        '{"assets":[{"id":42,"name":"%s","state":"starter","digest":null}]}' \
        "${asset}")"
    PATH="${bin_dir}:${PATH}" GH_LOG="${gh_log}" GH_COUNT_FILE="${gh_cnt}" \
    GH_API_MODE="ok" GH_API_JSON="${starter_json}" \
    GITHUB_REPOSITORY="org/repo" \
    NET_GH_RETRIES=2 NET_RETRY_DELAY=0 NET_GH_TIMEOUT=0 \
    TARGET="app-misc/demo" RELEASE_ASSETS_DIR="${rel}" \
        run_under_ci_bash "${WORKFLOW_SCRIPT}" publish-release >/dev/null 2>&1
    assert_contains "$(cat "${gh_log}")" \
        "api --method DELETE repos/org/repo/releases/assets/42" \
        "publish-release deletes initial starter asset before upload"
    assert_contains "$(cat "${gh_log}")" \
        "release upload deps/demo-1.0 ${rel}/${asset}" \
        "publish-release uploads after deleting starter asset"
    assert_not_contains "$(cat "${gh_log}")" "--clobber" \
        "publish-release never uses --clobber on upload"
    assert_eq "3" "$(cat "${gh_cnt}")" \
        "publish-release queries, deletes starter, and uploads"

    # Interrupted upload leaving starter asset is cleaned up on retry.
    : > "${gh_log}"
    rm --force "${gh_cnt}" "${gh_cnt}.uploaded"
    local retry_starter_json
    retry_starter_json="$(printf \
        '{"assets":[{"id":99,"name":"%s","state":"starter","digest":null}]}' \
        "${asset}")"
    PATH="${bin_dir}:${PATH}" GH_LOG="${gh_log}" GH_COUNT_FILE="${gh_cnt}" \
    GH_API_MODE="ok" GH_API_JSON='{"assets":[]}' GH_UPLOAD_FAIL_ONCE=1 \
    GH_API_JSON_AFTER_UPLOAD="${retry_starter_json}" \
    GITHUB_REPOSITORY="org/repo" \
    NET_GH_RETRIES=2 NET_RETRY_DELAY=0 NET_GH_TIMEOUT=0 \
    TARGET="app-misc/demo" RELEASE_ASSETS_DIR="${rel}" \
        run_under_ci_bash "${WORKFLOW_SCRIPT}" publish-release >/dev/null 2>&1
    assert_contains "$(cat "${gh_log}")" \
        "api --method DELETE repos/org/repo/releases/assets/99" \
        "publish-release deletes starter asset left by failed upload"
    assert_not_contains "$(cat "${gh_log}")" "--clobber" \
        "publish-release omits --clobber on starter retry"
    assert_eq "5" "$(cat "${gh_cnt}")" \
        "publish-release re-fetches, deletes starter, and re-uploads"

    # Interrupted upload that succeeded server-side skips re-upload on retry.
    : > "${gh_log}"
    rm --force "${gh_cnt}" "${gh_cnt}.uploaded"
    local uploaded_ok_json
    uploaded_ok_json="$(printf \
        '{"assets":[{"name":"%s","state":"uploaded","digest":"sha256:%s"}]}' \
        "${asset}" "${sha}")"
    local retry_out=""
    retry_out="$(
        PATH="${bin_dir}:${PATH}" GH_LOG="${gh_log}" \
        GH_COUNT_FILE="${gh_cnt}" GH_API_MODE="ok" \
        GH_API_JSON='{"assets":[]}' GH_UPLOAD_FAIL_ONCE=1 \
        GH_API_JSON_AFTER_UPLOAD="${uploaded_ok_json}" \
        NET_GH_RETRIES=2 NET_RETRY_DELAY=0 NET_GH_TIMEOUT=0 \
        TARGET="app-misc/demo" RELEASE_ASSETS_DIR="${rel}" \
            run_under_ci_bash "${WORKFLOW_SCRIPT}" publish-release 2>&1
    )"
    assert_contains "${retry_out}" "skipping upload." \
        "publish-release skips retry upload if server already has asset"
    assert_eq "3" "$(cat "${gh_cnt}")" \
        "publish-release stops after re-fetch sees matching digest"

    # Uploaded asset with missing digest fails closed without retry or delete.
    : > "${gh_log}"
    rm --force "${gh_cnt}"
    local uploaded_null_json
    uploaded_null_json="$(printf \
        '{"assets":[{"id":7,"name":"%s","state":"uploaded","digest":null}]}' \
        "${asset}")"
    _assert_publish_err "is missing a sha256 digest." \
        "publish-release fails closed on uploaded asset with null digest" \
        PATH="${bin_dir}:${PATH}" GH_LOG="${gh_log}" \
        GH_COUNT_FILE="${gh_cnt}" GH_API_MODE="ok" \
        GH_API_JSON="${uploaded_null_json}" NET_GH_RETRIES=3 \
        NET_RETRY_DELAY=0 NET_GH_TIMEOUT=0 \
        TARGET="app-misc/demo" RELEASE_ASSETS_DIR="${rel}"
    assert_not_contains "$(cat "${gh_log}")" "DELETE" \
        "publish-release does not delete uploaded asset with null digest"
    assert_eq "1" "$(cat "${gh_cnt}")" \
        "publish-release does not retry missing-digest error"

    # Uploaded asset with mismatched digest fails closed without retry.
    : > "${gh_log}"
    rm --force "${gh_cnt}"
    local uploaded_bad_json
    uploaded_bad_json="$(printf \
        '{"assets":[{"id":8,"name":"%s","state":"uploaded","digest":"%s"}]}' \
        "${asset}" "sha256:${other}")"
    _assert_publish_err "local: ${sha}, remote: ${other}" \
        "publish-release fails closed on uploaded asset digest mismatch" \
        PATH="${bin_dir}:${PATH}" GH_LOG="${gh_log}" \
        GH_COUNT_FILE="${gh_cnt}" GH_API_MODE="ok" \
        GH_API_JSON="${uploaded_bad_json}" NET_GH_RETRIES=3 \
        NET_RETRY_DELAY=0 NET_GH_TIMEOUT=0 \
        TARGET="app-misc/demo" RELEASE_ASSETS_DIR="${rel}"
    assert_not_contains "$(cat "${gh_log}")" "DELETE" \
        "publish-release does not delete mismatched uploaded asset"
    assert_eq "1" "$(cat "${gh_cnt}")" \
        "publish-release does not retry digest mismatch error"

    # Starter asset with boolean or non-positive ID fails closed.
    local bad_id bad_id_json
    for bad_id in true 0; do
        bad_id_json="$(printf \
            '{"assets":[{"id":%s,"name":"%s","state":"starter"}]}' \
            "${bad_id}" "${asset}")"
        : > "${gh_log}"
        rm --force "${gh_cnt}"
        _assert_publish_err \
            "Error: Invalid release API response for deps/demo-1.0." \
            "publish-release rejects invalid starter asset id" \
            PATH="${bin_dir}:${PATH}" GH_LOG="${gh_log}" \
            GH_COUNT_FILE="${gh_cnt}" GH_API_MODE="ok" \
            GH_API_JSON="${bad_id_json}" NET_GH_RETRIES=2 \
            NET_RETRY_DELAY=0 NET_GH_TIMEOUT=0 \
            TARGET="app-misc/demo" RELEASE_ASSETS_DIR="${rel}"
        assert_not_contains "$(cat "${gh_log}")" "DELETE" \
            "publish-release does not delete starter with invalid id"
        assert_eq "1" "$(cat "${gh_cnt}")" \
            "publish-release does not retry invalid starter id"
    done
}

test_publish_release() {
    _test_publish_release_validation
    _test_publish_release_api
    _test_publish_release_digests
}

test_workflow_scripts_source_guard() {
    local script=""
    local name=""
    local sub_tmp=""
    local caller_dir=""
    local guard_out=""
    local expected=""

    for script in "${WORKFLOW_SCRIPT}" "${INSTALL_SCRIPT}"; do
        name="$(basename "${script}")"
        sub_tmp="${TMP_DIR}/src-tmp-${name}"
        caller_dir="${TMP_DIR}/src-cwd-${name}"
        mkdir --parents "${sub_tmp}" "${caller_dir}"

        guard_out="$(
            TMPDIR="${sub_tmp}" bash --noprofile --norc -c '
                cd "${2}" || exit 1
                before_flags="$-"
                SCRIPT_DIR="/caller/scripts"
                REPO_ROOT="/caller/repo"
                source "${1}"
                same="$([[ "$-" == "${before_flags}" ]] && echo yes || echo no)"
                printf "same=%s|pf=%s|ng=%s|trap=%s|sd=%s|rr=%s|pwd=%s\n" \
                    "${same}" \
                    "$(shopt -qo pipefail && echo on || echo off)" \
                    "$(shopt -q nullglob && echo on || echo off)" \
                    "$(trap -p EXIT)" \
                    "${SCRIPT_DIR}" \
                    "${REPO_ROOT}" \
                    "${PWD}"
            ' _ "${script}" "${caller_dir}"
        )"
        expected="same=yes|pf=off|ng=off|trap="
        expected+="|sd=/caller/scripts|rr=/caller/repo|pwd=${caller_dir}"
        assert_eq "${expected}" "${guard_out}" \
            "sourcing ${name} leaves options, trap, vars, and cwd intact"
        assert_eq "" "$(find "${sub_tmp}" -mindepth 1)" \
            "sourcing ${name} creates no temporary files"
    done

    local install_rc_out=""
    install_rc_out="$(
        bash --noprofile --norc -c '
            source "${1}"
            rc_help=0
            main --help >/dev/null || rc_help="${?}"
            rc_bad=0
            main --unknown >/dev/null 2>&1 || rc_bad="${?}"
            printf "help=%d|bad=%d|alive=yes\n" "${rc_help}" "${rc_bad}"
        ' _ "${INSTALL_SCRIPT}"
    )"
    assert_eq "help=0|bad=1|alive=yes" "${install_rc_out}" \
        "install-validation-tools.sh main returns without killing caller"
}

test_reusable_package_update_helpers_direct() {
    local work="${TMP_DIR}/workflow-helpers-direct"
    local valid_env="${work}/valid.env"
    local bad_line_env="${work}/bad-line.env"
    local dup_tag_env="${work}/dup-tag.env"
    local unknown_key_env="${work}/unknown-key.env"
    local rel_dir="${work}/release"
    local out=""

    mkdir --parents "${rel_dir}"

    printf 'tag=deps/demo-1.2.3\nasset=demo-1.2.3-deps.tar.xz\n' \
        > "${valid_env}"
    printf 'not-a-kv-line\n' > "${bad_line_env}"
    printf 'tag=deps/demo-1.0\ntag=deps/demo-2.0\n' > "${dup_tag_env}"
    printf 'foo=bar\n' > "${unknown_key_env}"

    # 1. Direct _parse_release_env tests (valid and error return without exit)
    out="$(
        bash --noprofile --norc -c '
            source "${1}"
            _parse_release_env "${2}"
            printf "ok=%s|%s\n" "${_RELEASE_TAG}" "${_RELEASE_ASSET}"
            rc1=0; _parse_release_env "${3}" 2>/dev/null || rc1="${?}"
            rc2=0; _parse_release_env "${4}" 2>/dev/null || rc2="${?}"
            rc3=0; _parse_release_env "${5}" 2>/dev/null || rc3="${?}"
            printf "rc=%d,%d,%d|alive=yes\n" "${rc1}" "${rc2}" "${rc3}"
        ' _ "${WORKFLOW_SCRIPT}" "${valid_env}" "${bad_line_env}" \
            "${dup_tag_env}" "${unknown_key_env}"
    )"
    assert_contains "${out}" "ok=deps/demo-1.2.3|demo-1.2.3-deps.tar.xz" \
        "_parse_release_env parses valid release.env directly"
    assert_contains "${out}" "rc=1,1,1|alive=yes" \
        "_parse_release_env returns 1 on errors without killing caller"

    # 2. Direct _validate_release_meta tests
    out="$(
        bash --noprofile --norc -c '
            source "${1}"
            rc_ok=0
            _validate_release_meta "app-misc/demo" \
                "deps/demo-1.2.3" "demo-1.2.3-deps.tar.xz" || rc_ok="${?}"
            rc_bad_tag=0
            _validate_release_meta "app-misc/demo" \
                "deps/other-1.2.3" "other-1.2.3-deps.tar.xz" \
                2>/dev/null || rc_bad_tag="${?}"
            rc_bad_asset=0
            _validate_release_meta "app-misc/demo" \
                "deps/demo-1.2.3" "wrong-deps.tar.xz" \
                2>/dev/null || rc_bad_asset="${?}"
            printf "ok=%d|tag=%d|asset=%d|alive=yes\n" \
                "${rc_ok}" "${rc_bad_tag}" "${rc_bad_asset}"
        ' _ "${WORKFLOW_SCRIPT}"
    )"
    assert_eq "ok=0|tag=1|asset=1|alive=yes" "${out}" \
        "_validate_release_meta returns status without killing caller"

    # 3. Direct _check_release_asset_digest tests
    local sha="aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
    local alt="bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
    out="$(
        bash --noprofile --norc -c '
            source "${1}"
            a="demo-1.0-deps.tar.xz"
            s="${2}"
            alt="${3}"
            j_ok="{\"assets\":[{\"name\":\"${a}\","
            j_ok+="\"digest\":\"sha256:${s}\"}]}"
            j_mis="{\"assets\":[{\"name\":\"${a}\","
            j_mis+="\"digest\":\"sha256:${alt}\"}]}"
            j_nodig="{\"assets\":[{\"name\":\"${a}\",\"digest\":null}]}"
            j_start="{\"assets\":[{\"name\":\"${a}\","
            j_start+="\"state\":\"starter\",\"id\":42}]}"
            j_empty="{\"assets\":[]}"
            r_ok="$(_check_release_asset_digest "${a}" "${s}" "${j_ok}")"
            r_mis="$(_check_release_asset_digest "${a}" "${s}" "${j_mis}")"
            r_nd="$(_check_release_asset_digest "${a}" "${s}" "${j_nodig}")"
            r_st="$(_check_release_asset_digest "${a}" "${s}" "${j_start}")"
            r_em="$(_check_release_asset_digest "${a}" "${s}" "${j_empty}")"
            printf "exists=%s\nmismatch=%s\nnodig=%s\nstarter=%s\n" \
                "${r_ok}" "${r_mis}" "${r_nd}" "${r_st}"
            printf "missing=%s\n" "${r_em}"
            rc_bad=0
            _check_release_asset_digest "${a}" "${s}" "not-json" \
                >/dev/null || rc_bad="${?}"
            printf "bad_rc=%d\n" "${rc_bad}"
        ' _ "${WORKFLOW_SCRIPT}" "${sha}" "${alt}"
    )"
    assert_contains "${out}" "exists=exists" \
        "_check_release_asset_digest detects matching digest"
    assert_contains "${out}" "mismatch=mismatch ${alt}" \
        "_check_release_asset_digest detects mismatched digest"
    assert_contains "${out}" "nodig=missing-digest" \
        "_check_release_asset_digest detects missing digest"
    assert_contains "${out}" "starter=starter 42" \
        "_check_release_asset_digest detects starter asset"
    assert_contains "${out}" "missing=missing" \
        "_check_release_asset_digest detects missing asset"
    assert_contains "${out}" "bad_rc=1" \
        "_check_release_asset_digest returns 1 on invalid JSON"

    # 4. cmd_open_pr error return and select_latest_ebuild stub preservation
    local stub_log="${work}/open-pr-stub.log"
    out="$(
        bash --noprofile --norc -c '
            source "${1}"
            rc_empty=0
            TARGET="" cmd_open_pr 2>/dev/null || rc_empty="${?}"
            select_latest_ebuild() {
                printf "stub-select:%s:%s\n" "${1}" "${2}" >> "${STUB_LOG}"
                return 1
            }
            rc_stub=0
            STUB_LOG="${2}" TARGET="app-misc/demo" COMMIT_MESSAGE="" \
                cmd_open_pr 2>/dev/null || rc_stub="${?}"
            printf "empty=%d|stub=%d|alive=yes\n" "${rc_empty}" "${rc_stub}"
        ' _ "${WORKFLOW_SCRIPT}" "${stub_log}"
    )"
    assert_eq "empty=1|stub=1|alive=yes" "${out}" \
        "cmd_open_pr returns 1 on error without killing caller"
    assert_eq "stub-select:app-misc/demo:demo" "$(cat "${stub_log}")" \
        "cmd_open_pr preserves and invokes pre-defined select_latest_ebuild"

    # 5. cmd_publish_release preserves pre-defined net_retry stub
    printf 'tag=deps/demo-1.0\nasset=demo-1.0-deps.tar.xz\n' \
        > "${rel_dir}/release.env"
    printf 'payload\n' > "${rel_dir}/demo-1.0-deps.tar.xz"
    out="$(
        bash --noprofile --norc -c '
            source "${1}"
            net_retry() {
                printf "stub-net-retry:%s\n" "${1}"
                return 1
            }
            rc_pub=0
            TARGET="app-misc/demo" RELEASE_ASSETS_DIR="${2}" \
                cmd_publish_release 2>/dev/null || rc_pub="${?}"
            printf "pub_rc=%d|alive=yes\n" "${rc_pub}"
            net_retry "still-stub" || true
        ' _ "${WORKFLOW_SCRIPT}" "${rel_dir}"
    )"
    assert_contains "${out}" "pub_rc=1|alive=yes" \
        "cmd_publish_release returns 1 without killing caller"
    assert_contains "${out}" "stub-net-retry:still-stub" \
        "cmd_publish_release preserves pre-defined net_retry stub"
}

test_validate_target
test_run_update
test_check_changes
test_restore_artifact_and_symlink_guard
test_publish_release
test_open_pr
test_cli_usage_and_errors
test_install_validation_tools
test_workflow_scripts_source_guard
test_reusable_package_update_helpers_direct
echo "All workflow script tests passed."
