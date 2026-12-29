#!/usr/bin/env bash
# Offline unit tests for .scripts/update-chrome.sh.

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

inherit chromium-2 desktop pax-utils unpacker xdg

KEYWORDS="-* amd64"
SRC_URI="
	https://dl.google.com/linux/chrome/deb/pool/main/g/${MY_PN}/${MY_P}_amd64.deb
"
RDEPEND="
	sys-libs/glibc
"

pkg_nofetch() {
	eerror "Please wait 24 hours and sync your tree before reporting."
}

pkg_pretend() {
	# Protect against people using autounmask overzealously
	use amd64 || use arm64 || die "${PN} only works on (amd64, arm64)."
}

pkg_setup() {
	chromium_suid_sandbox_check_kernel_config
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

    local expected_wv_b2 expected_wv_dist
    printf '%s\n' "mock-widevine-binary" > "${work}/expected-wv.so"
    expected_wv_b2="$(b2sum "${work}/expected-wv.so" | awk '{print $1}')"
    expected_wv_dist="libwidevinecdm-${expected_wv_b2:0:16}.so"

    # shellcheck source=.scripts/update-chrome.sh
    source "${SCRIPT_DIR}/update-chrome.sh"

    local ebuild_text
    ebuild_text="$(cat "${rendered}")"
    assert_contains "${ebuild_text}" \
        "${CHROME_PYTHON_COMPAT}" \
        "rendered ebuild declares PYTHON_COMPAT"
    assert_contains "${ebuild_text}" \
        'inherit chromium-2 desktop pax-utils python-any-r1 unpacker xdg' \
        "rendered ebuild inherits python-any-r1 in sorted order"
    assert_contains "${ebuild_text}" "${CHROME_BDEPEND}" \
        "rendered ebuild declares Python BDEPEND"
    assert_contains "${ebuild_text}" \
        'chromium_suid_sandbox_check_kernel_config' \
        "rendered ebuild preserves chromium_suid_sandbox_check_kernel_config"
    assert_contains "${ebuild_text}" "${CHROME_PKG_SETUP_CALL}" \
        "rendered ebuild invokes python-any-r1_pkg_setup"
    assert_contains "${ebuild_text}" \
        "${CHROME_UACH_PATCH_CMD}" \
        "rendered ebuild invokes patch-chrome-uach.py with EPYTHON"
    assert_contains "${ebuild_text}" \
        "${CHROME_PAX_MARK_CMD}" \
        "rendered ebuild re-applies pax-mark after patching chrome"
    local expected_cros_ua
    expected_cros_ua="$(chrome_cros_ua)"
    assert_contains "${ebuild_text}" "${expected_cros_ua}" \
        "rendered ebuild updates ChromeOS UA version from patcher"
    assert_not_contains "${ebuild_text}" "${CHROME_LEGACY_CROS_UA_VER}" \
        "rendered ebuild drops old ChromeOS UA version 10066.0.0"
    assert_not_contains "${ebuild_text}" "CHROME_OS_UA" \
        "rendered ebuild removes undefined CHROME_OS_UA"
    assert_contains "${ebuild_text}" 'CHROME_USER_AGENT="${chrome_ua}"' \
        "rendered ebuild defines CHROME_USER_AGENT"
    assert_contains "${ebuild_text}" 'Chrome/${PV%%.*}.0.0.0' \
        "rendered ebuild includes Chrome PV expansion"
    assert_contains "${ebuild_text}" "${CHROME_KEYWORDS}" \
        "rendered ebuild rewrites KEYWORDS"
    assert_contains "${ebuild_text}" \
        "https://example.invalid/libwidevinecdm.so -> ${expected_wv_dist}" \
        "rendered ebuild uses EAPI 8 SRC_URI arrow renaming for Widevine"
    local expected_ins
    expected_ins="newins \"\${DISTDIR}/${expected_wv_dist}\""
    expected_ins+=" libwidevinecdm.so"
    assert_contains "${ebuild_text}" \
        "${expected_ins}" \
        "rendered ebuild installs hashed Widevine distfile via newins"
    assert_contains "${ebuild_text}" "${CHROME_NOFETCH_MSG}" \
        "rendered ebuild rewrites pkg_nofetch"
    assert_not_contains "${ebuild_text}" 'arm64' \
        "rendered ebuild drops arm64 from pkg_pretend"
    assert_contains "${ebuild_text}" \
        "${CHROME_PRETEND_CHECK}" \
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
    local manifest_text
    manifest_text="$(cat "${overlay_dir}/Manifest")"
    assert_contains "${manifest_text}" \
        "DIST ${expected_wv_dist} " \
        "Manifest records hashed Widevine distfile"
    assert_not_contains "${manifest_text}" \
        "DIST libwidevinecdm.so " \
        "Manifest omits bare libwidevinecdm.so entry"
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
    local before_manifest after_manifest before_ebuild after_ebuild
    local ebuild_path="${overlay_dir}/google-chrome-131.0.0.1.ebuild"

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
    before_ebuild="$(cat "${ebuild_path}")"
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
    after_ebuild="$(cat "${ebuild_path}")"
    assert_not_contains "$(cat "${curl_log}")" \
        "HEAD https://example.invalid/libwidevinecdm.so" \
        "update-chrome.sh does not use HEAD Content-Length shortcut"
    assert_contains "$(cat "${curl_log}")" \
        "GET https://example.invalid/libwidevinecdm.so" \
        "update-chrome.sh always downloads libwidevinecdm.so to hash"
    if [[ "${before_manifest}" == "${after_manifest}" ]]; then
        fail "same-size Widevine binary drift must update Manifest"
    fi
    if [[ "${before_ebuild}" == "${after_ebuild}" ]]; then
        fail "same-size Widevine binary drift must update Chrome ebuild"
    fi

    local expected_wv v1_b2 v2_b2 v1_dist v2_dist
    printf '%s\n' "widevine-binary-v1" > "${work}/expected-wv-v1.so"
    printf '%s\n' "widevine-binary-v2" > "${work}/expected-wv-v2.so"
    v1_b2="$(b2sum "${work}/expected-wv-v1.so" | awk '{print $1}')"
    v2_b2="$(b2sum "${work}/expected-wv-v2.so" | awk '{print $1}')"
    v1_dist="libwidevinecdm-${v1_b2:0:16}.so"
    v2_dist="libwidevinecdm-${v2_b2:0:16}.so"
    expected_wv="$(
        expected_dist_line "${work}/expected-wv-v2.so" "${v2_dist}"
    )"
    assert_contains "${after_manifest}" "${expected_wv}" \
        "Manifest records new hashed distfile for same-size Widevine drift"
    assert_not_contains "${after_manifest}" "${v1_dist}" \
        "Manifest removes old hashed Widevine distfile after drift"
    assert_contains "${after_ebuild}" \
        "https://example.invalid/libwidevinecdm.so -> ${v2_dist}" \
        "ebuild SRC_URI updates to new hashed Widevine distfile"
    assert_contains "${after_ebuild}" \
        "\"\${DISTDIR}/${v2_dist}\"" \
        "ebuild src_install updates to new hashed Widevine distfile"
    assert_not_contains "${after_ebuild}" "${v1_dist}" \
        "ebuild removes old hashed Widevine distfile after drift"
}

