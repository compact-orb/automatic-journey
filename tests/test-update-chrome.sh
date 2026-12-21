#!/usr/bin/env bash
# Offline unit tests for Chrome updater scripts and workflow.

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

TMP_DIR="$(mktemp --directory)"
trap 'rm --force --recursive "${TMP_DIR}"' EXIT

write_upstream_chrome_fixture() {
    local upstream_dir="${1}"
    local version="${2}"

    mkdir --parents "${upstream_dir}"
    cat << 'EOF' > "${upstream_dir}/metadata.xml"
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE pkgmetadata SYSTEM "https://www.gentoo.org/dtd/metadata.dtd">
<pkgmetadata>
	<maintainer type="project">
		<email>chromium@gentoo.org</email>
		<name>Chromium in Gentoo Project</name>
	</maintainer>
</pkgmetadata>
EOF

    cat << 'EOF' > "${upstream_dir}/google-chrome-${version}.ebuild"
# Copyright 2026 Gentoo Authors
EAPI=8

KEYWORDS="-* ~amd64"
SRC_URI="
	https://dl.google.com/linux/chrome/deb/pool/main/g/${MY_PN}/${MY_P}_amd64.deb
"

pkg_nofetch() {
	eerror "Please wait 24 hours and sync your tree before reporting."
}

pkg_pretend() {
	# Protect against people using autounmask overzealously
	use amd64 || use arm64 || die "${PN} only works on (amd64, arm64)."
}

src_install() {
	echo "upstream"
}
EOF

    printf 'DIST google-chrome-stable_%s-1_amd64.deb 1024 %s\n' \
        "${version}" "BLAKE2B deadbeef SHA512 cafebabe" \
        > "${upstream_dir}/Manifest"
}

test_chrome_rejects_http_widevine_url() {
    local work="${TMP_DIR}/http-reject"
    local upstream_dir="${work}/upstream"
    local overlay_dir="${work}/overlay"
    local before_manifest

    write_upstream_chrome_fixture "${upstream_dir}" "130.0.0.1"
    mkdir --parents "${overlay_dir}"
    printf 'DIST libwidevinecdm.so 10 BLAKE2B 11 SHA512 22\n' \
        > "${overlay_dir}/Manifest"
    before_manifest="$(cat "${overlay_dir}/Manifest")"

    if "${SCRIPT_DIR}/update-chrome.sh" \
        --refresh-widevine \
        "${upstream_dir}" \
        "${overlay_dir}" \
        "http://127.0.0.1:1/libwidevinecdm.so" >/dev/null 2>&1; then
        fail "update-chrome.sh should reject plain http:// WIDEVINE_URL"
    fi
    assert_eq "${before_manifest}" "$(cat "${overlay_dir}/Manifest")" \
        "Manifest unchanged on http:// URL"
}

test_chrome_offline_render_and_rewrites() {
    local work="${TMP_DIR}/render"
    local bin_dir="${work}/bin"
    local upstream_dir="${work}/upstream"
    local overlay_dir="${work}/overlay"
    local rendered="${overlay_dir}/google-chrome-130.0.6723.58.ebuild"

    install_mock_curl "${bin_dir}"
    write_upstream_chrome_fixture "${upstream_dir}" "130.0.6723.58"

    CURL_STATIC_BODY="mock-widevine-binary" \
    PATH="${bin_dir}:${PATH}" \
        "${SCRIPT_DIR}/update-chrome.sh" \
        "${upstream_dir}" \
        "${overlay_dir}" \
        "https://example.invalid/libwidevinecdm.so" >/dev/null

    if [[ ! -f "${rendered}" ]]; then
        fail "update-chrome.sh did not write rendered ebuild"
    fi
    bash -n "${rendered}"

    local ebuild_text
    ebuild_text="$(cat "${rendered}")"
    assert_not_contains "${ebuild_text}" "CHROME_OS_UA" \
        "rendered ebuild removes undefined CHROME_OS_UA"
    assert_contains "${ebuild_text}" 'CHROME_USER_AGENT="${chrome_ua}"' \
        "rendered ebuild defines CHROME_USER_AGENT"
    assert_contains "${ebuild_text}" 'Chrome/${PV%%.*}.0.0.0' \
        "rendered ebuild includes Chrome PV expansion"
    assert_contains "${ebuild_text}" 'KEYWORDS="-* amd64"' \
        "rendered ebuild rewrites KEYWORDS"
    assert_contains "${ebuild_text}" 'sync the automatic-journey overlay' \
        "rendered ebuild rewrites pkg_nofetch"
    assert_not_contains "${ebuild_text}" 'arm64' \
        "rendered ebuild drops arm64 from pkg_pretend"
    assert_contains "${ebuild_text}" \
        'use amd64 || die "${PN} only works on amd64."' \
        "rendered ebuild has amd64-only pkg_pretend"

    local meta_text
    meta_text="$(cat "${overlay_dir}/metadata.xml")"
    assert_not_contains "${meta_text}" 'chromium@gentoo.org' \
        "metadata.xml removes Gentoo maintainer"
    assert_contains "${meta_text}" \
        '<email>compact-orb@compact-orb.ovh</email>' \
        "metadata.xml sets Compact Orb email"
    assert_contains "${meta_text}" '<name>Compact Orb</name>' \
        "metadata.xml sets Compact Orb name"
    assert_contains "$(cat "${overlay_dir}/Manifest")" \
        "DIST libwidevinecdm.so " \
        "Manifest records libwidevinecdm.so"
}

test_chrome_idempotent_rerun() {
    local work="${TMP_DIR}/idempotent"
    local bin_dir="${work}/bin"
    local upstream_dir="${work}/upstream"
    local overlay_dir="${work}/overlay"
    local rerun_out

    install_mock_curl "${bin_dir}"
    write_upstream_chrome_fixture "${upstream_dir}" "130.0.6723.58"

    CURL_STATIC_BODY="mock-widevine-binary" \
    PATH="${bin_dir}:${PATH}" \
        "${SCRIPT_DIR}/update-chrome.sh" \
        "${upstream_dir}" \
        "${overlay_dir}" \
        "https://example.invalid/libwidevinecdm.so" >/dev/null

    rerun_out="$(
        CURL_STATIC_BODY="mock-widevine-binary" \
        PATH="${bin_dir}:${PATH}" \
            "${SCRIPT_DIR}/update-chrome.sh" \
            "${upstream_dir}" \
            "${overlay_dir}" \
            "https://example.invalid/libwidevinecdm.so"
    )"
    assert_eq "Google Chrome is already up to date." "${rerun_out}" \
        "update-chrome.sh early-exits on unchanged rerun"
}

test_chrome_fails_on_missing_maintainer() {
    local work="${TMP_DIR}/bad-meta"
    local bin_dir="${work}/bin"
    local upstream_dir="${work}/upstream"
    local overlay_dir="${work}/overlay"

    install_mock_curl "${bin_dir}"
    write_upstream_chrome_fixture "${upstream_dir}" "130.0.6723.58"
    printf '<?xml version="1.0" encoding="UTF-8"?>\n<pkgmetadata/>\n' \
        > "${upstream_dir}/metadata.xml"

    if CURL_STATIC_BODY="mock-widevine-binary" \
        PATH="${bin_dir}:${PATH}" \
            "${SCRIPT_DIR}/update-chrome.sh" \
            "${upstream_dir}" \
            "${overlay_dir}" \
            "https://example.invalid/libwidevinecdm.so" >/dev/null 2>&1; then
        fail "update-chrome.sh should fail fast on missing maintainer block"
    fi
}

test_chrome_detects_same_size_widevine_drift() {
    local work="${TMP_DIR}/widevine-same-size-drift"
    local bin_dir="${work}/bin"
    local upstream_dir="${work}/upstream"
    local overlay_dir="${work}/overlay"
    local curl_log="${work}/curl.log"
    local before_manifest after_manifest

    install_mock_curl "${bin_dir}"
    write_upstream_chrome_fixture "${upstream_dir}" "131.0.0.1"

    CURL_LOG="${curl_log}" \
    CURL_STATIC_BODY="widevine-binary-v1" \
    NET_CURL_RETRIES=0 \
    NET_RETRY_DELAY=0 \
    PATH="${bin_dir}:${PATH}" \
        "${SCRIPT_DIR}/update-chrome.sh" \
        "${upstream_dir}" \
        "${overlay_dir}" \
        "https://example.invalid/libwidevinecdm.so" >/dev/null 2>&1

    before_manifest="$(cat "${overlay_dir}/Manifest")"
    : > "${curl_log}"

    # Same byte length as widevine-binary-v1, unchanged Chrome ebuild
    CURL_LOG="${curl_log}" \
    CURL_STATIC_BODY="widevine-binary-v2" \
    NET_CURL_RETRIES=0 \
    NET_RETRY_DELAY=0 \
    PATH="${bin_dir}:${PATH}" \
        "${SCRIPT_DIR}/update-chrome.sh" \
        "${upstream_dir}" \
        "${overlay_dir}" \
        "https://example.invalid/libwidevinecdm.so" >/dev/null 2>&1

    after_manifest="$(cat "${overlay_dir}/Manifest")"
    assert_not_contains "$(cat "${curl_log}")" \
        "HEAD https://example.invalid/libwidevinecdm.so" \
        "update-chrome.sh does not use HEAD Content-Length shortcut"
    assert_contains "$(cat "${curl_log}")" \
        "GET https://example.invalid/libwidevinecdm.so" \
        "update-chrome.sh always downloads libwidevinecdm.so to hash"
    if [[ "${before_manifest}" == "${after_manifest}" ]]; then
        fail "same-size Widevine binary drift must update Manifest"
    fi

    local expected_wv
    printf '%s\n' "widevine-binary-v2" > "${work}/expected-wv.so"
    expected_wv="$(
        expected_dist_line "${work}/expected-wv.so" "libwidevinecdm.so"
    )"
    assert_contains "${after_manifest}" "${expected_wv}" \
        "Manifest records updated hashes for same-size Widevine binary"
}

