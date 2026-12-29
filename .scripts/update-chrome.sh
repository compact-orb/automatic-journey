#!/usr/bin/env bash
# Update Google Chrome ebuilds with ChromeOS Widevine CDM and
# UA Client Hints patching.

_UPDATE_CHROME_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
_UPDATE_CHROME_REPO_ROOT="$(cd "${_UPDATE_CHROME_DIR}/.." && pwd)"

# shellcheck source=.scripts/ebuild-common.sh
source "${_UPDATE_CHROME_DIR}/ebuild-common.sh"

DEFAULT_OVERLAY="${_UPDATE_CHROME_REPO_ROOT}/www-client/google-chrome"

CHROME_PYTHON_COMPAT='PYTHON_COMPAT=( python3_{11..14} )'
CHROME_PYTHON_ECLASS='python-any-r1'
CHROME_BDEPEND='BDEPEND="${PYTHON_DEPS}"'
CHROME_PKG_SETUP_CALL='python-any-r1_pkg_setup'
CHROME_KEYWORDS='KEYWORDS="-* amd64"'
CHROME_UPSTREAM_SRC_INSTALL='upstream_src_install()'
CHROME_UACH_PATCH_CMD='"${EPYTHON}" "${FILESDIR}/patch-chrome-uach.py"'
CHROME_UACH_PATCH_DIE='die "Failed to patch Chrome UA Client Hints"'
CHROME_PAX_MARK_CMD='pax-mark m "${ED}/${CHROME_HOME}/chrome"'
CHROME_LEGACY_CROS_UA_VER='10066.0.0'
CHROME_NOFETCH_MSG='Please wait 24 hours and sync the '
CHROME_NOFETCH_MSG+='automatic-journey overlay before reporting a bug '
CHROME_NOFETCH_MSG+='for google-chrome fetch failures.'
CHROME_PRETEND_CHECK='use amd64 || die "${PN} only works on amd64."'

usage() {
    cat << 'EOF'
Usage: update-chrome.sh [options] <upstream_dir> [overlay_dir] [widevine_url]

Update Google Chrome ebuilds with ChromeOS Widevine CDM and
UA Client Hints patching.

Options:
  --help, -h          Show this help message
  --refresh-widevine  Accepted for compatibility (checksums always recomputed)

Arguments:
  upstream_dir  Upstream ebuild directory (required)
  overlay_dir   Target overlay directory (default: www-client/google-chrome)
  widevine_url  HTTPS URL for libwidevinecdm.so
                (default: WIDEVINE_URL env var, or DEFAULT_WV_URL)

Environment:
  WIDEVINE_URL  Fallback HTTPS URL for libwidevinecdm.so when widevine_url
                is omitted (default: DEFAULT_WV_URL in
                .scripts/ebuild-common.sh)
EOF
}

parse_args() {
    local -a positional_args=()

    SHOW_HELP=0
    while (( ${#} > 0 )); do
        case "${1}" in
            -h|--help)
                SHOW_HELP=1
                return 0
                ;;
            --refresh-widevine)
                shift
                ;;
            --)
                shift
                positional_args+=("${@}")
                break
                ;;
            -*)
                echo "Error: Unknown option: ${1}" >&2
                usage >&2
                return 1
                ;;
            *)
                positional_args+=("${1}")
                shift
                ;;
        esac
    done

    UPSTREAM_DIR="${positional_args[0]:-}"
    OVERLAY_DIR="${positional_args[1]:-${DEFAULT_OVERLAY}}"
    WIDEVINE_URL="${positional_args[2]:-${WIDEVINE_URL:-${DEFAULT_WV_URL}}}"

    if [[ -z "${UPSTREAM_DIR}" ]]; then
        echo "Error: Missing required argument: upstream_dir" >&2
        usage >&2
        return 1
    fi

    if [[ "${WIDEVINE_URL}" != https://* ]]; then
        echo "Error: WIDEVINE_URL must use https://: ${WIDEVINE_URL}" >&2
        return 1
    fi
}

# shellcheck disable=SC2120
chrome_cros_ua() {
    local patcher_path="${1:-${DEFAULT_OVERLAY}/files/patch-chrome-uach.py}"
    local version

    if [[ ! -f "${patcher_path}" ]]; then
        echo "Error: Missing UA-CH patcher: ${patcher_path}" >&2
        return 1
    fi

    version="$(
        awk -F '"' '
            /^VERSION_BYTES = b"[^"]+"$/ {
                print $2
                count++
            }
            END {
                if (count != 1) {
                    exit 1
                }
            }
        ' "${patcher_path}"
    )" || {
        echo "Error: Failed to read VERSION_BYTES from ${patcher_path}." >&2
        return 1
    }

    printf 'CrOS x86_64 %s\n' "${version}"
}

