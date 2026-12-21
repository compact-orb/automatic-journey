#!/usr/bin/env bash
# Offline unit tests for net-vpn/amneziawg-modules ebuild hooks.

set -euo pipefail

TESTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${TESTS_DIR}/.." && pwd)"
EBUILD_DIR="${REPO_ROOT}/net-vpn/amneziawg-modules"

# shellcheck source=tests/lib/assert.sh
source "${TESTS_DIR}/lib/assert.sh"
# shellcheck source=.scripts/ebuild-common.sh
source "${REPO_ROOT}/.scripts/ebuild-common.sh"

if ! EBUILD="$(select_latest_ebuild "${EBUILD_DIR}" "amneziawg-modules")" ||
    [[ -z "${EBUILD}" ]]; then
    fail "could not resolve amneziawg-modules ebuild in ${EBUILD_DIR}"
fi
EBUILD_VERSION="$(extract_version "${EBUILD_DIR}" "${EBUILD}")"
EBUILD_PV="${EBUILD_VERSION%-r[0-9]*}"
EBUILD_P="amneziawg-modules-${EBUILD_PV}"

TMP_DIR="$(mktemp --directory)"
trap 'rm --force --recursive "${TMP_DIR}"' EXIT

stage_postinst_env() {
    local work="${1}"
    local loaded_ver="${2:-}"
    local staged="${work}/amneziawg-modules.ebuild"
    local sys_ver="/sys/module/amneziawg/version"

    mkdir --parents "${work}/bin"

    assert_contains "$(cat "${EBUILD}")" "${sys_ver}" \
        "ebuild references ${sys_ver}"

    sed -e "s|${sys_ver}|${work}${sys_ver}|g" "${EBUILD}" > "${staged}"

    if [[ -n "${loaded_ver}" ]]; then
        mkdir --parents "${work}/sys/module/amneziawg"
        printf '%s\n' "${loaded_ver}" > "${work}${sys_ver}"
    fi
}

write_postinst_stubs() {
    local work="${1}"
    local running_kv="${2}"
    local modinfo_out="${3}"
    local modinfo_rc="${4:-0}"
    local modinfo_err="${5:-}"

    cat << EOF > "${work}/bin/uname"
#!${BASH}
printf 'uname %s\n' "\${*}" >> "${work}/calls.log"
printf '%s\n' "${running_kv}"
EOF
    chmod +x "${work}/bin/uname"

    cat << EOF > "${work}/bin/modinfo"
#!${BASH}
printf 'modinfo %s\n' "\${*}" >> "${work}/calls.log"
if [[ -n "${modinfo_err}" ]]; then
    printf '%s\n' "${modinfo_err}" >&2
fi
if [[ -n "${modinfo_out}" ]]; then
    printf '%s\n' "${modinfo_out}"
fi
exit ${modinfo_rc}
EOF
    chmod +x "${work}/bin/modinfo"
}

run_pkg_postinst() {
    local work="${1}"
    local root_val="${2}"
    local kv_full="${3}"

    (
        set +euo pipefail
        export PATH="${work}/bin"
        export PV="${EBUILD_PV}" P="${EBUILD_P}"
        export WORKDIR="${work}"
        export ROOT="${root_val}"
        export KV_FULL="${kv_full}"
        export KV_OUT_DIR="${work}/kernel"
        inherit() { :; }
        linux-mod-r1_pkg_postinst() {
            printf 'linux-mod-r1_pkg_postinst\n' >> "${work}/calls.log"
        }
        ewarn() { printf 'EWARN:%s\n' "${*}"; }
        # shellcheck disable=SC1090
        source "${work}/amneziawg-modules.ebuild"
        pkg_postinst
    )
}

test_postinst_non_empty_root_suppresses_host_checks() {
    local work="${TMP_DIR}/postinst-root"
    local out calls rc=0

    stage_postinst_env "${work}" "1.0.20260101"
    write_postinst_stubs "${work}" "6.12.1-gentoo" "1.0.20261113" 0
    out="$(run_pkg_postinst "${work}" "/mnt/gentoo" "6.12.2-gentoo" 2>&1)" \
        || rc="${?}"
    calls="$(cat "${work}/calls.log")"

    assert_eq "0" "${rc}" "non-empty ROOT exits 0"
    assert_contains "${calls}" "linux-mod-r1_pkg_postinst" \
        "non-empty ROOT still runs linux-mod-r1_pkg_postinst"
    assert_not_contains "${calls}" "uname" \
        "non-empty ROOT skips uname check"
    assert_not_contains "${calls}" "modinfo" \
        "non-empty ROOT skips modinfo check"
    assert_not_contains "${out}" "EWARN:" \
        "non-empty ROOT emits no warnings"
}