test_chrome_prunes_obsolete_ebuilds() {
    local work="${TMP_DIR}/prune"
    local bin_dir="${work}/bin"
    local upstream_dir="${work}/upstream"
    local overlay_dir="${work}/overlay"
    local obsolete="${overlay_dir}/google-chrome-129.0.0.1.ebuild"
    local current="${overlay_dir}/google-chrome-132.0.0.1.ebuild"
    local output

    install_mock_curl "${bin_dir}"
    write_upstream_chrome_fixture "${upstream_dir}" "132.0.0.1"
    mkdir --parents "${overlay_dir}"
    printf 'EAPI=8\n' > "${obsolete}"

    output="$(
        CURL_STATIC_BODY="mock-widevine-binary" \
        PATH="${bin_dir}:${PATH}" \
            "${SCRIPT_DIR}/update-chrome.sh" \
            "${upstream_dir}" \
            "${overlay_dir}" \
            "https://example.invalid/libwidevinecdm.so"
    )"

    assert_contains "${output}" \
        "Removing obsolete ebuild: google-chrome-129.0.0.1.ebuild" \
        "pruning logs removed ebuild"
    if [[ -e "${obsolete}" ]]; then
        fail "update-chrome.sh did not prune obsolete ebuild"
    fi
    if [[ ! -f "${current}" ]]; then
        fail "update-chrome.sh did not install current ebuild"
    fi
}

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
    local wv_line
    wv_line="$(expected_dist_line "${work}/wv.so" "libwidevinecdm.so")"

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

    cat << 'EOF' > "${bin_dir}/gh"
#!/usr/bin/env bash
set -euo pipefail
printf '%s\n' "${*}" >> "${GH_LOG}"
if [[ "${1:-}" == "pr" && "${2:-}" == "list" ]]; then
    if [[ "${MOCK_GH_PR_FAIL:-0}" == "1" ]]; then
        exit 1
    fi
    if [[ -n "${MOCK_GH_PR_OUT:-}" ]]; then
        printf '%s\n' "${MOCK_GH_PR_OUT}"
    fi
    exit 0
fi
if [[ "${MOCK_GH_FAIL:-0}" == "1" ]]; then
    exit 1
fi
if [[ "${MOCK_GH_FAIL_COUNT:-0}" -gt 0 && -n "${MOCK_GH_COUNT_FILE:-}" ]]
then
    count=0
    if [[ -f "${MOCK_GH_COUNT_FILE}" ]]; then
        count="$(cat "${MOCK_GH_COUNT_FILE}")"
    fi
    count=$(( count + 1 ))
    printf '%s\n' "${count}" > "${MOCK_GH_COUNT_FILE}"
    if (( count <= MOCK_GH_FAIL_COUNT )); then
        exit 1
    fi
fi
if [[ -n "${MOCK_GH_OUT:-}" ]]; then
    printf '%s\n' "${MOCK_GH_OUT}"
fi
EOF
    chmod +x "${bin_dir}/gh"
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
    : > "${gh_out}"
    output="$(
        cd "${repo_dir}"
        GH_LOG="${gh_log}" \
        GITHUB_EVENT_NAME="workflow_dispatch" \
        GITHUB_OUTPUT="${gh_out}" \
        PATH="${bin_dir}:${PATH}" \
            "${SCRIPT_DIR}/check-chrome-upstream.sh" 2>&1
    )"
    assert_eq "should_update=true" "$(cat "${gh_out}")" \
        "manual run emits should_update=true"
    assert_eq "" "$(cat "${gh_log}")" "manual run skips gh api"

    # 1b. Unset GITHUB_EVENT_NAME uses non-empty fallback label
    : > "${gh_log}"
    : > "${gh_out}"
    output="$(
        cd "${repo_dir}"
        env --unset=GITHUB_EVENT_NAME \
            GH_LOG="${gh_log}" \
            GITHUB_OUTPUT="${gh_out}" \
            PATH="${bin_dir}:${PATH}" \
            "${SCRIPT_DIR}/check-chrome-upstream.sh" 2>&1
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
    : > "${gh_out}"
    output="$(
        cd "${repo_dir}"
        GH_LOG="${gh_log}" \
        GITHUB_EVENT_NAME="schedule" \
        GITHUB_OUTPUT="${gh_out}" \
        MOCK_GH_FAIL=1 \
        NET_GH_RETRIES=2 \
        NET_RETRY_DELAY=0 \
        PATH="${bin_dir}:${PATH}" \
            "${SCRIPT_DIR}/check-chrome-upstream.sh" 2>&1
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
    : > "${gh_out}"
    output="$(
        cd "${repo_dir}"
        CURL_STATIC_BODY="widevine-binary-v1" \
        GH_LOG="${gh_log}" \
        GITHUB_EVENT_NAME="schedule" \
        GITHUB_OUTPUT="${gh_out}" \
        MOCK_GH_COUNT_FILE="${gh_count}" \
        MOCK_GH_FAIL_COUNT=1 \
        MOCK_GH_OUT="google-chrome-130.0.0.1.ebuild" \
        NET_CURL_RETRIES=0 \
        NET_GH_RETRIES=2 \
        NET_RETRY_DELAY=0 \
        PATH="${bin_dir}:${PATH}" \
        WIDEVINE_URL="https://example.invalid/libwidevinecdm.so" \
            "${SCRIPT_DIR}/check-chrome-upstream.sh" 2>&1
    )"
    assert_eq "should_update=false" "$(cat "${gh_out}")" \
        "transient gh api failure recovers on retry"
    assert_eq "2" "$(cat "${gh_count}")" \
        "transient gh api failure retries once"

    # 4. Scheduled run with empty API output falls back to should_update=true
    : > "${gh_out}"
    output="$(
        cd "${repo_dir}"
        GH_LOG="${gh_log}" \
        GITHUB_EVENT_NAME="schedule" \
        GITHUB_OUTPUT="${gh_out}" \
        MOCK_GH_OUT="" \
        PATH="${bin_dir}:${PATH}" \
            "${SCRIPT_DIR}/check-chrome-upstream.sh" 2>&1
    )"
    assert_eq "should_update=true" "$(cat "${gh_out}")" \
        "empty API response emits should_update=true"
    assert_contains "${output}" "No upstream google-chrome ebuilds" \
        "empty API response logs warning"
    assert_contains "${output}" "falling back to full sync." \
        "empty API response logs full sync fallback"
}

test_chrome_helper_help_and_missing_mirror_dir() {
    local check_help
    local fetch_help
    local missing_dir="${TMP_DIR}/nonexistent-gentoo-mirror"
    local output
    local rc=0

    check_help="$("${SCRIPT_DIR}/check-chrome-upstream.sh" --help)"
    assert_contains "${check_help}" "GITHUB_EVENT_NAME=schedule" \
        "check-chrome-upstream.sh --help documents schedule gate"

    fetch_help="$("${SCRIPT_DIR}/fetch-chrome-tree.sh" --help)"
    assert_contains "${fetch_help}" "GENTOO_MIRROR_URL" \
        "fetch-chrome-tree.sh --help documents GENTOO_MIRROR_URL"

    output="$("${SCRIPT_DIR}/fetch-chrome-tree.sh" "${missing_dir}" 2>&1)" ||
        rc="${?}"
    assert_eq "1" "${rc}" "fetch-chrome-tree.sh missing mirror_dir exits 1"
    assert_contains "${output}" "Error: Mirror directory does not exist:" \
        "fetch-chrome-tree.sh reports missing mirror_dir cleanly"
    assert_not_contains "${output}" "No such file or directory" \
        "fetch-chrome-tree.sh avoids raw shell cd error"
}

