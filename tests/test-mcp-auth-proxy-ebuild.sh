#!/usr/bin/env bash
# Offline unit tests for net-proxy/mcp-auth-proxy ebuild metadata and hooks.

set -euo pipefail

TESTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${TESTS_DIR}/.." && pwd)"
EBUILD_DIR="${REPO_ROOT}/net-proxy/mcp-auth-proxy"

# shellcheck source=tests/lib/assert.sh
source "${TESTS_DIR}/lib/assert.sh"
# shellcheck source=.scripts/ebuild-common.sh
source "${REPO_ROOT}/.scripts/ebuild-common.sh"

if ! EBUILD="$(select_latest_ebuild "${EBUILD_DIR}" "mcp-auth-proxy")" ||
    [[ -z "${EBUILD}" ]]; then
    fail "could not resolve mcp-auth-proxy ebuild in ${EBUILD_DIR}"
fi
EBUILD_VERSION="$(extract_version "${EBUILD_DIR}" "${EBUILD}")"
EBUILD_PV="${EBUILD_VERSION%-r[0-9]*}"
EBUILD_P="mcp-auth-proxy-${EBUILD_PV}"

test_metadata_and_dependencies() {
    local out bdepend rc=0

    out="$(
        set +euo pipefail
        export PN="mcp-auth-proxy" PV="${EBUILD_PV}" P="${EBUILD_P}"
        export FILESDIR="${EBUILD_DIR}/files"
        inherited=""
        inherit() { inherited="${*}"; }
        # shellcheck disable=SC1090
        source "${EBUILD}"
        printf 'EAPI=%s\n' "${EAPI-}"
        printf 'INHERITED=%s\n' "${inherited}"
        printf 'BEGIN_BDEPEND\n%s\nEND_BDEPEND\n' "${BDEPEND-}"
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

test_src_compile() {
    local out rc=0

    out="$(
        set +euo pipefail
        export PN="mcp-auth-proxy" PV="${EBUILD_PV}" P="${EBUILD_P}"
        export FILESDIR="${EBUILD_DIR}/files"
        export CGO_ENABLED=1
        inherit() { :; }
        ego() {
            printf 'CGO_ENABLED=%s\n' "${CGO_ENABLED-UNSET}"
            printf 'EGO_ARGS=%s\n' "${*}"
        }
        # shellcheck disable=SC1090
        source "${EBUILD}"
        src_compile
    )" || rc="${?}"

    assert_eq "0" "${rc}" "src_compile exits 0"
    assert_contains "${out}" "CGO_ENABLED=0" \
        "src_compile sets CGO_ENABLED=0"
    assert_contains "${out}" "EGO_ARGS=build -trimpath -o mcp-auth-proxy ." \
        "src_compile runs ego build -trimpath -o mcp-auth-proxy ."
}

test_src_install() {
    local out rc=0

    out="$(
        set +euo pipefail
        export PN="mcp-auth-proxy" PV="${EBUILD_PV}" P="${EBUILD_P}"
        export FILESDIR="${EBUILD_DIR}/files"
        inherit() { :; }
        dobin() { printf 'DOBIN:%s\n' "${*}"; }
        einstalldocs() { printf 'EINSTALLDOCS\n'; }
        systemd_dounit() { printf 'SYSTEMD_DOUNIT:%s\n' "${*}"; }
        keepdir() { printf 'KEEPDIR:%s\n' "${*}"; }
        fperms() { printf 'FPERMS:%s\n' "${*}"; }
        fowners() { printf 'FOWNERS:%s\n' "${*}"; }
        # shellcheck disable=SC1090
        source "${EBUILD}"
        src_install
    )" || rc="${?}"

    assert_eq "0" "${rc}" "src_install exits 0"
    assert_contains "${out}" "DOBIN:mcp-auth-proxy" \
        "src_install installs mcp-auth-proxy binary"
    assert_contains "${out}" "EINSTALLDOCS" \
        "src_install invokes einstalldocs"
    assert_contains "${out}" \
        "SYSTEMD_DOUNIT:${EBUILD_DIR}/files/mcp-auth-proxy.service" \
        "src_install installs mcp-auth-proxy.service"
    assert_contains "${out}" "KEEPDIR:/etc/mcp-auth-proxy" \
        "src_install creates /etc/mcp-auth-proxy"
    assert_contains "${out}" "FPERMS:0750 /etc/mcp-auth-proxy" \
        "src_install sets /etc/mcp-auth-proxy mode to 0750"
    assert_contains "${out}" "FOWNERS:root:root /etc/mcp-auth-proxy" \
        "src_install sets /etc/mcp-auth-proxy owner to root:root"
}

run_pkg_postinst() {
    local replacing="${1}"

    (
        set +euo pipefail
        export PN="mcp-auth-proxy" PV="${EBUILD_PV}" P="${EBUILD_P}"
        export FILESDIR="${EBUILD_DIR}/files"
        export REPLACING_VERSIONS="${replacing}"
        inherit() { :; }
        elog() { printf 'ELOG:%s\n' "${*}"; }
        # shellcheck disable=SC1090
        source "${EBUILD}"
        pkg_postinst
    )
}

test_pkg_postinst() {
    local out rc=0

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

    rc=0
    out="$(run_pkg_postinst "2.11.4")" || rc="${?}"
    assert_eq "0" "${rc}" "pkg_postinst exits 0 on upgrade"
    assert_eq "" "${out}" "upgrade stays silent when REPLACING_VERSIONS is set"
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
        file="${file//\$\{PN\}/mcp-auth-proxy}"
        file="${file//\$PN/mcp-auth-proxy}"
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
    local unit_file="${EBUILD_DIR}/files/mcp-auth-proxy.service"
    local content

    if [[ ! -f "${unit_file}" ]]; then
        fail "missing systemd unit at ${unit_file}"
    fi
    content="$(cat "${unit_file}")"

    assert_contains "${content}" \
        "EnvironmentFile=-/etc/mcp-auth-proxy/mcp-auth-proxy.env" \
        "mcp-auth-proxy.service keeps mcp-auth-proxy.env EnvironmentFile"
    assert_contains "${content}" \
        "EnvironmentFile=-/etc/mcp-auth-proxy/secrets.env" \
        "mcp-auth-proxy.service keeps secrets.env EnvironmentFile"
    assert_contains "${content}" \
        "ExecStart=/usr/bin/mcp-auth-proxy -- \${MCP_AUTH_PROXY_TARGET}" \
        "mcp-auth-proxy.service keeps ExecStart invariant"
    assert_contains "${content}" "StateDirectory=mcp-auth-proxy" \
        "mcp-auth-proxy.service keeps StateDirectory invariant"
}

test_metadata_and_dependencies
test_src_compile
test_src_install
test_pkg_postinst
test_filesdir_entries_exist
test_metadata_maintainer
test_systemd_unit_invariants
echo "All mcp-auth-proxy ebuild tests passed."
