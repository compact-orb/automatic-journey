#!/usr/bin/env bash
# Offline direct helper unit tests for .scripts/check-chrome-upstream.sh.

set -euo pipefail

TESTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${TESTS_DIR}/.." && pwd)"
SCRIPT_DIR="${REPO_ROOT}/.scripts"

# shellcheck source=tests/lib/assert.sh
source "${TESTS_DIR}/lib/assert.sh"

TMP_DIR="$(mktemp --directory)"
trap 'rm --force --recursive "${TMP_DIR}"' EXIT

test_check_chrome_upstream_source_stubs_and_helpers() {
    # Generic source-safety invariants are enforced by lint.sh.
    local guard_out

    guard_out="$(
        bash -c '
            set -euo pipefail
            net_retry() { printf "stub-net-retry\n"; }
            widevine_manifest_entry() { printf "stub-wv-entry\n"; }
            source "'"${SCRIPT_DIR}/check-chrome-upstream.sh"'"
            net_retry
            widevine_manifest_entry
            type -t pr_branch_list_ebuilds
        '
    )"
    assert_eq \
        "$(printf 'stub-net-retry\nstub-wv-entry\nfunction')" \
        "${guard_out}" \
        "sourcing check-chrome-upstream.sh preserves stubs and loads pr lib"
}

test_check_chrome_upstream_emit_should_update_direct() {
    local work="${TMP_DIR}/emit-should-update"
    local gh_out="${work}/github_output"
    local out=""

    mkdir --parents "${work}"

    out="$(
        # shellcheck source=.scripts/check-chrome-upstream.sh
        source "${SCRIPT_DIR}/check-chrome-upstream.sh"
        unset GITHUB_OUTPUT
        emit_should_update "true"
    )"
    assert_eq "should_update=true" "${out}" \
        "emit_should_update writes to stdout when GITHUB_OUTPUT is unset"

    : > "${gh_out}"
    out="$(
        # shellcheck source=.scripts/check-chrome-upstream.sh
        source "${SCRIPT_DIR}/check-chrome-upstream.sh"
        GITHUB_OUTPUT="${gh_out}" emit_should_update "false"
    )"
    assert_eq "" "${out}" \
        "emit_should_update writes nothing to stdout with GITHUB_OUTPUT"
    assert_eq "should_update=false" "$(cat "${gh_out}")" \
        "emit_should_update appends to GITHUB_OUTPUT file"
}