test_check_chrome_upstream_matching_and_updates() {
    local work="${TMP_DIR}/check-chrome-match"
    local repo_dir="${work}/repo"
    local bin_dir="${work}/bin"
    local gh_log="${work}/gh.log"
    local gh_out="${work}/github_output"
    local output

    setup_check_chrome_upstream_work "${work}"

    # 1. Scheduled run matching local ebuilds and Widevine skips update
    : > "${gh_out}"
    output="$(
        cd "${repo_dir}"
        CURL_STATIC_BODY="widevine-binary-v1" \
        GH_LOG="${gh_log}" \
        GITHUB_EVENT_NAME="schedule" \
        GITHUB_OUTPUT="${gh_out}" \
        MOCK_GH_OUT="google-chrome-130.0.0.1.ebuild" \
        NET_CURL_RETRIES=0 \
        NET_RETRY_DELAY=0 \
        PATH="${bin_dir}:${PATH}" \
        WIDEVINE_URL="https://example.invalid/libwidevinecdm.so" \
            "${SCRIPT_DIR}/check-chrome-upstream.sh" 2>&1
    )"
    assert_eq "should_update=false" "$(cat "${gh_out}")" \
        "matching local ebuild and Widevine emits should_update=false"

    # 2. Scheduled run with matching ebuilds but same-size Widevine drift
    : > "${gh_out}"
    output="$(
        cd "${repo_dir}"
        CURL_STATIC_BODY="widevine-binary-v2" \
        GH_LOG="${gh_log}" \
        GITHUB_EVENT_NAME="schedule" \
        GITHUB_OUTPUT="${gh_out}" \
        MOCK_GH_OUT="google-chrome-130.0.0.1.ebuild" \
        NET_CURL_RETRIES=0 \
        NET_RETRY_DELAY=0 \
        PATH="${bin_dir}:${PATH}" \
        WIDEVINE_URL="https://example.invalid/libwidevinecdm.so" \
            "${SCRIPT_DIR}/check-chrome-upstream.sh" 2>&1
    )"
    assert_eq "should_update=true" "$(cat "${gh_out}")" \
        "same-size Widevine drift emits should_update=true"
    assert_contains "${output}" \
        "Widevine checksum changed; proceeding with full sync." \
        "same-size Widevine drift logs checksum change"

    # 3. Scheduled run matching open PR branch and Widevine skips update
    : > "${gh_out}"
    output="$(
        cd "${repo_dir}"
        CURL_STATIC_BODY="widevine-binary-v1" \
        GH_LOG="${gh_log}" \
        GITHUB_EVENT_NAME="schedule" \
        GITHUB_OUTPUT="${gh_out}" \
        GITHUB_REPOSITORY="compact-orb/automatic-journey" \
        MOCK_GH_OUT="google-chrome-131.0.0.1.ebuild" \
        MOCK_GH_PR_OUT="42" \
        NET_CURL_RETRIES=0 \
        NET_RETRY_DELAY=0 \
        PATH="${bin_dir}:${PATH}" \
        WIDEVINE_URL="https://example.invalid/libwidevinecdm.so" \
            "${SCRIPT_DIR}/check-chrome-upstream.sh" 2>&1
    )"
    assert_eq "should_update=false" "$(cat "${gh_out}")" \
        "matching PR branch and Widevine emits should_update=false"
    assert_contains "${output}" "origin/auto-update/google-chrome" \
        "PR branch match logs branch name"

    # 4. Scheduled run matching PR branch but drifted Widevine triggers update
    : > "${gh_out}"
    output="$(
        cd "${repo_dir}"
        CURL_STATIC_BODY="widevine-binary-v2" \
        GH_LOG="${gh_log}" \
        GITHUB_EVENT_NAME="schedule" \
        GITHUB_OUTPUT="${gh_out}" \
        GITHUB_REPOSITORY="compact-orb/automatic-journey" \
        MOCK_GH_OUT="google-chrome-131.0.0.1.ebuild" \
        MOCK_GH_PR_OUT="42" \
        NET_CURL_RETRIES=0 \
        NET_RETRY_DELAY=0 \
        PATH="${bin_dir}:${PATH}" \
        WIDEVINE_URL="https://example.invalid/libwidevinecdm.so" \
            "${SCRIPT_DIR}/check-chrome-upstream.sh" 2>&1
    )"
    assert_eq "should_update=true" "$(cat "${gh_out}")" \
        "PR branch with drifted Widevine emits should_update=true"
    assert_contains "${output}" \
        "Widevine checksum changed relative to" \
        "PR branch Widevine drift logs checksum change"
    assert_contains "${output}" "origin/auto-update/google-chrome" \
        "PR branch Widevine drift logs branch name"

    # 5. Scheduled run with newer upstream triggers update
    : > "${gh_out}"
    output="$(
        cd "${repo_dir}"
        GH_LOG="${gh_log}" \
        GITHUB_EVENT_NAME="schedule" \
        GITHUB_OUTPUT="${gh_out}" \
        GITHUB_REPOSITORY="compact-orb/automatic-journey" \
        MOCK_GH_OUT="google-chrome-132.0.0.1.ebuild" \
        MOCK_GH_PR_OUT="42" \
        PATH="${bin_dir}:${PATH}" \
            "${SCRIPT_DIR}/check-chrome-upstream.sh" 2>&1
    )"
    assert_eq "should_update=true" "$(cat "${gh_out}")" \
        "newer upstream emits should_update=true"

    # 6. Orphaned PR branch (no open PR) triggers update even on version match
    : > "${gh_out}"
    output="$(
        cd "${repo_dir}"
        CURL_STATIC_BODY="widevine-binary-v1" \
        GH_LOG="${gh_log}" \
        GITHUB_EVENT_NAME="schedule" \
        GITHUB_OUTPUT="${gh_out}" \
        GITHUB_REPOSITORY="compact-orb/automatic-journey" \
        MOCK_GH_OUT="google-chrome-131.0.0.1.ebuild" \
        MOCK_GH_PR_OUT="" \
        NET_CURL_RETRIES=0 \
        NET_RETRY_DELAY=0 \
        PATH="${bin_dir}:${PATH}" \
        WIDEVINE_URL="https://example.invalid/libwidevinecdm.so" \
            "${SCRIPT_DIR}/check-chrome-upstream.sh" 2>&1
    )"
    assert_eq "should_update=true" "$(cat "${gh_out}")" \
        "orphaned PR branch emits should_update=true"

    # 7. API failure during open PR lookup logs warning and triggers update
    : > "${gh_out}"
    output="$(
        cd "${repo_dir}"
        CURL_STATIC_BODY="widevine-binary-v1" \
        GH_LOG="${gh_log}" \
        GITHUB_EVENT_NAME="schedule" \
        GITHUB_OUTPUT="${gh_out}" \
        GITHUB_REPOSITORY="compact-orb/automatic-journey" \
        MOCK_GH_OUT="google-chrome-131.0.0.1.ebuild" \
        MOCK_GH_PR_FAIL=1 \
        NET_CURL_RETRIES=0 \
        NET_RETRY_DELAY=0 \
        PATH="${bin_dir}:${PATH}" \
        WIDEVINE_URL="https://example.invalid/libwidevinecdm.so" \
            "${SCRIPT_DIR}/check-chrome-upstream.sh" 2>&1
    )"
    assert_eq "should_update=true" "$(cat "${gh_out}")" \
        "open PR API failure emits should_update=true"
    assert_contains "${output}" "Warning:" \
        "open PR API failure logs warning"

    # 8. Failing WIDEVINE_URL fetch falls back without claiming checksum drift
    : > "${gh_out}"
    output="$(
        cd "${repo_dir}"
        CURL_SHOULD_FAIL=1 \
        GH_LOG="${gh_log}" \
        GITHUB_EVENT_NAME="schedule" \
        GITHUB_OUTPUT="${gh_out}" \
        MOCK_GH_OUT="google-chrome-130.0.0.1.ebuild" \
        NET_CURL_RETRIES=0 \
        NET_RETRY_DELAY=0 \
        PATH="${bin_dir}:${PATH}" \
        WIDEVINE_URL="https://example.invalid/libwidevinecdm.so" \
            "${SCRIPT_DIR}/check-chrome-upstream.sh" 2>&1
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

    # 9. Non-HTTPS WIDEVINE_URL falls back without claiming checksum drift
    : > "${gh_out}"
    output="$(
        cd "${repo_dir}"
        GH_LOG="${gh_log}" \
        GITHUB_EVENT_NAME="schedule" \
        GITHUB_OUTPUT="${gh_out}" \
        MOCK_GH_OUT="google-chrome-130.0.0.1.ebuild" \
        PATH="${bin_dir}:${PATH}" \
        WIDEVINE_URL="http://example.invalid/libwidevinecdm.so" \
            "${SCRIPT_DIR}/check-chrome-upstream.sh" 2>&1
    )"
    assert_eq "should_update=true" "$(cat "${gh_out}")" \
        "non-HTTPS WIDEVINE_URL emits should_update=true"
    assert_contains "${output}" "Warning: WIDEVINE_URL must use https://" \
        "non-HTTPS WIDEVINE_URL logs warning"
    assert_contains "${output}" \
        "Widevine check failed; falling back to full sync." \
        "non-HTTPS WIDEVINE_URL logs fallback message"
    assert_not_contains "${output}" "Widevine checksum changed" \
        "non-HTTPS WIDEVINE_URL does not claim checksum changed"

    # 10. Failing WIDEVINE_URL fetch on PR branch match logs PR fallback
    : > "${gh_out}"
    output="$(
        cd "${repo_dir}"
        CURL_SHOULD_FAIL=1 \
        GH_LOG="${gh_log}" \
        GITHUB_EVENT_NAME="schedule" \
        GITHUB_OUTPUT="${gh_out}" \
        GITHUB_REPOSITORY="compact-orb/automatic-journey" \
        MOCK_GH_OUT="google-chrome-131.0.0.1.ebuild" \
        MOCK_GH_PR_OUT="42" \
        NET_CURL_RETRIES=0 \
        NET_RETRY_DELAY=0 \
        PATH="${bin_dir}:${PATH}" \
        WIDEVINE_URL="https://example.invalid/libwidevinecdm.so" \
            "${SCRIPT_DIR}/check-chrome-upstream.sh" 2>&1
    )"
    assert_eq "should_update=true" "$(cat "${gh_out}")" \
        "PR branch Widevine fetch failure emits should_update=true"
    assert_contains "${output}" \
        "Widevine check failed relative to origin/auto-update/google-chrome" \
        "PR branch Widevine fetch failure logs fallback message"
    assert_not_contains "${output}" "Widevine checksum changed" \
        "PR branch Widevine fetch failure does not claim checksum changed"

    # 11. Missing Manifest entry logs missing-entry message
    local saved_manifest
    saved_manifest="$(cat "${repo_dir}/www-client/google-chrome/Manifest")"
    : > "${repo_dir}/www-client/google-chrome/Manifest"
    : > "${gh_out}"
    output="$(
        cd "${repo_dir}"
        GH_LOG="${gh_log}" \
        GITHUB_EVENT_NAME="schedule" \
        GITHUB_OUTPUT="${gh_out}" \
        MOCK_GH_OUT="google-chrome-130.0.0.1.ebuild" \
        PATH="${bin_dir}:${PATH}" \
        WIDEVINE_URL="https://example.invalid/libwidevinecdm.so" \
            "${SCRIPT_DIR}/check-chrome-upstream.sh" 2>&1
    )"
    printf '%s\n' "${saved_manifest}" \
        > "${repo_dir}/www-client/google-chrome/Manifest"
    assert_eq "should_update=true" "$(cat "${gh_out}")" \
        "missing Widevine Manifest entry emits should_update=true"
    assert_contains "${output}" \
        "Widevine Manifest entry missing; proceeding with full sync." \
        "missing Widevine Manifest entry logs missing-entry message"
    assert_not_contains "${output}" "Widevine checksum changed" \
        "missing Widevine Manifest entry does not claim checksum changed"
}