test_chrome_prunes_obsolete_ebuilds() {
    local work="${TMP_DIR}/prune"
    local bin_dir="${work}/bin"
    local upstream_dir="${work}/upstream"
    local overlay_dir="${work}/overlay"
    local obsolete="${overlay_dir}/google-chrome-129.0.0.1.ebuild"
    local current="${overlay_dir}/google-chrome-132.0.0.1.ebuild"
    local patcher="${overlay_dir}/files/patch-chrome-uach.py"
    local output

    install_mock_curl "${bin_dir}"
    write_upstream_chrome_fixture "${upstream_dir}" "132.0.0.1"
    mkdir --parents "${overlay_dir}/files"
    printf 'EAPI=8\n' > "${obsolete}"
    printf '#!/usr/bin/env python3\n# keep\n' > "${patcher}"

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
    if [[ ! -f "${patcher}" ]]; then
        fail "update-chrome.sh did not preserve files/patch-chrome-uach.py"
    fi
    assert_eq "$(printf '#!/usr/bin/env python3\n# keep')" \
        "$(cat "${patcher}")" \
        "update-chrome.sh leaves files/patch-chrome-uach.py untouched"
}

test_chrome_deb_filename_and_version() {
    # Generic source-safety invariants are enforced by lint.sh.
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
    local wv_dist="libwidevinecdm-0123456789abcdef.so"
    local wv_line="DIST ${wv_dist} 10 BLAKE2B aa SHA512 bb"
    local bare_wv_line="DIST libwidevinecdm.so 10 BLAKE2B aa SHA512 bb"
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

    local sort_bin="${work}/sort-bin"
    local sort_lc_log="${work}/sort-lc-all.log"
    local real_sort=""
    local utf8_locale=""
    local test_locale=""
    local deb_p1="google-chrome-stable_130.0.0.1-1_amd64.deb"
    local deb_p10="google-chrome-stable_130.0.0.10-1_amd64.deb"
    local locale_manifest="${work}/locale.Manifest"
    local locale_expected=""

    real_sort="$(command -v sort)"
    mkdir --parents "${sort_bin}"
    cat << EOF > "${sort_bin}/sort"
#!/usr/bin/env bash
printf '%s\n' "\${LC_ALL:-}" >> "${sort_lc_log}"
exec "${real_sort}" "\${@}"
EOF
    chmod +x "${sort_bin}/sort"

    utf8_locale="$(
        locale --all-locales 2>/dev/null \
            | grep --extended-regexp --max-count=1 '^en_US\.(utf8|UTF-8)$' \
            || true
    )"
    test_locale="${utf8_locale:-POSIX}"

    printf 'DIST %s 20 BLAKE2B cc SHA512 dd\n' "${deb_p10}" > "${upstream_deb}"
    printf 'DIST %s 10 BLAKE2B 11 SHA512 22\n' "${deb_p1}" >> "${upstream_deb}"
    (
        export LC_ALL="${test_locale}"
        export PATH="${sort_bin}:${PATH}"
        assemble_manifest "${upstream_deb}" "${wv_line}" "${locale_manifest}"
    )
    assert_eq "C" "$(cat "${sort_lc_log}")" \
        "assemble_manifest invokes sort with LC_ALL=C"

    locale_expected="$(printf '%s\n%s\n%s' \
        "DIST ${deb_p1} 10 BLAKE2B 11 SHA512 22" \
        "DIST ${deb_p10} 20 BLAKE2B cc SHA512 dd" \
        "${wv_line}")"
    assert_eq "${locale_expected}" "$(cat "${locale_manifest}")" \
        "assemble_manifest preserves C byte order with punctuation and digits"

    if [[ -n "${utf8_locale}" ]]; then
        (
            export LC_ALL="${utf8_locale}"
            assemble_manifest "${upstream_deb}" "${wv_line}" \
                "${locale_manifest}"
        )
        assert_eq "${locale_expected}" "$(cat "${locale_manifest}")" \
            "assemble_manifest keeps C byte order under ${utf8_locale}"
    fi

    cat << EOF > "${count_file}"