test_check_chrome_upstream_widevine_is_up_to_date_direct() {
    local work="${TMP_DIR}/widevine-up-to-date"
    local sub_tmp="${work}/tmp"
    local wv_line="DIST libwidevinecdm-0123456789abcdef.so 10 BLAKE2B aa"
    local out=""
    local rc=0

    mkdir --parents "${sub_tmp}"

    (
        # shellcheck source=.scripts/check-chrome-upstream.sh
        source "${SCRIPT_DIR}/check-chrome-upstream.sh"
        widevine_is_up_to_date ""
    ) || rc="${?}"
    assert_eq "2" "${rc}" \
        "widevine_is_up_to_date returns 2 for empty recorded line"

    rc=0
    out="$(
        # shellcheck source=.scripts/check-chrome-upstream.sh
        source "${SCRIPT_DIR}/check-chrome-upstream.sh"
        WIDEVINE_URL="http://insecure.invalid/libwidevinecdm.so" \
            widevine_is_up_to_date "${wv_line}" 2>&1
    )" || rc="${?}"
    assert_eq "3" "${rc}" \
        "widevine_is_up_to_date returns 3 for non-HTTPS WIDEVINE_URL"
    assert_contains "${out}" "WIDEVINE_URL must use https://" \
        "widevine_is_up_to_date warns on non-HTTPS WIDEVINE_URL"

    rc=0
    (
        # shellcheck source=.scripts/check-chrome-upstream.sh
        source "${SCRIPT_DIR}/check-chrome-upstream.sh"
        widevine_manifest_entry() { printf '%s\n' "${wv_line}"; }
        TMPDIR="${sub_tmp}" \
        WIDEVINE_URL="https://example.invalid/libwidevinecdm.so" \
            widevine_is_up_to_date "${wv_line}"
    ) || rc="${?}"
    assert_eq "0" "${rc}" \
        "widevine_is_up_to_date returns 0 when entry matches"
    assert_eq "" "$(find "${sub_tmp}" -mindepth 1)" \
        "widevine_is_up_to_date cleans temp dir on match"

    rc=0
    (
        # shellcheck source=.scripts/check-chrome-upstream.sh
        source "${SCRIPT_DIR}/check-chrome-upstream.sh"
        widevine_manifest_entry() { printf 'DIST different\n'; }
        TMPDIR="${sub_tmp}" \
        WIDEVINE_URL="https://example.invalid/libwidevinecdm.so" \
            widevine_is_up_to_date "${wv_line}"
    ) || rc="${?}"
    assert_eq "1" "${rc}" \
        "widevine_is_up_to_date returns 1 when entry differs"

    rc=0
    out="$(
        # shellcheck source=.scripts/check-chrome-upstream.sh
        source "${SCRIPT_DIR}/check-chrome-upstream.sh"
        widevine_manifest_entry() { return 1; }
        TMPDIR="${sub_tmp}" \
        WIDEVINE_URL="https://example.invalid/libwidevinecdm.so" \
            widevine_is_up_to_date "${wv_line}" 2>&1
    )" || rc="${?}"
    assert_eq "3" "${rc}" \
        "widevine_is_up_to_date returns 3 when fetch fails"
    assert_contains "${out}" "Warning: Failed to fetch" \
        "widevine_is_up_to_date warns when fetch fails"
    assert_eq "" "$(find "${sub_tmp}" -mindepth 1)" \
        "widevine_is_up_to_date cleans temp dir on fetch failure"
}

test_check_chrome_upstream_check_widevine_manifest_direct() {
    local work="${TMP_DIR}/check-widevine-manifest"
    local gh_out="${work}/github_output"
    local seen_file="${work}/seen-wv-line"
    local wv_line="DIST libwidevinecdm-0123456789abcdef.so 10 BLAKE2B aa"
    local manifest_text
    local out=""
    local case_rc

    mkdir --parents "${work}"
    manifest_text="$(printf 'DIST other.tar.gz 1\n%s\n' "${wv_line}")"
    : > "${gh_out}"
    out="$(
        # shellcheck source=.scripts/check-chrome-upstream.sh
        source "${SCRIPT_DIR}/check-chrome-upstream.sh"
        widevine_is_up_to_date() {
            printf '%s' "${1}" > "${seen_file}"
            return 0
        }
        GITHUB_OUTPUT="${gh_out}" \
            check_widevine_manifest "${manifest_text}" "origin/auto-update"
    )"
    assert_eq "${wv_line}" "$(cat "${seen_file}")" \
        "check_widevine_manifest extracts Widevine DIST line"
    assert_eq "should_update=false" "$(cat "${gh_out}")" \
        "check_widevine_manifest emits false on up-to-date Widevine"
    assert_contains "${out}" "already up to date on origin/auto-update" \
        "check_widevine_manifest logs branch-scoped up-to-date message"

    for case_rc in 1 2 3; do
        : > "${gh_out}"
        out="$(
            # shellcheck source=.scripts/check-chrome-upstream.sh
            source "${SCRIPT_DIR}/check-chrome-upstream.sh"
            widevine_is_up_to_date() { return "${case_rc}"; }
            GITHUB_OUTPUT="${gh_out}" \
                check_widevine_manifest "${manifest_text}"
        )"
        assert_eq "should_update=true" "$(cat "${gh_out}")" \
            "check_widevine_manifest emits true on wv_rc=${case_rc}"
    done
}

