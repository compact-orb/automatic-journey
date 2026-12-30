#!/usr/bin/env bash
# Offline unit tests for net-proxy/mcp-auth-proxy ebuild metadata and hooks.

set -euo pipefail

TESTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${TESTS_DIR}/.." && pwd)"
EBUILD_DIR="${REPO_ROOT}/net-proxy/mcp-auth-proxy"

# shellcheck source=tests/lib/assert.sh
source "${TESTS_DIR}/lib/assert.sh"
# shellcheck source=tests/lib/ebuild-helpers.sh
source "${TESTS_DIR}/lib/ebuild-helpers.sh"

resolve_package_ebuild "${EBUILD_DIR}" "mcp-auth-proxy"

_metadata_probe_cb() {
    local inherited=""
    inherit() { inherited="${*}"; }
    # shellcheck disable=SC1090
    source "${EBUILD}"
    printf 'EAPI=%s\n' "${EAPI-}"
    printf 'INHERITED=%s\n' "${inherited}"
    printf 'BEGIN_BDEPEND\n%s\nEND_BDEPEND\n' "${BDEPEND-}"
}

test_metadata_and_dependencies() {
    local out bdepend rc=0

    out="$(
        run_ebuild_subshell "mcp-auth-proxy" "${EBUILD_PV}" \
            "${EBUILD_DIR}/files" _metadata_probe_cb
    )" || rc="${?}"

    assert_eq "0" "${rc}" "sourcing mcp-auth-proxy ebuild succeeds"
    assert_contains "${out}" "EAPI=8" "mcp-auth-proxy ebuild uses EAPI=8"
    assert_contains "${out}" "INHERITED=go-module systemd" \
        "mcp-auth-proxy ebuild inherits go-module and systemd"

    bdepend="$(
        sed --quiet '/^BEGIN_BDEPEND$/,/^END_BDEPEND$/p' <<< "${out}"
    )"
    if ! grep --extended-regexp --quiet -- \
        '(^|[[:space:]])>=dev-lang/go-[0-9]+(\.[0-9]+)+($|[[:space:]])' \
        <<< "${bdepend}"; then
        fail "BDEPEND missing >=dev-lang/go-<version> atom (got: ${bdepend})"
    fi
}

_src_compile_cb() {
    export CGO_ENABLED=1
    ego() {
        printf 'CGO_ENABLED=%s\n' "${CGO_ENABLED-UNSET}"
        printf 'EGO_ARGS=%s\n' "${*}"
    }
    # shellcheck disable=SC1090
    source "${EBUILD}"
    src_compile
}

test_src_compile() {
    local out rc=0

    out="$(
        run_ebuild_subshell "mcp-auth-proxy" "${EBUILD_PV}" \
            "${EBUILD_DIR}/files" _src_compile_cb
    )" || rc="${?}"

    assert_eq "0" "${rc}" "src_compile exits 0"
    assert_contains "${out}" "CGO_ENABLED=0" \
        "src_compile sets CGO_ENABLED=0"
    assert_contains "${out}" "EGO_ARGS=build -trimpath -o mcp-auth-proxy ." \
        "src_compile runs ego build -trimpath -o mcp-auth-proxy ."
}

_src_install_cb() {
    dobin() { printf 'DOBIN:%s\n' "${*}"; }
    einstalldocs() { printf 'EINSTALLDOCS\n'; }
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
        run_ebuild_subshell "mcp-auth-proxy" "${EBUILD_PV}" \
            "${EBUILD_DIR}/files" _src_install_cb
    )" || rc="${?}"

    assert_eq "0" "${rc}" "src_install exits 0"
    assert_contains "${out}" "DOBIN:mcp-auth-proxy" \
        "src_install installs mcp-auth-proxy binary"
    assert_contains "${out}" "EINSTALLDOCS" \
        "src_install invokes einstalldocs"
    assert_contains "${out}" \
        "SYSTEMD_DOUNIT:${EBUILD_DIR}/files/mcp-auth-proxy.service" \
        "src_install installs mcp-auth-proxy.service"
    assert_contains "${out}" \
        "SYSTEMD_DOUNIT:${EBUILD_DIR}/files/mcp-auth-proxy@.service" \
        "src_install installs mcp-auth-proxy@.service"
    assert_contains "${out}" "KEEPDIR:/etc/mcp-auth-proxy" \
        "src_install creates /etc/mcp-auth-proxy"
    assert_contains "${out}" "FPERMS:0750 /etc/mcp-auth-proxy" \
        "src_install sets /etc/mcp-auth-proxy mode to 0750"
    assert_contains "${out}" "FOWNERS:root:root /etc/mcp-auth-proxy" \
        "src_install sets /etc/mcp-auth-proxy owner to root:root"
}

_run_pkg_postinst_cb() {
    local replacing="${1}"

    export REPLACING_VERSIONS="${replacing}"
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

    run_ebuild_subshell "mcp-auth-proxy" "${EBUILD_PV}" \
        "${EBUILD_DIR}/files" _run_pkg_postinst_cb "${replacing}"
}

