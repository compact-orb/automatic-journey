#!/usr/bin/env bash
# Offline unit tests for net-misc/colab-mcp ebuild metadata and hooks.

set -euo pipefail

TESTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${TESTS_DIR}/.." && pwd)"
EBUILD_DIR="${REPO_ROOT}/net-misc/colab-mcp"

# shellcheck source=tests/lib/assert.sh
source "${TESTS_DIR}/lib/assert.sh"
# shellcheck source=tests/lib/ebuild-helpers.sh
source "${TESTS_DIR}/lib/ebuild-helpers.sh"

resolve_package_ebuild "${EBUILD_DIR}" "colab-mcp"

_metadata_probe_cb() {
    local inherited=""
    local python_compat_at_inherit=""
    # shellcheck disable=SC2034
    WORKDIR="/var/tmp/work"
    # shellcheck disable=SC2034
    PYTHON_USEDEP="python_targets_python3_14(-)"
    inherit() {
        inherited="${*}"
        python_compat_at_inherit="${PYTHON_COMPAT[*]-}"
    }
    distutils_enable_tests() {
        printf 'ENABLE_TESTS=%s\n' "${*}"
    }
    # shellcheck disable=SC1090
    source "${EBUILD}"
    printf 'EAPI=%s\n' "${EAPI-}"
    printf 'INHERITED=%s\n' "${inherited}"
    printf 'PYTHON_COMPAT_AT_INHERIT=%s\n' "${python_compat_at_inherit}"
    printf 'PEP517=%s\n' "${DISTUTILS_USE_PEP517-}"
    printf 'S=%s\n' "${S-}"
    printf 'SRC_URI=%s\n' "${SRC_URI-}"
    printf 'LICENSE=%s\n' "${LICENSE-}"
    printf 'RDEPEND=%s\n' "${RDEPEND-}"
}

test_metadata_and_dependencies() {
    local out rc=0

    out="$(
        run_ebuild_subshell "colab-mcp" "${EBUILD_PV}" \
            "${EBUILD_DIR}/files" _metadata_probe_cb
    )" || rc="${?}"

    assert_eq "0" "${rc}" "sourcing colab-mcp ebuild succeeds"
    assert_contains "${out}" "EAPI=8" "colab-mcp ebuild uses EAPI=8"
    assert_contains "${out}" "INHERITED=distutils-r1 systemd" \
        "colab-mcp ebuild inherits distutils-r1 and systemd"
    assert_contains "${out}" "PYTHON_COMPAT_AT_INHERIT=python3_" \
        "PYTHON_COMPAT is set before inherit distutils-r1"
    assert_contains "${out}" "PEP517=setuptools" \
        "colab-mcp uses setuptools PEP517 backend"
    assert_contains "${out}" \
        "S=/var/tmp/work/laughing-octo-spork-${EBUILD_PV}" \
        "colab-mcp sets S to laughing-octo-spork-\${PV}"
    local expected_uri="compact-orb/laughing-octo-spork"
    expected_uri+="/archive/refs/tags/v${EBUILD_PV}.tar.gz"
    assert_contains "${out}" "${expected_uri}" \
        "colab-mcp SRC_URI targets laughing-octo-spork tag archive"
    assert_contains "${out}" "-> colab-mcp-${EBUILD_PV}.tar.gz" \
        "colab-mcp SRC_URI renames archive to \${P}.tar.gz"
    assert_contains "${out}" "LICENSE=Unlicense" \
        "colab-mcp ebuild uses Unlicense"
    assert_contains "${out}" "RDEPEND=dev-python/cryptography[" \
        "RDEPEND includes dev-python/cryptography"
    assert_contains "${out}" "ENABLE_TESTS=unittest" \
        "colab-mcp enables unittest suite"
}

_python_install_all_cb() {
    distutils_enable_tests() { :; }
    distutils-r1_python_install_all() {
        printf 'DISTUTILS_PYTHON_INSTALL_ALL\n'
    }
    systemd_dounit() { printf 'SYSTEMD_DOUNIT:%s\n' "${*}"; }
    keepdir() { printf 'KEEPDIR:%s\n' "${*}"; }
    fperms() { printf 'FPERMS:%s\n' "${*}"; }
    fowners() { printf 'FOWNERS:%s\n' "${*}"; }
    # shellcheck disable=SC1090
    source "${EBUILD}"
    if declare -F src_install >/dev/null 2>&1; then
        printf 'UNEXPECTED_SRC_INSTALL\n'
    fi
    python_install_all
}