DIST ${deb_a} 10 BLAKE2B 11 SHA512 22
DIST ${deb_a} 10 BLAKE2B 33 SHA512 44
DIST ${wv_dist} 10 BLAKE2B aa SHA512 bb
DIST ${wv_dist}.bak 10 BLAKE2B ee SHA512 ff
EBUILD google-chrome-130.0.0.1.ebuild 10 BLAKE2B 55 SHA512 66
EOF
    assert_eq "0" "$(count_manifest_dist_entries "${count_file}" "${deb_b}")" \
        "count_manifest_dist_entries returns 0 for missing entry"
    assert_eq "1" \
        "$(count_manifest_dist_entries "${count_file}" "${wv_dist}")" \
        "count_manifest_dist_entries matches exact DIST name only"
    assert_eq "2" "$(count_manifest_dist_entries "${count_file}" "${deb_a}")" \
        "count_manifest_dist_entries counts duplicate DIST entries"

    local stage_dir="${work}/stage"
    local final_manifest="${stage_dir}/Manifest"
    mkdir --parents "${stage_dir}"
    printf 'EAPI=8\n' > "${stage_dir}/google-chrome-130.0.0.1-r1.ebuild"
    printf 'DIST %s 10 BLAKE2B 11 SHA512 22\n' "${deb_a}" > "${upstream_deb}"

    build_and_validate_manifest \
        "${stage_dir}" "${upstream_deb}" "${wv_line}" "${final_manifest}" \
        "${wv_dist}"

    printf 'DIST %s 10 BLAKE2B 33 SHA512 44\n' "${deb_a}" >> "${upstream_deb}"
    if build_and_validate_manifest \
        "${stage_dir}" "${upstream_deb}" "${wv_line}" "${final_manifest}" \
        "${wv_dist}" 2>/dev/null; then
        fail "build_and_validate_manifest should fail on duplicate .deb entry"
    fi

    printf 'DIST %s 10 BLAKE2B 11 SHA512 22\n' "${deb_a}" > "${upstream_deb}"
    if build_and_validate_manifest \
        "${stage_dir}" "${upstream_deb}" "" "${final_manifest}" \
        2>/dev/null; then
        fail "build_and_validate_manifest should fail when Widevine is missing"
    fi

    if build_and_validate_manifest \
        "${stage_dir}" "${upstream_deb}" "${bare_wv_line}" "${final_manifest}" \
        2>/dev/null; then
        fail "build_and_validate_manifest should fail on bare libwidevinecdm.so"
    fi
}

test_chrome_stage_metadata_and_ebuild_units() {
    local work="${TMP_DIR}/unit-stage"
    local upstream_dir="${work}/upstream"
    local tmp_dir="${work}/tmp"
    local wv_url="https://example.invalid/libwidevinecdm.so"
    local wv_dist="libwidevinecdm-0123456789abcdef.so"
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
        "${wv_url}" \
        "${wv_dist}"
    bash -n "${staged}"
    assert_contains "$(cat "${staged}")" "${CHROME_KEYWORDS}" \
        "stage_ebuild rewrites KEYWORDS"
    assert_contains "$(cat "${staged}")" "${wv_url} -> ${wv_dist}" \
        "stage_ebuild injects WIDEVINE_URL arrow rename into SRC_URI"
    assert_contains "$(cat "${staged}")" "\"\${DISTDIR}/${wv_dist}\"" \
        "stage_ebuild copies hashed Widevine distfile in src_install"
    assert_contains "$(cat "${staged}")" "${CHROME_UPSTREAM_SRC_INSTALL}" \
        "stage_ebuild renames upstream src_install"

    local bad_ebuild="${work}/google-chrome-130.0.0.1.ebuild"
    printf 'EAPI=8\n' > "${bad_ebuild}"
    if stage_ebuild "${bad_ebuild}" "${tmp_dir}/bad.ebuild" \
        "${wv_url}" "${wv_dist}" 2>/dev/null; then
        fail "stage_ebuild should return non-zero on unrewritable ebuild"
    fi

    local conflict_ebuild="${work}/google-chrome-130.0.0.2.ebuild"
    cp "${upstream_dir}/google-chrome-130.0.6723.58.ebuild" \
        "${conflict_ebuild}"
    printf 'BDEPEND="virtual/pkgconfig"\n' >> "${conflict_ebuild}"
    if stage_ebuild "${conflict_ebuild}" "${tmp_dir}/conflict.ebuild" \
        "${wv_url}" "${wv_dist}" 2>/dev/null; then
        fail "stage_ebuild should fail when upstream already defines BDEPEND"
    fi
}

