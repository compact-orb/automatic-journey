#!/usr/bin/env bash
# Offline unit tests for net-vpn/glowing-computing-machine ebuild hooks.

set -euo pipefail

TESTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${TESTS_DIR}/.." && pwd)"
GCM_DIR="${REPO_ROOT}/net-vpn/glowing-computing-machine"
EBUILD="${GCM_DIR}/glowing-computing-machine-0.2.0.ebuild"

# shellcheck source=tests/lib/assert.sh
source "${TESTS_DIR}/lib/assert.sh"

TMP_DIR="$(mktemp --directory)"
trap 'rm --force --recursive "${TMP_DIR}"' EXIT

write_postinst_stubs() {
    local work="${1}"
    local sysctl_rc="${2}"
    local nmcli_rc="${3}"
    local systemctl_rc="${4}"

    mkdir --parents "${work}/bin"

    cat << EOF > "${work}/bin/sysctl"
#!/usr/bin/env bash
printf 'sysctl %s\n' "\${*}" >> "${work}/calls.log"
if (( ${sysctl_rc} != 0 )); then
    printf 'sysctl: cannot stat 90-gcm.conf\n' >&2
fi
exit ${sysctl_rc}
EOF
    chmod +x "${work}/bin/sysctl"

    cat << EOF > "${work}/bin/nmcli"
#!/usr/bin/env bash
printf 'nmcli %s\n' "\${*}" >> "${work}/calls.log"
if (( ${nmcli_rc} != 0 )); then
    printf 'Error: NetworkManager is not running.\n' >&2
fi
exit ${nmcli_rc}
EOF
    chmod +x "${work}/bin/nmcli"

    cat << EOF > "${work}/bin/systemctl"
#!/usr/bin/env bash
printf 'systemctl %s\n' "\${*}" >> "${work}/calls.log"
if (( ${systemctl_rc} != 0 )); then
    printf 'Failed to reload daemon: Access denied\n' >&2
fi
exit ${systemctl_rc}
EOF
    chmod +x "${work}/bin/systemctl"
}

run_pkg_postinst() {
    local work="${1}"
    local root_val="${2}"
    local eroot_val="${3}"
    local booted_rc="${4}"

    (
        set +e
        export PATH="${work}/bin:${PATH}"
        export PV="0.2.0" P="glowing-computing-machine-0.2.0"
        export ROOT="${root_val}"
        export EROOT="${eroot_val}"
        inherit() { :; }
        elog() { printf 'ELOG:%s\n' "${*}"; }
        ewarn() { printf 'EWARN:%s\n' "${*}"; }
        systemd_is_booted() { return "${booted_rc}"; }
        # shellcheck disable=SC1090
        source "${EBUILD}"
        pkg_postinst
    )
}

test_postinst_success() {
    local work="${TMP_DIR}/postinst-success"
    local out calls

    write_postinst_stubs "${work}" 0 0 0
    out="$(run_pkg_postinst "${work}" "" "" 0 2>&1)"
    calls="$(cat "${work}/calls.log")"

    assert_contains "${calls}" "sysctl --load /etc/sysctl.d/90-gcm.conf" \
        "runs sysctl --load on live root"
    assert_contains "${calls}" "nmcli general reload" \
        "runs nmcli general reload when nmcli is available"
    assert_contains "${calls}" "systemctl daemon-reload" \
        "runs systemctl daemon-reload when systemd is booted"
    assert_not_contains "${out}" "EWARN:" \
        "successful reload emits no warnings"
    assert_contains "${out}" "ELOG:Quick setup:" \
        "successful reload prints setup instructions"
}