chrome_deb_filename() {
    local ebuild_path="${1}"
    local pv

    pv="$(extract_version "google-chrome" "${ebuild_path}")"
    pv="${pv%-r[0-9]*}"
    printf 'google-chrome-stable_%s-1_amd64.deb\n' "${pv}"
}

assemble_manifest() {
    local upstream_deb_manifest="${1}"
    local widevine_manifest_line="${2}"
    local output_manifest="${3}"

    cp "${upstream_deb_manifest}" "${output_manifest}" || return 1
    printf '%s\n' "${widevine_manifest_line}" >> "${output_manifest}" ||
        return 1
    LC_ALL=C sort --output="${output_manifest}" --unique "${output_manifest}"
}

count_manifest_dist_entries() {
    local manifest_path="${1}"
    local dist_name="${2}"

    awk -v name="${dist_name}" \
        '$1 == "DIST" && $2 == name { n++ } END { print n + 0 }' \
        "${manifest_path}"
}

stage_metadata() {
    local upstream_dir="${1}"
    local tmp_dir="${2}"
    local maintainer_expr

    if [[ ! -f "${upstream_dir}/metadata.xml" ]]; then
        return 0
    fi

    maintainer_expr='/^[[:space:]]*<maintainer[[:space:]>]/,'
    maintainer_expr+='/^[[:space:]]*<\/maintainer>$/c\'
    maintainer_expr+='\t<maintainer type="person">\n'
    maintainer_expr+='\t\t<email>compact-orb@compact-orb.ovh</email>\n'
    maintainer_expr+='\t\t<name>Compact Orb</name>\n'
    maintainer_expr+='\t</maintainer>'

    sed --expression="${maintainer_expr}" \
        "${upstream_dir}/metadata.xml" > "${tmp_dir}/metadata.xml" || return 1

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
        return 1
    fi
}

widevine_dist_name_from_line() {
    local manifest_line="${1}"
    local tag dist_name _

    read -r tag dist_name _ <<< "${manifest_line}"
    if [[ "${tag}" != "DIST" ||
        ! "${dist_name}" =~ ^libwidevinecdm-[0-9a-f]{16}\.so$ ]]; then
        echo "Error: Invalid Widevine Manifest entry: ${manifest_line}" >&2
        return 1
    fi

    printf '%s\n' "${dist_name}"
}

_escape_sed_replacement() {
    local value="${1}"
    value="${value//\\/\\\\}"
    value="${value//&/\\&}"
    value="${value//|/\\|}"
    printf '%s' "${value}"
}

_escape_sed_change_text() {
    local value="${1}"
    value="${value//\\/\\\\}"
    printf '%s' "${value}"
}

