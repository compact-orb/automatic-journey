#!/usr/bin/env bash
# Self-check for shared ebuild update helpers and version extraction.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# shellcheck source=.scripts/ebuild-common.sh
source "${SCRIPT_DIR}/ebuild-common.sh"

tmp_dir="$(mktemp --directory)"
trap 'rm --force --recursive "${tmp_dir}"' EXIT

assert_eq() {
    local expected="${1}"
    local actual="${2}"
    local label="${3}"

    if [[ "${expected}" != "${actual}" ]]; then
        printf 'FAIL (%s): expected %q, got %q\n' \
            "${label}" "${expected}" "${actual}" >&2
        exit 1
    fi
}

# 1. Test ebuild_is_up_to_date on standard, revisioned, and mismatched files
pkg_dir="${tmp_dir}/windscribe-bin"
mkdir --parents "${pkg_dir}"
: > "${pkg_dir}/windscribe-bin-2.25.8-r1.ebuild"

if ! ebuild_is_up_to_date "${pkg_dir}" "windscribe-bin" "2.25.8"; then
    echo "FAIL: expected revisioned ebuild -r1 to match target version." >&2
    exit 1
fi

if ebuild_is_up_to_date "${pkg_dir}" "windscribe-bin" "2.25.9"; then
    echo "FAIL: unexpected match for newer version 2.25.9." >&2
    exit 1
fi

if ebuild_is_up_to_date "${pkg_dir}" "windscribe-bin" "2.25"; then
    echo "FAIL: unexpected prefix match for version 2.25." >&2
    exit 1
fi

: > "${pkg_dir}/windscribe-bin-2.26.0.ebuild"
if ! ebuild_is_up_to_date "${pkg_dir}" "windscribe-bin" "2.26.0"; then
    echo "FAIL: expected exact ebuild to match target version." >&2
    exit 1
fi

# 2. Test resolve_tag_commit (annotated peeled tag, lightweight tag, invalid)
sha_tag="1111111111111111111111111111111111111111"
sha_peeled="2222222222222222222222222222222222222222"
sha_direct="3333333333333333333333333333333333333333"

net_git_ls_remote() {
    printf '%s\trefs/tags/v1.0.0\n' "${sha_tag}"
    printf '%s\trefs/tags/v1.0.0^{}\n' "${sha_peeled}"
}
actual_sha="$(resolve_tag_commit "https://example.invalid/repo" "v1.0.0")"
assert_eq "${sha_peeled}" "${actual_sha}" "resolve_tag_commit peeled"

net_git_ls_remote() {
    printf '%s\trefs/tags/v1.0.0\n' "${sha_direct}"
}
actual_sha="$(resolve_tag_commit "https://example.invalid/repo" "v1.0.0")"
assert_eq "${sha_direct}" "${actual_sha}" "resolve_tag_commit direct"

net_git_ls_remote() {
    printf ''
}
if resolve_tag_commit "https://example.invalid/repo" "v1.0.0" \
    >/dev/null 2>&1; then
    echo "FAIL: resolve_tag_commit should fail on empty output." >&2
    exit 1
fi

# 3. Test pin_egit_commit (success and missing EGIT_COMMIT cleanup)
good_ebuild="${tmp_dir}/good.ebuild"
printf 'EAPI=8\nEGIT_COMMIT="0000000000000000000000000000000000000000"\n' \
    > "${good_ebuild}"
pin_egit_commit "${good_ebuild}" "${sha_peeled}"
if ! grep --fixed-strings --quiet "EGIT_COMMIT=\"${sha_peeled}\"" \
    "${good_ebuild}"; then
    echo "FAIL: pin_egit_commit did not update EGIT_COMMIT." >&2
    exit 1
fi

bad_ebuild="${tmp_dir}/bad.ebuild"
printf 'EAPI=8\n' > "${bad_ebuild}"
if pin_egit_commit "${bad_ebuild}" "${sha_peeled}" >/dev/null 2>&1; then
    echo "FAIL: pin_egit_commit should fail when EGIT_COMMIT is absent." >&2
    exit 1
fi
if [[ -e "${bad_ebuild}" ]]; then
    echo "FAIL: pin_egit_commit should remove unpinned ebuild on error." >&2
    exit 1
fi

