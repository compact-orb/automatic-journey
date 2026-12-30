#!/usr/bin/env bash
# Offline unit tests for net-misc/laughing-octo-spork ebuild and unit hooks.

set -euo pipefail

TESTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${TESTS_DIR}/.." && pwd)"
EBUILD_DIR="${REPO_ROOT}/net-misc/laughing-octo-spork"
PKG="laughing-octo-spork"

# shellcheck source=tests/lib/assert.sh
source "${TESTS_DIR}/lib/assert.sh"
# shellcheck source=tests/lib/ebuild-helpers.sh
source "${TESTS_DIR}/lib/ebuild-helpers.sh"

resolve_package_ebuild "${EBUILD_DIR}" "${PKG}"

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
    printf 'SRC_URI=%s\n' "${SRC_URI-}"
    printf 'LICENSE=%s\n' "${LICENSE-}"
    printf 'BEGIN_RDEPEND\n%s\nEND_RDEPEND\n' "${RDEPEND-}"
}

test_metadata_and_dependencies() {
    local out rdepend rc=0

    out="$(
        run_ebuild_subshell "${PKG}" "${EBUILD_PV}" \
            "${EBUILD_DIR}/files" _metadata_probe_cb
    )" || rc="${?}"

    assert_eq "0" "${rc}" "sourcing ${PKG} ebuild succeeds"
    assert_contains "${out}" "EAPI=8" "${PKG} ebuild uses EAPI=8"
    assert_contains "${out}" "INHERITED=distutils-r1 systemd" \
        "${PKG} ebuild inherits distutils-r1 and systemd"
    assert_contains "${out}" "PYTHON_COMPAT_AT_INHERIT=python3_" \
        "PYTHON_COMPAT is set before inherit distutils-r1"
    assert_contains "${out}" "PEP517=setuptools" \
        "${PKG} uses setuptools PEP517 backend"
    local expected_uri="compact-orb/${PKG}"
    expected_uri+="/archive/refs/tags/v${EBUILD_PV}.tar.gz"
    assert_contains "${out}" "${expected_uri}" \
        "${PKG} SRC_URI targets ${PKG} tag archive"
    assert_contains "${out}" "-> ${PKG}-${EBUILD_PV}.tar.gz" \
        "${PKG} SRC_URI renames archive to \${P}.tar.gz"
    assert_contains "${out}" "LICENSE=Unlicense" \
        "${PKG} ebuild uses Unlicense"
    rdepend="$(
        sed --quiet '/^BEGIN_RDEPEND$/,/^END_RDEPEND$/p' <<< "${out}"
    )"
    assert_not_contains "${rdepend}" "!net-misc/colab-mcp" \
        "RDEPEND does not reference moved net-misc/colab-mcp"
    assert_contains "${rdepend}" "dev-python/cryptography[" \
        "RDEPEND includes dev-python/cryptography"
    assert_contains "${out}" "ENABLE_TESTS=unittest" \
        "${PKG} enables unittest suite"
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
        run_ebuild_subshell "${PKG}" "${EBUILD_PV}" \
            "${EBUILD_DIR}/files" _python_install_all_cb
    )" || rc="${?}"

    assert_eq "0" "${rc}" "python_install_all exits 0"
    assert_not_contains "${out}" "UNEXPECTED_SRC_INSTALL" \
        "${PKG} ebuild does not override src_install"
    assert_contains "${out}" "DISTUTILS_PYTHON_INSTALL_ALL" \
        "python_install_all invokes distutils-r1_python_install_all"
    assert_contains "${out}" \
        "SYSTEMD_DOUNIT:${EBUILD_DIR}/files/${PKG}.service" \
        "python_install_all installs ${PKG}.service"
    assert_contains "${out}" "KEEPDIR:/etc/${PKG}" \
        "python_install_all creates /etc/${PKG}"
    assert_contains "${out}" "FPERMS:0700 /etc/${PKG}" \
        "python_install_all sets /etc/${PKG} mode to 0700"
    assert_contains "${out}" "FOWNERS:root:root /etc/${PKG}" \
        "python_install_all sets /etc/${PKG} owner to root:root"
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
        python3 -B - "${REPO_ROOT}/.scripts/select-latest-ebuild.py" \
            "${lhs}" "${rhs}" << 'PY'
