#!/usr/bin/env bash
# Offline unit tests for net-vpn/glowing-computing-machine ebuild hooks.

set -euo pipefail

TESTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${TESTS_DIR}/.." && pwd)"
EBUILD_DIR="${REPO_ROOT}/net-vpn/glowing-computing-machine"

# shellcheck source=tests/lib/assert.sh
source "${TESTS_DIR}/lib/assert.sh"
# shellcheck source=tests/lib/ebuild-helpers.sh
source "${TESTS_DIR}/lib/ebuild-helpers.sh"

resolve_package_ebuild "${EBUILD_DIR}" "glowing-computing-machine"

TMP_DIR="$(mktemp --directory)"
trap 'rm --force --recursive "${TMP_DIR}"' EXIT

write_postinst_stubs() {
    local work="${1}"
    local sysctl_rc="${2}"
    local nmcli_rc="${3}"
    local nm_active_rc="${4}"
    local reload_rc="${5}"
    local include_sysctl="${6:-1}"
    local include_nmcli="${7:-1}"

    if [[ "${include_sysctl}" == "1" ]]; then
        write_executable_stub "${work}/bin/sysctl" << EOF
printf 'sysctl %s\n' "\${*}" >> "${work}/calls.log"
if (( ${sysctl_rc} != 0 )); then
    printf 'sysctl: cannot write /proc/sys: Read-only file system\n' >&2
    exit ${sysctl_rc}
fi
printf 'net.ipv4.conf.all.rp_filter = 2\n'
exit 0
EOF
    fi

    if [[ "${include_nmcli}" == "1" ]]; then
        write_executable_stub "${work}/bin/nmcli" << EOF
printf 'nmcli %s\n' "\${*}" >> "${work}/calls.log"
if (( ${nmcli_rc} != 0 )); then
    printf 'Error: NetworkManager reload failed.\n' >&2
    exit ${nmcli_rc}
fi
exit 0
EOF
    fi

    write_executable_stub "${work}/bin/systemctl" << EOF
printf 'systemctl %s\n' "\${*}" >> "${work}/calls.log"
if [[ "\${1-}" == "is-active" ]]; then
    exit ${nm_active_rc}
fi
if [[ "\${1-}" == "daemon-reload" ]]; then
    if (( ${reload_rc} != 0 )); then
        printf 'Failed to reload daemon: Access denied\n' >&2
        exit ${reload_rc}
    fi
    exit 0
fi
exit 0
EOF
}

_run_pkg_postinst_cb() {
    local work="${1}"
    local root_val="${2}"
    local eroot_val="${3}"
    local booted_rc="${4}"

    export PATH="${work}/bin"
    export PYTHON_DEPS=""
    export ROOT="${root_val}"
    export EROOT="${eroot_val}"
    elog() { printf 'ELOG:%s\n' "${*}"; }
    ewarn() { printf 'EWARN:%s\n' "${*}"; }
    systemd_is_booted() { return "${booted_rc}"; }
    # shellcheck disable=SC1090
    source "${EBUILD}"
    pkg_postinst
}

run_pkg_postinst() {
    local work="${1}"
    local root_val="${2}"
    local eroot_val="${3}"
    local booted_rc="${4}"

    run_ebuild_subshell "glowing-computing-machine" "${EBUILD_PV}" \
        "${EBUILD_DIR}/files" \
        _run_pkg_postinst_cb "${work}" "${root_val}" "${eroot_val}" \
        "${booted_rc}"
}

test_postinst_reloads_succeed() {
    local work="${TMP_DIR}/postinst-ok"
    local out calls rc=0

    write_postinst_stubs "${work}" 0 0 0 0
    out="$(run_pkg_postinst "${work}" "" "" 0 2>&1)" || rc="${?}"
    calls="$(cat "${work}/calls.log")"

    assert_eq "0" "${rc}" "successful pkg_postinst exits 0"
    assert_contains "${calls}" "sysctl --load /etc/sysctl.d/90-gcm.conf" \
        "runs sysctl --load"
    assert_contains "${calls}" \
        "systemctl is-active --quiet NetworkManager.service" \
        "checks NetworkManager.service status"
    assert_contains "${calls}" "nmcli general reload" \
        "runs nmcli general reload when NetworkManager is active"
    assert_contains "${calls}" "systemctl daemon-reload" \
        "runs systemctl daemon-reload"
    assert_not_contains "${out}" "EWARN:" \
        "successful reloads emit no warnings"
    assert_not_contains "${out}" "net.ipv4.conf.all.rp_filter" \
        "sysctl stdout stays suppressed on success"
    assert_contains "${out}" "ELOG:Quick setup:" \
        "prints quick setup instructions"
}

