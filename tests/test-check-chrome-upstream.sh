#!/usr/bin/env bash
# Offline unit tests for .scripts/check-chrome-upstream.sh.

set -euo pipefail

TESTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${TESTS_DIR}/.." && pwd)"
SCRIPT_DIR="${REPO_ROOT}/.scripts"
REAL_GIT="$(command -v git)"

# shellcheck source=tests/lib/assert.sh
source "${TESTS_DIR}/lib/assert.sh"
# shellcheck source=tests/lib/git-helpers.sh
source "${TESTS_DIR}/lib/git-helpers.sh"
# shellcheck source=tests/lib/mock-curl.sh
source "${TESTS_DIR}/lib/mock-curl.sh"
# shellcheck source=tests/lib/mock-gh.sh
source "${TESTS_DIR}/lib/mock-gh.sh"
# shellcheck source=tests/lib/mock-git.sh
source "${TESTS_DIR}/lib/mock-git.sh"

TMP_DIR="$(mktemp --directory)"
trap 'rm --force --recursive "${TMP_DIR}"' EXIT

setup_check_chrome_upstream_work() {
    local work="${1}"
    local origin_dir="${work}/origin.git"
    local repo_dir="${work}/repo"
    local bin_dir="${work}/bin"
    local chrome_dir="${repo_dir}/www-client/google-chrome"

    mkdir --parents "${bin_dir}"
    install_mock_curl "${bin_dir}"
    init_test_repo_with_origin "${repo_dir}" "${origin_dir}"

    printf '%s\n' "widevine-binary-v1" > "${work}/wv.so"
    local wv_b2 wv_dist wv_line
    wv_b2="$(b2sum "${work}/wv.so" | awk '{print $1}')"
    wv_dist="libwidevinecdm-${wv_b2:0:16}.so"
    wv_line="$(expected_dist_line "${work}/wv.so" "${wv_dist}")"

    mkdir --parents "${chrome_dir}"
    printf 'EAPI=8\n' > "${chrome_dir}/google-chrome-130.0.0.1.ebuild"
    printf '%s\n' "${wv_line}" > "${chrome_dir}/Manifest"
    git -C "${repo_dir}" add --all
    git -C "${repo_dir}" commit --message="initial" --quiet
    git -C "${repo_dir}" push --quiet origin main

    git -C "${repo_dir}" checkout --quiet -b "auto-update/google-chrome"
    rm --force "${chrome_dir}/google-chrome-130.0.0.1.ebuild"
    printf 'EAPI=8\n' > "${chrome_dir}/google-chrome-131.0.0.1.ebuild"
    printf '%s\n' "${wv_line}" > "${chrome_dir}/Manifest"
    git -C "${repo_dir}" add --all
    git -C "${repo_dir}" commit --message="pr bump" --quiet
    git -C "${repo_dir}" push --quiet origin "auto-update/google-chrome"
    git -C "${repo_dir}" checkout --quiet main
    git -C "${repo_dir}" branch -D "auto-update/google-chrome" >/dev/null

    install_mock_gh "${bin_dir}"
}

run_check_chrome_upstream() {
    local repo_dir="${1}"
    local bin_dir="${2}"
    local gh_log="${3}"
    local gh_out="${4}"
    shift 4

    local -a unset_args=()
    local -a env_args=(
        "GH_LOG=${gh_log}"
        "GITHUB_EVENT_NAME=schedule"
        "GITHUB_OUTPUT=${gh_out}"
        "NET_CURL_RETRIES=0"
        "NET_RETRY_DELAY=0"
        "PATH=${bin_dir}:${PATH}"
    )
    if [[ "${1:-}" == "--unset-event" ]]; then
        unset_args=(--unset=GITHUB_EVENT_NAME)
        env_args=(
            "GH_LOG=${gh_log}"
            "GITHUB_OUTPUT=${gh_out}"
            "NET_CURL_RETRIES=0"
            "NET_RETRY_DELAY=0"
            "PATH=${bin_dir}:${PATH}"
        )
        shift
    fi

    : > "${gh_out}"
    (
        cd "${repo_dir}"
        env "${unset_args[@]}" "${env_args[@]}" "$@" \
            "${SCRIPT_DIR}/check-chrome-upstream.sh" 2>&1
    )
}