import importlib.util
import sys

sys.dont_write_bytecode = True

spec = importlib.util.spec_from_file_location("sle", sys.argv[1])
assert spec is not None and spec.loader is not None
mod = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mod)
a = mod.parse_ver(sys.argv[2])
b = mod.parse_ver(sys.argv[3])
assert a is not None and b is not None
raise SystemExit(0 if mod.cmp_pms(a, b) < 0 else 1)
PY
    }
    # shellcheck disable=SC1090
    source "${EBUILD}"
    pkg_postinst
}

run_pkg_postinst() {
    local replacing="${1}"

    (
        unset PYTHONDONTWRITEBYTECODE
        run_ebuild_subshell "${PKG}" "${EBUILD_PV}" \
            "${EBUILD_DIR}/files" _run_pkg_postinst_cb "${replacing}"
    )
}

test_pkg_postinst() {
    local out rc=0 v count
    local pycache_dir="${REPO_ROOT}/.scripts/__pycache__"
    local had_pycache=0

    if [[ -d "${pycache_dir}" ]]; then
        had_pycache=1
    fi

    out="$(run_pkg_postinst "")" || rc="${?}"
    assert_eq "0" "${rc}" "pkg_postinst exits 0 on fresh install"
    assert_contains "${out}" "ELOG:Create /etc/${PKG}/colab_adc.json" \
        "fresh install prints colab_adc.json notice"
    assert_contains "${out}" "ConditionPathExists=" \
        "fresh install documents ConditionPathExists startup guard"
    assert_contains "${out}" "/etc/${PKG}.env" \
        "fresh install documents optional /etc/${PKG}.env"
    assert_contains "${out}" "LAUGHING_OCTO_SPORK_HOST" \
        "fresh install documents LAUGHING_OCTO_SPORK_HOST"
    assert_contains "${out}" "LAUGHING_OCTO_SPORK_PORT" \
        "fresh install documents LAUGHING_OCTO_SPORK_PORT"
    assert_not_contains "${out}" "LAUGHING_OCTO_SPORK_CREDENTIALS_DIR" \
        "fresh install omits LAUGHING_OCTO_SPORK_CREDENTIALS_DIR"
    assert_not_contains "${out}" "LAUGHING_OCTO_SPORK_STATE_DIR" \
        "fresh install omits LAUGHING_OCTO_SPORK_STATE_DIR"
    assert_contains "${out}" "regular files" \
        "fresh install notes credential files must be regular files"
    assert_contains "${out}" "ignores symlinks" \
        "fresh install notes LoadCredential ignores symlinks"
    assert_contains "${out}" "systemctl enable --now ${PKG}.service" \
        "fresh install prints systemctl enable instruction"
    assert_not_contains "${out}" "EWARN:" \
        "fresh install does not emit upgrade warning"

    for v in "0.1.0" "0.1.0-r2"; do
        rc=0
        out="$(run_pkg_postinst "${v}")" || rc="${?}"
        assert_eq "0" "${rc}" "pkg_postinst exits 0 on upgrade from ${v}"
        assert_not_contains "${out}" "ELOG:" \
            "upgrade from ${v} omits fresh-install elog"
        assert_contains "${out}" "EWARN:" \
            "upgrade from ${v} emits ewarn migration notice"
        assert_contains "${out}" "/etc/colab-mcp" \
            "upgrade from ${v} references /etc/colab-mcp"
        assert_contains "${out}" "/etc/colab-mcp.env" \
            "upgrade from ${v} references /etc/colab-mcp.env"
        assert_contains "${out}" "colab-mcp.service" \
            "upgrade from ${v} references colab-mcp.service"
        assert_contains "${out}" "/etc/${PKG}" \
            "upgrade from ${v} references /etc/${PKG}"
        assert_contains "${out}" "/etc/${PKG}.env" \
            "upgrade from ${v} references /etc/${PKG}.env"
        assert_contains "${out}" "${PKG}.service" \
            "upgrade from ${v} references ${PKG}.service"
        assert_contains "${out}" "/etc/${PKG}/bunny_s3.json" \
            "upgrade from ${v} references /etc/${PKG}/bunny_s3.json"
        assert_contains "${out}" "/etc/${PKG}/s3.json" \
            "upgrade from ${v} references /etc/${PKG}/s3.json"
        assert_contains "${out}" "endpoint_url" \
            "upgrade from ${v} documents required endpoint_url field"
    done

    for v in "0.1.0-r3" "0.1.1"; do
        rc=0
        out="$(run_pkg_postinst "${v}")" || rc="${?}"
        assert_eq "0" "${rc}" "pkg_postinst exits 0 on upgrade from ${v}"
        assert_not_contains "${out}" "ELOG:" \
            "upgrade from ${v} omits fresh-install elog"
        assert_contains "${out}" "EWARN:" \
            "upgrade from ${v} emits S3 migration ewarn"
        assert_not_contains "${out}" "colab-mcp" \
            "upgrade from ${v} omits colab-mcp rename notice"
        assert_contains "${out}" "/etc/${PKG}/bunny_s3.json" \
            "upgrade from ${v} references /etc/${PKG}/bunny_s3.json"
        assert_contains "${out}" "/etc/${PKG}/s3.json" \
            "upgrade from ${v} references /etc/${PKG}/s3.json"
        assert_contains "${out}" "endpoint_url" \
            "upgrade from ${v} documents required endpoint_url field"
    done

    for v in "0.2.0" "0.2.4"; do
        rc=0
        out="$(run_pkg_postinst "${v}")" || rc="${?}"
        assert_eq "0" "${rc}" "pkg_postinst exits 0 on upgrade from ${v}"
        assert_eq "" "${out}" "upgrade from ${v} stays silent"
    done

    for v in "0.1.0 0.1.0-r2" "0.1.0 0.2.0"; do
        rc=0
        out="$(run_pkg_postinst "${v}")" || rc="${?}"
        assert_eq "0" "${rc}" \
            "pkg_postinst exits 0 on multi-version '${v}'"
        count="$(
            grep --count 'EWARN:net-misc/colab-mcp was renamed' <<< "${out}"
        )"
        assert_eq "1" "${count}" \
            "multi-version '${v}' prints rename notice once"
        count="$(
            grep --count 'replaced bunny_s3.json with s3.json' <<< "${out}"
        )"
        assert_eq "1" "${count}" \
            "multi-version '${v}' prints S3 notice once"
    done

    rc=0
    out="$(run_pkg_postinst "0.1.0-r3 0.1.1")" || rc="${?}"
    assert_eq "0" "${rc}" \
        "pkg_postinst exits 0 on multi-version '0.1.0-r3 0.1.1'"
    assert_not_contains "${out}" "colab-mcp" \
        "multi-version '0.1.0-r3 0.1.1' omits colab-mcp rename notice"
    count="$(
        grep --count 'replaced bunny_s3.json with s3.json' <<< "${out}"
    )"
    assert_eq "1" "${count}" \
        "multi-version '0.1.0-r3 0.1.1' prints S3 notice once"

    if (( ! had_pycache )) && [[ -d "${pycache_dir}" ]]; then
        fail "test_pkg_postinst created ${pycache_dir}"
    fi
}