run_staged_chrome_src_install() {
    local staged="${1}"
    local distdir="${2}"
    local ed_dir="${3}"
    local chrome_home="${4}"
    local filesdir="${5}"
    local epython_bin="${6}"

    (
        set +euo pipefail
        export PV="130.0.6723.58"
        export DISTDIR="${distdir}"
        export ED="${ed_dir}"
        export CHROME_HOME="${chrome_home}"
        export FILESDIR="${filesdir}"
        export EPYTHON="${epython_bin}"
        inherit() { :; }
        einfo() { :; }
        dodir() { mkdir --parents "${ED}/${1}"; }
        insinto() { _INSDIR="${ED}/${1#/}"; mkdir --parents "${_INSDIR}"; }
        newins() {
            install -m 0644 "${1}" "${_INSDIR}/${2}" || die "newins failed"
        }
        pax-mark() {
            printf 'pax-mark %s\n' "$*" >> "${ED}/.hook.log"
        }
        die() { printf '%s\n' "${*}" >&2; exit 1; }
        # shellcheck source=/dev/null
        source "${staged}"
        upstream_src_install() { :; }
        src_install
    )
}

stage_chrome_src_install_fixture() {
    local work="${1}"
    local upstream_dir="${work}/upstream"
    local staged="${work}/google-chrome-130.0.6723.58.ebuild"
    local distdir="${work}/distdir"
    local wv_url="https://example.invalid/libwidevinecdm.so"
    local wv_dist="libwidevinecdm-0123456789abcdef.so"

    mkdir --parents "${distdir}"
    printf 'mock-widevine-so\n' > "${distdir}/${wv_dist}"
    write_upstream_chrome_fixture "${upstream_dir}" "130.0.6723.58"

    # shellcheck source=.scripts/update-chrome.sh
    source "${SCRIPT_DIR}/update-chrome.sh"
    stage_ebuild \
        "${upstream_dir}/google-chrome-130.0.6723.58.ebuild" \
        "${staged}" \
        "${wv_url}" \
        "${wv_dist}"
}

active_epython() {
    python3 -c 'import sys; print("python%d.%d" % sys.version_info[:2])'
}

test_chrome_src_install_valid_launcher() {
    local work="${TMP_DIR}/src-install-valid"
    local staged="${work}/google-chrome-130.0.6723.58.ebuild"
    local distdir="${work}/distdir"
    local filesdir="${work}/files"
    local chrome_home="opt/google/chrome"
    local cdm_rel="${chrome_home}/WidevineCdm/_platform_specific/linux_x64"
    local ed_dir="${work}/ed-valid"
    local launcher="${ed_dir}/${chrome_home}/google-chrome"
    local epython_bin
    epython_bin="$(active_epython)"

    stage_chrome_src_install_fixture "${work}"
    mkdir --parents "${ed_dir}/${cdm_rel}" "${filesdir}"
    : > "${ed_dir}/${chrome_home}/chrome"
    cat << EOF > "${filesdir}/patch-chrome-uach.py"
import sys
with open("${ed_dir}/.hook.log", "a", encoding="utf-8") as log:
    log.write(f"patch {sys.argv[1]}\\n")
EOF
    cat << 'EOF' > "${launcher}"
#!/bin/bash
exec -a "$0" "$HERE/chrome" "$@"
EOF

    run_staged_chrome_src_install \
        "${staged}" "${distdir}" "${ed_dir}" "${chrome_home}" \
        "${filesdir}" "${epython_bin}"

    local expected_hooks
    expected_hooks="$(printf 'patch %s\npax-mark m %s' \
        "${ed_dir}/${chrome_home}/chrome" \
        "${ed_dir}/${chrome_home}/chrome")"
    assert_eq "${expected_hooks}" "$(cat "${ed_dir}/.hook.log")" \
        "src_install runs patch-chrome-uach.py then pax-mark"
    assert_eq "mock-widevine-so" \
        "$(cat "${ed_dir}/${cdm_rel}/libwidevinecdm.so")" \
        "src_install installs libwidevinecdm.so"
    assert_contains "$(cat "${ed_dir}/etc/default/google-chrome")" \
        "$(chrome_cros_ua)" \
        "src_install writes ChromeOS user agent version from patcher"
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
}