test_python_install_all() {
    local out rc=0

    out="$(
        run_ebuild_subshell "colab-mcp" "${EBUILD_PV}" \
            "${EBUILD_DIR}/files" _python_install_all_cb
    )" || rc="${?}"

    assert_eq "0" "${rc}" "python_install_all exits 0"
    assert_not_contains "${out}" "UNEXPECTED_SRC_INSTALL" \
        "colab-mcp ebuild does not override src_install"
    assert_contains "${out}" "DISTUTILS_PYTHON_INSTALL_ALL" \
        "python_install_all invokes distutils-r1_python_install_all"
    assert_contains "${out}" \
        "SYSTEMD_DOUNIT:${EBUILD_DIR}/files/colab-mcp.service" \
        "python_install_all installs colab-mcp.service"
    assert_contains "${out}" "KEEPDIR:/etc/colab-mcp" \
        "python_install_all creates /etc/colab-mcp"
    assert_contains "${out}" "FPERMS:0700 /etc/colab-mcp" \
        "python_install_all sets /etc/colab-mcp mode to 0700"
    assert_contains "${out}" "FOWNERS:root:root /etc/colab-mcp" \
        "python_install_all sets /etc/colab-mcp owner to root:root"
}

_run_pkg_postinst_cb() {
    local replacing="${1}"

    export REPLACING_VERSIONS="${replacing}"
    distutils_enable_tests() { :; }
    elog() { printf 'ELOG:%s\n' "${*}"; }
    ewarn() { printf 'EWARN:%s\n' "${*}"; }
    ver_test() {
        local lhs="${1}" op="${2}" rhs="${3}"
        if [[ "${op}" != "-lt" ]]; then
            return 1
        fi
        [[ "${lhs}" == *-r[0-9]* ]] || lhs="${lhs}-r0"
        [[ "${rhs}" == *-r[0-9]* ]] || rhs="${rhs}-r0"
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

    run_ebuild_subshell "colab-mcp" "${EBUILD_PV}" \
        "${EBUILD_DIR}/files" _run_pkg_postinst_cb "${replacing}"
}

test_pkg_postinst() {
    local out rc=0 v count

    out="$(run_pkg_postinst "")" || rc="${?}"
    assert_eq "0" "${rc}" "pkg_postinst exits 0 on fresh install"
    assert_contains "${out}" "ELOG:Create /etc/colab-mcp/colab_adc.json" \
        "fresh install prints colab_adc.json notice"
    assert_contains "${out}" "ConditionPathExists=" \
        "fresh install documents ConditionPathExists startup guard"
    assert_contains "${out}" "/etc/colab-mcp.env" \
        "fresh install documents optional /etc/colab-mcp.env"
    assert_not_contains "${out}" "/etc/colab-mcp/colab-mcp.env" \
        "fresh install omits old /etc/colab-mcp/colab-mcp.env path"
    assert_contains "${out}" "regular files" \
        "fresh install notes credential files must be regular files"
    assert_contains "${out}" "ignores symlinks" \
        "fresh install notes LoadCredential ignores symlinks"
    assert_contains "${out}" "systemctl enable --now colab-mcp.service" \
        "fresh install prints systemctl enable instruction"
    assert_not_contains "${out}" "EWARN:" \
        "fresh install does not emit upgrade warning"

    for v in "0.0.9" "0.1.0" "0.1.0-r1"; do
        rc=0
        out="$(run_pkg_postinst "${v}")" || rc="${?}"
        assert_eq "0" "${rc}" "pkg_postinst exits 0 on upgrade from ${v}"
        assert_not_contains "${out}" "ELOG:" \
            "upgrade from ${v} omits fresh-install elog"
        assert_contains "${out}" "EWARN:" \
            "upgrade from ${v} emits ewarn migration notice"
        assert_contains "${out}" "/etc/colab-mcp/colab-mcp.env" \
            "upgrade from ${v} mentions old env file path"
        assert_contains "${out}" "/etc/colab-mcp.env" \
            "upgrade from ${v} mentions new env file path"
    done

    rc=0
    out="$(run_pkg_postinst "0.0.9 0.1.0-r1")" || rc="${?}"
    assert_eq "0" "${rc}" \
        "pkg_postinst exits 0 on multi-version REPLACING_VERSIONS"
    count="$(grep --count 'EWARN:Upgrading colab-mcp' <<< "${out}")"
    assert_eq "1" "${count}" \
        "multi-version REPLACING_VERSIONS prints migration notice once"

    for v in "0.1.0-r2" "0.2.0"; do
        rc=0
        out="$(run_pkg_postinst "${v}")" || rc="${?}"
        assert_eq "0" "${rc}" "pkg_postinst exits 0 on upgrade from ${v}"
        assert_eq "" "${out}" "upgrade from ${v} stays silent"
    done
}

test_systemd_unit_invariants() {
    local unit_file="${EBUILD_DIR}/files/colab-mcp.service"
    local content

    if [[ ! -f "${unit_file}" ]]; then
        fail "missing systemd unit at ${unit_file}"
    fi
    content="$(cat "${unit_file}")"

    assert_contains "${content}" \
        "ConditionPathExists=/etc/colab-mcp/colab_adc.json" \
        "colab-mcp.service checks colab_adc.json"
    assert_contains "${content}" "StartLimitIntervalSec=60s" \
        "colab-mcp.service sets StartLimitIntervalSec=60s"
    assert_contains "${content}" "StartLimitBurst=5" \
        "colab-mcp.service sets StartLimitBurst=5"
    assert_contains "${content}" "DynamicUser=yes" \
        "colab-mcp.service runs with DynamicUser=yes"
    assert_contains "${content}" \
        "EnvironmentFile=-/etc/colab-mcp.env" \
        "colab-mcp.service loads /etc/colab-mcp.env"
    assert_not_contains "${content}" \
        "EnvironmentFile=-/etc/colab-mcp/colab-mcp.env" \
        "colab-mcp.service does not load env file from credential dir"
    assert_contains "${content}" "ExecStart=/usr/bin/colab-mcp" \
        "colab-mcp.service sets ExecStart=/usr/bin/colab-mcp"
    assert_contains "${content}" \
        "LoadCredential=colab-mcp:/etc/colab-mcp" \
        "colab-mcp.service uses LoadCredential"
    assert_contains "${content}" "MemoryDenyWriteExecute=yes" \
        "colab-mcp.service sets MemoryDenyWriteExecute=yes"
    assert_contains "${content}" "MemoryHigh=96M" \
        "colab-mcp.service sets MemoryHigh=96M"
    assert_contains "${content}" "MemoryMax=160M" \
        "colab-mcp.service sets MemoryMax=160M"
    assert_contains "${content}" "OOMScoreAdjust=200" \
        "colab-mcp.service sets OOMScoreAdjust=200"
    assert_contains "${content}" "PrivateUsers=yes" \
        "colab-mcp.service sets PrivateUsers=yes"
    assert_contains "${content}" \
        "RestrictAddressFamilies=AF_INET AF_INET6 AF_UNIX" \
        "colab-mcp.service restricts address families"
    assert_contains "${content}" "StateDirectory=colab-mcp" \
        "colab-mcp.service declares StateDirectory"
    assert_contains "${content}" "TasksMax=32" \
        "colab-mcp.service sets TasksMax=32"
    assert_contains "${content}" "Type=exec" \
        "colab-mcp.service uses Type=exec"
    assert_contains "${content}" "WorkingDirectory=/var/lib/colab-mcp" \
        "colab-mcp.service sets WorkingDirectory=/var/lib/colab-mcp"
}

test_readme_env_file_path() {
    local readme_file="${REPO_ROOT}/README.md"
    local content

    if [[ ! -f "${readme_file}" ]]; then
        fail "missing README at ${readme_file}"
    fi
    content="$(cat "${readme_file}")"

    assert_contains "${content}" "/etc/colab-mcp.env" \
        "README.md documents /etc/colab-mcp.env"
    assert_not_contains "${content}" "/etc/colab-mcp/colab-mcp.env" \
        "README.md omits old /etc/colab-mcp/colab-mcp.env path"
}

test_metadata_and_dependencies
test_python_install_all
test_pkg_postinst
assert_filesdir_entries_exist "${EBUILD}" "${EBUILD_DIR}" "colab-mcp"
assert_metadata_maintainer "${EBUILD_DIR}"
test_systemd_unit_invariants
test_readme_env_file_path
echo "All colab-mcp ebuild tests passed."