_transform_chrome_ebuild_headers() {
    local ebuild_path="${1}"

    LC_ALL=C \
        CHROME_PYTHON_COMPAT="${CHROME_PYTHON_COMPAT}" \
        CHROME_PYTHON_ECLASS="${CHROME_PYTHON_ECLASS}" \
        CHROME_BDEPEND="${CHROME_BDEPEND}" \
        CHROME_PKG_SETUP_CALL="${CHROME_PKG_SETUP_CALL}" \
        awk '
        function emit_inherit(line,    n, i, eclass, inserted, out, target) {
            target = ENVIRON["CHROME_PYTHON_ECLASS"]
            n = split(line, parts, /[[:space:]]+/)
            if (n < 2) {
                print line
                return
            }
            for (i = 2; i <= n; i++) {
                if (parts[i] == target) {
                    print line
                    return
                }
            }
            out = parts[1]
            inserted = 0
            for (i = 2; i <= n; i++) {
                eclass = parts[i]
                if (!inserted && eclass > target) {
                    out = out " " target
                    inserted = 1
                }
                out = out " " eclass
            }
            if (!inserted) {
                out = out " " target
            }
            print out
        }
        /^inherit / && !done_inherit {
            print ENVIRON["CHROME_PYTHON_COMPAT"]
            print ""
            emit_inherit($0)
            done_inherit = 1
            next
        }
        /^RDEPEND="$/ {
            in_rdepend = 1
        }
        in_rdepend && /^"$/ {
            print
            if (!done_bdepend) {
                print ""
                print ENVIRON["CHROME_BDEPEND"]
                done_bdepend = 1
            }
            in_rdepend = 0
            next
        }
        /^pkg_setup\(\) \{$/ {
            in_pkg_setup = 1
        }
        in_pkg_setup && /^\}$/ {
            print "\t" ENVIRON["CHROME_PKG_SETUP_CALL"]
            print
            in_pkg_setup = 0
            done_pkg_setup = 1
            next
        }
        { print }
        END {
            if (!done_inherit || !done_bdepend || !done_pkg_setup) {
                exit 2
            }
        }
    ' "${ebuild_path}"
}

_render_chrome_ebuild() {
    local ebuild_path="${1}"
    local staged_ebuild="${2}"
    local widevine_url="${3}"
    local widevine_dist="${4}"
    local src_uri_expr nofetch_expr pretend_expr
    local keywords_repl src_install_repl nofetch_text pretend_text

    if [[ ! "${widevine_dist}" =~ ^libwidevinecdm-[0-9a-f]{16}\.so$ ]]; then
        echo "Error: Invalid Widevine distfile name: ${widevine_dist}" >&2
        return 1
    fi

    if grep --extended-regexp --quiet '^(PYTHON_COMPAT|BDEPEND)=' \
        "${ebuild_path}"; then
        echo "Error: Unexpected PYTHON_COMPAT or BDEPEND in ${ebuild_path}." \
            >&2
        return 1
    fi

    src_uri_expr='/^SRC_URI="$/,/^"$/c\'
    src_uri_expr+='SRC_URI="\n'
    src_uri_expr+='\thttps://dl.google.com/linux/chrome/deb/pool/main/g/'
    src_uri_expr+='${MY_PN}/${MY_P}_amd64.deb\n'
    src_uri_expr+="\t${widevine_url} -> ${widevine_dist}\n\""

    nofetch_text="$(_escape_sed_change_text "${CHROME_NOFETCH_MSG}")"
    nofetch_expr='/^pkg_nofetch() {$/,/^}$/c\'
    nofetch_expr+='pkg_nofetch() {\n'
    nofetch_expr+='\teerror "'"${nofetch_text}"'"\n}'

    pretend_text="$(_escape_sed_change_text "${CHROME_PRETEND_CHECK}")"
    pretend_expr='/^pkg_pretend() {$/,/^}$/c\'
    pretend_expr+='pkg_pretend() {\n'
    pretend_expr+='\t# Protect against people using autounmask '
    pretend_expr+='overzealously\n'
    pretend_expr+="\t${pretend_text}\n}"

    if ! _transform_chrome_ebuild_headers "${ebuild_path}" \
        > "${staged_ebuild}"; then
        echo "Error: Failed to transform headers in ${ebuild_path}." >&2
        return 1
    fi

    keywords_repl="$(_escape_sed_replacement "${CHROME_KEYWORDS}")"
    src_install_repl="$(
        _escape_sed_replacement "${CHROME_UPSTREAM_SRC_INSTALL}"
    )"

    sed --in-place \
        --expression="s|^KEYWORDS=\".*\"|${keywords_repl}|" \
        --expression="s|^src_install()|${src_install_repl}|" \
        --expression='s/^\(\t*\)unpacker$/\1unpacker "${MY_P}_amd64.deb"/' \
        --expression="${src_uri_expr}" \
        --expression="${nofetch_expr}" \
        --expression="${pretend_expr}" \
        "${staged_ebuild}" || return 1

    _append_chrome_src_install "${staged_ebuild}" "${widevine_dist}"
}