install_mock_chrome_tree_tools() {
    local bin_dir="${1}"
    local root_oid="${2}"
    local www_oid="${3}"
    local chrome_oid="${4}"
    local bad_oid="0000000000000000000000000000000000000000"
    local root_json www_json

    root_json="$(
        printf '{"truncated":false,"tree":[{"mode":"040000",'
        printf '"type":"tree","sha":"%s","path":"www-client"}]}' \
            "${www_oid}"
    )"
    www_json="$(
        printf '{"truncated":false,"tree":[{"mode":"040000",'
        printf '"type":"tree","sha":"%s","path":"google-chrome"}]}' \
            "${chrome_oid}"
    )"

    cat << EOF > "${bin_dir}/gh"
#!/usr/bin/env bash
set -euo pipefail
endpoint="\${2:-}"
case "\${GH_MODE:-ok}" in
    ok)
        if [[ "\${endpoint}" == *"${root_oid}" ]]; then
            printf '%s\n' '${root_json}'
        elif [[ "\${endpoint}" == *"${www_oid}" ]]; then
            printf '%s\n' '${www_json}'
        else
            exit 1
        fi
        ;;
    mismatch)
        printf '{"truncated":false,"tree":[{"mode":"040000",'
        printf '"type":"tree","sha":"%s","path":"www-client"}]}\n' \
            "${bad_oid}"
        ;;
    truncated)
        printf '{"truncated":true,"tree":[]}\n'
        ;;
    malformed)
        printf '{"truncated":false,"tree":"not-an-array"}\n'
        ;;
    retry_ok)
        count=0
        if [[ -f "\${GH_COUNT_FILE}" ]]; then
            count="\$(cat "\${GH_COUNT_FILE}")"
        fi
        count=\$(( count + 1 ))
        printf '%s\n' "\${count}" > "\${GH_COUNT_FILE}"
        if (( count == 1 )); then
            exit 1
        fi
        if [[ "\${endpoint}" == *"${root_oid}" ]]; then
            printf '%s\n' '${root_json}'
        elif [[ "\${endpoint}" == *"${www_oid}" ]]; then
            printf '%s\n' '${www_json}'
        else
            exit 1
        fi
        ;;
    api_fail)
        exit 1
        ;;
    *)
        exit 1
        ;;
esac
EOF
    chmod +x "${bin_dir}/gh"

    cat << EOF > "${bin_dir}/git"
#!/usr/bin/env bash
set -euo pipefail
if [[ "\${1:-}" == "verify-commit" ]]; then
    printf 'verify-commit %s\n' "\${2:-}" >> "\${GIT_LOG}"
    exit 0
fi
if [[ "\${1:-}" == "clone" ]]; then
    printf 'clone %s\n' "\${*}" >> "\${GIT_LOG}"
fi
if [[ "\${MOCK_FETCH_FAIL:-0}" == "1" && "\${*}" == *"--stdin"* ]]; then
    printf 'fetch-fail %s\n' "\${*}" >> "\${GIT_LOG}"
    exit 128
fi
exec "${REAL_GIT}" "\${@}"
EOF
    chmod +x "${bin_dir}/git"
}

setup_fetch_chrome_tree_work() {
    local work="${1}"
    local origin_dir="${work}/origin.git"
    local seed_dir="${work}/seed"
    local bin_dir="${work}/bin"
    local root_oid www_oid chrome_oid

    mkdir --parents "${bin_dir}"
    init_test_repo_with_origin "${seed_dir}" "${origin_dir}"
    git -C "${origin_dir}" config uploadpack.allowFilter true
    git -C "${origin_dir}" config uploadpack.allowAnySHA1InWant true

    mkdir --parents "${seed_dir}/www-client/google-chrome"
    printf 'EAPI=8\n# verified chrome\n' \
        > "${seed_dir}/www-client/google-chrome/google-chrome-130.0.0.1.ebuild"
    printf 'DIST google-chrome.deb 1 BLAKE2B aa SHA512 bb\n' \
        > "${seed_dir}/www-client/google-chrome/Manifest"
    git -C "${seed_dir}" add --all
    git -C "${seed_dir}" commit --message="seed chrome" --quiet
    git -C "${seed_dir}" push --quiet origin main

    root_oid="$(git -C "${origin_dir}" rev-parse 'HEAD^{tree}')"
    www_oid="$(git -C "${origin_dir}" rev-parse 'HEAD:www-client')"
    chrome_oid="$(
        git -C "${origin_dir}" rev-parse 'HEAD:www-client/google-chrome'
    )"
    install_mock_chrome_tree_tools \
        "${bin_dir}" "${root_oid}" "${www_oid}" "${chrome_oid}"
}

clone_partial_chrome_mirror() {
    local origin_dir="${1}"
    local mirror_dir="${2}"

    rm --force --recursive "${mirror_dir}"
    "${REAL_GIT}" clone \
        --depth=1 \
        --filter=tree:0 \
        --no-checkout \
        --quiet \
        "file://${origin_dir}" \
        "${mirror_dir}"
}