test_pkg_postinst() {
    local out rc=0 v count

    out="$(run_pkg_postinst "")" || rc="${?}"
    assert_eq "0" "${rc}" "pkg_postinst exits 0 on fresh install"
    assert_contains "${out}" \
        "ELOG:Configure non-secret settings in /etc/mcp-auth-proxy/" \
        "fresh install prints non-secret config notice"
    assert_contains "${out}" "/etc/mcp-auth-proxy/secrets.env" \
        "fresh install prints secrets.env notice"
    assert_contains "${out}" \
        "systemctl enable --now mcp-auth-proxy.service" \
        "fresh install prints systemctl enable instruction"
    assert_contains "${out}" "ConditionPathExists=" \
        "fresh install documents ConditionPathExists guards"
    assert_contains "${out}" "MCP_AUTH_PROXY_TARGET and a unique" \
        "fresh install requires MCP_AUTH_PROXY_TARGET in <instance>.env"
    assert_contains "${out}" "LISTEN address" \
        "fresh install requires unique LISTEN in <instance>.env"
    assert_not_contains "${out}" "colliding with port 8002" \
        "fresh install omits removed port 8002 default for templates"
    assert_contains "${out}" "root:root, mode 0600" \
        "fresh install documents 0600 root:root on instance secrets"
    assert_not_contains "${out}" "EWARN:" \
        "fresh install does not emit upgrade warning"

    for v in "2.11.4" "2.11.5" "2.11.5-r1"; do
        rc=0
        out="$(run_pkg_postinst "${v}")" || rc="${?}"
        assert_eq "0" "${rc}" "pkg_postinst exits 0 on upgrade from ${v}"
        assert_not_contains "${out}" "ELOG:" \
            "upgrade from ${v} omits fresh-install elog"
        assert_contains "${out}" "EWARN:" \
            "upgrade from ${v} emits ewarn migration notice"
        assert_contains "${out}" "/var/lib/mcp-auth-proxy-%i" \
            "upgrade from ${v} documents state path move"
        assert_contains "${out}" "default LISTEN" \
            "upgrade from ${v} documents removed default LISTEN"
        assert_contains "${out}" "ConditionPathExists=" \
            "upgrade from ${v} documents ConditionPathExists guards"
    done

    rc=0
    out="$(run_pkg_postinst "2.11.4 2.11.5-r1")" || rc="${?}"
    assert_eq "0" "${rc}" \
        "pkg_postinst exits 0 on multi-version REPLACING_VERSIONS"
    count="$(grep --count 'EWARN:Upgrading mcp-auth-proxy' <<< "${out}")"
    assert_eq "1" "${count}" \
        "multi-version REPLACING_VERSIONS prints migration notice once"

    for v in "2.11.5-r2" "2.11.6"; do
        rc=0
        out="$(run_pkg_postinst "${v}")" || rc="${?}"
        assert_eq "0" "${rc}" "pkg_postinst exits 0 on upgrade from ${v}"
        assert_eq "" "${out}" "upgrade from ${v} stays silent"
    done
}