test_postinst_sysctl_failure_warns() {
    local work="${TMP_DIR}/postinst-sysctl-fail"
    local out calls rc=0

    write_postinst_stubs "${work}" 1 0 0 0
    out="$(run_pkg_postinst "${work}" "" "" 0 2>&1)" || rc="${?}"
    calls="$(cat "${work}/calls.log")"

    assert_eq "0" "${rc}" "failed sysctl does not abort pkg_postinst"
    assert_contains "${calls}" "sysctl --load /etc/sysctl.d/90-gcm.conf" \
        "attempts sysctl --load"
    assert_contains "${out}" "Read-only file system" \
        "preserves sysctl stderr on failure"
    assert_contains "${out}" \
        "EWARN:sysctl --load /etc/sysctl.d/90-gcm.conf failed; run manually." \
        "emits ewarn with manual sysctl retry command"
    assert_contains "${calls}" "nmcli general reload" \
        "continues to nmcli reload after sysctl failure"
    assert_contains "${calls}" "systemctl daemon-reload" \
        "continues to systemctl daemon-reload after sysctl failure"
    assert_contains "${out}" "ELOG:Quick setup:" \
        "still prints quick setup instructions after sysctl failure"
}

test_postinst_nmcli_failure_warns() {
    local work="${TMP_DIR}/postinst-nmcli-fail"
    local out calls rc=0

    write_postinst_stubs "${work}" 0 1 0 0
    out="$(run_pkg_postinst "${work}" "" "" 0 2>&1)" || rc="${?}"
    calls="$(cat "${work}/calls.log")"

    assert_eq "0" "${rc}" "failed nmcli does not abort pkg_postinst"
    assert_contains "${calls}" "nmcli general reload" \
        "attempts nmcli general reload"
    assert_contains "${out}" "Error: NetworkManager reload failed." \
        "preserves nmcli stderr on failure"
    assert_contains "${out}" \
        "EWARN:nmcli general reload failed; run manually." \
        "emits ewarn with manual nmcli retry command"
    assert_contains "${calls}" "systemctl daemon-reload" \
        "continues to systemctl daemon-reload after nmcli failure"
    assert_contains "${out}" "ELOG:Quick setup:" \
        "still prints quick setup instructions after nmcli failure"
}

test_postinst_daemon_reload_failure_warns() {
    local work="${TMP_DIR}/postinst-daemon-reload-fail"
    local out calls rc=0

    write_postinst_stubs "${work}" 0 0 0 1
    out="$(run_pkg_postinst "${work}" "" "" 0 2>&1)" || rc="${?}"
    calls="$(cat "${work}/calls.log")"

    assert_eq "0" "${rc}" "failed daemon-reload does not abort pkg_postinst"
    assert_contains "${calls}" "systemctl daemon-reload" \
        "attempts systemctl daemon-reload"
    assert_contains "${out}" "Failed to reload daemon: Access denied" \
        "preserves systemctl stderr on failure"
    assert_contains "${out}" \
        "EWARN:systemctl daemon-reload failed; run manually." \
        "emits ewarn with manual systemctl retry command"
    assert_contains "${out}" "ELOG:Quick setup:" \
        "still prints quick setup instructions after daemon-reload failure"
}

test_postinst_non_empty_root_skips_reloads() {
    local work="${TMP_DIR}/postinst-root"
    local out rc=0

    write_postinst_stubs "${work}" 1 1 0 1
    out="$(run_pkg_postinst "${work}" "/mnt/gentoo" "/mnt/gentoo" 0 2>&1)" \
        || rc="${?}"

    assert_eq "0" "${rc}" "non-empty ROOT exits 0"
    if [[ -e "${work}/calls.log" ]]; then
        fail "non-empty ROOT should not invoke sysctl, nmcli, or systemctl"
    fi
    assert_not_contains "${out}" "EWARN:" \
        "non-empty ROOT emits no warnings"
    assert_contains "${out}" "ELOG:Quick setup:" \
        "non-empty ROOT still prints quick setup instructions"
}