test_fetch_chrome_tree_verified_and_fail_closed() {
    local work="${TMP_DIR}/fetch-chrome-verify"
    local origin_dir="${work}/origin.git"
    local mirror_dir="${work}/gentoo-mirror"
    local bin_dir="${work}/bin"
    local git_log="${work}/git.log"
    local extracted="${mirror_dir}/www-client/google-chrome"
    local output rc=0

    setup_fetch_chrome_tree_work "${work}"

    # 1. Happy path verifies tree hashes and extracts google-chrome
    clone_partial_chrome_mirror "${origin_dir}" "${mirror_dir}"
    : > "${git_log}"
    GENTOO_MIRROR_URL="file://${origin_dir}" \
    GH_MODE="ok" \
    GIT_LOG="${git_log}" \
    PATH="${bin_dir}:${PATH}" \
        "${SCRIPT_DIR}/fetch-chrome-tree.sh" "${mirror_dir}" >/dev/null
    if [[ ! -f "${extracted}/google-chrome-130.0.0.1.ebuild" ]]; then
        fail "fetch-chrome-tree.sh did not extract chrome ebuild"
    fi
    assert_eq "" "$(cat "${git_log}")" \
        "happy path must not trigger fallback clone"

    # 2. Tree-hash mismatch fails closed without fallback
    clone_partial_chrome_mirror "${origin_dir}" "${mirror_dir}"
    : > "${git_log}"
    rc=0
    output="$(
        GENTOO_MIRROR_URL="file://${origin_dir}" \
        GH_MODE="mismatch" \
        GIT_LOG="${git_log}" \
        PATH="${bin_dir}:${PATH}" \
            "${SCRIPT_DIR}/fetch-chrome-tree.sh" "${mirror_dir}" 2>&1
    )" || rc="${?}"
    assert_eq "1" "${rc}" "tree-hash mismatch exits 1"
    assert_contains "${output}" "Tree hash mismatch" \
        "tree-hash mismatch reports error"
    assert_eq "" "$(cat "${git_log}")" \
        "tree-hash mismatch must not fall back to sparse clone"
    if [[ -e "${extracted}" ]]; then
        fail "tree-hash mismatch must not extract chrome tree"
    fi

    # 3. Truncated JSON fails closed without fallback
    clone_partial_chrome_mirror "${origin_dir}" "${mirror_dir}"
    : > "${git_log}"
    rc=0
    output="$(
        GENTOO_MIRROR_URL="file://${origin_dir}" \
        GH_MODE="truncated" \
        GIT_LOG="${git_log}" \
        PATH="${bin_dir}:${PATH}" \
            "${SCRIPT_DIR}/fetch-chrome-tree.sh" "${mirror_dir}" 2>&1
    )" || rc="${?}"
    assert_eq "1" "${rc}" "truncated JSON exits 1"
    assert_contains "${output}" "truncated or malformed" \
        "truncated JSON reports error"
    assert_eq "" "$(cat "${git_log}")" \
        "truncated JSON must not fall back to sparse clone"

    # 4. Malformed tree JSON fails closed without fallback
    clone_partial_chrome_mirror "${origin_dir}" "${mirror_dir}"
    : > "${git_log}"
    rc=0
    output="$(
        GENTOO_MIRROR_URL="file://${origin_dir}" \
        GH_MODE="malformed" \
        GIT_LOG="${git_log}" \
        PATH="${bin_dir}:${PATH}" \
            "${SCRIPT_DIR}/fetch-chrome-tree.sh" "${mirror_dir}" 2>&1
    )" || rc="${?}"
    assert_eq "1" "${rc}" "malformed JSON exits 1"
    assert_contains "${output}" "truncated or malformed" \
        "malformed JSON reports error"
    assert_eq "" "$(cat "${git_log}")" \
        "malformed JSON must not fall back to sparse clone"

    # 5. Transient gh api failure retries and extracts without fallback
    local gh_count="${work}/gh-tree-count"
    rm --force "${gh_count}"
    clone_partial_chrome_mirror "${origin_dir}" "${mirror_dir}"
    : > "${git_log}"
    GENTOO_MIRROR_URL="file://${origin_dir}" \
    GH_COUNT_FILE="${gh_count}" \
    GH_MODE="retry_ok" \
    GIT_LOG="${git_log}" \
    NET_GH_RETRIES=2 \
    NET_RETRY_DELAY=0 \
    PATH="${bin_dir}:${PATH}" \
        "${SCRIPT_DIR}/fetch-chrome-tree.sh" "${mirror_dir}" >/dev/null 2>&1
    assert_eq "3" "$(cat "${gh_count}")" \
        "fetch-chrome-tree.sh retries transient gh api failure"
    if [[ ! -f "${extracted}/google-chrome-130.0.0.1.ebuild" ]]; then
        fail "retried gh api did not extract chrome ebuild"
    fi
    assert_eq "" "$(cat "${git_log}")" \
        "retried gh api must not trigger fallback clone"
}

test_fetch_chrome_tree_api_fallback() {
    local work="${TMP_DIR}/fetch-chrome-fallback"
    local origin_dir="${work}/origin.git"
    local mirror_dir="${work}/gentoo-mirror"
    local bin_dir="${work}/bin"
    local git_log="${work}/git.log"
    local extracted="${mirror_dir}/www-client/google-chrome"
    local output

    setup_fetch_chrome_tree_work "${work}"
    clone_partial_chrome_mirror "${origin_dir}" "${mirror_dir}"
    : > "${git_log}"

    output="$(
        GENTOO_MIRROR_URL="file://${origin_dir}" \
        GH_MODE="api_fail" \
        GIT_LOG="${git_log}" \
        NET_GH_RETRIES=2 \
        NET_RETRY_DELAY=0 \
        PATH="${bin_dir}:${PATH}" \
            "${SCRIPT_DIR}/fetch-chrome-tree.sh" "${mirror_dir}" 2>&1
    )"
    assert_contains "${output}" "falling back to sparse-checkout clone" \
        "API failure logs fallback warning"
    assert_contains "$(cat "${git_log}")" "--sparse" \
        "API failure runs sparse clone"
    assert_contains "$(cat "${git_log}")" "verify-commit HEAD" \
        "fallback clone verifies commit signature"
    if [[ ! -f "${extracted}/google-chrome-130.0.0.1.ebuild" ]]; then
        fail "fallback_sparse_clone did not check out chrome ebuild"
    fi
}

test_fetch_chrome_tree_fetch_fallback() {
    local work="${TMP_DIR}/fetch-chrome-oid-fallback"
    local origin_dir="${work}/origin.git"
    local mirror_dir="${work}/gentoo-mirror"
    local bin_dir="${work}/bin"
    local git_log="${work}/git.log"
    local extracted="${mirror_dir}/www-client/google-chrome"
    local output

    setup_fetch_chrome_tree_work "${work}"
    clone_partial_chrome_mirror "${origin_dir}" "${mirror_dir}"
    : > "${git_log}"

    output="$(
        GENTOO_MIRROR_URL="file://${origin_dir}" \
        GH_MODE="ok" \
        GIT_LOG="${git_log}" \
        MOCK_FETCH_FAIL=1 \
        NET_GIT_RETRIES=2 \
        NET_RETRY_DELAY=0 \
        PATH="${bin_dir}:${PATH}" \
            "${SCRIPT_DIR}/fetch-chrome-tree.sh" "${mirror_dir}" 2>&1
    )"
    assert_contains "${output}" "Tree OID fetch failed" \
        "failed tree OID fetch logs fallback warning"
    assert_eq "2" "$(grep --count '^fetch-fail ' "${git_log}")" \
        "tree OID fetch retries before falling back"
    assert_contains "$(cat "${git_log}")" "--sparse" \
        "failed tree OID fetch falls back to sparse clone"
    assert_contains "$(cat "${git_log}")" "verify-commit HEAD" \
        "sparse fallback verifies commit signature"
    if [[ ! -f "${extracted}/google-chrome-130.0.0.1.ebuild" ]]; then
        fail "fetch fallback did not check out chrome ebuild"
    fi
}