test_systemd_unit_invariants() {
    local unit_file="${EBUILD_DIR}/files/mcp-auth-proxy.service"
    local tmpl_file="${EBUILD_DIR}/files/mcp-auth-proxy@.service"
    local content tmpl_content

    if [[ ! -f "${unit_file}" ]]; then
        fail "missing systemd unit at ${unit_file}"
    fi
    if [[ ! -f "${tmpl_file}" ]]; then
        fail "missing templated systemd unit at ${tmpl_file}"
    fi
    content="$(cat "${unit_file}")"
    tmpl_content="$(cat "${tmpl_file}")"

    assert_contains "${content}" \
        "ConditionPathExists=/etc/mcp-auth-proxy/secrets.env" \
        "mcp-auth-proxy.service guards startup on secrets.env"
    assert_contains "${content}" "StartLimitIntervalSec=60s" \
        "mcp-auth-proxy.service sets StartLimitIntervalSec=60s"
    assert_contains "${content}" "StartLimitBurst=5" \
        "mcp-auth-proxy.service sets StartLimitBurst=5"
    assert_contains "${content}" \
        "Environment=DATA_PATH=/var/lib/mcp-auth-proxy" \
        "mcp-auth-proxy.service keeps base DATA_PATH"
    assert_contains "${content}" \
        "Environment=LISTEN=127.0.0.1:8002" \
        "mcp-auth-proxy.service keeps default LISTEN"
    assert_contains "${content}" \
        "EnvironmentFile=-/etc/mcp-auth-proxy/mcp-auth-proxy.env" \
        "mcp-auth-proxy.service keeps mcp-auth-proxy.env EnvironmentFile"
    assert_contains "${content}" \
        "EnvironmentFile=-/etc/mcp-auth-proxy/secrets.env" \
        "mcp-auth-proxy.service keeps secrets.env EnvironmentFile"
    assert_contains "${content}" \
        "ExecStart=/usr/bin/mcp-auth-proxy -- \${MCP_AUTH_PROXY_TARGET}" \
        "mcp-auth-proxy.service keeps ExecStart invariant"
    assert_contains "${content}" "MemoryHigh=64M" \
        "mcp-auth-proxy.service sets MemoryHigh=64M"
    assert_contains "${content}" "MemoryMax=96M" \
        "mcp-auth-proxy.service sets MemoryMax=96M"
    assert_contains "${content}" "OOMScoreAdjust=200" \
        "mcp-auth-proxy.service sets OOMScoreAdjust=200"
    assert_contains "${content}" "PrivateUsers=yes" \
        "mcp-auth-proxy.service sets PrivateUsers=yes"
    assert_contains "${content}" "ProcSubset=pid" \
        "mcp-auth-proxy.service sets ProcSubset=pid"
    assert_contains "${content}" "StateDirectory=mcp-auth-proxy" \
        "mcp-auth-proxy.service keeps StateDirectory invariant"
    assert_contains "${content}" "TasksMax=64" \
        "mcp-auth-proxy.service sets TasksMax=64"
    assert_contains "${content}" "TimeoutStopSec=30s" \
        "mcp-auth-proxy.service sets TimeoutStopSec=30s"
    assert_contains "${content}" "WorkingDirectory=/var/lib/mcp-auth-proxy" \
        "mcp-auth-proxy.service keeps base WorkingDirectory"

    assert_contains "${tmpl_content}" \
        "ConditionPathExists=/etc/mcp-auth-proxy/%i.env" \
        "mcp-auth-proxy@.service guards startup on instance env"
    assert_contains "${tmpl_content}" \
        "ConditionPathExists=/etc/mcp-auth-proxy/%i.secrets.env" \
        "mcp-auth-proxy@.service guards startup on instance secrets"
    assert_contains "${tmpl_content}" "StartLimitIntervalSec=60s" \
        "mcp-auth-proxy@.service sets StartLimitIntervalSec=60s"
    assert_contains "${tmpl_content}" "StartLimitBurst=5" \
        "mcp-auth-proxy@.service sets StartLimitBurst=5"
    assert_contains "${tmpl_content}" \
        "Environment=DATA_PATH=/var/lib/mcp-auth-proxy-%i" \
        "mcp-auth-proxy@.service sets flat sibling DATA_PATH"
    assert_not_contains "${tmpl_content}" \
        "Environment=LISTEN=127.0.0.1:8002" \
        "mcp-auth-proxy@.service omits colliding LISTEN default"
    assert_contains "${tmpl_content}" \
        "EnvironmentFile=-/etc/mcp-auth-proxy/%i.env" \
        "mcp-auth-proxy@.service sets instance env EnvironmentFile"
    assert_contains "${tmpl_content}" \
        "EnvironmentFile=-/etc/mcp-auth-proxy/%i.secrets.env" \
        "mcp-auth-proxy@.service sets instance secrets EnvironmentFile"
    assert_contains "${tmpl_content}" "MemoryHigh=64M" \
        "mcp-auth-proxy@.service sets MemoryHigh=64M"
    assert_contains "${tmpl_content}" "MemoryMax=96M" \
        "mcp-auth-proxy@.service sets MemoryMax=96M"
    assert_contains "${tmpl_content}" "OOMScoreAdjust=200" \
        "mcp-auth-proxy@.service sets OOMScoreAdjust=200"
    assert_contains "${tmpl_content}" "PrivateUsers=yes" \
        "mcp-auth-proxy@.service sets PrivateUsers=yes"
    assert_contains "${tmpl_content}" "ProcSubset=pid" \
        "mcp-auth-proxy@.service sets ProcSubset=pid"
    assert_contains "${tmpl_content}" "StateDirectory=mcp-auth-proxy-%i" \
        "mcp-auth-proxy@.service sets flat sibling StateDirectory"
    assert_contains "${tmpl_content}" "TasksMax=64" \
        "mcp-auth-proxy@.service sets TasksMax=64"
    assert_contains "${tmpl_content}" "TimeoutStopSec=30s" \
        "mcp-auth-proxy@.service sets TimeoutStopSec=30s"
    assert_contains "${tmpl_content}" \
        "WorkingDirectory=/var/lib/mcp-auth-proxy-%i" \
        "mcp-auth-proxy@.service sets flat sibling WorkingDirectory"
}

test_single_active_ebuild() {
    local -a ebuilds=("${EBUILD_DIR}"/mcp-auth-proxy-*.ebuild)
    assert_eq "1" "${#ebuilds[@]}" \
        "net-proxy/mcp-auth-proxy retains only the single active ebuild"
}

test_metadata_and_dependencies
test_src_compile
test_src_install
test_pkg_postinst
assert_filesdir_entries_exist "${EBUILD}" "${EBUILD_DIR}" "mcp-auth-proxy"
assert_metadata_maintainer "${EBUILD_DIR}"
test_systemd_unit_invariants
test_single_active_ebuild
echo "All mcp-auth-proxy ebuild tests passed."