test_chrome_src_install_failure_guards() {
    local work="${TMP_DIR}/src-install-fail"
    local staged="${work}/google-chrome-130.0.6723.58.ebuild"
    local distdir="${work}/distdir"
    local filesdir="${work}/files"
    local chrome_home="opt/google/chrome"
    local cdm_rel="${chrome_home}/WidevineCdm/_platform_specific/linux_x64"
    local ed_dir launcher err_out rc epython_bin
    epython_bin="$(active_epython)"

    stage_chrome_src_install_fixture "${work}"
    mkdir --parents "${filesdir}"

    ed_dir="${work}/ed-patch-fail"
    launcher="${ed_dir}/${chrome_home}/google-chrome"
    mkdir --parents "${ed_dir}/${cdm_rel}"
    cat << 'EOF' > "${launcher}"
#!/bin/bash
exec -a "$0" "$HERE/chrome" "$@"
EOF
    printf 'import sys; sys.exit(1)\n' > "${filesdir}/patch-chrome-uach.py"

    rc=0
    err_out="$(
        run_staged_chrome_src_install \
            "${staged}" "${distdir}" "${ed_dir}" "${chrome_home}" \
            "${filesdir}" "${epython_bin}" 2>&1
    )" || rc="${?}"
    if (( rc == 0 )); then
        fail "src_install should fail when patch-chrome-uach.py fails"
    fi
    assert_contains "${err_out}" \
        "Failed to patch Chrome UA Client Hints" \
        "src_install reports UA Client Hints patch failure"

    printf 'import sys; sys.exit(0)\n' > "${filesdir}/patch-chrome-uach.py"

    ed_dir="${work}/ed-unmatched"
    launcher="${ed_dir}/${chrome_home}/google-chrome"
    mkdir --parents "${ed_dir}/${cdm_rel}"
    cat << 'EOF' > "${launcher}"
#!/bin/bash
exec "$HERE/chrome" "$@"
EOF

    rc=0
    err_out="$(
        run_staged_chrome_src_install \
            "${staged}" "${distdir}" "${ed_dir}" "${chrome_home}" \
            "${filesdir}" "${epython_bin}" 2>&1
    )" || rc="${?}"
    if (( rc == 0 )); then
        fail "src_install should fail when launcher lacks exec -a line"
    fi
    assert_contains "${err_out}" \
        "Failed to verify google-chrome launcher patch" \
        "src_install reports launcher patch verification failure"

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
        run_staged_chrome_src_install \
            "${staged}" "${distdir}" "${ed_dir}" "${chrome_home}" \
            "${filesdir}" "${epython_bin}" 2>&1
    )" || rc="${?}"
    chmod 0755 "${ed_dir}/etc/default"
    if (( rc == 0 )); then
        fail "src_install should fail when /etc/default is read-only"
    fi
    assert_contains "${err_out}" \
        "Failed to write /etc/default/google-chrome" \
        "src_install reports /etc/default/google-chrome write failure"
}

test_chrome_env_widevine_url_and_http_rejection() {
    local work="${TMP_DIR}/env-widevine-url"
    local bin_dir="${work}/bin"
    local upstream_dir="${work}/upstream"
    local overlay_dir="${work}/overlay"
    local curl_log="${work}/curl.log"
    local custom_url="https://mirror.invalid/custom/libwidevinecdm.so"
    local rendered="${overlay_dir}/google-chrome-133.0.0.1.ebuild"
    local help_out rerun_out err_out before_manifest rc

    help_out="$("${SCRIPT_DIR}/update-chrome.sh" --help)"
    assert_contains "${help_out}" "UA Client Hints patching" \
        "update-chrome.sh --help documents UA Client Hints patching"
    assert_contains "${help_out}" "WIDEVINE_URL" \
        "update-chrome.sh --help documents WIDEVINE_URL"
    assert_not_contains "${help_out}" "/tmp/gentoo-mirror" \
        "update-chrome.sh --help omits /tmp/gentoo-mirror default"

    rc=0
    err_out="$("${SCRIPT_DIR}/update-chrome.sh" 2>&1)" || rc="${?}"
    assert_eq "1" "${rc}" "update-chrome.sh exits 1 without upstream_dir"
    assert_contains "${err_out}" \
        "Error: Missing required argument: upstream_dir" \
        "update-chrome.sh reports missing upstream_dir"

    install_mock_curl "${bin_dir}"
    write_upstream_chrome_fixture "${upstream_dir}" "133.0.0.1"

    : > "${curl_log}"
    CURL_LOG="${curl_log}" \
    CURL_STATIC_BODY="mock-widevine-env" \
    PATH="${bin_dir}:${PATH}" \
    WIDEVINE_URL="${custom_url}" \
        "${SCRIPT_DIR}/update-chrome.sh" \
        "${upstream_dir}" \
        "${overlay_dir}" >/dev/null

    assert_contains "$(cat "${rendered}")" "${custom_url}" \
        "two-arg update-chrome.sh writes env WIDEVINE_URL into ebuild"
    assert_not_contains "$(cat "${rendered}")" \
        "lively-flower-f91a.compact-orb.workers.dev" \
        "two-arg update-chrome.sh does not overwrite env with DEFAULT_WV_URL"
    assert_contains "$(cat "${curl_log}")" "GET ${custom_url}" \
        "two-arg update-chrome.sh fetches env WIDEVINE_URL"

    rerun_out="$(
        CURL_LOG="${curl_log}" \
        CURL_STATIC_BODY="mock-widevine-env" \
        PATH="${bin_dir}:${PATH}" \
        WIDEVINE_URL="${custom_url}" \
            "${SCRIPT_DIR}/update-chrome.sh" \
            "${upstream_dir}" \
            "${overlay_dir}"
    )"
    assert_eq "Google Chrome is already up to date." "${rerun_out}" \
        "two-arg update-chrome.sh converges on rerun with env WIDEVINE_URL"

    before_manifest="$(cat "${overlay_dir}/Manifest")"
    : > "${curl_log}"
    rc=0
    err_out="$(
        CURL_LOG="${curl_log}" \
        CURL_STATIC_BODY="mock-widevine-env" \
        PATH="${bin_dir}:${PATH}" \
        WIDEVINE_URL="http://127.0.0.1:1/libwidevinecdm.so" \
            "${SCRIPT_DIR}/update-chrome.sh" \
            "${upstream_dir}" \
            "${overlay_dir}" 2>&1
    )" || rc="${?}"
    if (( rc == 0 )); then
        fail "two-arg update-chrome.sh should reject non-HTTPS env WIDEVINE_URL"
    fi
    assert_contains "${err_out}" "WIDEVINE_URL must use https://" \
        "non-HTTPS env WIDEVINE_URL reports https:// error"
    assert_eq "" "$(cat "${curl_log}")" \
        "non-HTTPS env WIDEVINE_URL fails before fetching"
    assert_eq "${before_manifest}" "$(cat "${overlay_dir}/Manifest")" \
        "non-HTTPS env WIDEVINE_URL leaves Manifest unchanged"
}