test_check_chrome_upstream_help() {
    local check_help
    local flag
    local rc

    for flag in --help -h; do
        rc=0
        check_help="$(
            "${SCRIPT_DIR}/check-chrome-upstream.sh" "${flag}" 2>&1
        )" || rc="${?}"
        assert_eq "0" "${rc}" "check-chrome-upstream.sh ${flag} exits 0"
        assert_contains "${check_help}" "GH_TOKEN" \
            "check-chrome-upstream.sh ${flag} documents GH_TOKEN"
        assert_contains "${check_help}" "GITHUB_EVENT_NAME=schedule" \
            "check-chrome-upstream.sh ${flag} documents schedule gate"
        assert_contains "${check_help}" "GITHUB_EVENT_NAME" \
            "check-chrome-upstream.sh ${flag} documents GITHUB_EVENT_NAME"
        assert_contains "${check_help}" "GITHUB_OUTPUT" \
            "check-chrome-upstream.sh ${flag} documents GITHUB_OUTPUT"
        assert_contains "${check_help}" "GITHUB_REPOSITORY" \
            "check-chrome-upstream.sh ${flag} documents GITHUB_REPOSITORY"
        assert_contains "${check_help}" "GITHUB_SERVER_URL" \
            "check-chrome-upstream.sh ${flag} documents GITHUB_SERVER_URL"
        assert_contains "${check_help}" "PR_BRANCH" \
            "check-chrome-upstream.sh ${flag} documents PR_BRANCH"
        assert_contains "${check_help}" "auto-update/google-chrome" \
            "check-chrome-upstream.sh ${flag} documents default PR_BRANCH"
        assert_contains "${check_help}" "Widevine" \
            "check-chrome-upstream.sh ${flag} documents Widevine check"
        assert_contains "${check_help}" "WIDEVINE_URL" \
            "check-chrome-upstream.sh ${flag} documents WIDEVINE_URL"
    done
}

test_check_chrome_upstream_manual_and_fallbacks() {
    local work="${TMP_DIR}/check-chrome-fallbacks"
    local repo_dir="${work}/repo"
    local bin_dir="${work}/bin"
    local gh_log="${work}/gh.log"
    local gh_out="${work}/github_output"
    local output

    setup_check_chrome_upstream_work "${work}"

    # 1. Manual run skips API call and sets should_update=true
    : > "${gh_log}"
    output="$(
        run_check_chrome_upstream "${repo_dir}" "${bin_dir}" \
            "${gh_log}" "${gh_out}" \
            GITHUB_EVENT_NAME="workflow_dispatch"
    )"
    assert_eq "should_update=true" "$(cat "${gh_out}")" \
        "manual run emits should_update=true"
    assert_eq "" "$(cat "${gh_log}")" "manual run skips gh api"

    # 1b. Unset GITHUB_EVENT_NAME uses non-empty fallback label
    : > "${gh_log}"
    output="$(
        run_check_chrome_upstream "${repo_dir}" "${bin_dir}" \
            "${gh_log}" "${gh_out}" \
            --unset-event
    )"
    assert_eq "should_update=true" "$(cat "${gh_out}")" \
        "unset event emits should_update=true"
    assert_contains "${output}" \
        "Manual run (local); proceeding with full sync." \
        "unset event logs non-empty local label"
    assert_not_contains "${output}" "Manual run ()" \
        "unset event does not print empty parens"

    # 2. Scheduled run with API failure retries then falls back
    : > "${gh_log}"
    output="$(
        run_check_chrome_upstream "${repo_dir}" "${bin_dir}" \
            "${gh_log}" "${gh_out}" \
            MOCK_GH_FAIL=1 \
            NET_GH_RETRIES=2
    )"
    assert_eq "should_update=true" "$(cat "${gh_out}")" \
        "API failure emits should_update=true"
    assert_contains "${output}" "Warning: GitHub API request failed" \
        "API failure logs warning"
    assert_contains "${output}" "falling back to full sync." \
        "API failure logs full sync fallback"
    assert_eq "2" "$(grep --count '^api ' "${gh_log}")" \
        "API failure retries gh api before falling back"

    # 3. Transient gh api failure succeeds on retry and skips update
    local gh_count="${work}/gh-count"
    rm --force "${gh_count}"
    : > "${gh_log}"
    output="$(
        run_check_chrome_upstream "${repo_dir}" "${bin_dir}" \
            "${gh_log}" "${gh_out}" \
            CURL_STATIC_BODY="widevine-binary-v1" \
            MOCK_GH_COUNT_FILE="${gh_count}" \
            MOCK_GH_FAIL_COUNT=1 \
            MOCK_GH_OUT="google-chrome-130.0.0.1.ebuild" \
            NET_GH_RETRIES=2 \
            WIDEVINE_URL="https://example.invalid/libwidevinecdm.so"
    )"
    assert_eq "should_update=false" "$(cat "${gh_out}")" \
        "transient gh api failure recovers on retry"
    assert_eq "2" "$(cat "${gh_count}")" \
        "transient gh api failure retries once"

    # 4. Scheduled run with empty API output falls back to should_update=true
    output="$(
        run_check_chrome_upstream "${repo_dir}" "${bin_dir}" \
            "${gh_log}" "${gh_out}" \
            MOCK_GH_OUT=""
    )"
    assert_eq "should_update=true" "$(cat "${gh_out}")" \
        "empty API response emits should_update=true"
    assert_contains "${output}" "No upstream google-chrome ebuilds" \
        "empty API response logs warning"
    assert_contains "${output}" "falling back to full sync." \
        "empty API response logs full sync fallback"
}