_append_chrome_src_install() {
    local staged_ebuild="${1}"
    local widevine_dist="${2}"
    local cros_ua uach_cmd_repl uach_die_repl pax_mark_repl cros_ua_repl
    local wv_dist_repl

    cros_ua="$(chrome_cros_ua)" || return 1
    uach_cmd_repl="$(_escape_sed_replacement "${CHROME_UACH_PATCH_CMD}")"
    uach_die_repl="$(_escape_sed_replacement "${CHROME_UACH_PATCH_DIE}")"
    pax_mark_repl="$(_escape_sed_replacement "${CHROME_PAX_MARK_CMD}")"
    cros_ua_repl="$(_escape_sed_replacement "${cros_ua}")"
    wv_dist_repl="$(_escape_sed_replacement "${widevine_dist}")"

    # Append custom src_install (ebuilds use tabs)
    sed \
        --expression=':a; s/^\(\t*\)    /\1\t/; ta' \
        --expression="s|__UACH_PATCH_CMD__|${uach_cmd_repl}|g" \
        --expression="s|__UACH_PATCH_DIE__|${uach_die_repl}|g" \
        --expression="s|__PAX_MARK_CMD__|${pax_mark_repl}|g" \
        --expression="s|__CROS_UA__|${cros_ua_repl}|g" \
        --expression="s|__WIDEVINE_DIST__|${wv_dist_repl}|g" \
        << 'EOF' >> "${staged_ebuild}"

src_install() {
    upstream_src_install

    einfo "Patching Chrome UA Client Hints..."
    __UACH_PATCH_CMD__ \
        "${ED}/${CHROME_HOME}/chrome" || \
        __UACH_PATCH_DIE__
    # Re-apply PaX markings; apply_patches_atomic() replaces the binary via
    # os.replace() and drops prior markings.
    __PAX_MARK_CMD__

    einfo "Installing ChromeOS Atlas libwidevinecdm.so..."
    insinto "/${CHROME_HOME}/WidevineCdm/_platform_specific/linux_x64"
    newins "${DISTDIR}/__WIDEVINE_DIST__" libwidevinecdm.so

    # Add ChromeOS User-Agent and GPU video acceleration flags
    local chrome_ua="Mozilla/5.0 (X11; __CROS_UA__)"
    chrome_ua+=" AppleWebKit/537.36 (KHTML, like Gecko)"
    chrome_ua+=" Chrome/${PV%%.*}.0.0.0 Safari/537.36"
    local chrome_flags="--enable-features=AcceleratedVideoDecodeLinuxGL"
    chrome_flags+=",AcceleratedVideoDecodeLinuxZeroCopyGL"
    chrome_flags+=",AcceleratedVideoEncoder,VaapiOnNvidiaGPUs"

    dodir /etc/default
    cat <<- CONF > "${ED}/etc/default/google-chrome" || \
        die "Failed to write /etc/default/google-chrome"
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
    grep --fixed-strings --quiet 'source /etc/default/google-chrome' \
        "${ED}/${CHROME_HOME}/google-chrome" || \
        die "Failed to verify google-chrome launcher patch"
}
EOF
}