test_chrome_positional_and_empty_widevine_url() {
    local work="${TMP_DIR}/pos-widevine-url"
    local bin_dir="${work}/bin"
    local upstream_dir="${work}/upstream"
    local overlay_dir="${work}/overlay"
    local curl_log="${work}/curl.log"
    local custom_url="https://mirror.invalid/custom/libwidevinecdm.so"
    local pos_url="https://positional.invalid/libwidevinecdm.so"
    local rendered="${overlay_dir}/google-chrome-133.0.0.1.ebuild"
    local default_url

    install_mock_curl "${bin_dir}"
    write_upstream_chrome_fixture "${upstream_dir}" "133.0.0.1"

    : > "${curl_log}"
    CURL_LOG="${curl_log}" \
    CURL_STATIC_BODY="mock-widevine-pos" \
    PATH="${bin_dir}:${PATH}" \
    WIDEVINE_URL="${custom_url}" \
        "${SCRIPT_DIR}/update-chrome.sh" \
        "${upstream_dir}" \
        "${overlay_dir}" \
        "${pos_url}" >/dev/null

    assert_contains "$(cat "${rendered}")" "${pos_url}" \
        "positional widevine_url overrides env WIDEVINE_URL in ebuild"
    assert_not_contains "$(cat "${rendered}")" "${custom_url}" \
        "positional widevine_url suppresses env WIDEVINE_URL in ebuild"
    assert_contains "$(cat "${curl_log}")" "GET ${pos_url}" \
        "positional widevine_url overrides env WIDEVINE_URL for fetch"

    default_url="$(
        # shellcheck source=.scripts/ebuild-common.sh
        source "${SCRIPT_DIR}/ebuild-common.sh"
        printf '%s\n' "${DEFAULT_WV_URL}"
    )"
    : > "${curl_log}"
    CURL_LOG="${curl_log}" \
    CURL_STATIC_BODY="mock-widevine-default" \
    PATH="${bin_dir}:${PATH}" \
    WIDEVINE_URL="" \
        "${SCRIPT_DIR}/update-chrome.sh" \
        "${upstream_dir}" \
        "${overlay_dir}" >/dev/null

    assert_contains "$(cat "${rendered}")" "${default_url}" \
        "empty WIDEVINE_URL falls back to DEFAULT_WV_URL in ebuild"
    assert_contains "$(cat "${curl_log}")" "GET ${default_url}" \
        "empty WIDEVINE_URL falls back to DEFAULT_WV_URL for fetch"
}

assert_verify_chrome_fails() {
    local staged="${1}"
    local ebuild_name="${2}"
    local wv_url="${3}"
    local wv_dist="${4}"
    local expected_err="${5}"
    local label="${6}"
    local err_out rc=0

    err_out="$(
        _verify_staged_chrome_ebuild \
            "${staged}" "${ebuild_name}" "${wv_url}" "${wv_dist}" 2>&1
    )" || rc="${?}"
    if (( rc == 0 )); then
        fail "${label}: expected _verify_staged_chrome_ebuild to fail"
    fi
    assert_contains "${err_out}" "${expected_err}" "${label}"
}