test_check_chrome_upstream_local_and_widevine_drift() {
    local work="${TMP_DIR}/check-chrome-local-drift"
    local repo_dir="${work}/repo"
    local bin_dir="${work}/bin"
    local gh_log="${work}/gh.log"
    local gh_out="${work}/github_output"
    local wv_url="https://example.invalid/libwidevinecdm.so"
    local output

    setup_check_chrome_upstream_work "${work}"

    # 1. Scheduled run matching local ebuilds and Widevine skips update
    output="$(
        run_check_chrome_upstream "${repo_dir}" "${bin_dir}" \
            "${gh_log}" "${gh_out}" \
            CURL_STATIC_BODY="widevine-binary-v1" \
            MOCK_GH_OUT="google-chrome-130.0.0.1.ebuild" \
            WIDEVINE_URL="${wv_url}"
    )"
    assert_eq "should_update=false" "$(cat "${gh_out}")" \
        "matching local ebuild and Widevine emits should_update=false"

    # 2. Scheduled run with matching ebuilds but same-size Widevine drift
    output="$(
        run_check_chrome_upstream "${repo_dir}" "${bin_dir}" \
            "${gh_log}" "${gh_out}" \
            CURL_STATIC_BODY="widevine-binary-v2" \
            MOCK_GH_OUT="google-chrome-130.0.0.1.ebuild" \
            WIDEVINE_URL="${wv_url}"
    )"
    assert_eq "should_update=true" "$(cat "${gh_out}")" \
        "same-size Widevine drift emits should_update=true"
    assert_contains "${output}" \
        "Widevine checksum changed; proceeding with full sync." \
        "same-size Widevine drift logs checksum change"
}

test_check_chrome_upstream_pr_branch_matching() {
    local work="${TMP_DIR}/check-chrome-pr-branch"
    local repo_dir="${work}/repo"
    local bin_dir="${work}/bin"
    local gh_log="${work}/gh.log"
    local gh_out="${work}/github_output"
    local repo_slug="compact-orb/automatic-journey"
    local wv_url="https://example.invalid/libwidevinecdm.so"
    local output

    setup_check_chrome_upstream_work "${work}"

    # 1. Scheduled run matching open PR branch and Widevine skips update
    output="$(
        run_check_chrome_upstream "${repo_dir}" "${bin_dir}" \
            "${gh_log}" "${gh_out}" \
            CURL_STATIC_BODY="widevine-binary-v1" \
            GITHUB_REPOSITORY="${repo_slug}" \
            MOCK_GH_OUT="google-chrome-131.0.0.1.ebuild" \
            MOCK_GH_PR_OUT="42" \
            WIDEVINE_URL="${wv_url}"
    )"
    assert_eq "should_update=false" "$(cat "${gh_out}")" \
        "matching PR branch and Widevine emits should_update=false"
    assert_contains "${output}" "origin/auto-update/google-chrome" \
        "PR branch match logs branch name"

    # 2. Scheduled run matching PR branch but drifted Widevine triggers update
    output="$(
        run_check_chrome_upstream "${repo_dir}" "${bin_dir}" \
            "${gh_log}" "${gh_out}" \
            CURL_STATIC_BODY="widevine-binary-v2" \
            GITHUB_REPOSITORY="${repo_slug}" \
            MOCK_GH_OUT="google-chrome-131.0.0.1.ebuild" \
            MOCK_GH_PR_OUT="42" \
            WIDEVINE_URL="${wv_url}"
    )"
    assert_eq "should_update=true" "$(cat "${gh_out}")" \
        "PR branch with drifted Widevine emits should_update=true"
    assert_contains "${output}" \
        "Widevine checksum changed relative to" \
        "PR branch Widevine drift logs checksum change"
    assert_contains "${output}" "origin/auto-update/google-chrome" \
        "PR branch Widevine drift logs branch name"

    # 3. Scheduled run with newer upstream triggers update
    output="$(
        run_check_chrome_upstream "${repo_dir}" "${bin_dir}" \
            "${gh_log}" "${gh_out}" \
            GITHUB_REPOSITORY="${repo_slug}" \
            MOCK_GH_OUT="google-chrome-132.0.0.1.ebuild" \
            MOCK_GH_PR_OUT="42"
    )"
    assert_eq "should_update=true" "$(cat "${gh_out}")" \
        "newer upstream emits should_update=true"

    # 4. Orphaned PR branch (no open PR) triggers update even on version match
    output="$(
        run_check_chrome_upstream "${repo_dir}" "${bin_dir}" \
            "${gh_log}" "${gh_out}" \
            CURL_STATIC_BODY="widevine-binary-v1" \
            GITHUB_REPOSITORY="${repo_slug}" \
            MOCK_GH_OUT="google-chrome-131.0.0.1.ebuild" \
            MOCK_GH_PR_OUT="" \
            WIDEVINE_URL="${wv_url}"
    )"
    assert_eq "should_update=true" "$(cat "${gh_out}")" \
        "orphaned PR branch emits should_update=true"

    # 5. API failure during open PR lookup logs warning and triggers update
    output="$(
        run_check_chrome_upstream "${repo_dir}" "${bin_dir}" \
            "${gh_log}" "${gh_out}" \
            CURL_STATIC_BODY="widevine-binary-v1" \
            GITHUB_REPOSITORY="${repo_slug}" \
            MOCK_GH_OUT="google-chrome-131.0.0.1.ebuild" \
            MOCK_GH_PR_FAIL=1 \
            WIDEVINE_URL="${wv_url}"
    )"
    assert_eq "should_update=true" "$(cat "${gh_out}")" \
        "open PR API failure emits should_update=true"
    assert_contains "${output}" "Warning:" \
        "open PR API failure logs warning"
}