test_check_chrome_upstream_parse_args_direct() {
    local flag
    local out=""
    local rc=0

    out="$(
        # shellcheck source=.scripts/check-chrome-upstream.sh
        source "${SCRIPT_DIR}/check-chrome-upstream.sh"
        parse_args
        printf 'help=%d\n' "${SHOW_HELP}"
    )"
    assert_eq "help=0" "${out}" "parse_args with no args keeps SHOW_HELP=0"

    for flag in -h --help; do
        out="$(
            # shellcheck source=.scripts/check-chrome-upstream.sh
            source "${SCRIPT_DIR}/check-chrome-upstream.sh"
            parse_args "${flag}"
            printf 'help=%d\n' "${SHOW_HELP}"
        )"
        assert_eq "help=1" "${out}" \
            "parse_args ${flag} sets SHOW_HELP=1"
    done

    out="$(
        # shellcheck source=.scripts/check-chrome-upstream.sh
        source "${SCRIPT_DIR}/check-chrome-upstream.sh"
        parse_args --unknown 2>&1
    )" || rc="${?}"
    assert_eq "1" "${rc}" "parse_args returns 1 on unknown argument"
    assert_contains "${out}" "Error: Unknown argument: --unknown" \
        "parse_args reports unknown argument"
    assert_contains "${out}" "Usage: check-chrome-upstream.sh" \
        "parse_args prints usage on unknown argument"
}

test_check_chrome_upstream_fetch_upstream_ebuilds_direct() {
    local expected_upstream
    local out=""
    local rc=0

    out="$(
        # shellcheck source=.scripts/check-chrome-upstream.sh
        source "${SCRIPT_DIR}/check-chrome-upstream.sh"
        net_gh() {
            printf 'google-chrome-132.0.0.1.ebuild\n'
            printf 'google-chrome-130.0.0.1.ebuild\n'
        }
        fetch_upstream_ebuilds
    )"
    expected_upstream="$(
        printf '%s\n%s' \
            "google-chrome-130.0.0.1.ebuild" \
            "google-chrome-132.0.0.1.ebuild"
    )"
    assert_eq "${expected_upstream}" "${out}" \
        "fetch_upstream_ebuilds returns LC_ALL=C sorted ebuilds"

    rc=0
    out="$(
        # shellcheck source=.scripts/check-chrome-upstream.sh
        source "${SCRIPT_DIR}/check-chrome-upstream.sh"
        net_gh() { return 1; }
        fetch_upstream_ebuilds 2>&1
    )" || rc="${?}"
    assert_eq "1" "${rc}" "fetch_upstream_ebuilds returns 1 on API failure"
    assert_contains "${out}" "Warning: GitHub API request failed" \
        "fetch_upstream_ebuilds warns on API failure"

    rc=0
    out="$(
        # shellcheck source=.scripts/check-chrome-upstream.sh
        source "${SCRIPT_DIR}/check-chrome-upstream.sh"
        net_gh() { :; }
        fetch_upstream_ebuilds 2>&1
    )" || rc="${?}"
    assert_eq "1" "${rc}" "fetch_upstream_ebuilds returns 1 on empty output"
    assert_contains "${out}" "No upstream google-chrome ebuilds" \
        "fetch_upstream_ebuilds warns on empty output"
}

test_check_chrome_upstream_list_local_ebuilds_direct() {
    local work="${TMP_DIR}/list-local-ebuilds"
    local local_dir="${work}/local-ebuilds"
    local empty_local="${work}/empty-ebuilds"
    local expected_local
    local out=""

    mkdir --parents "${local_dir}" "${empty_local}"
    : > "${local_dir}/google-chrome-131.0.0.1.ebuild"
    : > "${local_dir}/google-chrome-130.0.0.1.ebuild"
    : > "${local_dir}/Manifest"
    out="$(
        # shellcheck source=.scripts/check-chrome-upstream.sh
        source "${SCRIPT_DIR}/check-chrome-upstream.sh"
        list_local_ebuilds "${local_dir}"
    )"
    expected_local="$(
        printf '%s\n%s' \
            "google-chrome-130.0.0.1.ebuild" \
            "google-chrome-131.0.0.1.ebuild"
    )"
    assert_eq "${expected_local}" "${out}" \
        "list_local_ebuilds lists sorted chrome ebuilds only"

    out="$(
        # shellcheck source=.scripts/check-chrome-upstream.sh
        source "${SCRIPT_DIR}/check-chrome-upstream.sh"
        list_local_ebuilds "${empty_local}"
        printf 'ng=%s\n' "$(shopt -q nullglob && echo on || echo off)"
    )"
    assert_eq "ng=off" "${out}" \
        "list_local_ebuilds handles empty dir without leaking nullglob"
}