test_postinst_missing_binaries_skip_quietly() {
    local work="${TMP_DIR}/postinst-missing-bins"
    local out calls rc=0

    write_postinst_stubs "${work}" 0 0 0 0 0 0
    out="$(run_pkg_postinst "${work}" "" "" 0 2>&1)" || rc="${?}"
    calls="$(cat "${work}/calls.log")"

    assert_eq "0" "${rc}" "missing sysctl and nmcli exits 0"
    assert_not_contains "${calls}" "sysctl" \
        "skips sysctl when binary is missing"
    assert_not_contains "${calls}" "nmcli" \
        "skips nmcli when binary is missing"
    assert_not_contains "${calls}" "is-active" \
        "skips NetworkManager active check when nmcli is missing"
    assert_contains "${calls}" "systemctl daemon-reload" \
        "still runs systemctl daemon-reload when sysctl and nmcli are missing"
    assert_not_contains "${out}" "EWARN:" \
        "missing binaries emit no warnings"
}

test_postinst_inactive_networkmanager_skips_nmcli() {
    local work="${TMP_DIR}/postinst-nm-inactive"
    local out calls rc=0

    write_postinst_stubs "${work}" 0 1 3 0
    out="$(run_pkg_postinst "${work}" "" "" 0 2>&1)" || rc="${?}"
    calls="$(cat "${work}/calls.log")"

    assert_eq "0" "${rc}" "inactive NetworkManager exits 0"
    assert_contains "${calls}" \
        "systemctl is-active --quiet NetworkManager.service" \
        "checks NetworkManager.service status"
    assert_not_contains "${calls}" "nmcli" \
        "skips nmcli general reload when NetworkManager.service is inactive"
    assert_contains "${calls}" "systemctl daemon-reload" \
        "still runs systemctl daemon-reload when NetworkManager is inactive"
    assert_not_contains "${out}" "EWARN:" \
        "inactive NetworkManager emits no warnings"
}

test_postinst_non_booted_systemd_skips_systemd_reloads() {
    local work="${TMP_DIR}/postinst-no-systemd"
    local out calls rc=0

    write_postinst_stubs "${work}" 0 1 0 1
    out="$(run_pkg_postinst "${work}" "" "" 1 2>&1)" || rc="${?}"
    calls="$(cat "${work}/calls.log")"

    assert_eq "0" "${rc}" "non-booted systemd exits 0"
    assert_contains "${calls}" "sysctl --load /etc/sysctl.d/90-gcm.conf" \
        "still runs sysctl --load when systemd is not booted"
    assert_not_contains "${calls}" "nmcli" \
        "skips nmcli general reload when systemd is not booted"
    assert_not_contains "${calls}" "systemctl" \
        "skips systemctl calls when systemd is not booted"
    assert_not_contains "${out}" "EWARN:" \
        "non-booted systemd emits no warnings"
}

_run_pkg_setup_cb() {
    local work="${1}"
    local use_test="${2}"

    export PYTHON_DEPS=""
    use() { [[ "${1}" == "test" && "${use_test}" == "1" ]]; }
    python-any-r1_pkg_setup() {
        printf 'python-any-r1_pkg_setup\n' >> "${work}/calls.log"
    }
    # shellcheck disable=SC1090
    source "${EBUILD}"
    pkg_setup
}

run_pkg_setup() {
    local work="${1}"
    local use_test="${2}"

    run_ebuild_subshell "glowing-computing-machine" "${EBUILD_PV}" \
        "${EBUILD_DIR}/files" _run_pkg_setup_cb "${work}" "${use_test}"
}

_python_any_r1_probe_cb() {
    export PYTHON_DEPS="|| ( dev-lang/python:3.13[sqlite] )"
    inherit() {
        printf 'INHERIT:%s\n' "${*}"
        # shellcheck disable=SC2154
        printf 'PYTHON_COMPAT_COUNT:%d\n' "${#PYTHON_COMPAT[@]}"
        printf 'PYTHON_REQ_USE:%s\n' "${PYTHON_REQ_USE-}"
    }
    # shellcheck disable=SC1090
    source "${EBUILD}"
    printf 'BDEPEND:%s\n' "${BDEPEND-}"
}