test_fetch_chrome_tree_retries_and_cleanup() {
    local work="${TMP_DIR}/fetch-chrome-retry-cleanup"
    local origin_dir="${work}/origin.git"
    local mirror_dir="${work}/gentoo-mirror"
    local bin_dir="${work}/bin"
    local fetch_count="${work}/fetch-count"
    local clone_count="${work}/clone-count"
    local env_log="${work}/git-env.log"
    local extracted="${mirror_dir}/www-client/google-chrome"

    setup_fetch_chrome_tree_work "${work}"

    cat << EOF > "${bin_dir}/git"
#!/usr/bin/env bash
set -euo pipefail
if [[ "\${1:-}" == "verify-commit" ]]; then
    exit 0
fi
if [[ "\${*}" == *"--stdin"* ]]; then
    printf 'fetch|prompt=%s|limit=%s|time=%s\n' \
        "\${GIT_TERMINAL_PROMPT:-}" "\${GIT_HTTP_LOW_SPEED_LIMIT:-}" \
        "\${GIT_HTTP_LOW_SPEED_TIME:-}" >> "${env_log}"
    count=0
    if [[ -f "${fetch_count}" ]]; then
        count="\$(cat "${fetch_count}")"
    fi
    count=\$(( count + 1 ))
    printf '%s\n' "\${count}" > "${fetch_count}"
    if (( count == 1 )); then
        cat >/dev/null
        exit 128
    fi
fi
if [[ "\${1:-}" == "clone" ]]; then
    printf 'clone|prompt=%s|limit=%s|time=%s\n' \
        "\${GIT_TERMINAL_PROMPT:-}" "\${GIT_HTTP_LOW_SPEED_LIMIT:-}" \
        "\${GIT_HTTP_LOW_SPEED_TIME:-}" >> "${env_log}"
    count=0
    if [[ -f "${clone_count}" ]]; then
        count="\$(cat "${clone_count}")"
    fi
    count=\$(( count + 1 ))
    printf '%s\n' "\${count}" > "${clone_count}"
    if (( count == 1 )); then
        mkdir --parents "${mirror_dir}"
        printf 'partial\n' > "${mirror_dir}/partial.tmp"
        exit 128
    fi
    if [[ -e "${mirror_dir}" ]]; then
        printf 'Error: partial mirror dir was not cleaned\n' >&2
        exit 99
    fi
fi
exec "${REAL_GIT}" "\${@}"
EOF
    chmod +x "${bin_dir}/git"

    # 1. Transient git fetch --stdin failure retries and re-pipes tree OID
    clone_partial_chrome_mirror "${origin_dir}" "${mirror_dir}"
    rm --force "${fetch_count}" "${env_log}"
    GENTOO_MIRROR_URL="file://${origin_dir}" \
    GH_MODE="ok" \
    NET_GIT_RETRIES=2 \
    NET_RETRY_DELAY=0 \
    PATH="${bin_dir}:${PATH}" \
        "${SCRIPT_DIR}/fetch-chrome-tree.sh" "${mirror_dir}" >/dev/null 2>&1
    assert_eq "2" "$(cat "${fetch_count}")" \
        "fetch-chrome-tree.sh retries git fetch --stdin once"
    assert_contains "$(cat "${env_log}")" "fetch|prompt=0|limit=1000|time=30" \
        "fetch-chrome-tree.sh passes low-speed env vars to git fetch"
    if [[ ! -f "${extracted}/google-chrome-130.0.0.1.ebuild" ]]; then
        fail "retried git fetch --stdin did not extract chrome ebuild"
    fi

    # 2. fallback_sparse_clone cleans partial mirror_dir before retrying
    clone_partial_chrome_mirror "${origin_dir}" "${mirror_dir}"
    rm --force "${clone_count}" "${env_log}"
    GENTOO_MIRROR_URL="file://${origin_dir}" \
    GH_MODE="api_fail" \
    NET_GH_RETRIES=1 \
    NET_GIT_RETRIES=2 \
    NET_RETRY_DELAY=0 \
    PATH="${bin_dir}:${PATH}" \
        "${SCRIPT_DIR}/fetch-chrome-tree.sh" "${mirror_dir}" >/dev/null 2>&1
    assert_eq "2" "$(cat "${clone_count}")" \
        "fallback_sparse_clone retries after cleaning partial mirror dir"
    assert_contains "$(cat "${env_log}")" "clone|prompt=0|limit=1000|time=30" \
        "fallback_sparse_clone passes low-speed env vars to git clone"
    if [[ -e "${mirror_dir}/partial.tmp" ]]; then
        fail "fallback_sparse_clone left partial file from failed attempt"
    fi
    if [[ ! -f "${extracted}/google-chrome-130.0.0.1.ebuild" ]]; then
        fail "retried fallback_sparse_clone did not extract chrome ebuild"
    fi
}

test_update_chrome_workflow() {
    local workflow="${REPO_ROOT}/.github/workflows/update-chrome.yml"
    local py_bin

    if ! py_bin="$(find_yaml_python)"; then
        fail "python3 with PyYAML is required for workflow verification"
    fi

    "${py_bin}" - "${workflow}" << 'EOF'
from pathlib import Path
import sys
import yaml

path = Path(sys.argv[1])
data = yaml.safe_load(path.read_text(encoding="utf-8"))
on_block = data.get("on", data.get(True))
wv_input = on_block["workflow_dispatch"]["inputs"]["refresh_widevine"]
assert wv_input["type"] == "boolean"
assert wv_input["required"] is False
assert wv_input["default"] is False
wv_desc = wv_input["description"].lower()
assert "deprecated" in wv_desc and "no-op" in wv_desc
assert "always" in wv_desc and "libwidevinecdm.so" in wv_input["description"]
jobs = data["jobs"]
assert set(jobs.keys()) == {"update", "open-pr"}

update_job = jobs["update"]
assert update_job["permissions"] == {
    "contents": "read",
    "pull-requests": "read",
}
assert update_job["timeout-minutes"] == 20
assert update_job["outputs"]["has-changes"] == (
    "${{ steps.check-changes.outputs.has-changes }}"
)
u_steps = {s["name"]: s for s in update_job["steps"]}

check_up = u_steps["Check Upstream Chrome Ebuilds"]
assert check_up["run"].strip() == "./.scripts/check-chrome-upstream.sh"

clone_step = u_steps["Clone gentoo-mirror/gentoo Commit"]
assert "source ./.scripts/lib-net.sh" in clone_step["run"]
assert (
    "rm --force --recursive -- /tmp/gentoo-mirror || return"
    in clone_step["run"]
)
assert "net_git clone" in clone_step["run"]
assert "net_retry" in clone_step["run"]

fetch_tree = u_steps["Fetch Verified Chrome Tree"]
assert fetch_tree["run"].strip() == "./.scripts/fetch-chrome-tree.sh"

check_chg = u_steps["Check for Changes"]
assert check_chg["id"] == "check-changes"
assert "git status --porcelain -- www-client/google-chrome" in check_chg["run"]
assert "has-changes=true" in check_chg["run"]
assert "has-changes=false" in check_chg["run"]

install_step = u_steps["Install Validation Tools"]
assert (
    install_step["if"] == "steps.check-changes.outputs.has-changes == 'true'"
)
assert install_step["uses"] == "./.github/actions/install-validation-tools"

val_step = u_steps["Validate Changes"]
assert val_step["if"] == "steps.check-changes.outputs.has-changes == 'true'"
assert val_step["run"].strip() == "./lint.sh"
assert "apt-get" not in val_step["run"]

upload_step = u_steps["Upload Updated Package"]
assert upload_step["if"] == "steps.check-changes.outputs.has-changes == 'true'"
assert upload_step["uses"] == "actions/upload-artifact@v7"

pr_job = jobs["open-pr"]
assert pr_job["needs"] == "update"
assert pr_job["if"] == "needs.update.outputs.has-changes == 'true'"
assert pr_job["timeout-minutes"] == 10
assert pr_job["permissions"] == {
    "contents": "write",
    "pull-requests": "write",
}
p_steps = {s["name"]: s for s in pr_job["steps"]}
assert p_steps["Checkout Repository"]["uses"] == "actions/checkout@v7"
assert p_steps["Download Updated Package"]["uses"] == (
    "actions/download-artifact@v8"
)
restore_run = p_steps["Restore Updated Package"]["run"]
assert "-type l" in restore_run
assert "Artifact directory is empty" in restore_run
pr_run = p_steps["Open Pull Request"]["run"]
assert "./.scripts/github-pr.sh" in pr_run
assert "www-client/google-chrome: update from gentoo-mirror" in pr_run
EOF
}

test_chrome_source_guard_and_deb_filename() {
    local guard_out

    guard_out="$(
        bash -c '
            source "'"${SCRIPT_DIR}"'/update-chrome.sh"
            printf "e=%s|nullglob=%s|trap=%s\n" \
                "$([[ $- == *e* ]] && echo on || echo off)" \
                "$(shopt -q nullglob && echo on || echo off)" \
                "$(trap -p EXIT)"
        '
    )"
    assert_eq "e=off|nullglob=off|trap=" "${guard_out}" \
        "sourcing update-chrome.sh leaves shell options and EXIT trap untouched"

    # shellcheck source=.scripts/update-chrome.sh
    source "${SCRIPT_DIR}/update-chrome.sh"

    assert_eq "google-chrome-stable_130.0.6723.58-1_amd64.deb" \
        "$(chrome_deb_filename "google-chrome-130.0.6723.58.ebuild")" \
        "chrome_deb_filename handles standard ebuild version"
    local rev_ebuild="/tmp/x/google-chrome-130.0.6723.58-r1.ebuild"
    assert_eq "google-chrome-stable_130.0.6723.58-1_amd64.deb" \
        "$(chrome_deb_filename "${rev_ebuild}")" \
        "chrome_deb_filename strips -r1 revision"
    assert_eq "google-chrome-stable_130.0.6723.58-1_amd64.deb" \
        "$(chrome_deb_filename "google-chrome-130.0.6723.58-r12.ebuild")" \
        "chrome_deb_filename strips multi-digit -rN revision"
    assert_eq "130.0.6723.58-r1" \
        "$(extract_version "google-chrome" \
            "google-chrome-130.0.6723.58-r1.ebuild")" \
        "extract_version still preserves -r1 revision"
}

