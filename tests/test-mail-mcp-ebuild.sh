#!/usr/bin/env bash
# Offline unit tests for net-mail/mail-mcp ebuild metadata and hooks.

set -euo pipefail

TESTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${TESTS_DIR}/.." && pwd)"
EBUILD_DIR="${REPO_ROOT}/net-mail/mail-mcp"

# shellcheck source=tests/lib/assert.sh
source "${TESTS_DIR}/lib/assert.sh"
# shellcheck source=.scripts/ebuild-common.sh
source "${REPO_ROOT}/.scripts/ebuild-common.sh"

if ! EBUILD="$(select_latest_ebuild "${EBUILD_DIR}" "mail-mcp")" ||
    [[ -z "${EBUILD}" ]]; then
    fail "could not resolve mail-mcp ebuild in ${EBUILD_DIR}"
fi
EBUILD_VERSION="$(extract_version "${EBUILD_DIR}" "${EBUILD}")"
EBUILD_PV="${EBUILD_VERSION%-r[0-9]*}"
EBUILD_P="mail-mcp-${EBUILD_PV}"

test_metadata_and_rust_min_ver_ordering() {
    local out bdepend rc=0
    local at_inherit="" final_ver=""

    out="$(
        set +euo pipefail
        export PN="mail-mcp" PV="${EBUILD_PV}" P="${EBUILD_P}"
        export FILESDIR="${EBUILD_DIR}/files"
        at_inherit_cargo="NOT_CALLED"
        inherited=""
        inherit() {
            local eclass
            inherited="${*}"
            for eclass in "$@"; do
                if [[ "${eclass}" == "cargo" ]]; then
                    at_inherit_cargo="${RUST_MIN_VER-UNSET}"
                fi
            done
        }
        # shellcheck disable=SC1090
        source "${EBUILD}"
        printf 'EAPI=%s\n' "${EAPI-}"
        printf 'INHERITED=%s\n' "${inherited}"
        printf 'AT_INHERIT=%s\n' "${at_inherit_cargo}"
        printf 'FINAL=%s\n' "${RUST_MIN_VER-UNSET}"
        printf 'BEGIN_BDEPEND\n%s\nEND_BDEPEND\n' "${BDEPEND-}"
    )" || rc="${?}"

    assert_eq "0" "${rc}" "sourcing mail-mcp ebuild succeeds"
    assert_contains "${out}" "EAPI=8" "mail-mcp ebuild uses EAPI=8"
    assert_contains "${out}" "INHERITED=cargo systemd" \
        "mail-mcp ebuild inherits cargo and systemd"

    at_inherit="$(sed --quiet 's/^AT_INHERIT=//p' <<< "${out}")"
    final_ver="$(sed --quiet 's/^FINAL=//p' <<< "${out}")"

    if [[ ! "${at_inherit}" =~ ^[0-9]+(\.[0-9]+)+$ ]]; then
        fail "RUST_MIN_VER not set to valid version at inherit cargo" \
            "(got '${at_inherit}')"
    fi
    assert_eq "${final_ver}" "${at_inherit}" \
        "RUST_MIN_VER at inherit cargo matches final RUST_MIN_VER"

    bdepend="$(
        sed --quiet '/^BEGIN_BDEPEND$/,/^END_BDEPEND$/p' <<< "${out}"
    )"
    assert_contains "${bdepend}" "dev-build/cmake" \
        "BDEPEND includes dev-build/cmake"
}

test_src_install() {
    local out rc=0

    out="$(
        set +euo pipefail
        export PN="mail-mcp" PV="${EBUILD_PV}" P="${EBUILD_P}"
        export FILESDIR="${EBUILD_DIR}/files"
        inherit() { :; }
        cargo_src_install() { printf 'CARGO_SRC_INSTALL\n'; }
        systemd_dounit() { printf 'SYSTEMD_DOUNIT:%s\n' "${*}"; }
        insinto() { printf 'INSINTO:%s\n' "${*}"; }
        newins() { printf 'NEWINS:%s\n' "${*}"; }
        dodoc() {
            local doc
            for doc in "$@"; do
                printf 'DODOC:%s\n' "${doc}"
            done
        }
        # shellcheck disable=SC1090
        source "${EBUILD}"
        src_install
    )" || rc="${?}"

    assert_eq "0" "${rc}" "src_install exits 0"
    assert_contains "${out}" "CARGO_SRC_INSTALL" \
        "src_install invokes cargo_src_install"
    assert_contains "${out}" \
        "SYSTEMD_DOUNIT:${EBUILD_DIR}/files/mail-mcp.service" \
        "src_install installs mail-mcp.service"
    assert_contains "${out}" "INSINTO:/etc/mail-mcp" \
        "src_install targets /etc/mail-mcp"
    assert_contains "${out}" "NEWINS:.env.example mail-mcp.env.example" \
        "src_install installs /etc/mail-mcp/mail-mcp.env.example"
    assert_contains "${out}" "DODOC:AGENTS.md" \
        "src_install installs AGENTS.md from DOCS"
    assert_contains "${out}" "DODOC:CONTRIBUTING.md" \
        "src_install installs CONTRIBUTING.md from DOCS"
    assert_contains "${out}" "DODOC:README.md" \
        "src_install installs README.md from DOCS"
}