test_systemd_unit_invariants() {
    local unit_file="${EBUILD_DIR}/files/${PKG}.service"
    local content

    if [[ ! -f "${unit_file}" ]]; then
        fail "missing systemd unit at ${unit_file}"
    fi
    content="$(cat "${unit_file}")"

    assert_contains "${content}" \
        "ConditionPathExists=/etc/${PKG}/colab_adc.json" \
        "${PKG}.service checks colab_adc.json"
    assert_contains "${content}" "StartLimitIntervalSec=60s" \
        "${PKG}.service sets StartLimitIntervalSec=60s"
    assert_contains "${content}" "StartLimitBurst=5" \
        "${PKG}.service sets StartLimitBurst=5"
    assert_contains "${content}" "DynamicUser=yes" \
        "${PKG}.service runs with DynamicUser=yes"
    assert_contains "${content}" "EnvironmentFile=-/etc/${PKG}.env" \
        "${PKG}.service loads /etc/${PKG}.env"
    assert_contains "${content}" "LAUGHING_OCTO_SPORK_HOST" \
        "${PKG}.service documents LAUGHING_OCTO_SPORK_HOST"
    assert_contains "${content}" "LAUGHING_OCTO_SPORK_PORT" \
        "${PKG}.service documents LAUGHING_OCTO_SPORK_PORT"
    assert_not_contains "${content}" "logging, timeouts" \
        "${PKG}.service omits unsupported logging, timeouts comment"
    assert_contains "${content}" "ExecStart=/usr/bin/${PKG}" \
        "${PKG}.service sets ExecStart=/usr/bin/${PKG}"
    assert_contains "${content}" "LoadCredential=${PKG}:/etc/${PKG}" \
        "${PKG}.service uses LoadCredential"
    assert_contains "${content}" "MemoryDenyWriteExecute=yes" \
        "${PKG}.service sets MemoryDenyWriteExecute=yes"
    assert_contains "${content}" "MemoryHigh=96M" \
        "${PKG}.service sets MemoryHigh=96M"
    assert_contains "${content}" "MemoryMax=160M" \
        "${PKG}.service sets MemoryMax=160M"
    assert_contains "${content}" "OOMScoreAdjust=200" \
        "${PKG}.service sets OOMScoreAdjust=200"
    assert_contains "${content}" "PrivateUsers=yes" \
        "${PKG}.service sets PrivateUsers=yes"
    assert_contains "${content}" \
        "RestrictAddressFamilies=AF_INET AF_INET6 AF_UNIX" \
        "${PKG}.service restricts address families"
    assert_contains "${content}" "StateDirectory=${PKG}" \
        "${PKG}.service declares StateDirectory"
    assert_contains "${content}" "TasksMax=32" \
        "${PKG}.service sets TasksMax=32"
    assert_contains "${content}" "Type=exec" \
        "${PKG}.service uses Type=exec"
    assert_contains "${content}" "WorkingDirectory=/var/lib/${PKG}" \
        "${PKG}.service sets WorkingDirectory=/var/lib/${PKG}"
}