_extract_ebuild_block() {
    local file_path="${1}"
    local block_name="${2}"
    local start_re end_re

    if [[ "${block_name}" =~ ^[A-Z0-9_]+$ ]]; then
        start_re="^${block_name}=\"\$"
        end_re='^"$'
    else
        start_re="^${block_name}\\(\\) \\{\$"
        end_re='^\}$'
    fi

    START_RE="${start_re}" END_RE="${end_re}" awk '
        $0 ~ ENVIRON["START_RE"] { in_block = 1 }
        in_block { print }
        in_block && $0 ~ ENVIRON["END_RE"] { in_block = 0 }
    ' "${file_path}"
}

_require_file_line() {
    local file_path="${1}"
    local expected="${2}"
    local error_msg="${3}"

    if ! grep --fixed-strings --line-regexp --quiet -- \
        "${expected}" "${file_path}"; then
        echo "Error: ${error_msg}" >&2
        return 1
    fi
}

_require_file_fixed() {
    local file_path="${1}"
    local needle="${2}"
    local error_msg="${3}"

    if ! grep --fixed-strings --quiet -- "${needle}" "${file_path}"; then
        echo "Error: ${error_msg}" >&2
        return 1
    fi
}

_require_file_regex() {
    local file_path="${1}"
    local pattern="${2}"
    local error_msg="${3}"

    if ! grep --extended-regexp --quiet -- "${pattern}" "${file_path}"; then
        echo "Error: ${error_msg}" >&2
        return 1
    fi
}

_forbid_file_fixed() {
    local file_path="${1}"
    local needle="${2}"
    local error_msg="${3}"

    if grep --fixed-strings --quiet -- "${needle}" "${file_path}"; then
        echo "Error: ${error_msg}" >&2
        return 1
    fi
}

_require_block_fixed() {
    local block="${1}"
    local needle="${2}"
    local error_msg="${3}"

    if ! grep --fixed-strings --quiet -- "${needle}" <<< "${block}"; then
        echo "Error: ${error_msg}" >&2
        return 1
    fi
}

_forbid_block_fixed() {
    local block="${1}"
    local needle="${2}"
    local error_msg="${3}"

    if grep --fixed-strings --quiet -- "${needle}" <<< "${block}"; then
        echo "Error: ${error_msg}" >&2
        return 1
    fi
}

_verify_chrome_ebuild_blocks() {
    local staged_ebuild="${1}"
    local ebuild_name="${2}"
    local widevine_url="${3}"
    local widevine_dist="${4}"
    local block

    block="$(_extract_ebuild_block "${staged_ebuild}" "pkg_setup")"
    _require_block_fixed "${block}" \
        'chromium_suid_sandbox_check_kernel_config' \
        "Invalid pkg_setup in ${ebuild_name}." || return 1
    _require_block_fixed "${block}" "${CHROME_PKG_SETUP_CALL}" \
        "Invalid pkg_setup in ${ebuild_name}." || return 1

    block="$(_extract_ebuild_block "${staged_ebuild}" "SRC_URI")"
    _require_block_fixed "${block}" "${widevine_url} -> ${widevine_dist}" \
        "Failed to rewrite SRC_URI in ${ebuild_name}." || return 1

    block="$(_extract_ebuild_block "${staged_ebuild}" "pkg_nofetch")"
    _require_block_fixed "${block}" "${CHROME_NOFETCH_MSG}" \
        "Failed to rewrite pkg_nofetch in ${ebuild_name}." || return 1

    block="$(_extract_ebuild_block "${staged_ebuild}" "pkg_pretend")"
    _require_block_fixed "${block}" "${CHROME_PRETEND_CHECK}" \
        "Failed to rewrite pkg_pretend in ${ebuild_name}." || return 1
    _forbid_block_fixed "${block}" 'arm64' \
        "Failed to rewrite pkg_pretend in ${ebuild_name}." || return 1
}

