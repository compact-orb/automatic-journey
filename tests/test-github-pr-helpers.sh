#!/usr/bin/env bash
# Offline direct helper unit tests for github-pr.sh.

set -euo pipefail

TESTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${TESTS_DIR}/.." && pwd)"
SCRIPT_DIR="${REPO_ROOT}/.scripts"

# shellcheck source=tests/lib/assert.sh
source "${TESTS_DIR}/lib/assert.sh"

TMP_DIR="$(mktemp --directory)"
trap 'rm --force --recursive "${TMP_DIR}"' EXIT

test_github_pr_source_preserves_stubs() {
    # Generic source-safety invariants are enforced by lint.sh.
    local guard_out

    guard_out="$(
        bash -c '
            set -euo pipefail
            net_retry() { printf "stub-net-retry\n"; }
            pr_branch_fetch() { printf "stub-pr-fetch\n"; }
            source "'"${SCRIPT_DIR}/github-pr.sh"'"
            net_retry
            pr_branch_fetch
        '
    )"
    assert_eq "$(printf 'stub-net-retry\nstub-pr-fetch')" "${guard_out}" \
        "sourcing github-pr.sh preserves pre-defined library stubs"
}

test_github_pr_is_permission_error_direct() {
    local rc=0

    (
        # shellcheck source=.scripts/github-pr.sh
        source "${SCRIPT_DIR}/github-pr.sh"
        local perm_msg="GitHub Actions is not permitted to create or approve"
        perm_msg+=" pull requests"
        local msg
        for msg in \
            "${perm_msg}" \
            "GraphQL: HTTP 403 Forbidden" \
            "Resource not accessible by integration"; do
            if ! is_pr_permission_error "${msg}"; then
                exit 1
            fi
        done
        for msg in \
            "HTTP 502 Bad Gateway" \
            "network timeout" \
            ""; do
            if is_pr_permission_error "${msg}"; then
                exit 2
            fi
        done
    ) || rc="${?}"
    assert_eq "0" "${rc}" \
        "is_pr_permission_error classifies permission vs transient errors"
}

test_github_pr_build_body_inline_and_egit_direct() {
    local work="${TMP_DIR}/build-body-inline"
    local pkg_dir="${work}/app-misc/demo"
    local out=""

    mkdir --parents "${pkg_dir}"
    printf 'DIST demo-1.0.tar.gz 100 BLAKE2B abcd SHA512 1234\n' \
        > "${pkg_dir}/Manifest"
    cat > "${pkg_dir}/demo-1.0.ebuild" << 'EOF'
EAPI=8
EGIT_REPO_URI="https://github.com/example/demo.git"
EGIT_COMMIT="0123456789abcdef0123456789abcdef01234567"
EOF
    out="$(
        # shellcheck source=.scripts/github-pr.sh
        source "${SCRIPT_DIR}/github-pr.sh"
        git() {
            printf 'M\t%s/Manifest\nA\t%s/demo-1.0.ebuild\n' \
                "${pkg_dir}" "${pkg_dir}"
        }
        build_pr_body "${pkg_dir}" "main" "baseoid" "treeoid"
    )"
    assert_contains "${out}" "### Changed Files" \
        "build_pr_body renders Changed Files section"
    assert_contains "${out}" "### Manifest Checksums" \
        "build_pr_body renders Manifest Checksums section"
    assert_contains "${out}" "DIST demo-1.0.tar.gz 100" \
        "build_pr_body inlines small Manifest"
    assert_contains "${out}" "### Pinned Upstream Commit" \
        "build_pr_body renders Pinned Upstream Commit section"
    assert_contains "${out}" "https://github.com/example/demo.git" \
        "build_pr_body includes EGIT_REPO_URI"
    assert_contains "${out}" "0123456789abcdef0123456789abcdef01234567" \
        "build_pr_body includes EGIT_COMMIT"
    assert_contains "${out}" "pinned commit, and checksums before merging" \
        "build_pr_body renders combined review footer"
}