test_check_chrome_upstream_pr_branch_match_direct() {
    local work="${TMP_DIR}/pr-branch-match-direct"
    local gh_out="${work}/github_output"
    local wv_line="DIST libwidevinecdm-0123456789abcdef.so 10 BLAKE2B aa"
    local manifest_text
    local out=""

    mkdir --parents "${work}"
    manifest_text="$(printf 'DIST other.tar.gz 1\n%s\n' "${wv_line}")"

    : > "${gh_out}"
    out="$(
        # shellcheck source=.scripts/check-chrome-upstream.sh
        source "${SCRIPT_DIR}/check-chrome-upstream.sh"
        pr_branch_list_ebuilds() { printf 'google-chrome-130.0.0.1.ebuild\n'; }
        GITHUB_OUTPUT="${gh_out}" \
            check_pr_branch_match "google-chrome-131.0.0.1.ebuild"
    )"
    assert_eq "should_update=true" "$(cat "${gh_out}")" \
        "check_pr_branch_match emits true on ebuild mismatch"
    assert_contains "${out}" "Upstream Chrome ebuild list changed;" \
        "check_pr_branch_match logs ebuild change on mismatch"

    : > "${gh_out}"
    out="$(
        # shellcheck source=.scripts/check-chrome-upstream.sh
        source "${SCRIPT_DIR}/check-chrome-upstream.sh"
        pr_branch_list_ebuilds() { printf 'google-chrome-131.0.0.1.ebuild\n'; }
        pr_branch_run_capture_stderr() { printf '%s\n' "${manifest_text}"; }
        widevine_is_up_to_date() { return 0; }
        GITHUB_OUTPUT="${gh_out}" PR_BRANCH="origin/custom/chrome" \
            check_pr_branch_match "google-chrome-131.0.0.1.ebuild"
    )"
    assert_eq "should_update=false" "$(cat "${gh_out}")" \
        "check_pr_branch_match emits false when PR ebuild and Widevine match"
    assert_contains "${out}" \
        "already up to date on origin/custom/chrome;" \
        "check_pr_branch_match passes normalized branch label"
    assert_contains "${out}" "skipping clone and update." \
        "check_pr_branch_match logs skip message"

    : > "${gh_out}"
    out="$(
        # shellcheck source=.scripts/check-chrome-upstream.sh
        source "${SCRIPT_DIR}/check-chrome-upstream.sh"
        pr_branch_list_ebuilds() { printf 'google-chrome-131.0.0.1.ebuild\n'; }
        pr_branch_run_capture_stderr() { return 128; }
        GITHUB_OUTPUT="${gh_out}" PR_BRANCH="auto-update/google-chrome" \
            check_pr_branch_match "google-chrome-131.0.0.1.ebuild" 2>&1
    )"
    assert_eq "should_update=true" "$(cat "${gh_out}")" \
        "check_pr_branch_match emits true when Manifest read fails"
    assert_contains "${out}" \
        "Warning: failed to read Manifest on origin/auto-update/google-chrome" \
        "check_pr_branch_match logs Manifest read failure"
    assert_contains "${out}" "(exit 128)" \
        "check_pr_branch_match includes exit status on Manifest read failure"
}

test_check_chrome_upstream_source_stubs_and_helpers
test_check_chrome_upstream_emit_should_update_direct
test_check_chrome_upstream_widevine_is_up_to_date_direct
test_check_chrome_upstream_check_widevine_manifest_direct
test_check_chrome_upstream_parse_args_direct
test_check_chrome_upstream_fetch_upstream_ebuilds_direct
test_check_chrome_upstream_list_local_ebuilds_direct
test_check_chrome_upstream_pr_branch_match_direct
echo "All check-chrome-upstream helper tests passed."