test_python_any_r1_metadata_and_bdepend() {
    local out rc=0

    out="$(
        run_ebuild_subshell "glowing-computing-machine" "${EBUILD_PV}" \
            "${EBUILD_DIR}/files" _python_any_r1_probe_cb
    )" || rc="${?}"

    assert_eq "0" "${rc}" "sourcing ebuild succeeds"
    assert_contains "${out}" "INHERIT:python-any-r1 systemd toolchain-funcs" \
        "inherits python-any-r1 alongside systemd and toolchain-funcs"
    assert_not_contains "${out}" "PYTHON_COMPAT_COUNT:0" \
        "sets PYTHON_COMPAT before inherit"
    assert_contains "${out}" "PYTHON_REQ_USE:sqlite" \
        "sets PYTHON_REQ_USE=sqlite before inherit"
    assert_contains "${out}" "|| ( dev-lang/python:3.13[sqlite] )" \
        "BDEPEND includes PYTHON_DEPS"
    assert_contains "${out}" "app-misc/jq" \
        "BDEPEND includes app-misc/jq"
    assert_contains "${out}" "dev-libs/openssl" \
        "BDEPEND includes dev-libs/openssl"
    assert_contains "${out}" "net-misc/curl[ssl]" \
        "BDEPEND includes net-misc/curl[ssl]"
    assert_contains "${out}" "net-vpn/wireguard-tools" \
        "BDEPEND includes net-vpn/wireguard-tools"
}

test_pkg_setup_use_test_enabled() {
    local work="${TMP_DIR}/pkg-setup-test-on"
    local calls rc=0

    mkdir --parents "${work}"
    run_pkg_setup "${work}" "1" || rc="${?}"
    calls="$(cat "${work}/calls.log")"

    assert_eq "0" "${rc}" "pkg_setup exits 0 when USE=test"
    assert_contains "${calls}" "python-any-r1_pkg_setup" \
        "pkg_setup runs python-any-r1_pkg_setup when USE=test"
}

test_pkg_setup_use_test_disabled() {
    local work="${TMP_DIR}/pkg-setup-test-off"
    local rc=0

    mkdir --parents "${work}"
    run_pkg_setup "${work}" "0" || rc="${?}"

    assert_eq "0" "${rc}" "pkg_setup exits 0 when USE=-test"
    if [[ -e "${work}/calls.log" ]]; then
        fail "pkg_setup should skip python-any-r1_pkg_setup when USE=-test"
    fi
}

_src_test_epython_cb() {
    local work="${1}"

    cd "${work}" || exit 1
    export PATH="${work}/bin"
    export PYTHON_DEPS="" EPYTHON="python3.13"
    tc-getAR() { printf 'llvm-ar\n'; }
    tc-getCXX() { printf 'c++\n'; }
    emake() { printf 'emake %s\n' "${*}" >> "${work}/calls.log"; }
    die() { printf 'DIE:%s\n' "${*}" >&2; exit 42; }
    # shellcheck disable=SC1090
    source "${EBUILD}"
    src_test
}

test_src_test_uses_epython() {
    local work="${TMP_DIR}/src-test-epython"
    local calls rc=0

    write_executable_stub "${work}/tests/lint.sh" << EOF
printf 'script lint.sh\n' >> "${work}/calls.log"
exit 0
EOF

    write_executable_stub "${work}/bin/python3.13" << EOF
printf 'epython %s\n' "\${*}" >> "${work}/calls.log"
exit 0
EOF

    write_executable_stub "${work}/bin/python3" << EOF
printf 'raw-python3 %s\n' "\${*}" >> "${work}/calls.log"
exit 1
EOF

    run_ebuild_subshell "glowing-computing-machine" "${EBUILD_PV}" \
        "${EBUILD_DIR}/files" _src_test_epython_cb "${work}" || rc="${?}"
    calls="$(cat "${work}/calls.log")"

    assert_eq "0" "${rc}" "src_test exits 0 with EPYTHON stub"
    assert_contains "${calls}" \
        "emake AR=llvm-ar CXX=c++ -C control-server test-unit" \
        "src_test passes tc-getAR and tc-getCXX to control-server test-unit"
    assert_contains "${calls}" "script lint.sh" \
        "src_test invokes tests/lint.sh"
    assert_contains "${calls}" "emake test-shell" \
        "src_test invokes emake test-shell"
    assert_contains "${calls}" \
        "epython -m unittest discover -s tests -p test_*.py -v" \
        "src_test invokes EPYTHON for unittest"
    assert_not_contains "${calls}" "raw-python3" \
        "src_test does not invoke raw python3"
}