test_github_pr_build_body_oversized_manifest_direct() {
    local work="${TMP_DIR}/build-body-oversized"
    local pkg_dir="${work}/app-misc/demo"
    local out=""

    mkdir --parents "${pkg_dir}"
    printf 'DIST demo-1.0.tar.gz 100 BLAKE2B abcd SHA512 1234\n' \
        > "${pkg_dir}/Manifest"
    printf 'DIST demo-2.0.tar.gz 200 BLAKE2B ef01 SHA512 5678\n' \
        >> "${pkg_dir}/Manifest"
    out="$(
        # shellcheck source=.scripts/github-pr.sh
        source "${SCRIPT_DIR}/github-pr.sh"
        git() { printf 'M\t%s/Manifest\n' "${pkg_dir}"; }
        MANIFEST_INLINE_MAX_LINES=1 \
            build_pr_body "${pkg_dir}" "main" "baseoid" "treeoid"
    )"
    assert_contains "${out}" "Manifest has 2 entries" \
        "build_pr_body summarizes oversized Manifest entry count"
    assert_contains "${out}" "exceeding the inline PR body limit." \
        "build_pr_body explains Manifest inline limit"
}

test_github_pr_write_body_direct() {
    local work="${TMP_DIR}/write-body"
    local out_file="${work}/pr-body.md"
    local out=""

    mkdir --parents "${work}"
    (
        # shellcheck source=.scripts/github-pr.sh
        source "${SCRIPT_DIR}/github-pr.sh"
        build_pr_body() { printf 'short pr body'; }
        write_pr_body "${out_file}"
    )
    assert_eq "short pr body" "$(cat "${out_file}")" \
        "write_pr_body writes short body verbatim"

    (
        # shellcheck source=.scripts/github-pr.sh
        source "${SCRIPT_DIR}/github-pr.sh"
        build_pr_body() { printf '%0.sx' {1..200}; }
        PR_BODY_MAX_CHARS=120 write_pr_body "${out_file}"
    )
    out="$(cat "${out_file}")"
    if (( ${#out} > 120 )); then
        fail "write_pr_body truncated length (${#out}) exceeded 120"
    fi
    assert_contains "${out}" "truncated to fit GitHub PR body limit" \
        "write_pr_body appends truncation notice when over limit"
}

test_github_pr_render_changed_files_direct() {
    local work="${TMP_DIR}/render-changed-files"
    local pkg_dir="${work}/app-misc/render-demo"
    local out=""

    mkdir --parents "${pkg_dir}"
    out="$(
        # shellcheck source=.scripts/github-pr.sh
        source "${SCRIPT_DIR}/github-pr.sh"
        render_pr_changed_files \
            "${pkg_dir}" "main" \
            "$(printf 'M\t%s/Manifest\nA\t%s/demo-1.0.ebuild\n' \
                "${pkg_dir}" "${pkg_dir}")"
    )"
    assert_contains "${out}" \
        "Automated package update for \`${pkg_dir}\` targeting \`main\`." \
        "render_pr_changed_files prints summary header"
    assert_contains "${out}" "- \`M\` \`${pkg_dir}/Manifest\`" \
        "render_pr_changed_files lists modified Manifest"
    assert_contains "${out}" "- \`A\` \`${pkg_dir}/demo-1.0.ebuild\`" \
        "render_pr_changed_files lists added ebuild"
}

test_github_pr_render_manifest_section_direct() {
    local work="${TMP_DIR}/render-manifest"
    local pkg_dir="${work}/app-misc/render-demo"
    local out=""
    local rc=0

    mkdir --parents "${pkg_dir}"
    printf 'DIST demo-1.0.tar.gz 100 BLAKE2B abcd SHA512 1234\n' \
        > "${pkg_dir}/Manifest"

    out="$(
        # shellcheck source=.scripts/github-pr.sh
        source "${SCRIPT_DIR}/github-pr.sh"
        render_pr_manifest_section \
            "${pkg_dir}" "$(printf 'M\t%s/Manifest\n' "${pkg_dir}")" 50 16384
    )"
    assert_contains "${out}" "### Manifest Checksums" \
        "render_pr_manifest_section prints heading for small Manifest"
    assert_contains "${out}" "DIST demo-1.0.tar.gz 100" \
        "render_pr_manifest_section inlines small Manifest"

    out="$(
        # shellcheck source=.scripts/github-pr.sh
        source "${SCRIPT_DIR}/github-pr.sh"
        render_pr_manifest_section \
            "${pkg_dir}" "$(printf 'M\t%s/Manifest\n' "${pkg_dir}")" 0 16384
    )"
    assert_contains "${out}" "Manifest has 1 entries" \
        "render_pr_manifest_section summarizes oversized Manifest"

    rc=0
    out="$(
        # shellcheck source=.scripts/github-pr.sh
        source "${SCRIPT_DIR}/github-pr.sh"
        render_pr_manifest_section \
            "${pkg_dir}" "$(printf 'D\t%s/Manifest\n' "${pkg_dir}")" 50 16384
    )" || rc="${?}"
    assert_eq "1" "${rc}" \
        "render_pr_manifest_section returns 1 when Manifest is deleted"
    assert_eq "" "${out}" \
        "render_pr_manifest_section prints nothing when Manifest is deleted"
}