test_chrome_manifest_helpers() {
    local work="${TMP_DIR}/unit-manifest"
    local upstream_deb="${work}/upstream-deb.Manifest"
    local assembled="${work}/assembled.Manifest"
    local count_file="${work}/count.Manifest"
    local wv_line="DIST libwidevinecdm.so 10 BLAKE2B aa SHA512 bb"
    local deb_a="google-chrome-stable_130.0.0.1-1_amd64.deb"
    local deb_b="google-chrome-stable_131.0.0.1-1_amd64.deb"
    local expected

    mkdir --parents "${work}"
    # shellcheck source=.scripts/update-chrome.sh
    source "${SCRIPT_DIR}/update-chrome.sh"

    printf 'DIST %s 20 BLAKE2B cc SHA512 dd\n' "${deb_b}" > "${upstream_deb}"
    printf 'DIST %s 10 BLAKE2B 11 SHA512 22\n' "${deb_a}" >> "${upstream_deb}"
    printf 'DIST %s 10 BLAKE2B 11 SHA512 22\n' "${deb_a}" >> "${upstream_deb}"

    assemble_manifest "${upstream_deb}" "${wv_line}" "${assembled}"
    expected="$(printf '%s\n%s\n%s' \
        "DIST ${deb_a} 10 BLAKE2B 11 SHA512 22" \
        "DIST ${deb_b} 20 BLAKE2B cc SHA512 dd" \
        "${wv_line}")"
    assert_eq "${expected}" "$(cat "${assembled}")" \
        "assemble_manifest sorts and deduplicates entries"

    cat << EOF > "${count_file}"
DIST ${deb_a} 10 BLAKE2B 11 SHA512 22
DIST ${deb_a} 10 BLAKE2B 33 SHA512 44
DIST libwidevinecdm.so 10 BLAKE2B aa SHA512 bb
DIST libwidevinecdm.so.bak 10 BLAKE2B ee SHA512 ff
EBUILD google-chrome-130.0.0.1.ebuild 10 BLAKE2B 55 SHA512 66
EOF
    assert_eq "0" "$(count_manifest_dist_entries "${count_file}" "${deb_b}")" \
        "count_manifest_dist_entries returns 0 for missing entry"
    assert_eq "1" \
        "$(count_manifest_dist_entries "${count_file}" "libwidevinecdm.so")" \
        "count_manifest_dist_entries matches exact DIST name only"
    assert_eq "2" "$(count_manifest_dist_entries "${count_file}" "${deb_a}")" \
        "count_manifest_dist_entries counts duplicate DIST entries"

    local stage_dir="${work}/stage"
    local final_manifest="${stage_dir}/Manifest"
    mkdir --parents "${stage_dir}"
    printf 'EAPI=8\n' > "${stage_dir}/google-chrome-130.0.0.1-r1.ebuild"
    printf 'DIST %s 10 BLAKE2B 11 SHA512 22\n' "${deb_a}" > "${upstream_deb}"

    build_and_validate_manifest \
        "${stage_dir}" "${upstream_deb}" "${wv_line}" "${final_manifest}"

    printf 'DIST %s 10 BLAKE2B 33 SHA512 44\n' "${deb_a}" >> "${upstream_deb}"
    if build_and_validate_manifest \
        "${stage_dir}" "${upstream_deb}" "${wv_line}" "${final_manifest}" \
        2>/dev/null; then
        fail "build_and_validate_manifest should fail on duplicate .deb entry"
    fi

    printf 'DIST %s 10 BLAKE2B 11 SHA512 22\n' "${deb_a}" > "${upstream_deb}"
    if build_and_validate_manifest \
        "${stage_dir}" "${upstream_deb}" "" "${final_manifest}" \
        2>/dev/null; then
        fail "build_and_validate_manifest should fail when Widevine is missing"
    fi
}

test_chrome_stage_metadata_and_ebuild_units() {
    local work="${TMP_DIR}/unit-stage"
    local upstream_dir="${work}/upstream"
    local tmp_dir="${work}/tmp"
    local wv_url="https://example.invalid/libwidevinecdm.so"
    local staged="${tmp_dir}/google-chrome-130.0.6723.58.ebuild"

    mkdir --parents "${tmp_dir}"
    write_upstream_chrome_fixture "${upstream_dir}" "130.0.6723.58"

    # shellcheck source=.scripts/update-chrome.sh
    source "${SCRIPT_DIR}/update-chrome.sh"

    stage_metadata "${upstream_dir}" "${tmp_dir}"
    assert_contains "$(cat "${tmp_dir}/metadata.xml")" \
        '<email>compact-orb@compact-orb.ovh</email>' \
        "stage_metadata writes Compact Orb email"
    assert_not_contains "$(cat "${tmp_dir}/metadata.xml")" \
        'chromium@gentoo.org' \
        "stage_metadata removes Gentoo maintainer"

    local bad_meta_dir="${work}/bad-meta"
    mkdir --parents "${bad_meta_dir}"
    printf '<pkgmetadata/>\n' > "${bad_meta_dir}/metadata.xml"
    if stage_metadata "${bad_meta_dir}" "${tmp_dir}" 2>/dev/null; then
        fail "stage_metadata should return non-zero on missing maintainer"
    fi

    local no_meta_dir="${work}/no-meta"
    mkdir --parents "${no_meta_dir}"
    rm --force "${tmp_dir}/metadata.xml"
    stage_metadata "${no_meta_dir}" "${tmp_dir}"
    if [[ -e "${tmp_dir}/metadata.xml" ]]; then
        fail "stage_metadata should no-op when metadata.xml is absent"
    fi

    stage_ebuild \
        "${upstream_dir}/google-chrome-130.0.6723.58.ebuild" \
        "${staged}" \
        "${wv_url}"
    bash -n "${staged}"
    assert_contains "$(cat "${staged}")" 'KEYWORDS="-* amd64"' \
        "stage_ebuild rewrites KEYWORDS"
    assert_contains "$(cat "${staged}")" "${wv_url}" \
        "stage_ebuild injects WIDEVINE_URL into SRC_URI"
    assert_contains "$(cat "${staged}")" 'upstream_src_install()' \
        "stage_ebuild renames upstream src_install"

    local bad_ebuild="${work}/google-chrome-130.0.0.1.ebuild"
    printf 'EAPI=8\n' > "${bad_ebuild}"
    if stage_ebuild "${bad_ebuild}" "${tmp_dir}/bad.ebuild" "${wv_url}" \
        2>/dev/null; then
        fail "stage_ebuild should return non-zero on unrewritable ebuild"
    fi
}

test_fetch_chrome_tree_sparse_checkout_retry() {
    local work="${TMP_DIR}/fetch-chrome-sparse-retry"
    local origin_dir="${work}/origin.git"
    local mirror_dir="${work}/gentoo-mirror"
    local bin_dir="${work}/bin"
    local sparse_count="${work}/sparse-count"
    local checkout_count="${work}/checkout-count"
    local extracted="${mirror_dir}/www-client/google-chrome"
    local rc=0

    setup_fetch_chrome_tree_work "${work}"

    cat << EOF > "${bin_dir}/git"
#!/usr/bin/env bash
set -euo pipefail
if [[ "\${1:-}" == "verify-commit" ]]; then
    exit 0
fi
if [[ "\${1:-}" == "sparse-checkout" ]]; then
    count=0
    if [[ -f "${sparse_count}" ]]; then
        count="\$(cat "${sparse_count}")"
    fi
    count=\$(( count + 1 ))
    printf '%s\n' "\${count}" > "${sparse_count}"
    if [[ "\${MOCK_SPARSE_FAIL:-0}" == "1" ]] || (( count == 1 )); then
        exit 128
    fi
fi
if [[ "\${1:-}" == "checkout" ]]; then
    count=0
    if [[ -f "${checkout_count}" ]]; then
        count="\$(cat "${checkout_count}")"
    fi
    count=\$(( count + 1 ))
    printf '%s\n' "\${count}" > "${checkout_count}"
fi
exec "${REAL_GIT}" "\${@}"
EOF
    chmod +x "${bin_dir}/git"

    # 1. Transient sparse-checkout failure skips checkout and retries
    clone_partial_chrome_mirror "${origin_dir}" "${mirror_dir}"
    rm --force "${sparse_count}" "${checkout_count}"
    GENTOO_MIRROR_URL="file://${origin_dir}" \
    GH_MODE="api_fail" \
    NET_GH_RETRIES=1 \
    NET_GIT_RETRIES=2 \
    NET_RETRY_DELAY=0 \
    PATH="${bin_dir}:${PATH}" \
        "${SCRIPT_DIR}/fetch-chrome-tree.sh" "${mirror_dir}" >/dev/null 2>&1
    assert_eq "2" "$(cat "${sparse_count}")" \
        "sparse-checkout failure triggers retry"
    assert_eq "1" "$(cat "${checkout_count}")" \
        "failed sparse-checkout stops before net_git checkout"
    if [[ ! -f "${extracted}/google-chrome-130.0.0.1.ebuild" ]]; then
        fail "retried sparse-checkout did not extract chrome ebuild"
    fi

    # 2. Persistent sparse-checkout failure exits non-zero without checkout
    clone_partial_chrome_mirror "${origin_dir}" "${mirror_dir}"
    rm --force "${sparse_count}" "${checkout_count}"
    rc=0
    GENTOO_MIRROR_URL="file://${origin_dir}" \
    GH_MODE="api_fail" \
    MOCK_SPARSE_FAIL=1 \
    NET_GH_RETRIES=1 \
    NET_GIT_RETRIES=2 \
    NET_RETRY_DELAY=0 \
    PATH="${bin_dir}:${PATH}" \
        "${SCRIPT_DIR}/fetch-chrome-tree.sh" "${mirror_dir}" \
        >/dev/null 2>&1 || rc="${?}"
    assert_eq "128" "${rc}" \
        "persistent sparse-checkout failure exits non-zero"
    assert_eq "2" "$(cat "${sparse_count}")" \
        "persistent sparse-checkout failure retries NET_GIT_RETRIES times"
    if [[ -f "${checkout_count}" ]]; then
        fail "persistent sparse-checkout failure must not run checkout"
    fi
}