test_check_chrome_upstream_widevine_errors_and_missing_manifest() {
    local work="${TMP_DIR}/check-chrome-widevine-errors"
    local repo_dir="${work}/repo"
    local bin_dir="${work}/bin"
    local gh_log="${work}/gh.log"
    local gh_out="${work}/github_output"
    local repo_slug="compact-orb/automatic-journey"
    local wv_url="https://example.invalid/libwidevinecdm.so"
    local output

    setup_check_chrome_upstream_work "${work}"

    # 1. Failing WIDEVINE_URL fetch falls back without claiming checksum drift
    output="$(
        run_check_chrome_upstream "${repo_dir}" "${bin_dir}" \
            "${gh_log}" "${gh_out}" \
            CURL_SHOULD_FAIL=1 \
            MOCK_GH_OUT="google-chrome-130.0.0.1.ebuild" \
            WIDEVINE_URL="${wv_url}"
    )"
    assert_eq "should_update=true" "$(cat "${gh_out}")" \
        "Widevine fetch failure emits should_update=true"
    assert_contains "${output}" "Warning: Failed to fetch" \
        "Widevine fetch failure logs warning"
    assert_contains "${output}" \
        "Widevine check failed; falling back to full sync." \
        "Widevine fetch failure logs fallback message"
    assert_not_contains "${output}" "Widevine checksum changed" \
        "Widevine fetch failure does not claim checksum changed"

    # 2. Non-HTTPS WIDEVINE_URL falls back without claiming checksum drift
    local bad_wv_url="http://example.invalid/libwidevinecdm.so"
    output="$(
        run_check_chrome_upstream "${repo_dir}" "${bin_dir}" \
            "${gh_log}" "${gh_out}" \
            MOCK_GH_OUT="google-chrome-130.0.0.1.ebuild" \
            WIDEVINE_URL="${bad_wv_url}"
    )"
    assert_eq "should_update=true" "$(cat "${gh_out}")" \
        "non-HTTPS WIDEVINE_URL emits should_update=true"
    assert_contains "${output}" \
        "Warning: WIDEVINE_URL must use https://: ${bad_wv_url};" \
        "non-HTTPS WIDEVINE_URL logs warning with URL"
    assert_contains "${output}" \
        "Widevine check failed; falling back to full sync." \
        "non-HTTPS WIDEVINE_URL logs fallback message"
    assert_not_contains "${output}" "Widevine checksum changed" \
        "non-HTTPS WIDEVINE_URL does not claim checksum changed"

    # 3. Failing WIDEVINE_URL fetch on PR branch match logs PR fallback
    output="$(
        run_check_chrome_upstream "${repo_dir}" "${bin_dir}" \
            "${gh_log}" "${gh_out}" \
            CURL_SHOULD_FAIL=1 \
            GITHUB_REPOSITORY="${repo_slug}" \
            MOCK_GH_OUT="google-chrome-131.0.0.1.ebuild" \
            MOCK_GH_PR_OUT="42" \
            WIDEVINE_URL="${wv_url}"
    )"
    assert_eq "should_update=true" "$(cat "${gh_out}")" \
        "PR branch Widevine fetch failure emits should_update=true"
    assert_contains "${output}" \
        "Widevine check failed relative to origin/auto-update/google-chrome" \
        "PR branch Widevine fetch failure logs fallback message"
    assert_not_contains "${output}" "Widevine checksum changed" \
        "PR branch Widevine fetch failure does not claim checksum changed"

    # 4. Missing Manifest entry logs missing-entry message
    : > "${repo_dir}/www-client/google-chrome/Manifest"
    output="$(
        run_check_chrome_upstream "${repo_dir}" "${bin_dir}" \
            "${gh_log}" "${gh_out}" \
            MOCK_GH_OUT="google-chrome-130.0.0.1.ebuild" \
            WIDEVINE_URL="${wv_url}"
    )"
    assert_eq "should_update=true" "$(cat "${gh_out}")" \
        "missing Widevine Manifest entry emits should_update=true"
    assert_contains "${output}" \
        "Widevine Manifest entry missing; proceeding with full sync." \
        "missing Widevine Manifest entry logs missing-entry message"
    assert_not_contains "${output}" "Widevine checksum changed" \
        "missing Widevine Manifest entry does not claim checksum changed"

    # 5. Legacy bare libwidevinecdm.so entry triggers full sync as missing
    local legacy_wv_line
    legacy_wv_line="$(expected_dist_line "${work}/wv.so" "libwidevinecdm.so")"
    printf '%s\n' "${legacy_wv_line}" \
        > "${repo_dir}/www-client/google-chrome/Manifest"
    output="$(
        run_check_chrome_upstream "${repo_dir}" "${bin_dir}" \
            "${gh_log}" "${gh_out}" \
            CURL_STATIC_BODY="widevine-binary-v1" \
            MOCK_GH_OUT="google-chrome-130.0.0.1.ebuild" \
            WIDEVINE_URL="${wv_url}"
    )"
    assert_eq "should_update=true" "$(cat "${gh_out}")" \
        "legacy bare Widevine Manifest entry emits should_update=true"
    assert_contains "${output}" \
        "Widevine Manifest entry missing; proceeding with full sync." \
        "legacy bare Widevine Manifest entry logs missing-entry message"
}