test_github_pr_render_egit_section_direct() {
    local work="${TMP_DIR}/render-egit"
    local pkg_dir="${work}/app-misc/render-demo"
    local out=""
    local rc=0

    mkdir --parents "${pkg_dir}"
    cat > "${pkg_dir}/demo-1.0.ebuild" << 'EOF'
EAPI=8
EGIT_REPO_URI="https://github.com/example/render-demo.git"
EGIT_COMMIT="aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
EOF
    out="$(
        # shellcheck source=.scripts/github-pr.sh
        source "${SCRIPT_DIR}/github-pr.sh"
        render_pr_egit_section "${pkg_dir}"
    )"
    assert_contains "${out}" "Repository: \`https://github.com/example/" \
        "render_pr_egit_section prints repository URI"
    assert_contains "${out}" "Commit: \`aaaaaaaaaaaaaaaaaaaaaaaa" \
        "render_pr_egit_section prints pinned commit"

    cat > "${pkg_dir}/demo-1.0.ebuild" << 'EOF'
EAPI=8
EGIT_COMMIT="bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
EOF
    out="$(
        # shellcheck source=.scripts/github-pr.sh
        source "${SCRIPT_DIR}/github-pr.sh"
        render_pr_egit_section "${pkg_dir}"
    )"
    assert_not_contains "${out}" "Repository:" \
        "render_pr_egit_section omits repository when EGIT_REPO_URI unset"
    assert_contains "${out}" "Commit: \`bbbbbbbbbbbbbbbbbbbbbbbb" \
        "render_pr_egit_section prints commit without repository"

    printf 'EAPI=8\n' > "${pkg_dir}/demo-1.0.ebuild"
    rc=0
    out="$(
        # shellcheck source=.scripts/github-pr.sh
        source "${SCRIPT_DIR}/github-pr.sh"
        render_pr_egit_section "${pkg_dir}"
    )" || rc="${?}"
    assert_eq "1" "${rc}" \
        "render_pr_egit_section returns 1 when EGIT_COMMIT is absent"
}

test_github_pr_render_review_footer_direct() {
    local out=""

    out="$(
        # shellcheck source=.scripts/github-pr.sh
        source "${SCRIPT_DIR}/github-pr.sh"
        render_pr_review_footer "main" 1 1
        render_pr_review_footer "main" 1 0
        render_pr_review_footer "main" 0 1
        render_pr_review_footer "main" 0 0
    )"
    assert_contains "${out}" \
        "pinned commit, and checksums before merging into \`main\`." \
        "render_pr_review_footer renders manifest+egit footer"
    assert_contains "${out}" \
        "release diff and checksums before merging into \`main\`." \
        "render_pr_review_footer renders manifest-only footer"
    assert_contains "${out}" \
        "release diff and pinned commit before merging into \`main\`." \
        "render_pr_review_footer renders egit-only footer"
    assert_contains "${out}" \
        "Review the upstream release diff before merging into \`main\`." \
        "render_pr_review_footer renders plain footer"
}