test_chrome_verify_staged_ebuild_rejects_mutations() {
    local work="${TMP_DIR}/verify-mutations"
    local upstream_dir="${work}/upstream"
    local ebuild_name="google-chrome-130.0.6723.58.ebuild"
    local base_staged="${work}/base.ebuild"
    local mutated="${work}/mutated.ebuild"
    local wv_url="https://example.invalid/libwidevinecdm.so"
    local wv_dist="libwidevinecdm-0123456789abcdef.so"
    local special='a\b&c|d/e${VAR}'
    local escaped rendered_special

    mkdir --parents "${work}"
    write_upstream_chrome_fixture "${upstream_dir}" "130.0.6723.58"

    # shellcheck source=.scripts/update-chrome.sh
    source "${SCRIPT_DIR}/update-chrome.sh"

    escaped="$(_escape_sed_replacement "${special}")"
    rendered_special="$(
        printf '__TOK__\n' | sed --expression="s|__TOK__|${escaped}|"
    )"
    assert_eq "${special}" "${rendered_special}" \
        "_escape_sed_replacement renders special characters verbatim"

    stage_ebuild \
        "${upstream_dir}/${ebuild_name}" \
        "${base_staged}" \
        "${wv_url}" \
        "${wv_dist}"
    _verify_staged_chrome_ebuild \
        "${base_staged}" "${ebuild_name}" "${wv_url}" "${wv_dist}"

    grep --fixed-strings --invert-match -- "${CHROME_PYTHON_COMPAT}" \
        "${base_staged}" > "${mutated}"
    assert_verify_chrome_fails "${mutated}" "${ebuild_name}" \
        "${wv_url}" "${wv_dist}" \
        "Error: Missing PYTHON_COMPAT in ${ebuild_name}." \
        "verifier rejects missing PYTHON_COMPAT"

    sed --expression="s| ${CHROME_PYTHON_ECLASS}||" \
        "${base_staged}" > "${mutated}"
    assert_verify_chrome_fails "${mutated}" "${ebuild_name}" \
        "${wv_url}" "${wv_dist}" \
        "Error: Missing python-any-r1 inherit in ${ebuild_name}." \
        "verifier rejects missing python-any-r1 inherit"

    grep --fixed-strings --invert-match -- "${CHROME_BDEPEND}" \
        "${base_staged}" > "${mutated}"
    assert_verify_chrome_fails "${mutated}" "${ebuild_name}" \
        "${wv_url}" "${wv_dist}" \
        "Error: Missing Python BDEPEND in ${ebuild_name}." \
        "verifier rejects missing BDEPEND"

    grep --fixed-strings --invert-match -- \
        'chromium_suid_sandbox_check_kernel_config' \
        "${base_staged}" > "${mutated}"
    assert_verify_chrome_fails "${mutated}" "${ebuild_name}" \
        "${wv_url}" "${wv_dist}" \
        "Error: Invalid pkg_setup in ${ebuild_name}." \
        "verifier rejects pkg_setup missing sandbox check"

    grep --fixed-strings --invert-match -- "${CHROME_PKG_SETUP_CALL}" \
        "${base_staged}" > "${mutated}"
    assert_verify_chrome_fails "${mutated}" "${ebuild_name}" \
        "${wv_url}" "${wv_dist}" \
        "Error: Invalid pkg_setup in ${ebuild_name}." \
        "verifier rejects pkg_setup missing python-any-r1_pkg_setup"

    sed --expression='s|^KEYWORDS=".*"|KEYWORDS="~amd64"|' \
        "${base_staged}" > "${mutated}"
    assert_verify_chrome_fails "${mutated}" "${ebuild_name}" \
        "${wv_url}" "${wv_dist}" \
        "Error: Failed to rewrite KEYWORDS in ${ebuild_name}." \
        "verifier rejects unrewritten KEYWORDS"

    sed --expression='s|^upstream_src_install()|orig_src_install()|' \
        "${base_staged}" > "${mutated}"
    assert_verify_chrome_fails "${mutated}" "${ebuild_name}" \
        "${wv_url}" "${wv_dist}" \
        "Error: Failed to rename src_install() in ${ebuild_name}." \
        "verifier rejects missing upstream_src_install()"

    grep --fixed-strings --invert-match -- "${CHROME_UACH_PATCH_CMD}" \
        "${base_staged}" > "${mutated}"
    assert_verify_chrome_fails "${mutated}" "${ebuild_name}" \
        "${wv_url}" "${wv_dist}" \
        "Error: Missing patch-chrome-uach.py call in ${ebuild_name}." \
        "verifier rejects missing patch-chrome-uach.py call"

    grep --fixed-strings --invert-match -- "${CHROME_UACH_PATCH_DIE}" \
        "${base_staged}" > "${mutated}"
    assert_verify_chrome_fails "${mutated}" "${ebuild_name}" \
        "${wv_url}" "${wv_dist}" \
        "Error: Missing patcher die guard in ${ebuild_name}." \
        "verifier rejects missing patcher die guard"

    grep --fixed-strings --invert-match -- "${CHROME_PAX_MARK_CMD}" \
        "${base_staged}" > "${mutated}"
    assert_verify_chrome_fails "${mutated}" "${ebuild_name}" \
        "${wv_url}" "${wv_dist}" \
        "Error: Missing pax-mark call in ${ebuild_name}." \
        "verifier rejects missing pax-mark call"

    local expected_cros_ua
    expected_cros_ua="$(chrome_cros_ua)"
    sed --expression="s|${expected_cros_ua}|CrOS x86_64 99999.0.0|" \
        "${base_staged}" > "${mutated}"
    assert_verify_chrome_fails "${mutated}" "${ebuild_name}" \
        "${wv_url}" "${wv_dist}" \
        "Error: Invalid ChromeOS UA version in ${ebuild_name}." \
        "verifier rejects wrong ChromeOS UA version"

    cp "${base_staged}" "${mutated}"
    printf '# %s\n' "${CHROME_LEGACY_CROS_UA_VER}" >> "${mutated}"
    assert_verify_chrome_fails "${mutated}" "${ebuild_name}" \
        "${wv_url}" "${wv_dist}" \
        "Error: Invalid ChromeOS UA version in ${ebuild_name}." \
        "verifier rejects legacy ChromeOS UA version 10066.0.0"

    sed --expression="s| -> ${wv_dist}||" "${base_staged}" > "${mutated}"
    assert_verify_chrome_fails "${mutated}" "${ebuild_name}" \
        "${wv_url}" "${wv_dist}" \
        "Error: Failed to rewrite SRC_URI in ${ebuild_name}." \
        "verifier rejects missing SRC_URI arrow rename"

    sed --expression="s|\"\${DISTDIR}/${wv_dist}\"|\"\${DISTDIR}/other\"|" \
        "${base_staged}" > "${mutated}"
    assert_verify_chrome_fails "${mutated}" "${ebuild_name}" \
        "${wv_url}" "${wv_dist}" \
        "Error: Failed to set Widevine distfile in ${ebuild_name}." \
        "verifier rejects missing Widevine distfile reference"

    sed --expression="s|automatic-journey overlay|gentoo tree|" \
        "${base_staged}" > "${mutated}"
    assert_verify_chrome_fails "${mutated}" "${ebuild_name}" \
        "${wv_url}" "${wv_dist}" \
        "Error: Failed to rewrite pkg_nofetch in ${ebuild_name}." \
        "verifier rejects unrewritten pkg_nofetch"

    sed --expression='s|use amd64 \|\| die.*|use x86 \|\| die "bad"|' \
        "${base_staged}" > "${mutated}"
    assert_verify_chrome_fails "${mutated}" "${ebuild_name}" \
        "${wv_url}" "${wv_dist}" \
        "Error: Failed to rewrite pkg_pretend in ${ebuild_name}." \
        "verifier rejects missing pkg_pretend amd64 check"

    sed --expression='/^pkg_pretend() {$/a\	# arm64' \
        "${base_staged}" > "${mutated}"
    assert_verify_chrome_fails "${mutated}" "${ebuild_name}" \
        "${wv_url}" "${wv_dist}" \
        "Error: Failed to rewrite pkg_pretend in ${ebuild_name}." \
        "verifier rejects forbidden arm64 in pkg_pretend"

    cp "${base_staged}" "${mutated}"
    printf 'if then\n' >> "${mutated}"
    assert_verify_chrome_fails "${mutated}" "${ebuild_name}" \
        "${wv_url}" "${wv_dist}" \
        "Error: Invalid shell syntax in ${ebuild_name}." \
        "verifier rejects invalid bash syntax"
}

