#!/usr/bin/env bash
# Update Google Chrome ebuilds with ChromeOS Widevine CDM.

set -euo pipefail

shopt -s nullglob

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

# shellcheck source=.scripts/lib-net.sh
source "${SCRIPT_DIR}/lib-net.sh"
# shellcheck source=.scripts/ebuild-common.sh
source "${SCRIPT_DIR}/ebuild-common.sh"

DEFAULT_WV_URL="https://lively-flower-f91a.compact-orb.workers.dev"
DEFAULT_WV_URL+="/local/libwidevinecdm.so"

REFRESH_WIDEVINE=0
POSITIONAL_ARGS=()

usage() {
    cat << 'EOF'
Usage: update-chrome.sh [options] [upstream_dir] [overlay_dir] [widevine_url]

Update Google Chrome ebuilds with ChromeOS Widevine CDM.

Options:
  --help, -h          Show this help message
  --refresh-widevine  Re-download libwidevinecdm.so even if size is unchanged

Arguments:
  upstream_dir  Upstream ebuild directory
                (default: /tmp/gentoo-mirror/www-client/google-chrome)
  overlay_dir   Target overlay directory (default: www-client/google-chrome)
  widevine_url  HTTPS URL for libwidevinecdm.so
EOF
}

while (( ${#} > 0 )); do
    case "${1}" in
        -h|--help)
            usage
            exit 0
            ;;
        --refresh-widevine)
            REFRESH_WIDEVINE=1
            shift
            ;;
        --)
            shift
            POSITIONAL_ARGS+=("$@")
            break
            ;;
        -*)
            echo "Error: Unknown option: ${1}" >&2
            usage >&2
            exit 1
            ;;
        *)
            POSITIONAL_ARGS+=("${1}")
            shift
            ;;
    esac
done

DEFAULT_UPSTREAM="/tmp/gentoo-mirror/www-client/google-chrome"
UPSTREAM_DIR="${POSITIONAL_ARGS[0]:-${DEFAULT_UPSTREAM}}"
OVERLAY_DIR="${POSITIONAL_ARGS[1]:-${REPO_ROOT}/www-client/google-chrome}"
WIDEVINE_URL="${POSITIONAL_ARGS[2]:-${DEFAULT_WV_URL}}"