test_check_chrome_upstream_custom_pr_branch_normalization() {
    local work="${TMP_DIR}/check-chrome-custom-pr"
    local repo_dir="${work}/repo"
    local bin_dir="${work}/bin"
    local gh_log="${work}/gh.log"
    local gh_out="${work}/github_output"
    local repo_slug="compact-orb/automatic-journey"
    local wv_url="https://example.invalid/libwidevinecdm.so"
    local output

    setup_check_chrome_upstream_work "${work}"

    push_pr_branch_ebuild "${repo_dir}" "custom/chrome-bump" \
        "www-client/google-chrome" \
        "google-chrome-130.0.0.1.ebuild" \
        "google-chrome-133.0.0.1.ebuild"

    # 1. Custom PR_BRANCH matching upstream ebuild and Widevine skips update
    : > "${gh_log}"
    output="$(
        run_check_chrome_upstream "${repo_dir}" "${bin_dir}" \
            "${gh_log}" "${gh_out}" \
            CURL_STATIC_BODY="widevine-binary-v1" \
            GITHUB_REPOSITORY="${repo_slug}" \
            MOCK_GH_OUT="google-chrome-133.0.0.1.ebuild" \
            MOCK_GH_PR_OUT="99" \
            PR_BRANCH="custom/chrome-bump" \
            WIDEVINE_URL="${wv_url}"
    )"
    assert_eq "should_update=false" "$(cat "${gh_out}")" \
        "custom PR_BRANCH match emits should_update=false"
    assert_contains "${output}" "origin/custom/chrome-bump" \
        "custom PR_BRANCH match logs normalized branch name"
    assert_contains "$(cat "${gh_log}")" "--head custom/chrome-bump" \
        "custom PR_BRANCH queries open PR with custom head branch"

    # 2. refs/heads/-prefixed PR_BRANCH normalizes cleanly
    : > "${gh_log}"
    output="$(
        run_check_chrome_upstream "${repo_dir}" "${bin_dir}" \
            "${gh_log}" "${gh_out}" \
            CURL_STATIC_BODY="widevine-binary-v1" \
            GITHUB_REPOSITORY="${repo_slug}" \
            MOCK_GH_OUT="google-chrome-133.0.0.1.ebuild" \
            MOCK_GH_PR_OUT="99" \
            PR_BRANCH="refs/heads/custom/chrome-bump" \
            WIDEVINE_URL="${wv_url}"
    )"
    assert_eq "should_update=false" "$(cat "${gh_out}")" \
        "refs/heads/ PR_BRANCH match emits should_update=false"
    assert_contains "${output}" "origin/custom/chrome-bump" \
        "refs/heads/ PR_BRANCH logs normalized branch name"
    assert_not_contains "${output}" "refs/heads/" \
        "refs/heads/ PR_BRANCH strips prefix from logs"

    # 3. origin/-prefixed PR_BRANCH normalizes cleanly
    : > "${gh_log}"
    output="$(
        run_check_chrome_upstream "${repo_dir}" "${bin_dir}" \
            "${gh_log}" "${gh_out}" \
            CURL_STATIC_BODY="widevine-binary-v1" \
            GITHUB_REPOSITORY="${repo_slug}" \
            MOCK_GH_OUT="google-chrome-133.0.0.1.ebuild" \
            MOCK_GH_PR_OUT="99" \
            PR_BRANCH="origin/custom/chrome-bump" \
            WIDEVINE_URL="${wv_url}"
    )"
    assert_eq "should_update=false" "$(cat "${gh_out}")" \
        "origin/ PR_BRANCH match emits should_update=false"
    assert_contains "${output}" "origin/custom/chrome-bump" \
        "origin/ PR_BRANCH logs normalized branch name"
    assert_not_contains "${output}" "origin/origin/" \
        "origin/ PR_BRANCH strips duplicate origin/ prefix"

    # 4. Custom PR_BRANCH with drifted Widevine logs custom branch name
    output="$(
        run_check_chrome_upstream "${repo_dir}" "${bin_dir}" \
            "${gh_log}" "${gh_out}" \
            CURL_STATIC_BODY="widevine-binary-v2" \
            GITHUB_REPOSITORY="${repo_slug}" \
            MOCK_GH_OUT="google-chrome-133.0.0.1.ebuild" \
            MOCK_GH_PR_OUT="99" \
            PR_BRANCH="origin/custom/chrome-bump" \
            WIDEVINE_URL="${wv_url}"
    )"
    assert_eq "should_update=true" "$(cat "${gh_out}")" \
        "custom PR_BRANCH Widevine drift emits should_update=true"
    assert_contains "${output}" \
        "Widevine checksum changed relative to origin/custom/chrome-bump;" \
        "custom PR_BRANCH Widevine drift logs normalized branch name"

    # 5. Prefix-only PR_BRANCH skips PR lookup and triggers full sync
    : > "${gh_log}"
    output="$(
        run_check_chrome_upstream "${repo_dir}" "${bin_dir}" \
            "${gh_log}" "${gh_out}" \
            GITHUB_REPOSITORY="${repo_slug}" \
            MOCK_GH_OUT="google-chrome-133.0.0.1.ebuild" \
            MOCK_GH_PR_OUT="99" \
            PR_BRANCH="origin/"
    )"
    assert_eq "should_update=true" "$(cat "${gh_out}")" \
        "prefix-only PR_BRANCH emits should_update=true"
    assert_not_contains "$(cat "${gh_log}")" "pr list" \
        "prefix-only PR_BRANCH skips open PR lookup"
}