test_chrome_cros_ua_reads_patcher_version() {
    local work="${TMP_DIR}/cros-ua-helper"
    local fake_patcher="${work}/patch-chrome-uach.py"

    mkdir --parents "${work}"
    # shellcheck source=.scripts/update-chrome.sh
    source "${SCRIPT_DIR}/update-chrome.sh"

    assert_eq "CrOS x86_64 14541.0.0" "$(chrome_cros_ua)" \
        "chrome_cros_ua reads VERSION_BYTES from default patcher"

    printf 'VERSION_BYTES = b"15117.0.0"\n' > "${fake_patcher}"
    assert_eq "CrOS x86_64 15117.0.0" \
        "$(chrome_cros_ua "${fake_patcher}")" \
        "chrome_cros_ua reflects updated VERSION_BYTES"

    printf '# no version constant\n' > "${fake_patcher}"
    if chrome_cros_ua "${fake_patcher}" >/dev/null 2>&1; then
        fail "chrome_cros_ua should fail when VERSION_BYTES is missing"
    fi

    if chrome_cros_ua "${work}/missing.py" >/dev/null 2>&1; then
        fail "chrome_cros_ua should fail when patcher file is missing"
    fi
}

test_chrome_cros_ua_reads_patcher_version
test_chrome_deb_filename_and_version
test_chrome_manifest_helpers
test_chrome_stage_metadata_and_ebuild_units
test_chrome_verify_staged_ebuild_rejects_mutations
test_chrome_src_install_valid_launcher
test_chrome_src_install_failure_guards
test_chrome_rejects_http_widevine_url
test_chrome_env_widevine_url_and_http_rejection
test_chrome_positional_and_empty_widevine_url
test_chrome_offline_render_and_rewrites
test_chrome_idempotent_rerun
test_chrome_fails_on_missing_maintainer
test_chrome_detects_same_size_widevine_drift
test_chrome_prunes_obsolete_ebuilds
echo "All update-chrome tests passed."
