#!/usr/bin/env bash
# Offline unit tests for net-mail/mail-mcp ebuild metadata and hooks.

set -euo pipefail

TESTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${TESTS_DIR}/.." && pwd)"
EBUILD_DIR="${REPO_ROOT}/net-mail/mail-mcp"

# shellcheck source=tests/lib/assert.sh
source "${TESTS_DIR}/lib/assert.sh"
# shellcheck source=tests/lib/ebuild-helpers.sh
source "${TESTS_DIR}/lib/ebuild-helpers.sh"

resolve_package_ebuild "${EBUILD_DIR}" "mail-mcp"

_metadata_probe_cb() {
    local inherited=""
    inherit() { inherited="${*}"; }
    # shellcheck disable=SC1090
    source "${EBUILD}"
    printf 'EAPI=%s\n' "${EAPI-}"
    printf 'INHERITED=%s\n' "${inherited}"
    printf 'BEGIN_BDEPEND\n%s\nEND_BDEPEND\n' "${BDEPEND-}"
}

test_metadata_and_rust_min_ver_ordering() {
    local out bdepend rc=0

    assert_rust_min_ver_before_inherit_cargo "${EBUILD}" "mail-mcp"

    out="$(
        run_ebuild_subshell "mail-mcp" "${EBUILD_PV}" "${EBUILD_DIR}/files" \
            _metadata_probe_cb
    )" || rc="${?}"

    assert_eq "0" "${rc}" "sourcing mail-mcp ebuild succeeds"
    assert_contains "${out}" "EAPI=8" "mail-mcp ebuild uses EAPI=8"
    assert_contains "${out}" "INHERITED=cargo systemd" \
        "mail-mcp ebuild inherits cargo and systemd"

    bdepend="$(
        sed --quiet '/^BEGIN_BDEPEND$/,/^END_BDEPEND$/p' <<< "${out}"
    )"
    assert_contains "${bdepend}" "dev-build/cmake" \
        "BDEPEND includes dev-build/cmake"
}

_src_install_cb() {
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
}

test_src_install() {
    local out rc=0

    out="$(
        run_ebuild_subshell "mail-mcp" "${EBUILD_PV}" "${EBUILD_DIR}/files" \
            _src_install_cb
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

_run_pkg_postinst_cb() {
    local replacing="${1}"

    export REPLACING_VERSIONS="${replacing}"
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
}

run_pkg_postinst() {
    local replacing="${1}"

    run_ebuild_subshell "mail-mcp" "${EBUILD_PV}" "${EBUILD_DIR}/files" \
        _run_pkg_postinst_cb "${replacing}"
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

test_systemd_unit_invariants() {
    local unit_file="${EBUILD_DIR}/files/mail-mcp.service"
    local content

    if [[ ! -f "${unit_file}" ]]; then
        fail "missing systemd unit at ${unit_file}"
    fi
    content="$(cat "${unit_file}")"

    assert_contains "${content}" "After=network-online.target" \
        "mail-mcp.service orders after network-online.target"
    assert_contains "${content}" "Wants=network-online.target" \
        "mail-mcp.service wants network-online.target"
    assert_contains "${content}" \
        "ConditionPathExists=/etc/mail-mcp/config.toml" \
        "mail-mcp.service keeps ConditionPathExists invariant"
    assert_contains "${content}" "StartLimitIntervalSec=60s" \
        "mail-mcp.service sets StartLimitIntervalSec=60s"
    assert_contains "${content}" "StartLimitBurst=5" \
        "mail-mcp.service sets StartLimitBurst=5"
    assert_contains "${content}" \
        "EnvironmentFile=-/etc/mail-mcp/mail-mcp.env" \
        "mail-mcp.service keeps EnvironmentFile invariant"
    assert_contains "${content}" \
        "LoadCredential=config.toml:/etc/mail-mcp/config.toml" \
        "mail-mcp.service keeps LoadCredential invariant"
    assert_contains "${content}" "MemoryHigh=128M" \
        "mail-mcp.service sets MemoryHigh=128M"
    assert_contains "${content}" "MemoryMax=256M" \
        "mail-mcp.service sets MemoryMax=256M"
    assert_contains "${content}" "OOMScoreAdjust=200" \
        "mail-mcp.service sets OOMScoreAdjust=200"
    assert_contains "${content}" "PrivateUsers=yes" \
        "mail-mcp.service sets PrivateUsers=yes"
    assert_contains "${content}" "ProcSubset=pid" \
        "mail-mcp.service sets ProcSubset=pid"
    assert_contains "${content}" \
        "StateDirectory=mail-mcp mail-mcp/attachments" \
        "mail-mcp.service keeps StateDirectory invariant"
    assert_contains "${content}" "TasksMax=64" \
        "mail-mcp.service sets TasksMax=64"
    assert_contains "${content}" "TimeoutStopSec=30s" \
        "mail-mcp.service sets TimeoutStopSec=30s"
    assert_contains "${content}" "Type=exec" \
        "mail-mcp.service sets Type=exec"
}

test_metadata_and_rust_min_ver_ordering
test_src_install
test_pkg_postinst
assert_filesdir_entries_exist "${EBUILD}" "${EBUILD_DIR}" "mail-mcp"
assert_metadata_maintainer "${EBUILD_DIR}"
test_systemd_unit_invariants
echo "All mail-mcp ebuild tests passed."