test_check_chrome_upstream_pr_branch_manifest_read_errors() {
    local work="${TMP_DIR}/check-chrome-manifest-read"
    local repo_dir="${work}/repo"
    local bin_dir="${work}/bin"
    local gh_log="${work}/gh.log"
    local gh_out="${work}/github_output"
    local repo_slug="compact-orb/automatic-journey"
    local wv_url="https://example.invalid/libwidevinecdm.so"
    local output

    setup_check_chrome_upstream_work "${work}"
    install_mock_git "${bin_dir}" "${REAL_GIT}"

    # 1. Failing git show on PR branch replays stderr and avoids missing-entry
    output="$(
        run_check_chrome_upstream "${repo_dir}" "${bin_dir}" \
            "${gh_log}" "${gh_out}" \
            CURL_STATIC_BODY="widevine-binary-v1" \
            GITHUB_REPOSITORY="${repo_slug}" \
            MOCK_GH_OUT="google-chrome-131.0.0.1.ebuild" \
            MOCK_GH_PR_OUT="42" \
            MOCK_GIT_FAIL_MSG="fatal: unable to fetch blob for Manifest" \
            MOCK_GIT_FAIL_SUBS="show" \
            WIDEVINE_URL="${wv_url}"
    )"
    assert_eq "should_update=true" "$(cat "${gh_out}")" \
        "PR branch git show failure emits should_update=true"
    assert_contains "${output}" "fatal: unable to fetch blob for Manifest" \
        "PR branch git show failure replays git stderr"
    assert_contains "${output}" \
        "Warning: failed to read Manifest on origin/auto-update/google-chrome" \
        "PR branch git show failure logs Manifest read warning"
    assert_contains "${output}" "(exit 128)" \
        "PR branch git show failure logs exit status"
    assert_not_contains "${output}" "Widevine Manifest entry missing" \
        "PR branch git show failure does not report missing Widevine entry"

    # 2. PR branch Manifest without Widevine entry still logs missing-entry
    output="$(
        run_check_chrome_upstream "${repo_dir}" "${bin_dir}" \
            "${gh_log}" "${gh_out}" \
            CURL_STATIC_BODY="widevine-binary-v1" \
            GITHUB_REPOSITORY="${repo_slug}" \
            MOCK_GH_OUT="google-chrome-131.0.0.1.ebuild" \
            MOCK_GH_PR_OUT="42" \
            MOCK_GIT_EMPTY_SUBS="show" \
            WIDEVINE_URL="${wv_url}"
    )"
    assert_eq "should_update=true" "$(cat "${gh_out}")" \
        "PR branch missing Widevine entry emits should_update=true"
    assert_contains "${output}" \
        "Widevine Manifest entry missing on origin/auto-update/google-chrome" \
        "PR branch missing Widevine entry logs missing-entry message"
    assert_not_contains "${output}" "failed to read Manifest" \
        "PR branch missing Widevine entry does not log Manifest read error"
}