test_postinst_sysctl_failure_warns_only() {
    local work="${TMP_DIR}/postinst-sysctl-fail"
    local out calls

    write_postinst_stubs "${work}" 1 0 0
    out="$(run_pkg_postinst "${work}" "" "" 0 2>&1)"
    calls="$(cat "${work}/calls.log")"

    assert_contains "${calls}" "sysctl --load /etc/sysctl.d/90-gcm.conf" \
        "attempts sysctl --load"
    assert_contains "${calls}" "nmcli general reload" \
        "continues to nmcli after sysctl failure"
    assert_contains "${calls}" "systemctl daemon-reload" \
        "continues to systemctl after sysctl failure"
    assert_contains "${out}" "sysctl: cannot stat 90-gcm.conf" \
        "surfaces sysctl stderr on failure"
    assert_contains "${out}" "EWARN:sysctl --load failed" \
        "emits ewarn when sysctl --load fails"
    assert_contains "${out}" "ELOG:Quick setup:" \
        "failed sysctl --load does not abort pkg_postinst"
}

test_postinst_nmcli_failure_warns_only() {
    local work="${TMP_DIR}/postinst-nmcli-fail"
    local out calls

    write_postinst_stubs "${work}" 0 1 0
    out="$(run_pkg_postinst "${work}" "" "" 0 2>&1)"
    calls="$(cat "${work}/calls.log")"

    assert_contains "${calls}" "nmcli general reload" \
        "attempts nmcli general reload"
    assert_contains "${calls}" "systemctl daemon-reload" \
        "continues to systemctl after nmcli failure"
    assert_contains "${out}" "Error: NetworkManager is not running." \
        "surfaces nmcli stderr on failure"
    assert_contains "${out}" "EWARN:nmcli general reload failed" \
        "emits ewarn when nmcli general reload fails"
    assert_contains "${out}" "ELOG:Quick setup:" \
        "failed nmcli general reload does not abort pkg_postinst"
}

test_postinst_systemctl_failure_warns_only() {
    local work="${TMP_DIR}/postinst-systemctl-fail"
    local out calls

    write_postinst_stubs "${work}" 0 0 1
    out="$(run_pkg_postinst "${work}" "" "" 0 2>&1)"
    calls="$(cat "${work}/calls.log")"

    assert_contains "${calls}" "systemctl daemon-reload" \
        "attempts systemctl daemon-reload"
    assert_contains "${out}" "Failed to reload daemon: Access denied" \
        "surfaces systemctl stderr on failure"
    assert_contains "${out}" "EWARN:systemctl daemon-reload failed" \
        "emits ewarn when systemctl daemon-reload fails"
    assert_contains "${out}" "ELOG:Quick setup:" \
        "failed systemctl daemon-reload does not abort pkg_postinst"
}

test_postinst_root_and_non_systemd_guards() {
    local work="${TMP_DIR}/postinst-root-guard"
    local out calls

    write_postinst_stubs "${work}" 0 0 0
    out="$(run_pkg_postinst "${work}" "/mnt/gentoo" "/mnt/gentoo" 0 2>&1)"
    if [[ -e "${work}/calls.log" ]]; then
        fail "non-empty ROOT should not call sysctl, nmcli, or systemctl"
    fi
    assert_not_contains "${out}" "EWARN:" \
        "non-empty ROOT emits no warnings"
    assert_contains "${out}" "ELOG:Quick setup:" \
        "non-empty ROOT still prints setup instructions"

    work="${TMP_DIR}/postinst-no-systemd"
    write_postinst_stubs "${work}" 0 0 0
    out="$(run_pkg_postinst "${work}" "" "" 1 2>&1)"
    calls="$(cat "${work}/calls.log")"
    assert_contains "${calls}" "sysctl --load" \
        "non-booted systemd still runs sysctl --load"
    assert_contains "${calls}" "nmcli general reload" \
        "non-booted systemd still runs nmcli general reload"
    assert_not_contains "${calls}" "systemctl daemon-reload" \
        "non-booted systemd skips systemctl daemon-reload"
    assert_not_contains "${out}" "EWARN:" \
        "non-booted systemd emits no warnings"
}

test_postinst_success
test_postinst_sysctl_failure_warns_only
test_postinst_nmcli_failure_warns_only
test_postinst_systemctl_failure_warns_only
test_postinst_root_and_non_systemd_guards
echo "All glowing-computing-machine ebuild tests passed."
