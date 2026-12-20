#!/usr/bin/env bash
# Offline unit tests for update-chrome.sh.

set -euo pipefail

TESTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${TESTS_DIR}/.." && pwd)"
SCRIPT_DIR="${REPO_ROOT}/.scripts"

# shellcheck source=tests/lib/assert.sh
source "${TESTS_DIR}/lib/assert.sh"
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

test_chrome_head_reuse_unchanged_size() {
    local work="${TMP_DIR}/head-reuse"
    local bin_dir="${work}/bin"
    local upstream_dir="${work}/upstream"
    local overlay_dir="${work}/overlay"
    local curl_log="${work}/curl.log"
    local existing_wv="DIST libwidevinecdm.so 42 BLAKE2B aaaa SHA512 bbbb"
    local output

    install_mock_curl "${bin_dir}"
    write_upstream_chrome_fixture "${upstream_dir}" "131.0.0.1"
    mkdir --parents "${overlay_dir}"
    printf '%s\n' "${existing_wv}" > "${overlay_dir}/Manifest"

    output="$(
        CURL_HEAD_CONTENT_LENGTH="42" \
        CURL_LOG="${curl_log}" \
        NET_CURL_RETRIES=0 \
        NET_RETRY_DELAY=0 \
        PATH="${bin_dir}:${PATH}" \
            "${SCRIPT_DIR}/update-chrome.sh" \
            "${upstream_dir}" \
            "${overlay_dir}" \
            "https://example.invalid/libwidevinecdm.so"
    )"

    assert_contains "${output}" \
        "Reusing existing Manifest entry for libwidevinecdm.so" \
        "HEAD reuse logs unchanged Widevine size"
    assert_contains "$(cat "${curl_log}")" \
        "HEAD https://example.invalid/libwidevinecdm.so" \
        "HEAD request is sent"
    assert_not_contains "$(cat "${curl_log}")" \
        "GET https://example.invalid/libwidevinecdm.so" \
        "HEAD reuse skips GET download"
    assert_contains "$(cat "${overlay_dir}/Manifest")" "${existing_wv}" \
        "HEAD reuse preserves existing Widevine Manifest entry"
}

test_chrome_head_redownload_on_size_change() {
    local work="${TMP_DIR}/head-redownload"
    local bin_dir="${work}/bin"
    local upstream_dir="${work}/upstream"
    local overlay_dir="${work}/overlay"
    local curl_log="${work}/curl.log"

    install_mock_curl "${bin_dir}"
    write_upstream_chrome_fixture "${upstream_dir}" "131.0.0.2"
    mkdir --parents "${overlay_dir}"
    printf 'DIST libwidevinecdm.so 42 BLAKE2B aaaa SHA512 bbbb\n' \
        > "${overlay_dir}/Manifest"

    CURL_HEAD_CONTENT_LENGTH="999" \
    CURL_LOG="${curl_log}" \
    CURL_STATIC_BODY="updated-widevine-bytes" \
    NET_CURL_RETRIES=0 \
    NET_RETRY_DELAY=0 \
    PATH="${bin_dir}:${PATH}" \
        "${SCRIPT_DIR}/update-chrome.sh" \
        "${upstream_dir}" \
        "${overlay_dir}" \
        "https://example.invalid/libwidevinecdm.so" >/dev/null

    assert_contains "$(cat "${curl_log}")" \
        "HEAD https://example.invalid/libwidevinecdm.so" \
        "size change probes with HEAD first"
    assert_contains "$(cat "${curl_log}")" \
        "GET https://example.invalid/libwidevinecdm.so" \
        "size change triggers GET download"
    assert_not_contains "$(cat "${overlay_dir}/Manifest")" \
        "BLAKE2B aaaa SHA512 bbbb" \
        "size change replaces stale Widevine Manifest entry"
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

test_chrome_rejects_http_widevine_url
test_chrome_offline_render_and_rewrites
test_chrome_idempotent_rerun
test_chrome_fails_on_missing_maintainer
test_chrome_head_reuse_unchanged_size
test_chrome_head_redownload_on_size_change
test_chrome_prunes_obsolete_ebuilds
echo "All update-chrome tests passed."