test_update_chrome_workflow_clone_rm_guard() {
    local workflow="${REPO_ROOT}/.github/workflows/update-chrome.yml"
    local work="${TMP_DIR}/workflow-clone-rm-guard"
    local bin_dir="${work}/bin"
    local rm_count="${work}/rm-count"
    local git_log="${work}/git.log"
    local clone_script="${work}/clone-step.sh"
    local py_bin
    local rc=0

    if ! py_bin="$(find_yaml_python)"; then
        fail "python3 with PyYAML is required for workflow verification"
    fi

    mkdir --parents "${bin_dir}"
    "${py_bin}" - "${workflow}" "${clone_script}" << 'EOF'
from pathlib import Path
import sys
import yaml

data = yaml.safe_load(Path(sys.argv[1]).read_text(encoding="utf-8"))
steps = {s["name"]: s for s in data["jobs"]["update"]["steps"]}
run_body = steps["Clone gentoo-mirror/gentoo Commit"]["run"]
Path(sys.argv[2]).write_text(
    "#!/usr/bin/env bash\nset -euo pipefail\n" + run_body,
    encoding="utf-8",
)
EOF

    cat << EOF > "${bin_dir}/rm"
#!/usr/bin/env bash
set -euo pipefail
count=0
if [[ -f "${rm_count}" ]]; then
    count="\$(cat "${rm_count}")"
fi
count=\$(( count + 1 ))
printf '%s\n' "\${count}" > "${rm_count}"
exit 1
EOF
    cat << EOF > "${bin_dir}/git"
#!/usr/bin/env bash
set -euo pipefail
printf '%s\n' "\${*}" >> "${git_log}"
exit 0
EOF
    chmod +x "${bin_dir}/rm" "${bin_dir}/git"

    (
        cd "${REPO_ROOT}"
        NET_GIT_RETRIES=2 \
        NET_RETRY_DELAY=0 \
        PATH="${bin_dir}:${PATH}" \
            bash "${clone_script}" >/dev/null 2>&1
    ) || rc="${?}"

    assert_eq "1" "${rc}" \
        "clone_gentoo_mirror exits non-zero when rm fails"
    assert_eq "2" "$(cat "${rm_count}")" \
        "clone_gentoo_mirror retries rm under net_retry"
    if [[ -f "${git_log}" ]]; then
        fail "clone_gentoo_mirror must not invoke net_git clone when rm fails"
    fi
}

test_chrome_src_install_execution() {
    local work="${TMP_DIR}/src-install-exec"
    local upstream_dir="${work}/upstream"
    local staged="${work}/google-chrome-130.0.6723.58.ebuild"
    local distdir="${work}/distdir"
    local wv_url="https://example.invalid/libwidevinecdm.so"
    local chrome_home="opt/google/chrome"
    local cdm_rel="${chrome_home}/WidevineCdm/_platform_specific/linux_x64"
    local ed_dir launcher err_out rc

    mkdir --parents "${distdir}"
    printf 'mock-widevine-so\n' > "${distdir}/libwidevinecdm.so"
    write_upstream_chrome_fixture "${upstream_dir}" "130.0.6723.58"

    # shellcheck source=.scripts/update-chrome.sh
    source "${SCRIPT_DIR}/update-chrome.sh"
    stage_ebuild \
        "${upstream_dir}/google-chrome-130.0.6723.58.ebuild" \
        "${staged}" \
        "${wv_url}"

    # 1. Valid launcher succeeds and writes config + launcher hook
    ed_dir="${work}/ed-valid"
    launcher="${ed_dir}/${chrome_home}/google-chrome"
    mkdir --parents "${ed_dir}/${cdm_rel}"
    cat << 'EOF' > "${launcher}"
#!/bin/bash
exec -a "$0" "$HERE/chrome" "$@"
EOF

    (
        set +euo pipefail
        export PV="130.0.6723.58"
        export DISTDIR="${distdir}"
        export ED="${ed_dir}"
        export CHROME_HOME="${chrome_home}"
        einfo() { :; }
        dodir() { mkdir --parents "${ED}/${1}"; }
        die() { printf '%s\n' "${*}" >&2; exit 1; }
        # shellcheck source=/dev/null
        source "${staged}"
        upstream_src_install() { :; }
        src_install
    )

    assert_eq "mock-widevine-so" \
        "$(cat "${ed_dir}/${cdm_rel}/libwidevinecdm.so")" \
        "src_install copies libwidevinecdm.so"
    assert_contains "$(cat "${ed_dir}/etc/default/google-chrome")" \
        'Chrome/130.0.0.0' \
        "src_install writes ChromeOS user agent to /etc/default/google-chrome"
    assert_contains "$(cat "${ed_dir}/etc/default/google-chrome")" \
        'CHROME_FLAGS="--enable-features=' \
        "src_install writes CHROME_FLAGS to /etc/default/google-chrome"
    assert_contains "$(cat "${launcher}")" \
        'source /etc/default/google-chrome' \
        "src_install injects config hook into launcher"
    assert_contains "$(cat "${launcher}")" \
        'exec -a "$0" "$HERE/chrome" "$@"' \
        "src_install preserves exec -a line in launcher"

    # 2. Unmatched launcher fails verification
    ed_dir="${work}/ed-unmatched"
    launcher="${ed_dir}/${chrome_home}/google-chrome"
    mkdir --parents "${ed_dir}/${cdm_rel}"
    cat << 'EOF' > "${launcher}"
#!/bin/bash
exec "$HERE/chrome" "$@"
EOF

    rc=0
    err_out="$(
        set +euo pipefail
        export PV="130.0.6723.58"
        export DISTDIR="${distdir}"
        export ED="${ed_dir}"
        export CHROME_HOME="${chrome_home}"
        einfo() { :; }
        dodir() { mkdir --parents "${ED}/${1}"; }
        die() { printf '%s\n' "${*}" >&2; exit 1; }
        # shellcheck source=/dev/null
        source "${staged}"
        upstream_src_install() { :; }
        src_install 2>&1
    )" || rc="${?}"

    if (( rc == 0 )); then
        fail "src_install should fail when launcher lacks exec -a line"
    fi
    assert_contains "${err_out}" \
        "Failed to verify google-chrome launcher patch" \
        "src_install reports launcher patch verification failure"

    # 3. Read-only /etc/default fails config write
    ed_dir="${work}/ed-readonly"
    launcher="${ed_dir}/${chrome_home}/google-chrome"
    mkdir --parents "${ed_dir}/${cdm_rel}" "${ed_dir}/etc/default"
    cat << 'EOF' > "${launcher}"
#!/bin/bash
exec -a "$0" "$HERE/chrome" "$@"
EOF
    chmod 0555 "${ed_dir}/etc/default"

    rc=0
    err_out="$(
        set +euo pipefail
        export PV="130.0.6723.58"
        export DISTDIR="${distdir}"
        export ED="${ed_dir}"
        export CHROME_HOME="${chrome_home}"
        einfo() { :; }
        dodir() { mkdir --parents "${ED}/${1}"; }
        die() { printf '%s\n' "${*}" >&2; exit 1; }
        # shellcheck source=/dev/null
        source "${staged}"
        upstream_src_install() { :; }
        src_install 2>&1
    )" || rc="${?}"
    chmod 0755 "${ed_dir}/etc/default"

    if (( rc == 0 )); then
        fail "src_install should fail when /etc/default is read-only"
    fi
    assert_contains "${err_out}" \
        "Failed to write /etc/default/google-chrome" \
        "src_install reports /etc/default/google-chrome write failure"
}

test_chrome_source_guard_and_deb_filename
test_chrome_manifest_helpers
test_chrome_stage_metadata_and_ebuild_units
test_chrome_src_install_execution
test_chrome_rejects_http_widevine_url
test_chrome_offline_render_and_rewrites
test_chrome_idempotent_rerun
test_chrome_fails_on_missing_maintainer
test_chrome_detects_same_size_widevine_drift
test_chrome_prunes_obsolete_ebuilds
test_check_chrome_upstream_manual_and_fallbacks
test_chrome_helper_help_and_missing_mirror_dir
test_check_chrome_upstream_matching_and_updates
test_fetch_chrome_tree_verified_and_fail_closed
test_fetch_chrome_tree_api_fallback
test_fetch_chrome_tree_fetch_fallback
test_fetch_chrome_tree_retries_and_cleanup
test_fetch_chrome_tree_sparse_checkout_retry
test_update_chrome_workflow
test_update_chrome_workflow_clone_rm_guard
echo "All update-chrome tests passed."