test_check_chrome_upstream_git_show_retries() {
    local work="${TMP_DIR}/check-chrome-show-retry"
    local repo_dir="${work}/repo"
    local bin_dir="${work}/bin"
    local gh_log="${work}/gh.log"
    local gh_out="${work}/github_output"
    local state_dir="${work}/git-state"
    local sub_tmp="${work}/tmp"
    local repo_slug="compact-orb/automatic-journey"
    local wv_url="https://example.invalid/libwidevinecdm.so"
    local output=""

    setup_check_chrome_upstream_work "${work}"
    install_mock_git "${bin_dir}" "${REAL_GIT}"
    mkdir --parents "${sub_tmp}"

    # 1. Transient promisor git show failure retries and recovers
    output="$(
        run_check_chrome_upstream "${repo_dir}" "${bin_dir}" \
            "${gh_log}" "${gh_out}" \
            CURL_STATIC_BODY="widevine-binary-v1" \
            GITHUB_REPOSITORY="${repo_slug}" \
            MOCK_GH_OUT="google-chrome-131.0.0.1.ebuild" \
            MOCK_GH_PR_OUT="42" \
            MOCK_GIT_FAIL_MSG="fatal: unable to access promisor remote" \
            MOCK_GIT_FAIL_ONCE_SUBS="show" \
            MOCK_GIT_STATE_DIR="${state_dir}" \
            NET_GIT_RETRIES=3 \
            TMPDIR="${sub_tmp}" \
            WIDEVINE_URL="${wv_url}"
    )"
    assert_eq "should_update=false" "$(cat "${gh_out}")" \
        "transient git show failure recovers to should_update=false"
    assert_eq "2" "$(cat "${state_dir}/show")" \
        "transient git show failure retries once before succeeding"
    assert_eq "" "$(find "${sub_tmp}" -mindepth 1)" \
        "check-chrome-upstream.sh leaves no temp files on recovery"

    # 2. Persistent git show failure exhausts retries and falls back
    rm --force --recursive "${state_dir}"
    output="$(
        run_check_chrome_upstream "${repo_dir}" "${bin_dir}" \
            "${gh_log}" "${gh_out}" \
            CURL_STATIC_BODY="widevine-binary-v1" \
            GITHUB_REPOSITORY="${repo_slug}" \
            MOCK_GH_OUT="google-chrome-131.0.0.1.ebuild" \
            MOCK_GH_PR_OUT="42" \
            MOCK_GIT_FAIL_MSG="fatal: unable to access promisor remote" \
            MOCK_GIT_FAIL_SUBS="show" \
            MOCK_GIT_STATE_DIR="${state_dir}" \
            NET_GIT_RETRIES=3 \
            TMPDIR="${sub_tmp}" \
            WIDEVINE_URL="${wv_url}"
    )"
    assert_eq "should_update=true" "$(cat "${gh_out}")" \
        "persistent git show failure falls back to should_update=true"
    assert_eq "3" "$(cat "${state_dir}/show")" \
        "persistent git show failure retries NET_GIT_RETRIES times"
    assert_contains "${output}" "Warning: git show failed" \
        "persistent git show failure uses git show retry label"
    assert_contains "${output}" "fatal: unable to access promisor remote" \
        "persistent git show failure replays git stderr"
    assert_contains "${output}" \
        "Warning: failed to read Manifest on origin/auto-update/google-chrome" \
        "persistent git show failure logs Manifest warning"
    assert_eq "" "$(find "${sub_tmp}" -mindepth 1)" \
        "check-chrome-upstream.sh leaves no temp files on failure"
}