_verify_staged_chrome_ebuild() {
    local staged_ebuild="${1}"
    local ebuild_name="${2}"
    local widevine_url="${3}"
    local widevine_dist="${4}"
    local inherit_re cros_ua

    cros_ua="$(chrome_cros_ua)" || return 1
    inherit_re="^inherit (.*[[:space:]])?${CHROME_PYTHON_ECLASS}"
    inherit_re+="([[:space:]]|\$)"
    _require_file_line "${staged_ebuild}" "${CHROME_PYTHON_COMPAT}" \
        "Missing PYTHON_COMPAT in ${ebuild_name}." || return 1
    _require_file_regex "${staged_ebuild}" "${inherit_re}" \
        "Missing python-any-r1 inherit in ${ebuild_name}." || return 1
    _require_file_line "${staged_ebuild}" "${CHROME_BDEPEND}" \
        "Missing Python BDEPEND in ${ebuild_name}." || return 1
    _require_file_line "${staged_ebuild}" "${CHROME_KEYWORDS}" \
        "Failed to rewrite KEYWORDS in ${ebuild_name}." || return 1
    _require_file_fixed "${staged_ebuild}" "${CHROME_UPSTREAM_SRC_INSTALL}" \
        "Failed to rename src_install() in ${ebuild_name}." || return 1
    _require_file_fixed "${staged_ebuild}" "${CHROME_UACH_PATCH_CMD}" \
        "Missing patch-chrome-uach.py call in ${ebuild_name}." || return 1
    _require_file_fixed "${staged_ebuild}" "${CHROME_UACH_PATCH_DIE}" \
        "Missing patcher die guard in ${ebuild_name}." || return 1
    _require_file_fixed "${staged_ebuild}" "${CHROME_PAX_MARK_CMD}" \
        "Missing pax-mark call in ${ebuild_name}." || return 1
    _require_file_fixed "${staged_ebuild}" "${cros_ua}" \
        "Invalid ChromeOS UA version in ${ebuild_name}." || return 1
    _forbid_file_fixed "${staged_ebuild}" "${CHROME_LEGACY_CROS_UA_VER}" \
        "Invalid ChromeOS UA version in ${ebuild_name}." || return 1
    _require_file_fixed "${staged_ebuild}" "\"\${DISTDIR}/${widevine_dist}\"" \
        "Failed to set Widevine distfile in ${ebuild_name}." || return 1

    _verify_chrome_ebuild_blocks "${staged_ebuild}" "${ebuild_name}" \
        "${widevine_url}" "${widevine_dist}" || return 1

    if ! bash -n "${staged_ebuild}"; then
        echo "Error: Invalid shell syntax in ${ebuild_name}." >&2
        return 1
    fi
}

stage_ebuild() {
    local ebuild_path="${1}"
    local staged_ebuild="${2}"
    local widevine_url="${3}"
    local widevine_dist="${4}"
    local ebuild_name

    ebuild_name="$(basename "${ebuild_path}")"
    _render_chrome_ebuild "${ebuild_path}" "${staged_ebuild}" \
        "${widevine_url}" "${widevine_dist}" || return 1
    _verify_staged_chrome_ebuild "${staged_ebuild}" "${ebuild_name}" \
        "${widevine_url}" "${widevine_dist}"
}

stage_ebuilds() {
    local tmp_dir="${1}"
    local widevine_url="${2}"
    local widevine_dist="${3}"
    shift 3

    local ebuild_path ebuild_name
    for ebuild_path in "${@}"; do
        ebuild_name="$(basename "${ebuild_path}")"
        stage_ebuild "${ebuild_path}" "${tmp_dir}/${ebuild_name}" \
            "${widevine_url}" "${widevine_dist}" || return 1
    done
}

