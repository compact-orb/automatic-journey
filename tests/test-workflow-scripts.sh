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
    local stub_log="${work}/open-pr-stub.log"
    local out=""

    mkdir --parents "${work}"

    # cmd_open_pr error return and select_latest_ebuild stub preservation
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
}

test_validate_target
test_run_update
test_check_changes
test_restore_artifact_and_symlink_guard
test_open_pr
test_cli_usage_and_errors
test_install_validation_tools
test_workflow_scripts_source_guard
test_reusable_package_update_helpers_direct
echo "All workflow script tests passed."