test_postinst_kernel_mismatch_warns() {
    local work="${TMP_DIR}/postinst-kv-mismatch"
    local out calls rc=0

    stage_postinst_env "${work}" "1.0.20260101"
    write_postinst_stubs "${work}" "6.12.1-gentoo" "1.0.20261113" 0
    out="$(run_pkg_postinst "${work}" "" "6.12.2-gentoo" 2>&1)" || rc="${?}"
    calls="$(cat "${work}/calls.log")"

    assert_eq "0" "${rc}" "kernel mismatch exits 0"
    assert_contains "${calls}" "linux-mod-r1_pkg_postinst" \
        "runs linux-mod-r1_pkg_postinst"
    assert_contains "${calls}" "uname -r" \
        "queries running kernel via uname -r"
    assert_not_contains "${calls}" "modinfo" \
        "skips modinfo when running kernel differs from KV_FULL"
    assert_contains "${out}" \
        "EWARN:You have just built AmneziaWG for kernel 6.12.2-gentoo" \
        "warns about target kernel mismatch"
    assert_contains "${out}" "kernel is 6.12.1-gentoo." \
        "reports currently running kernel in reboot warning"
}

test_postinst_stale_module_warns() {
    local work="${TMP_DIR}/postinst-stale-mod"
    local out calls rc=0

    stage_postinst_env "${work}" "1.0.20260101"
    write_postinst_stubs "${work}" "6.12.2-gentoo" "1.0.20261113" 0
    out="$(run_pkg_postinst "${work}" "" "6.12.2-gentoo" 2>&1)" || rc="${?}"
    calls="$(cat "${work}/calls.log")"

    assert_eq "0" "${rc}" "stale module check exits 0"
    assert_contains "${calls}" "modinfo -k 6.12.2-gentoo -F version amneziawg" \
        "queries installed amneziawg version with modinfo -k"
    assert_contains "${out}" \
        "upgraded AmneziaWG from version v1.0.20260101 to v1.0.20261113." \
        "warns with old and new module versions"
    assert_contains "${out}" "# rmmod amneziawg" \
        "includes rmmod instruction"
    assert_contains "${out}" "# modprobe amneziawg" \
        "includes modprobe instruction"
}

test_postinst_matching_version_silent() {
    local work="${TMP_DIR}/postinst-same-ver"
    local out calls rc=0

    stage_postinst_env "${work}" "1.0.20261113"
    write_postinst_stubs "${work}" "6.12.2-gentoo" "1.0.20261113" 0
    out="$(run_pkg_postinst "${work}" "" "6.12.2-gentoo" 2>&1)" || rc="${?}"
    calls="$(cat "${work}/calls.log")"

    assert_eq "0" "${rc}" "matching version exits 0"
    assert_contains "${calls}" "modinfo -k 6.12.2-gentoo -F version amneziawg" \
        "queries installed amneziawg version with modinfo -k"
    assert_not_contains "${out}" "EWARN:" \
        "matching loaded and installed versions emit no warnings"
}

test_postinst_empty_modinfo_silent() {
    local work="${TMP_DIR}/postinst-empty-modinfo"
    local out calls rc=0

    stage_postinst_env "${work}" "1.0.20260101"
    write_postinst_stubs "${work}" "6.12.2-gentoo" "" 0
    out="$(run_pkg_postinst "${work}" "" "6.12.2-gentoo" 2>&1)" || rc="${?}"
    calls="$(cat "${work}/calls.log")"

    assert_eq "0" "${rc}" "empty modinfo output exits 0"
    assert_contains "${calls}" "modinfo -k 6.12.2-gentoo -F version amneziawg" \
        "queries installed amneziawg version with modinfo -k"
    assert_not_contains "${out}" "EWARN:" \
        "empty modinfo output emits no stale module warning"
}

test_postinst_failing_modinfo_silent() {
    local work="${TMP_DIR}/postinst-fail-modinfo"
    local out calls rc=0

    stage_postinst_env "${work}" "1.0.20260101"
    write_postinst_stubs "${work}" "6.12.2-gentoo" "" 1 \
        "modinfo: ERROR: Module amneziawg not found."
    out="$(run_pkg_postinst "${work}" "" "6.12.2-gentoo" 2>&1)" || rc="${?}"
    calls="$(cat "${work}/calls.log")"

    assert_eq "0" "${rc}" "failing modinfo exits 0"
    assert_contains "${calls}" "modinfo -k 6.12.2-gentoo -F version amneziawg" \
        "queries installed amneziawg version with modinfo -k"
    assert_not_contains "${out}" "Module amneziawg not found" \
        "suppresses modinfo stderr on failure"
    assert_not_contains "${out}" "EWARN:" \
        "failing modinfo emits no warnings"
}

test_postinst_unloaded_module_silent() {
    local work="${TMP_DIR}/postinst-unloaded"
    local out calls rc=0

    stage_postinst_env "${work}" ""
    write_postinst_stubs "${work}" "6.12.2-gentoo" "1.0.20261113" 0
    out="$(run_pkg_postinst "${work}" "" "6.12.2-gentoo" 2>&1)" || rc="${?}"
    calls="$(cat "${work}/calls.log")"

    assert_eq "0" "${rc}" "unloaded module exits 0"
    assert_contains "${calls}" "uname -r" \
        "checks running kernel version"
    assert_not_contains "${calls}" "modinfo" \
        "skips modinfo when module is not loaded"
    assert_not_contains "${out}" "EWARN:" \
        "unloaded module emits no warnings"
}

test_postinst_non_empty_root_suppresses_host_checks
test_postinst_kernel_mismatch_warns
test_postinst_stale_module_warns
test_postinst_matching_version_silent
test_postinst_empty_modinfo_silent
test_postinst_failing_modinfo_silent
test_postinst_unloaded_module_silent
echo "All amneziawg-modules ebuild tests passed."
