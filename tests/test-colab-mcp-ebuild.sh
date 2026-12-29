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
    assert_contains "${out}" "LICENSE=Unlicense" \
        "colab-mcp ebuild uses Unlicense"
    assert_contains "${out}" "RDEPEND=dev-python/cryptography[" \
        "RDEPEND includes dev-python/cryptography"
    assert_contains "${out}" "ENABLE_TESTS=unittest" \
        "colab-mcp enables unittest suite"
}

_src_install_cb() {
    distutils_enable_tests() { :; }
    distutils-r1_src_install() { printf 'DISTUTILS_SRC_INSTALL\n'; }
    systemd_dounit() { printf 'SYSTEMD_DOUNIT:%s\n' "${*}"; }
    keepdir() { printf 'KEEPDIR:%s\n' "${*}"; }
    fperms() { printf 'FPERMS:%s\n' "${*}"; }
    fowners() { printf 'FOWNERS:%s\n' "${*}"; }
    # shellcheck disable=SC1090
    source "${EBUILD}"
    src_install
}

test_src_install() {
    local out rc=0

    out="$(
        run_ebuild_subshell "colab-mcp" "${EBUILD_PV}" \
            "${EBUILD_DIR}/files" _src_install_cb
    )" || rc="${?}"

    assert_eq "0" "${rc}" "src_install exits 0"
    assert_contains "${out}" "DISTUTILS_SRC_INSTALL" \
        "src_install invokes distutils-r1_src_install"
    assert_contains "${out}" \
        "SYSTEMD_DOUNIT:${EBUILD_DIR}/files/colab-mcp.service" \
        "src_install installs colab-mcp.service"
    assert_contains "${out}" "KEEPDIR:/etc/colab-mcp" \
        "src_install creates /etc/colab-mcp"
    assert_contains "${out}" "FPERMS:0700 /etc/colab-mcp" \
        "src_install sets /etc/colab-mcp mode to 0700"
    assert_contains "${out}" "FOWNERS:root:root /etc/colab-mcp" \
        "src_install sets /etc/colab-mcp owner to root:root"
}

_run_pkg_postinst_cb() {
    local replacing="${1}"

    export REPLACING_VERSIONS="${replacing}"
    distutils_enable_tests() { :; }
    elog() { printf 'ELOG:%s\n' "${*}"; }
    # shellcheck disable=SC1090
    source "${EBUILD}"
    pkg_postinst
}

test_pkg_postinst() {
    local out rc=0

    out="$(
        run_ebuild_subshell "colab-mcp" "${EBUILD_PV}" \
            "${EBUILD_DIR}/files" _run_pkg_postinst_cb ""
    )" || rc="${?}"
    assert_eq "0" "${rc}" "pkg_postinst exits 0 on fresh install"
    assert_contains "${out}" "ELOG:Create /etc/colab-mcp/colab_adc.json" \
        "fresh install prints colab_adc.json notice"
    assert_contains "${out}" "systemctl enable --now colab-mcp.service" \
        "fresh install prints systemctl enable instruction"

    rc=0
    out="$(
        run_ebuild_subshell "colab-mcp" "${EBUILD_PV}" \
            "${EBUILD_DIR}/files" _run_pkg_postinst_cb "0.0.9"
    )" || rc="${?}"
    assert_eq "0" "${rc}" "pkg_postinst exits 0 on upgrade"
    assert_eq "" "${out}" "upgrade stays silent when REPLACING_VERSIONS is set"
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
    assert_contains "${content}" "DynamicUser=yes" \
        "colab-mcp.service runs with DynamicUser=yes"
    assert_contains "${content}" \
        "EnvironmentFile=-/etc/colab-mcp/colab-mcp.env" \
        "colab-mcp.service loads colab-mcp.env"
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
}

test_metadata_and_dependencies
test_src_install
test_pkg_postinst
assert_filesdir_entries_exist "${EBUILD}" "${EBUILD_DIR}" "colab-mcp"
assert_metadata_maintainer "${EBUILD_DIR}"
test_systemd_unit_invariants
echo "All colab-mcp ebuild tests passed."