stage_upstream_manifest() {
    local upstream_dir="${1}"
    local tmp_dir="${2}"
    local upstream_manifest="${upstream_dir}/Manifest"
    local upstream_deb_manifest="${tmp_dir}/upstream-deb.Manifest"
    local staged_ebuild deb_file

    if [[ ! -f "${upstream_manifest}" ]]; then
        echo "Error: Missing upstream Manifest: ${upstream_manifest}" >&2
        return 1
    fi

    if ! grep --extended-regexp '^DIST google-chrome-stable_.*_amd64\.deb ' \
        "${upstream_manifest}" > "${upstream_deb_manifest}"; then
        echo "Error: No upstream amd64 .deb entries in" \
            "${upstream_manifest}." >&2
        return 1
    fi

    for staged_ebuild in "${tmp_dir}"/google-chrome-*.ebuild; do
        [[ -f "${staged_ebuild}" ]] || continue
        deb_file="$(chrome_deb_filename "${staged_ebuild}")"
        if ! grep --fixed-strings --quiet -- "DIST ${deb_file} " \
            "${upstream_deb_manifest}"; then
            echo "Error: Missing upstream Manifest entry for ${deb_file}." >&2
            return 1
        fi
    done
}

fetch_widevine_manifest_entry() {
    local widevine_url="${1}"
    local tmp_dir="${2}"
    local tmp_widevine="${tmp_dir}/libwidevinecdm.so"

    echo "Downloading ${widevine_url} to compute checksums..." >&2
    widevine_manifest_entry "${widevine_url}" "${tmp_widevine}"
}

build_and_validate_manifest() {
    local tmp_dir="${1}"
    local upstream_deb_manifest="${2}"
    local widevine_manifest_line="${3}"
    local final_manifest="${4}"
    local widevine_dist="${5:-}"
    local staged_ebuild deb_file deb_count wv_count bare_wv_count

    if [[ -z "${widevine_dist}" ]]; then
        widevine_dist="$(
            widevine_dist_name_from_line "${widevine_manifest_line}"
        )" || return 1
    elif [[ ! "${widevine_dist}" =~ ^libwidevinecdm-[0-9a-f]{16}\.so$ ]]; then
        echo "Error: Invalid Widevine distfile name: ${widevine_dist}" >&2
        return 1
    fi

    assemble_manifest "${upstream_deb_manifest}" "${widevine_manifest_line}" \
        "${final_manifest}" || return 1

    for staged_ebuild in "${tmp_dir}"/google-chrome-*.ebuild; do
        [[ -f "${staged_ebuild}" ]] || continue
        deb_file="$(chrome_deb_filename "${staged_ebuild}")"
        deb_count="$(
            count_manifest_dist_entries "${final_manifest}" "${deb_file}"
        )"
        if (( deb_count != 1 )); then
            echo "Error: Expected 1 Manifest entry for ${deb_file}," \
                "found ${deb_count}." >&2
            return 1
        fi
    done

    wv_count="$(
        count_manifest_dist_entries "${final_manifest}" "${widevine_dist}"
    )"
    if (( wv_count != 1 )); then
        echo "Error: Expected 1 Manifest entry for ${widevine_dist}," \
            "found ${wv_count}." >&2
        return 1
    fi

    bare_wv_count="$(
        count_manifest_dist_entries "${final_manifest}" "libwidevinecdm.so"
    )"
    if (( bare_wv_count != 0 )); then
        echo "Error: Unexpected bare libwidevinecdm.so Manifest entry." >&2
        return 1
    fi
}

overlay_is_up_to_date() {
    local tmp_dir="${1}"
    local overlay_dir="${2}"
    local final_manifest="${3}"
    local manifest_file="${overlay_dir}/Manifest"
    local staged_ebuild ebuild_name local_ebuild_path local_name

    if [[ -f "${tmp_dir}/metadata.xml" ]]; then
        if [[ ! -f "${overlay_dir}/metadata.xml" ]] ||
            ! cmp --silent "${tmp_dir}/metadata.xml" \
                "${overlay_dir}/metadata.xml"; then
            return 1
        fi
    fi

    for staged_ebuild in "${tmp_dir}"/google-chrome-*.ebuild; do
        [[ -f "${staged_ebuild}" ]] || continue
        ebuild_name="$(basename "${staged_ebuild}")"
        if [[ ! -f "${overlay_dir}/${ebuild_name}" ]] ||
            ! cmp --silent "${staged_ebuild}" \
                "${overlay_dir}/${ebuild_name}"; then
            return 1
        fi
    done

    for local_ebuild_path in "${overlay_dir}"/google-chrome-*.ebuild; do
        [[ -f "${local_ebuild_path}" ]] || continue
        local_name="$(basename "${local_ebuild_path}")"
        if [[ ! -f "${tmp_dir}/${local_name}" ]]; then
            return 1
        fi
    done

    if [[ ! -f "${manifest_file}" ]] ||
        ! cmp --silent "${final_manifest}" "${manifest_file}"; then
        return 1
    fi

    return 0
}