_run_src_install_cb() {
    local work="${1}"
    local eprefix_val="${2}"

    export PYTHON_DEPS=""
    export EPREFIX="${eprefix_val}"
    export D="${work}/image"
    export ED="${D}${EPREFIX}"
    systemd_get_systemunitdir() {
        printf '%s/usr/lib/systemd/system\n' "${EPREFIX}"
    }
    emake() {
        printf '%s\n' "$@" > "${work}/emake.log"
    }
    dodoc() {
        printf 'dodoc %s\n' "${*}" >> "${work}/calls.log"
    }
    die() { printf 'DIE:%s\n' "${*}" >&2; exit 42; }
    # shellcheck disable=SC1090
    source "${EBUILD}"
    src_install
}

run_src_install() {
    local work="${1}"
    local eprefix_val="${2}"

    mkdir --parents "${work}/image${eprefix_val}/usr/lib/sysusers.d"
    : > "${work}/image${eprefix_val}/usr/lib/sysusers.d/gcm-control.conf"

    run_ebuild_subshell "glowing-computing-machine" "${EBUILD_PV}" \
        "${EBUILD_DIR}/files" _run_src_install_cb "${work}" "${eprefix_val}"
}

test_src_install_eprefix_systemd_unitdir() {
    local work="${TMP_DIR}/src-install-eprefix"
    local emake_args rc=0

    run_src_install "${work}" "/opt/gentoo" || rc="${?}"
    emake_args="$(cat "${work}/emake.log")"

    assert_eq "0" "${rc}" "src_install exits 0 with non-empty EPREFIX"
    assert_contains "${emake_args}" \
        "SYSTEMD_UNITDIR=/opt/gentoo/usr/lib/systemd/system" \
        "src_install passes single-prefixed SYSTEMD_UNITDIR"
    assert_not_contains "${emake_args}" \
        "SYSTEMD_UNITDIR=/opt/gentoo/opt/gentoo/" \
        "src_install does not duplicate EPREFIX in SYSTEMD_UNITDIR"
    if [[ -e "${work}/image/opt/gentoo/usr/lib/sysusers.d/gcm-control.conf" ]]
    then
        fail "src_install should remove gcm-control.conf from ED"
    fi
}

test_src_install_empty_eprefix_systemd_unitdir() {
    local work="${TMP_DIR}/src-install-no-eprefix"
    local emake_args rc=0

    run_src_install "${work}" "" || rc="${?}"
    emake_args="$(cat "${work}/emake.log")"

    assert_eq "0" "${rc}" "src_install exits 0 with empty EPREFIX"
    assert_contains "${emake_args}" \
        "SYSTEMD_UNITDIR=/usr/lib/systemd/system" \
        "src_install passes standard SYSTEMD_UNITDIR when EPREFIX is empty"
}

test_postinst_reloads_succeed
test_postinst_sysctl_failure_warns
test_postinst_nmcli_failure_warns
test_postinst_daemon_reload_failure_warns
test_postinst_non_empty_root_skips_reloads
test_postinst_missing_binaries_skip_quietly
test_postinst_inactive_networkmanager_skips_nmcli
test_postinst_non_booted_systemd_skips_systemd_reloads
test_python_any_r1_metadata_and_bdepend
test_pkg_setup_use_test_enabled
test_pkg_setup_use_test_disabled
test_src_test_uses_epython
test_src_install_eprefix_systemd_unitdir
test_src_install_empty_eprefix_systemd_unitdir
echo "All glowing-computing-machine ebuild tests passed."