test_github_pr_parse_and_validate_args_direct() {
    local out=""
    local rc=0

    out="$(
        # shellcheck source=.scripts/github-pr.sh
        source "${SCRIPT_DIR}/github-pr.sh"
        base_branch="" branch="" commit_msg="" target_dir="" show_help=0
        parse_cli_args base_branch branch commit_msg target_dir show_help \
            --base "refs/heads/release" \
            --branch "origin/auto-update/demo" \
            --message "app-misc/demo: bump" \
            --target "app-misc/demo/"
        printf '%s|%s|%s|%s|%s\n' \
            "${base_branch}" "${branch}" "${commit_msg}" \
            "${target_dir}" "${show_help}"
    )"
    assert_eq "release|auto-update/demo|app-misc/demo: bump|app-misc/demo|0" \
        "${out}" \
        "parse_cli_args normalizes branches and strips trailing target slash"

    out="$(
        # shellcheck source=.scripts/github-pr.sh
        source "${SCRIPT_DIR}/github-pr.sh"
        base_branch="" branch="" commit_msg="" target_dir="" show_help=0
        parse_cli_args base_branch branch commit_msg target_dir show_help \
            --help >/dev/null
        printf '%s\n' "${show_help}"
    )"
    assert_eq "1" "${out}" "parse_cli_args sets show_help=1 on --help"

    rc=0
    (
        # shellcheck source=.scripts/github-pr.sh
        source "${SCRIPT_DIR}/github-pr.sh"
        validate_pr_args "main" "main" "msg" "app-misc/demo" 2>/dev/null
    ) || rc="${?}"
    assert_eq "1" "${rc}" "validate_pr_args rejects protected main branch"
}

test_github_pr_resolve_repo_context_direct() {
    local out=""
    local rc=0

    out="$(
        # shellcheck source=.scripts/github-pr.sh
        source "${SCRIPT_DIR}/github-pr.sh"
        _pr_branch_resolve_repo() { printf 'owner/repo\n'; }
        git() { printf 'deadbeef\n'; }
        repo="" base_oid=""
        resolve_repo_context repo base_oid
        printf '%s|%s\n' "${repo}" "${base_oid}"
    )"
    assert_eq "owner/repo|deadbeef" "${out}" \
        "resolve_repo_context populates repo and base_oid"

    rc=0
    (
        # shellcheck source=.scripts/github-pr.sh
        source "${SCRIPT_DIR}/github-pr.sh"
        _pr_branch_resolve_repo() { return 1; }
        git() { printf 'deadbeef\n'; }
        repo="" base_oid=""
        resolve_repo_context repo base_oid 2>/dev/null
    ) || rc="${?}"
    assert_eq "1" "${rc}" \
        "resolve_repo_context fails when repository cannot be resolved"
}

test_github_pr_build_target_tree_direct() {
    local work="${TMP_DIR}/build-target-tree"
    local log_file="${work}/calls.log"
    local out=""

    mkdir --parents "${work}"
    out="$(
        # shellcheck source=.scripts/github-pr.sh
        source "${SCRIPT_DIR}/github-pr.sh"
        git() {
            printf '%s|%s\n' "${GIT_INDEX_FILE:-}" "$*" >> "${log_file}"
            if [[ "${1}" == "write-tree" ]]; then
                printf 'treeoid123\n'
            fi
        }
        build_target_tree "${work}/tmp.idx" "baseoid123" "app-misc/demo"
    )"
    assert_eq "treeoid123" "${out}" \
        "build_target_tree outputs generated tree OID"
    assert_contains "$(cat "${log_file}")" \
        "${work}/tmp.idx|read-tree baseoid123" \
        "build_target_tree runs git read-tree with ephemeral index"
    assert_contains "$(cat "${log_file}")" \
        "${work}/tmp.idx|add --all -- app-misc/demo" \
        "build_target_tree stages target directory with ephemeral index"
}

test_github_pr_sync_remote_branch_direct() {
    local work="${TMP_DIR}/sync-remote-branch"
    local log_file="${work}/calls.log"
    local out=""

    mkdir --parents "${work}"
    out="$(
        # shellcheck source=.scripts/github-pr.sh
        source "${SCRIPT_DIR}/github-pr.sh"
        pr_branch_fetch() {
            PR_BRANCH_FETCH_STATUS="fetched"
            return 0
        }
        git() { printf 'treeoid123\n'; }
        pr_branch_git() {
            printf 'unexpected-push\n' >> "${log_file}"
            return 1
        }
        tree_unchanged=0
        sync_remote_branch \
            "owner/repo" "auto-update/demo" "baseoid123" "treeoid123" \
            "app-misc/demo: bump" tree_unchanged >/dev/null
        printf '%s\n' "${tree_unchanged}"
    )"
    assert_eq "1" "${out}" \
        "sync_remote_branch marks tree_unchanged=1 when remote tree matches"
    if [[ -f "${log_file}" ]]; then
        fail "sync_remote_branch must not push when remote tree matches"
    fi

    rm --force "${log_file}"
    out="$(
        # shellcheck source=.scripts/github-pr.sh
        source "${SCRIPT_DIR}/github-pr.sh"
        pr_branch_fetch() {
            PR_BRANCH_FETCH_STATUS="missing"
            return 0
        }
        git() { printf 'commitoid999\n'; }
        pr_branch_git() {
            printf '%s\n' "$*" >> "${log_file}"
            return 0
        }
        tree_unchanged=1
        sync_remote_branch \
            "owner/repo" "auto-update/demo" "baseoid123" "treeoid123" \
            "app-misc/demo: bump" tree_unchanged >/dev/null
        printf '%s\n' "${tree_unchanged}"
    )"
    assert_eq "0" "${out}" \
        "sync_remote_branch marks tree_unchanged=0 when pushing new commit"
    assert_contains "$(cat "${log_file}")" \
        "push --force origin commitoid999:refs/heads/auto-update/demo" \
        "sync_remote_branch force-pushes generated commit"
}