apply_staged_updates() {
    local tmp_dir="${1}"
    local upstream_dir="${2}"
    local overlay_dir="${3}"
    local final_manifest="${4}"
    local manifest_file="${overlay_dir}/Manifest"
    local staged_ebuild ebuild_name local_ebuild_path local_name

    mkdir --parents "${overlay_dir}"

    if [[ -f "${tmp_dir}/metadata.xml" ]]; then
        cp "${tmp_dir}/metadata.xml" "${overlay_dir}/metadata.xml"
    fi

    for staged_ebuild in "${tmp_dir}"/google-chrome-*.ebuild; do
        [[ -f "${staged_ebuild}" ]] || continue
        ebuild_name="$(basename "${staged_ebuild}")"
        echo "Processing ${ebuild_name}..."
        cp "${staged_ebuild}" "${overlay_dir}/${ebuild_name}"
    done

    for local_ebuild_path in "${overlay_dir}"/google-chrome-*.ebuild; do
        [[ -f "${local_ebuild_path}" ]] || continue
        local_name="$(basename "${local_ebuild_path}")"
        if [[ ! -f "${upstream_dir}/${local_name}" ]]; then
            echo "Removing obsolete ebuild: ${local_name}"
            rm --force "${local_ebuild_path}"
        fi
    done

    echo "Updating Manifest..."
    cp "${final_manifest}" "${manifest_file}"

    echo "Updated ebuilds and Manifest."
}

main() {
    set -euo pipefail
    shopt -s nullglob

    parse_args "${@}" || return 1
    if (( SHOW_HELP == 1 )); then
        usage
        return 0
    fi

    local -a upstream_ebuilds=("${UPSTREAM_DIR}"/google-chrome-*.ebuild)
    if (( ${#upstream_ebuilds[@]} == 0 )); then
        echo "Error: No upstream google-chrome ebuilds in ${UPSTREAM_DIR}" >&2
        return 1
    fi

    create_updater_tmp_dir
    local tmp_dir="${UPDATER_TMP_DIR}"

    stage_metadata "${UPSTREAM_DIR}" "${tmp_dir}" || return 1

    local widevine_manifest_line widevine_dist_name
    widevine_manifest_line="$(
        fetch_widevine_manifest_entry "${WIDEVINE_URL}" "${tmp_dir}"
    )" || return 1
    widevine_dist_name="$(
        widevine_dist_name_from_line "${widevine_manifest_line}"
    )" || return 1

    stage_ebuilds \
        "${tmp_dir}" \
        "${WIDEVINE_URL}" \
        "${widevine_dist_name}" \
        "${upstream_ebuilds[@]}" || return 1
    stage_upstream_manifest "${UPSTREAM_DIR}" "${tmp_dir}" || return 1

    local final_manifest="${tmp_dir}/Manifest"
    build_and_validate_manifest \
        "${tmp_dir}" \
        "${tmp_dir}/upstream-deb.Manifest" \
        "${widevine_manifest_line}" \
        "${final_manifest}" \
        "${widevine_dist_name}" || return 1

    if overlay_is_up_to_date "${tmp_dir}" "${OVERLAY_DIR}" \
        "${final_manifest}"; then
        echo "Google Chrome is already up to date."
        return 0
    fi

    apply_staged_updates \
        "${tmp_dir}" \
        "${UPSTREAM_DIR}" \
        "${OVERLAY_DIR}" \
        "${final_manifest}"
}

if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    main "${@}"
fi