# 4. Test dist_manifest_entry with mocked net_curl
net_curl() {
    local out=""
    while (( ${#} > 0 )); do
        if [[ "${1}" == "--output" ]]; then
            out="${2}"
            shift 2
        else
            shift
        fi
    done
    printf 'sample-payload\n' > "${out}"
}

sample_path="${tmp_dir}/sample-1.0.tar.gz"
actual_dist="$(
    dist_manifest_entry "https://example.invalid/sample.tar.gz" \
        "${sample_path}" "sample-1.0.tar.gz"
)"
expected_size="$(stat --format=%s "${sample_path}")"
expected_b2="$(b2sum "${sample_path}" | awk '{print $1}')"
expected_sha512="$(sha512sum "${sample_path}" | awk '{print $1}')"
expected_dist="DIST sample-1.0.tar.gz ${expected_size}"
expected_dist+=" BLAKE2B ${expected_b2} SHA512 ${expected_sha512}"
assert_eq "${expected_dist}" "${actual_dist}" "dist_manifest_entry"

if failed_dist="$(
    net_curl() { return 1; }
    dist_manifest_entry "https://example.invalid/fail.tar.gz" \
        "${tmp_dir}/missing.tar.gz" "fail.tar.gz"
)" 2>/dev/null; then
    echo "FAIL: dist_manifest_entry should fail when net_curl fails" \
        "(got: ${failed_dist})." >&2
    exit 1
fi

# 5. Test version extraction on standard and revisioned ebuild paths
extract_version() {
    local target="${1%/}"
    local ebuild_path="${2}"
    local pkg="${target##*/}"
    local ebuild_name
    local version

    ebuild_name="$(basename "${ebuild_path}")"
    version="${ebuild_name#"${pkg}-"}"
    version="${version%.ebuild}"
    printf '%s\n' "${version}"
}

assert_eq "2.25.8-r1" \
    "$(extract_version "net-vpn/windscribe-bin" \
        "net-vpn/windscribe-bin/windscribe-bin-2.25.8-r1.ebuild")" \
    "version extraction windscribe revisioned"
assert_eq "1.1.0-r2" \
    "$(extract_version "games-util/mcpelauncher-ui-qt" \
        "games-util/mcpelauncher-ui-qt/mcpelauncher-ui-qt-1.1.0-r2.ebuild")" \
    "version extraction hyphenated pkg revisioned"
assert_eq "1.0.20250521_p1" \
    "$(extract_version "net-vpn/amneziawg-modules" \
        "net-vpn/amneziawg-modules/amneziawg-modules-1.0.20250521_p1.ebuild")" \
    "version extraction patch version"

# 6. Test update-windscribe.sh preserves existing -r1 ebuild and exits 0
mock_repo="${tmp_dir}/mock-repo"
mkdir --parents \
    "${mock_repo}/.scripts" \
    "${mock_repo}/net-vpn/windscribe-bin"
cp "${SCRIPT_DIR}/lib-net.sh" \
    "${SCRIPT_DIR}/ebuild-common.sh" \
    "${SCRIPT_DIR}/lib-pr-branch.sh" \
    "${SCRIPT_DIR}/update-windscribe.sh" \
    "${mock_repo}/.scripts/"
rev_ebuild="${mock_repo}/net-vpn/windscribe-bin/windscribe-bin-2.25.8-r1.ebuild"
: > "${rev_ebuild}"

"${mock_repo}/.scripts/update-windscribe.sh" "2.25.8" >/dev/null
if [[ ! -f "${rev_ebuild}" ]]; then
    echo "FAIL: update-windscribe.sh removed existing -r1 ebuild." >&2
    exit 1
fi

# 7. Test net_curl passes HTTPS-only, redirect, TLS, and timeout flags to curl
captured_args="$(
    # shellcheck source=.scripts/lib-net.sh
    source "${SCRIPT_DIR}/lib-net.sh"
    curl() {
        printf '%s\n' "${@}"
    }
    net_curl --location "https://example.invalid/file"
)"
for required_flag in \
    "--connect-timeout" \
    "--max-time" \
    "--proto" \
    "=https" \
    "--proto-redir" \
    "--tlsv1.2"; do
    if ! grep --fixed-strings --line-regexp --quiet -- "${required_flag}" \
        <<< "${captured_args}"; then
        echo "FAIL: net_curl missing expected flag: ${required_flag}" >&2
        exit 1
    fi
done

# 8. Test net_curl rejects plain http:// URLs locally without network calls
if (
    # shellcheck source=.scripts/lib-net.sh
    source "${SCRIPT_DIR}/lib-net.sh"
    NET_CURL_RETRIES=0 net_curl "http://127.0.0.1:1/insecure" \
        >/dev/null 2>&1
); then
    echo "FAIL: net_curl should reject plain http:// URLs." >&2
    exit 1
fi

# 9. Test update-chrome.sh rejects plain http:// WIDEVINE_URL immediately
chrome_upstream="${tmp_dir}/chrome-upstream"
chrome_overlay="${tmp_dir}/chrome-overlay"
mkdir --parents "${chrome_upstream}" "${chrome_overlay}"
cat > "${chrome_upstream}/google-chrome-130.0.0.1.ebuild" << 'EOF'
EAPI=8
KEYWORDS="-* amd64"
SRC_URI="
	https://dl.google.com/linux/chrome/deb/pool/main/g/${MY_PN}/${MY_P}_amd64.deb
"
src_install() { :; }
EOF
printf 'DIST %s 1 BLAKE2B aa SHA512 bb\n' \
    "google-chrome-stable_130.0.0.1-1_amd64.deb" \
    > "${chrome_upstream}/Manifest"
printf 'DIST libwidevinecdm.so 10 BLAKE2B 11 SHA512 22\n' \
    > "${chrome_overlay}/Manifest"
before_manifest="$(cat "${chrome_overlay}/Manifest")"

if bash "${SCRIPT_DIR}/update-chrome.sh" \
    --refresh-widevine \
    "${chrome_upstream}" \
    "${chrome_overlay}" \
    "http://127.0.0.1:1/libwidevinecdm.so" >/dev/null 2>&1; then
    echo "FAIL: update-chrome.sh should reject plain http:// WIDEVINE_URL." >&2
    exit 1
fi
assert_eq "${before_manifest}" "$(cat "${chrome_overlay}/Manifest")" \
    "update-chrome.sh Manifest unchanged on http:// URL"

echo "All ebuild-common self-checks passed."