test_github_pr_upsert_pull_request_direct() {
    local work="${TMP_DIR}/upsert-pr"
    local log_file="${work}/calls.log"
    local body_file="${work}/body.md"
    local out=""
    local rc=0

    mkdir --parents "${work}"
    printf 'body\n' > "${body_file}"

    out="$(
        # shellcheck source=.scripts/github-pr.sh
        source "${SCRIPT_DIR}/github-pr.sh"
        pr_branch_find_open_pr() { printf '42\n'; }
        net_gh() { printf 'edit %s\n' "$*" >> "${log_file}"; }
        upsert_pull_request \
            "owner/repo" "auto-update/demo" "main" "bump" "${body_file}" 1
    )"
    assert_contains "${out}" "Existing PR #42 on owner/repo is already up to" \
        "upsert_pull_request skips edit when tree is unchanged"
    if [[ -f "${log_file}" ]]; then
        fail "upsert_pull_request must not edit unchanged existing PR"
    fi

    rm --force "${log_file}"
    (
        # shellcheck source=.scripts/github-pr.sh
        source "${SCRIPT_DIR}/github-pr.sh"
        pr_branch_find_open_pr() { printf '42\n'; }
        net_gh() { printf '%s\n' "$*" >> "${log_file}"; }
        upsert_pull_request \
            "owner/repo" "auto-update/demo" "main" "bump" "${body_file}" 0 \
            >/dev/null
    )
    assert_contains "$(cat "${log_file}")" \
        "pr edit 42 --body-file ${body_file} --repo owner/repo --title bump" \
        "upsert_pull_request edits existing PR when tree changed"

    rc=0
    (
        # shellcheck source=.scripts/github-pr.sh
        source "${SCRIPT_DIR}/github-pr.sh"
        pr_branch_find_open_pr() { printf ''; }
        net_gh_once() {
            printf 'HTTP 403: Forbidden\n' >&2
            return 1
        }
        NET_GH_RETRIES=3 NET_RETRY_DELAY=0 \
            upsert_pull_request \
                "owner/repo" "auto-update/demo" "main" "bump" \
                "${body_file}" 0 >/dev/null 2>&1
    ) || rc="${?}"
    assert_eq "1" "${rc}" \
        "upsert_pull_request maps permission stop sentinel back to exit 1"
}