run_pkg_postinst() {
    local replacing="${1}"

    (
        set +euo pipefail
        export PN="mail-mcp" PV="${EBUILD_PV}" P="${EBUILD_P}"
        export FILESDIR="${EBUILD_DIR}/files"
        export REPLACING_VERSIONS="${replacing}"
        inherit() { :; }
        elog() { printf 'ELOG:%s\n' "${*}"; }
        ver_test() {
            local lhs="${1}" op="${2}" rhs="${3}"
            if [[ "${op}" != "-lt" ]]; then
                return 1
            fi
            [[ "${lhs}" != "${rhs}" &&
                "$(printf '%s\n%s\n' "${lhs}" "${rhs}" |
                    sort --version-sort | head --lines=1)" == "${lhs}" ]]
        }
        # shellcheck disable=SC1090
        source "${EBUILD}"
        pkg_postinst
    )
}

test_pkg_postinst() {
    local out rc=0

    out="$(run_pkg_postinst "")" || rc="${?}"
    assert_eq "0" "${rc}" "pkg_postinst exits 0 on fresh install"
    assert_contains "${out}" "ELOG:Create /etc/mail-mcp/config.toml" \
        "fresh install prints config.toml notice"
    assert_contains "${out}" "/etc/mail-mcp/mail-mcp.env.example" \
        "fresh install prints env example notice"
    assert_contains "${out}" "systemctl enable --now mail-mcp.service" \
        "fresh install prints systemctl enable instruction"

    rc=0
    out="$(run_pkg_postinst "0.7.4")" || rc="${?}"
    assert_eq "0" "${rc}" "pkg_postinst exits 0 on upgrade from < 0.7.5"
    assert_contains "${out}" "ELOG:Create /etc/mail-mcp/config.toml" \
        "upgrade from 0.7.4 prints setup notice"

    rc=0
    out="$(run_pkg_postinst "0.7.3 0.7.5")" || rc="${?}"
    assert_eq "0" "${rc}" \
        "pkg_postinst exits 0 on multi-version upgrade including < 0.7.5"
    assert_contains "${out}" "ELOG:Create /etc/mail-mcp/config.toml" \
        "multi-version upgrade with 0.7.3 prints setup notice"

    rc=0
    out="$(run_pkg_postinst "0.7.5")" || rc="${?}"
    assert_eq "0" "${rc}" "pkg_postinst exits 0 on upgrade from 0.7.5"
    assert_eq "" "${out}" "upgrade from 0.7.5 stays silent"

    rc=0
    out="$(run_pkg_postinst "0.8.0")" || rc="${?}"
    assert_eq "0" "${rc}" "pkg_postinst exits 0 on upgrade from > 0.7.5"
    assert_eq "" "${out}" "upgrade from 0.8.0 stays silent"
}

test_filesdir_entries_exist() {
    local -a refs=()
    local ref file

    mapfile -t refs < <(
        grep --extended-regexp --only-matching \
            '\$\{FILESDIR\}(/"|"/|/)[^[:space:]"'"'"']+' "${EBUILD}"
    )

    if (( ${#refs[@]} == 0 )); then
        fail "expected at least one FILESDIR reference in ${EBUILD}"
    fi

    for ref in "${refs[@]}"; do
        file="${ref#\$\{FILESDIR\}}"
        file="${file#\"}"
        file="${file#/}"
        file="${file#\"}"
        file="${file//\$\{PN\}/mail-mcp}"
        if [[ ! -f "${EBUILD_DIR}/files/${file}" ]]; then
            fail "missing FILESDIR file: ${EBUILD_DIR}/files/${file}"
        fi
    done
}

test_metadata_maintainer() {
    local metadata_file="${EBUILD_DIR}/metadata.xml"
    local content

    if [[ ! -f "${metadata_file}" ]]; then
        fail "missing metadata.xml at ${metadata_file}"
    fi
    content="$(cat "${metadata_file}")"

    assert_contains "${content}" "<email>compact-orb@compact-orb.ovh</email>" \
        "metadata.xml lists overlay maintainer email"
    assert_contains "${content}" "<name>Compact Orb</name>" \
        "metadata.xml lists overlay maintainer name"
}

test_systemd_unit_invariants() {
    local unit_file="${EBUILD_DIR}/files/mail-mcp.service"
    local content

    if [[ ! -f "${unit_file}" ]]; then
        fail "missing systemd unit at ${unit_file}"
    fi
    content="$(cat "${unit_file}")"

    assert_contains "${content}" \
        "ConditionPathExists=/etc/mail-mcp/config.toml" \
        "mail-mcp.service keeps ConditionPathExists invariant"
    assert_contains "${content}" \
        "EnvironmentFile=-/etc/mail-mcp/mail-mcp.env" \
        "mail-mcp.service keeps EnvironmentFile invariant"
    assert_contains "${content}" \
        "LoadCredential=config.toml:/etc/mail-mcp/config.toml" \
        "mail-mcp.service keeps LoadCredential invariant"
    assert_contains "${content}" \
        "StateDirectory=mail-mcp mail-mcp/attachments" \
        "mail-mcp.service keeps StateDirectory invariant"
}

test_metadata_and_rust_min_ver_ordering
test_src_install
test_pkg_postinst
test_filesdir_entries_exist
test_metadata_maintainer
test_systemd_unit_invariants
echo "All mail-mcp ebuild tests passed."