test_readme_env_file_path() {
    local readme_file="${REPO_ROOT}/README.md"
    local content

    if [[ ! -f "${readme_file}" ]]; then
        fail "missing README at ${readme_file}"
    fi
    content="$(cat "${readme_file}")"

    assert_contains "${content}" "/etc/${PKG}.env" \
        "README.md documents /etc/${PKG}.env"
}

test_package_move_entry() {
    local updates_dir="${REPO_ROOT}/profiles/updates"
    local move_line="move net-misc/colab-mcp net-misc/${PKG}"
    local had_nullglob=0
    local -a quarter_files=()

    if [[ ! -d "${updates_dir}" ]]; then
        fail "missing updates directory at ${updates_dir}"
    fi
    shopt -q nullglob && had_nullglob=1
    shopt -s nullglob
    quarter_files=("${updates_dir}"/[1-4]Q-[0-9][0-9][0-9][0-9])
    (( had_nullglob )) || shopt -u nullglob

    if (( ${#quarter_files[@]} == 0 )); then
        fail "no quarterly update files found under ${updates_dir}"
    fi
    if ! grep --fixed-strings --line-regexp --quiet \
        -- "${move_line}" "${quarter_files[@]}"; then
        fail "profiles/updates/ missing '${move_line}'"
    fi
}

test_metadata_and_dependencies
test_python_install_all
test_pkg_postinst
assert_filesdir_entries_exist "${EBUILD}" "${EBUILD_DIR}" "${PKG}"
assert_metadata_maintainer "${EBUILD_DIR}"
test_systemd_unit_invariants
test_readme_env_file_path
test_package_move_entry
echo "All ${PKG} ebuild tests passed."