test_check_chrome_upstream_source_guard() {
    local sub_tmp="${TMP_DIR}/check-chrome-source-tmp"
    local caller_dir="${TMP_DIR}/check-chrome-caller-cwd"
    local guard_out

    mkdir --parents "${sub_tmp}" "${caller_dir}"

    guard_out="$(
        TMPDIR="${sub_tmp}" bash -c '
            cd "'"${caller_dir}"'"
            SCRIPT_DIR="/caller/scripts"
            REPO_ROOT="/caller/repo"
            source "'"${SCRIPT_DIR}/check-chrome-upstream.sh"'"
            printf "e=%s|nullglob=%s|trap=%s|sd=%s|rr=%s|pwd=%s\n" \
                "$([[ $- == *e* ]] && echo on || echo off)" \
                "$(shopt -q nullglob && echo on || echo off)" \
                "$(trap -p EXIT)" \
                "${SCRIPT_DIR}" \
                "${REPO_ROOT}" \
                "${PWD}"
        '
    )"
    local expected="e=off|nullglob=off|trap="
    expected+="|sd=/caller/scripts|rr=/caller/repo|pwd=${caller_dir}"
    assert_eq "${expected}" "${guard_out}" \
        "sourcing check-chrome-upstream.sh leaves state intact"
    assert_eq "" "$(find "${sub_tmp}" -mindepth 1)" \
        "sourcing check-chrome-upstream.sh creates no temporary files"

    guard_out="$(
        bash -c '
            set -euo pipefail
            widevine_manifest_entry() { printf "stub-wv\n"; }
            net_retry() { printf "stub-net-retry\n"; }
            source "'"${SCRIPT_DIR}/check-chrome-upstream.sh"'"
            widevine_manifest_entry
            net_retry
            for fn in \
                _pr_branch_normalize \
                pr_branch_list_ebuilds \
                pr_branch_run_capture_stderr \
                pr_branch_git; do
                declare -F "${fn}" >/dev/null
            done
            printf "pr-helpers-ok\n"
        '
    )"
    assert_eq "$(printf 'stub-wv\nstub-net-retry\npr-helpers-ok')" \
        "${guard_out}" \
        "sourcing check-chrome-upstream.sh preserves stubs and loads pr lib"
}

test_check_chrome_upstream_helpers_direct() {
    local work="${TMP_DIR}/check-chrome-direct"
    local sub_tmp="${work}/tmp"
    local gh_out="${work}/github_output"
    local wv_line="DIST libwidevinecdm-0123456789abcdef.so 10 BLAKE2B aa"
    local out=""
    local rc=0

    mkdir --parents "${sub_tmp}"

    # 1. Direct unit tests for emit_should_update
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

    # 2. Direct unit tests for widevine_is_up_to_date
    rc=0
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

    # 3. Direct unit tests for check_widevine_manifest
    local manifest_text
    manifest_text="$(printf 'DIST other.tar.gz 1\n%s\n' "${wv_line}")"
    local seen_file="${work}/seen-wv-line"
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

    local case_rc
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

    # 4. Direct unit tests for parse_args
    out="$(
        # shellcheck source=.scripts/check-chrome-upstream.sh
        source "${SCRIPT_DIR}/check-chrome-upstream.sh"
        parse_args
        printf 'help=%d\n' "${SHOW_HELP}"
    )"
    assert_eq "help=0" "${out}" "parse_args with no args keeps SHOW_HELP=0"

    local flag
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

    rc=0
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

    # 5. Direct unit tests for fetch_upstream_ebuilds
    out="$(
        # shellcheck source=.scripts/check-chrome-upstream.sh
        source "${SCRIPT_DIR}/check-chrome-upstream.sh"
        net_gh() {
            printf 'google-chrome-132.0.0.1.ebuild\n'
            printf 'google-chrome-130.0.0.1.ebuild\n'
        }
        fetch_upstream_ebuilds
    )"
    local expected_upstream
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

    # 6. Direct unit tests for list_local_ebuilds
    local local_dir="${work}/local-ebuilds"
    mkdir --parents "${local_dir}"
    : > "${local_dir}/google-chrome-131.0.0.1.ebuild"
    : > "${local_dir}/google-chrome-130.0.0.1.ebuild"
    : > "${local_dir}/Manifest"
    out="$(
        # shellcheck source=.scripts/check-chrome-upstream.sh
        source "${SCRIPT_DIR}/check-chrome-upstream.sh"
        list_local_ebuilds "${local_dir}"
    )"
    local expected_local
    expected_local="$(
        printf '%s\n%s' \
            "google-chrome-130.0.0.1.ebuild" \
            "google-chrome-131.0.0.1.ebuild"
    )"
    assert_eq "${expected_local}" "${out}" \
        "list_local_ebuilds lists sorted chrome ebuilds only"

    local empty_local="${work}/empty-ebuilds"
    mkdir --parents "${empty_local}"
    out="$(
        # shellcheck source=.scripts/check-chrome-upstream.sh
        source "${SCRIPT_DIR}/check-chrome-upstream.sh"
        list_local_ebuilds "${empty_local}"
        printf 'ng=%s\n' "$(shopt -q nullglob && echo on || echo off)"
    )"
    assert_eq "ng=off" "${out}" \
        "list_local_ebuilds handles empty dir without leaking nullglob"

    # 7. Direct unit tests for check_pr_branch_match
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

test_check_chrome_upstream_help
test_check_chrome_upstream_manual_and_fallbacks
test_check_chrome_upstream_local_and_widevine_drift
test_check_chrome_upstream_pr_branch_matching
test_check_chrome_upstream_widevine_errors_and_missing_manifest
test_check_chrome_upstream_custom_pr_branch_normalization
test_check_chrome_upstream_pr_branch_manifest_read_errors
test_check_chrome_upstream_git_show_retries
test_check_chrome_upstream_source_guard
test_check_chrome_upstream_helpers_direct
echo "All check-chrome-upstream tests passed."