if [[ "${WIDEVINE_URL}" != https://* ]]; then
    echo "Error: WIDEVINE_URL must use https://: ${WIDEVINE_URL}" >&2
    exit 1
fi

upstream_ebuilds=("${UPSTREAM_DIR}"/google-chrome-*.ebuild)
if (( ${#upstream_ebuilds[@]} == 0 )); then
    echo "Error: No upstream google-chrome ebuilds in ${UPSTREAM_DIR}" >&2
    exit 1
fi

tmp_dir="$(mktemp --directory)"
trap 'rm --force --recursive "${tmp_dir}"' EXIT

# 1. Stage metadata.xml
if [[ -f "${UPSTREAM_DIR}/metadata.xml" ]]; then
    maintainer_expr='/^[[:space:]]*<maintainer[[:space:]>]/,'
    maintainer_expr+='/^[[:space:]]*<\/maintainer>$/c\'
    maintainer_expr+='\t<maintainer type="person">\n'
    maintainer_expr+='\t\t<email>compact-orb@compact-orb.ovh</email>\n'
    maintainer_expr+='\t\t<name>Compact Orb</name>\n'
    maintainer_expr+='\t</maintainer>'

    sed --expression="${maintainer_expr}" \
        "${UPSTREAM_DIR}/metadata.xml" > "${tmp_dir}/metadata.xml"

    if ! grep --fixed-strings --quiet -- '<maintainer type="person">' \
        "${tmp_dir}/metadata.xml" ||
        ! grep --fixed-strings --quiet -- \
            '<email>compact-orb@compact-orb.ovh</email>' \
            "${tmp_dir}/metadata.xml" ||
        ! grep --fixed-strings --quiet -- '<name>Compact Orb</name>' \
            "${tmp_dir}/metadata.xml" ||
        grep --fixed-strings --quiet -- 'chromium@gentoo.org' \
            "${tmp_dir}/metadata.xml"; then
        echo "Error: Failed to rewrite maintainer in metadata.xml." >&2
        exit 1
    fi
fi

# 2. Stage rendered upstream ebuilds
for ebuild_path in "${upstream_ebuilds[@]}"; do
    ebuild_name="$(basename "${ebuild_path}")"
    staged_ebuild="${tmp_dir}/${ebuild_name}"

    # Multiline SRC_URI replacement
    src_uri_expr='/^SRC_URI="$/,/^"$/c\'
    src_uri_expr+='SRC_URI="\n'
    src_uri_expr+='\thttps://dl.google.com/linux/chrome/deb/pool/main/g/'
    src_uri_expr+='${MY_PN}/${MY_P}_amd64.deb\n'
    src_uri_expr+="\t${WIDEVINE_URL}\n\""

    # Multiline pkg_nofetch and pkg_pretend replacements
    nofetch_expr='/^pkg_nofetch() {$/,/^}$/c\'
    nofetch_expr+='pkg_nofetch() {\n'
    nofetch_expr+='\teerror "Please wait 24 hours and sync the '
    nofetch_expr+='automatic-journey overlay before reporting a bug '
    nofetch_expr+='for google-chrome fetch failures."\n}'

    pretend_expr='/^pkg_pretend() {$/,/^}$/c\'
    pretend_expr+='pkg_pretend() {\n'
    pretend_expr+='\t# Protect against people using autounmask '
    pretend_expr+='overzealously\n'
    pretend_expr+='\tuse amd64 || die "${PN} only works on amd64."\n}'

    # Adapt upstream ebuild for this overlay
    sed \
        --expression='s/^KEYWORDS=".*"/KEYWORDS="-* amd64"/' \
        --expression='s/^src_install()/upstream_src_install()/' \
        --expression="${src_uri_expr}" \
        --expression="${nofetch_expr}" \
        --expression="${pretend_expr}" \
        "${ebuild_path}" > "${staged_ebuild}"

    # Append custom src_install (ebuilds use tabs)
    sed ':a; s/^\(\t*\)    /\1\t/; ta' << 'EOF' >> "${staged_ebuild}"

src_install() {
    upstream_src_install

    einfo "Installing ChromeOS Atlas libwidevinecdm.so..."
    local cdm_base="${ED}/${CHROME_HOME}/WidevineCdm/_platform_specific"
    local target_dir="${cdm_base}/linux_x64"
    cp "${DISTDIR}/libwidevinecdm.so" "${target_dir}/libwidevinecdm.so" || \
        die "Failed to copy Widevine CDM"

    # Add ChromeOS User-Agent and GPU video acceleration flags
    local chrome_ua="Mozilla/5.0 (X11; CrOS x86_64 10066.0.0)"
    chrome_ua+=" AppleWebKit/537.36 (KHTML, like Gecko)"
    chrome_ua+=" Chrome/${PV%%.*}.0.0.0 Safari/537.36"
    local chrome_flags="--enable-features=AcceleratedVideoDecodeLinuxGL"
    chrome_flags+=",AcceleratedVideoDecodeLinuxZeroCopyGL"
    chrome_flags+=",AcceleratedVideoEncoder,VaapiOnNvidiaGPUs"

    dodir /etc/default
    cat <<- CONF > "${ED}/etc/default/google-chrome"
    # ChromeOS User Agent for Widevine DRM streaming
    CHROME_USER_AGENT="${chrome_ua}"
    # Hardware video acceleration flags
    CHROME_FLAGS="${chrome_flags}"
    CONF

    local hook
    hook='if [[ -f /etc/default/google-chrome ]]; then\n'
    hook+='\tsource /etc/default/google-chrome\n'
    hook+='fi\n'
    hook+='if [[ -n "${CHROME_FLAGS:-}" ]]; then\n'
    hook+='\tset -- ${CHROME_FLAGS} "$@"\n'
    hook+='fi\n'
    hook+='if [[ -n "${CHROME_USER_AGENT:-}" ]]; then\n'
    hook+='\tset -- --user-agent="${CHROME_USER_AGENT}" "$@"\n'
    hook+='fi\n&'

    sed --in-place \
        "s|^exec -a .*|${hook}|" \
        "${ED}/${CHROME_HOME}/google-chrome" || \
        die "Failed to patch google-chrome launcher"
}
EOF

    if ! grep --fixed-strings --line-regexp --quiet \
        'KEYWORDS="-* amd64"' "${staged_ebuild}"; then
        echo "Error: Failed to rewrite KEYWORDS in ${ebuild_name}." >&2
        exit 1
    fi

    if ! grep --fixed-strings --quiet \
        'upstream_src_install()' "${staged_ebuild}"; then
        echo "Error: Failed to rename src_install() in ${ebuild_name}." >&2
        exit 1
    fi

    src_uri_block="$(awk '/^SRC_URI="$/,/^"$/' "${staged_ebuild}")"
    if ! grep --fixed-strings --quiet -- "${WIDEVINE_URL}" \
        <<< "${src_uri_block}"; then
        echo "Error: Failed to rewrite SRC_URI in ${ebuild_name}." >&2
        exit 1
    fi

    nofetch_block="$(awk '/^pkg_nofetch\(\) \{$/,/^}$/' "${staged_ebuild}")"
    if ! grep --fixed-strings --quiet -- \
        'sync the automatic-journey overlay' <<< "${nofetch_block}"; then
        echo "Error: Failed to rewrite pkg_nofetch in ${ebuild_name}." >&2
        exit 1
    fi

    pretend_block="$(awk '/^pkg_pretend\(\) \{$/,/^}$/' "${staged_ebuild}")"
    if ! grep --fixed-strings --quiet -- \
        'use amd64 || die "${PN} only works on amd64."' \
        <<< "${pretend_block}" ||
        grep --fixed-strings --quiet -- 'arm64' <<< "${pretend_block}"; then
        echo "Error: Failed to rewrite pkg_pretend in ${ebuild_name}." >&2
        exit 1
    fi

    if ! bash -n "${staged_ebuild}"; then
        echo "Error: Invalid shell syntax in ${ebuild_name}." >&2
        exit 1
    fi
done

# 3. Stage upstream .deb Manifest entries and preserve existing Widevine entry
upstream_manifest="${UPSTREAM_DIR}/Manifest"
if [[ ! -f "${upstream_manifest}" ]]; then
    echo "Error: Missing upstream Manifest: ${upstream_manifest}" >&2
    exit 1
fi

upstream_deb_manifest="${tmp_dir}/upstream-deb.Manifest"
if ! grep --extended-regexp '^DIST google-chrome-stable_.*_amd64\.deb ' \
    "${upstream_manifest}" > "${upstream_deb_manifest}"; then
    echo "Error: No upstream amd64 .deb entries in ${upstream_manifest}." >&2
    exit 1
fi

for staged_ebuild in "${tmp_dir}"/google-chrome-*.ebuild; do
    ebuild_name="$(basename "${staged_ebuild}")"
    pv="${ebuild_name#google-chrome-}"
    pv="${pv%.ebuild}"
    pv="${pv%-r[0-9]*}"
    deb_file="google-chrome-stable_${pv}-1_amd64.deb"
    if ! grep --fixed-strings --quiet -- "DIST ${deb_file} " \
        "${upstream_deb_manifest}"; then
        echo "Error: Missing upstream Manifest entry for ${deb_file}." >&2
        exit 1
    fi
done

manifest_file="${OVERLAY_DIR}/Manifest"
existing_widevine_line=""
if [[ -f "${manifest_file}" ]]; then
    existing_widevine_line="$(
        grep --extended-regexp '^DIST libwidevinecdm\.so ' "${manifest_file}" |
            head --lines=1 || true
    )"
fi

# 4. Exit early if all staged files match local copies and Widevine entry exists
if (( REFRESH_WIDEVINE == 0 )) && [[ -n "${existing_widevine_line}" ]]; then
    candidate_manifest="${tmp_dir}/candidate.Manifest"
    cp "${upstream_deb_manifest}" "${candidate_manifest}"
    printf '%s\n' "${existing_widevine_line}" >> "${candidate_manifest}"
    sort --output="${candidate_manifest}" --unique "${candidate_manifest}"

    up_to_date=1

    if [[ -f "${tmp_dir}/metadata.xml" ]]; then
        if [[ ! -f "${OVERLAY_DIR}/metadata.xml" ]] ||
            ! cmp --silent "${tmp_dir}/metadata.xml" \
                "${OVERLAY_DIR}/metadata.xml"; then
            up_to_date=0
        fi
    fi

    if (( up_to_date == 1 )); then
        for staged_ebuild in "${tmp_dir}"/google-chrome-*.ebuild; do
            ebuild_name="$(basename "${staged_ebuild}")"
            if [[ ! -f "${OVERLAY_DIR}/${ebuild_name}" ]] ||
                ! cmp --silent "${staged_ebuild}" \
                    "${OVERLAY_DIR}/${ebuild_name}"; then
                up_to_date=0
                break
            fi
        done
    fi

    if (( up_to_date == 1 )); then
        for local_ebuild_path in "${OVERLAY_DIR}"/google-chrome-*.ebuild; do
            local_name="$(basename "${local_ebuild_path}")"
            if [[ ! -f "${tmp_dir}/${local_name}" ]]; then
                up_to_date=0
                break
            fi
        done
    fi

    if (( up_to_date == 1 )); then
        if [[ ! -f "${manifest_file}" ]] ||
            ! cmp --silent "${candidate_manifest}" "${manifest_file}"; then
            up_to_date=0
        fi
    fi

    if (( up_to_date == 1 )); then
        echo "Google Chrome is already up to date."
        exit 0
    fi
fi

# 5. Resolve libwidevinecdm.so Manifest entry (reuse via HEAD if size unchanged)
widevine_manifest_line=""
if (( REFRESH_WIDEVINE == 0 )) && [[ -n "${existing_widevine_line}" ]]; then
    recorded_wv_size="$(awk '{print $3}' <<< "${existing_widevine_line}")"
    if [[ "${recorded_wv_size}" =~ ^[0-9]+$ ]]; then
        remote_wv_size=""
        if head_headers="$(NET_MAX_TIME="${NET_MAX_TIME:-30}" \
            net_curl --head --location "${WIDEVINE_URL}" 2>/dev/null)"; then
            remote_wv_size="$(
                printf '%s\n' "${head_headers}" |
                    tr --delete '\r' |
                    awk '
                        {
                            line = tolower($0)
                            if (line ~ /^http\//) {
                                val = ""
                            } else if (line ~ /^content-length:[[:space:]]*/) {
                                sub(/^content-length:[[:space:]]*/, "", line)
                                split(line, parts, /[[:space:]]+/)
                                val = parts[1]
                            }
                        }
                        END { print val }
                    '
            )"
        fi

        if [[ -n "${remote_wv_size}" &&
            "${remote_wv_size}" == "${recorded_wv_size}" ]]; then
            echo "Reusing existing Manifest entry for libwidevinecdm.so" \
                "(${recorded_wv_size} bytes unchanged)."
            widevine_manifest_line="${existing_widevine_line}"
        fi
    fi
fi

if [[ -z "${widevine_manifest_line}" ]]; then
    tmp_widevine="${tmp_dir}/libwidevinecdm.so"
    echo "Downloading ${WIDEVINE_URL} to compute checksums..."
    widevine_manifest_line="$(
        dist_manifest_entry "${WIDEVINE_URL}" "${tmp_widevine}" \
            "libwidevinecdm.so"
    )"
fi

# 6. Build and validate final Manifest in staging directory
final_manifest="${tmp_dir}/Manifest"
cp "${upstream_deb_manifest}" "${final_manifest}"
printf '%s\n' "${widevine_manifest_line}" >> "${final_manifest}"
sort --output="${final_manifest}" --unique "${final_manifest}"

for staged_ebuild in "${tmp_dir}"/google-chrome-*.ebuild; do
    ebuild_name="$(basename "${staged_ebuild}")"
    pv="${ebuild_name#google-chrome-}"
    pv="${pv%.ebuild}"
    pv="${pv%-r[0-9]*}"
    deb_file="google-chrome-stable_${pv}-1_amd64.deb"
    deb_count="$(
        awk -v name="${deb_file}" \
            '$1 == "DIST" && $2 == name { n++ } END { print n + 0 }' \
            "${final_manifest}"
    )"
    if (( deb_count != 1 )); then
        echo "Error: Expected 1 Manifest entry for ${deb_file}," \
            "found ${deb_count}." >&2
        exit 1
    fi
done

wv_count="$(
    awk -v name="libwidevinecdm.so" \
        '$1 == "DIST" && $2 == name { n++ } END { print n + 0 }' \
        "${final_manifest}"
)"
if (( wv_count != 1 )); then
    echo "Error: Expected 1 Manifest entry for libwidevinecdm.so," \
        "found ${wv_count}." >&2
    exit 1
fi

# 7. Apply staged updates to overlay directory
mkdir --parents "${OVERLAY_DIR}"

if [[ -f "${tmp_dir}/metadata.xml" ]]; then
    cp "${tmp_dir}/metadata.xml" "${OVERLAY_DIR}/metadata.xml"
fi

for staged_ebuild in "${tmp_dir}"/google-chrome-*.ebuild; do
    ebuild_name="$(basename "${staged_ebuild}")"
    echo "Processing ${ebuild_name}..."
    cp "${staged_ebuild}" "${OVERLAY_DIR}/${ebuild_name}"
done

for local_ebuild_path in "${OVERLAY_DIR}"/google-chrome-*.ebuild; do
    local_name="$(basename "${local_ebuild_path}")"
    if [[ ! -f "${UPSTREAM_DIR}/${local_name}" ]]; then
        echo "Removing obsolete ebuild: ${local_name}"
        rm --force "${local_ebuild_path}"
    fi
done

echo "Updating Manifest..."
cp "${final_manifest}" "${manifest_file}"

echo "Updated ebuilds and Manifest."