test_github_pr_create_pr_attempt_direct() {
    local work="${TMP_DIR}/github-pr-attempt-direct"
    local body_file="${work}/body.md"
    local stderr_file="${work}/stderr.log"
    local calls_file="${work}/calls.log"
    local rc=0

    mkdir --parents "${work}"
    printf 'body\n' > "${body_file}"

    # Verify create_pr_attempt returns sentinel without calling exit in the
    # same shell, remaps genuine sentinel rc on transient errors, and sets
    # conflict_pr on "already exists".
    (
        # shellcheck source=.scripts/github-pr.sh
        source "${SCRIPT_DIR}/github-pr.sh"

        local attempt_rc=0
        local conflict_pr=""
        local call_count=0

        # 1. Direct permission error returns sentinel without aborting shell
        rm --force "${calls_file}"
        net_gh_once() {
            printf 'call\n' >> "${calls_file}"
            printf 'HTTP 403: Resource not accessible by integration\n' >&2
            return 1
        }
        attempt_rc=0
        create_pr_attempt \
            "owner/repo" "auto-update/demo" "main" "bump" "${body_file}" \
            "conflict_pr" 2>"${stderr_file}" || attempt_rc="${?}"
        assert_eq "${_GITHUB_PR_PERM_ERROR_RC}" "${attempt_rc}" \
            "create_pr_attempt returns NET_RETRY_STOP_RC sentinel directly"
        assert_contains "$(cat "${stderr_file}")" \
            "Allow GitHub Actions to create and approve pull requests" \
            "create_pr_attempt prints permission remediation hint"

        # 2. Under net_retry with NET_RETRY_STOP_RC, aborts after 1 attempt
        rm --force "${calls_file}"
        attempt_rc=0
        NET_RETRY_ATTEMPTS=4 \
        NET_RETRY_DELAY=0 \
        NET_RETRY_LABEL="gh pr create" \
        NET_RETRY_STOP_RC="${_GITHUB_PR_PERM_ERROR_RC}" \
            net_retry create_pr_attempt \
                "owner/repo" "auto-update/demo" "main" "bump" \
                "${body_file}" "conflict_pr" 2>"${stderr_file}" \
            || attempt_rc="${?}"
        call_count="$(wc -l < "${calls_file}" | tr -d '[:space:]')"
        assert_eq "${_GITHUB_PR_PERM_ERROR_RC}" "${attempt_rc}" \
            "net_retry returns sentinel immediately on permission error"
        assert_eq "1" "${call_count}" \
            "net_retry stops after 1 attempt on permission error"
        assert_not_contains "$(cat "${stderr_file}")" "retrying in" \
            "net_retry does not log retry warning on permission sentinel"

        # 3. Genuine exit code matching sentinel on transient error remaps to 1
        rm --force "${calls_file}"
        attempt_rc=0
        net_gh_once() {
            printf 'call\n' >> "${calls_file}"
            printf 'HTTP 502 Bad Gateway\n' >&2
            return "${_GITHUB_PR_PERM_ERROR_RC}"
        }
        NET_RETRY_ATTEMPTS=3 \
        NET_RETRY_DELAY=0 \
        NET_RETRY_LABEL="gh pr create" \
        NET_RETRY_STOP_RC="${_GITHUB_PR_PERM_ERROR_RC}" \
            net_retry create_pr_attempt \
                "owner/repo" "auto-update/demo" "main" "bump" \
                "${body_file}" "conflict_pr" 2>"${stderr_file}" \
            || attempt_rc="${?}"
        call_count="$(wc -l < "${calls_file}" | tr -d '[:space:]')"
        assert_eq "1" "${attempt_rc}" \
            "create_pr_attempt remaps transient sentinel rc to 1"
        assert_eq "3" "${call_count}" \
            "transient error with genuine sentinel rc still retries"

        # 4. Already-exists conflict sets conflict_pr via explicit var name
        conflict_pr=""
        net_gh_once() {
            printf 'a pull request for branch already exists\n' >&2
            return 1
        }
        pr_branch_find_open_pr() { printf '99\n'; }
        attempt_rc=0
        create_pr_attempt \
            "owner/repo" "auto-update/demo" "main" "bump" "${body_file}" \
            "conflict_pr" 2>"${stderr_file}" || attempt_rc="${?}"
        assert_eq "0" "${attempt_rc}" \
            "create_pr_attempt returns 0 when existing PR resolves conflict"
        assert_eq "99" "${conflict_pr}" \
            "create_pr_attempt populates caller conflict_pr variable"
    ) || rc="${?}"
    assert_eq "0" "${rc}" \
        "direct create_pr_attempt suite completed without subshell abort"
}

test_github_pr_source_preserves_stubs
test_github_pr_is_permission_error_direct
test_github_pr_build_body_inline_and_egit_direct
test_github_pr_build_body_oversized_manifest_direct
test_github_pr_write_body_direct
test_github_pr_render_changed_files_direct
test_github_pr_render_manifest_section_direct
test_github_pr_render_egit_section_direct
test_github_pr_render_review_footer_direct
test_github_pr_parse_and_validate_args_direct
test_github_pr_resolve_repo_context_direct
test_github_pr_build_target_tree_direct
test_github_pr_sync_remote_branch_direct
test_github_pr_upsert_pull_request_direct
test_github_pr_create_pr_attempt_direct
echo "All github-pr helper tests passed."
