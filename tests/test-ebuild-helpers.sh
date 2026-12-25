#!/usr/bin/env bash
# Offline unit tests for tests/lib/ebuild-helpers.sh.

set -euo pipefail

TESTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# shellcheck source=tests/lib/assert.sh
source "${TESTS_DIR}/lib/assert.sh"
# shellcheck source=tests/lib/ebuild-helpers.sh
source "${TESTS_DIR}/lib/ebuild-helpers.sh"

TMP_DIR="$(mktemp --directory)"
trap 'rm --force --recursive "${TMP_DIR}"' EXIT

test_source_safety_and_idempotence() {
    local work="${TMP_DIR}/source-safety"
    local helpers="${TESTS_DIR}/lib/ebuild-helpers.sh"
    local out rc=0

    mkdir --parents "${work}"
    out="$(
        bash --noprofile --norc -c '
            cd "${2}" || exit 1
            before_flags="$-"
            before_pf="$(shopt -qo pipefail && echo on || echo off)"
            before_ng="$(shopt -q nullglob && echo on || echo off)"
            before_trap="$(trap -p EXIT)"
            SCRIPT_DIR="/sentinel/script-dir"
            REPO_ROOT="/sentinel/repo-root"
            before_pwd="${PWD}"

            source "${1}"
            source "${1}"

            after_flags="$-"
            after_pf="$(shopt -qo pipefail && echo on || echo off)"
            after_ng="$(shopt -q nullglob && echo on || echo off)"
            after_trap="$(trap -p EXIT)"

            [[ "${after_flags}" == "${before_flags}" ]] || {
                echo "mutated flags: ${before_flags} -> ${after_flags}" >&2
                exit 1
            }
            [[ "${after_pf}" == "${before_pf}" ]] || {
                echo "mutated pipefail: ${before_pf} -> ${after_pf}" >&2
                exit 1
            }
            [[ "${after_ng}" == "${before_ng}" ]] || {
                echo "mutated nullglob: ${before_ng} -> ${after_ng}" >&2
                exit 1
            }
            [[ "${after_trap}" == "${before_trap}" ]] || {
                echo "mutated trap" >&2
                exit 1
            }
            [[ "${SCRIPT_DIR}" == "/sentinel/script-dir" ]] || {
                echo "mutated SCRIPT_DIR: ${SCRIPT_DIR}" >&2
                exit 1
            }
            [[ "${REPO_ROOT}" == "/sentinel/repo-root" ]] || {
                echo "mutated REPO_ROOT: ${REPO_ROOT}" >&2
                exit 1
            }
            [[ "${PWD}" == "${before_pwd}" ]] || {
                echo "mutated PWD: ${before_pwd} -> ${PWD}" >&2
                exit 1
            }
            printf "OK\n"
        ' _ "${helpers}" "${work}" 2>&1
    )" || rc="${?}"

    assert_eq "0" "${rc}" "sourcing ebuild-helpers.sh is source-safe"
    assert_eq "OK" "${out}" "source-safety probe completes cleanly"
}

test_resolve_package_ebuild() {
    local pkg_dir="${TMP_DIR}/resolve/demo-pkg"
    local empty_dir="${TMP_DIR}/resolve/empty-pkg"
    local out rc=0

    mkdir --parents "${pkg_dir}" "${empty_dir}"
    printf 'EAPI=8\n' > "${pkg_dir}/demo-pkg-1.0.0.ebuild"
    printf 'EAPI=8\n' > "${pkg_dir}/demo-pkg-1.2.0-r2.ebuild"

    resolve_package_ebuild "${pkg_dir}" "demo-pkg"
    assert_eq "${pkg_dir}/demo-pkg-1.2.0-r2.ebuild" "${EBUILD}" \
        "resolve_package_ebuild picks latest ebuild"
    assert_eq "1.2.0-r2" "${EBUILD_VERSION}" \
        "resolve_package_ebuild sets EBUILD_VERSION with revision"
    assert_eq "1.2.0" "${EBUILD_PV}" \
        "resolve_package_ebuild strips revision for EBUILD_PV"
    assert_eq "demo-pkg-1.2.0" "${EBUILD_P}" \
        "resolve_package_ebuild sets EBUILD_P"

    out="$(
        resolve_package_ebuild "${empty_dir}" "empty-pkg" 2>&1
    )" || rc="${?}"
    if (( rc == 0 )); then
        fail "resolve_package_ebuild should fail on empty directory"
    fi
    assert_contains "${out}" "could not resolve empty-pkg ebuild" \
        "resolve_package_ebuild reports missing ebuild"
}

test_subshell_isolation_and_read_ebuild_var() {
    local pkg_dir="${TMP_DIR}/isolation/iso-pkg"
    local ebuild="${pkg_dir}/iso-pkg-2.3.4-r1.ebuild"
    local meta rc=0

    mkdir --parents "${pkg_dir}/files"
    cat << 'EOF' > "${ebuild}"
EAPI=8
inherit fake-eclass
false | true
MY_META="${PN}|${PV}|${P}|${FILESDIR}|${UNBOUND_EBUILD_VAR}"
LEAKED_VAR="should-not-leak"
EOF

    meta="$(read_ebuild_var "${ebuild}" "MY_META")" || rc="${?}"
    assert_eq "0" "${rc}" "read_ebuild_var succeeds despite unbound/pipefail"
    assert_eq "iso-pkg|2.3.4|iso-pkg-2.3.4|${pkg_dir}/files|" "${meta}" \
        "read_ebuild_var exports PN, PV, P, FILESDIR and resets strict flags"

    if [[ -n "${LEAKED_VAR+x}" ]]; then
        fail "subshell variable leaked into caller shell"
    fi
    if [[ "$-" != *e* || "$-" != *u* ]] || ! shopt -qo pipefail; then
        fail "caller shell strict flags were mutated by subshell helper"
    fi
}

test_filesdir_entries_exist_positive_and_negative() {
    local pkg_dir="${TMP_DIR}/filesdir/demo"
    local ebuild="${pkg_dir}/demo-1.0.ebuild"
    local no_ref_ebuild="${pkg_dir}/no-ref-1.0.ebuild"
    local out rc=0

    mkdir --parents "${pkg_dir}/files"
    : > "${pkg_dir}/files/demo.service"
    : > "${pkg_dir}/files/demo.conf"
    : > "${pkg_dir}/files/plain.txt"
    : > "${pkg_dir}/files/bare.cfg"

    cat << 'EOF' > "${ebuild}"
EAPI=8
src_install() {
    doins "${FILESDIR}/${PN}.service"
    doins "${FILESDIR}/$PN.conf"
    doins "${FILESDIR}"/plain.txt
    doins ${FILESDIR}/bare.cfg
}
EOF

    out="$(
        assert_filesdir_entries_exist "${ebuild}" "${pkg_dir}" "demo" 2>&1
    )" || rc="${?}"
    assert_eq "0" "${rc}" "existing FILESDIR entries with \${PN} and \$PN pass"
    assert_eq "" "${out}" "passing FILESDIR check emits no errors"

    rm --force "${pkg_dir}/files/demo.service"
    rc=0
    out="$(
        assert_filesdir_entries_exist "${ebuild}" "${pkg_dir}" "demo" 2>&1
    )" || rc="${?}"
    if (( rc == 0 )); then
        fail "missing \${PN} FILESDIR entry should fail"
    fi
    assert_contains "${out}" \
        "missing FILESDIR file: ${pkg_dir}/files/demo.service" \
        "missing \${PN} FILESDIR entry reports expanded path"

    : > "${pkg_dir}/files/demo.service"
    rm --force "${pkg_dir}/files/demo.conf"
    rc=0
    out="$(
        assert_filesdir_entries_exist "${ebuild}" "${pkg_dir}" "demo" 2>&1
    )" || rc="${?}"
    if (( rc == 0 )); then
        fail "missing \$PN FILESDIR entry should fail"
    fi
    assert_contains "${out}" \
        "missing FILESDIR file: ${pkg_dir}/files/demo.conf" \
        "missing \$PN FILESDIR entry reports expanded path"

    printf 'EAPI=8\n' > "${no_ref_ebuild}"
    rc=0
    out="$(
        assert_filesdir_entries_exist \
            "${no_ref_ebuild}" "${pkg_dir}" "demo" 2>&1
    )" || rc="${?}"
    if (( rc == 0 )); then
        fail "ebuild without FILESDIR references should fail"
    fi
    assert_contains "${out}" "expected at least one FILESDIR reference" \
        "missing FILESDIR references reports clear error"
}

test_metadata_maintainer_positive_and_negative() {
    local good_dir="${TMP_DIR}/meta/good"
    local missing_dir="${TMP_DIR}/meta/missing"
    local wrong_dir="${TMP_DIR}/meta/wrong"
    local out rc=0

    mkdir --parents "${good_dir}" "${missing_dir}" "${wrong_dir}"
    cat << 'EOF' > "${good_dir}/metadata.xml"
<?xml version="1.0" encoding="UTF-8"?>
<pkgmetadata>
    <maintainer type="person">
        <email>compact-orb@compact-orb.ovh</email>
        <name>Compact Orb</name>
    </maintainer>
</pkgmetadata>
EOF

    out="$(assert_metadata_maintainer "${good_dir}" 2>&1)" || rc="${?}"
    assert_eq "0" "${rc}" "valid metadata.xml passes maintainer check"
    assert_eq "" "${out}" "valid metadata.xml emits no errors"

    rc=0
    out="$(assert_metadata_maintainer "${missing_dir}" 2>&1)" || rc="${?}"
    if (( rc == 0 )); then
        fail "missing metadata.xml should fail"
    fi
    assert_contains "${out}" "missing metadata.xml" \
        "missing metadata.xml reports clear error"

    printf '<pkgmetadata><maintainer><email>other@example.invalid</email>' \
        > "${wrong_dir}/metadata.xml"
    printf '</maintainer></pkgmetadata>\n' >> "${wrong_dir}/metadata.xml"
    rc=0
    out="$(assert_metadata_maintainer "${wrong_dir}" 2>&1)" || rc="${?}"
    if (( rc == 0 )); then
        fail "metadata.xml with wrong maintainer should fail"
    fi
    assert_contains "${out}" "overlay maintainer email" \
        "wrong metadata.xml reports missing overlay maintainer email"
}

test_rust_min_ver_before_inherit_cargo_positive_and_negative() {
    local good_dir="${TMP_DIR}/rust/good-pkg"
    local late_dir="${TMP_DIR}/rust/late-pkg"
    local mutated_dir="${TMP_DIR}/rust/mutated-pkg"
    local no_cargo_dir="${TMP_DIR}/rust/nocargo-pkg"
    local out rc=0

    mkdir --parents "${good_dir}" "${late_dir}" \
        "${mutated_dir}" "${no_cargo_dir}"

    cat << 'EOF' > "${good_dir}/good-pkg-1.0.ebuild"
EAPI=8
RUST_MIN_VER="1.85.0"
inherit cargo systemd
EOF

    out="$(
        assert_rust_min_ver_before_inherit_cargo \
            "${good_dir}/good-pkg-1.0.ebuild" 2>&1
    )" || rc="${?}"
    assert_eq "0" "${rc}" "RUST_MIN_VER before inherit cargo passes"
    assert_eq "" "${out}" "valid RUST_MIN_VER emits no errors"

    cat << 'EOF' > "${late_dir}/late-pkg-1.0.ebuild"
EAPI=8
inherit cargo
RUST_MIN_VER="1.85.0"
EOF

    rc=0
    out="$(
        assert_rust_min_ver_before_inherit_cargo \
            "${late_dir}/late-pkg-1.0.ebuild" 2>&1
    )" || rc="${?}"
    if (( rc == 0 )); then
        fail "RUST_MIN_VER set after inherit cargo should fail"
    fi
    assert_contains "${out}" "got 'UNSET'" \
        "late RUST_MIN_VER reports UNSET at inherit cargo"

    cat << 'EOF' > "${mutated_dir}/mutated-pkg-1.0.ebuild"
EAPI=8
RUST_MIN_VER="1.85.0"
inherit cargo
RUST_MIN_VER="1.86.0"
EOF

    rc=0
    out="$(
        assert_rust_min_ver_before_inherit_cargo \
            "${mutated_dir}/mutated-pkg-1.0.ebuild" 2>&1
    )" || rc="${?}"
    if (( rc == 0 )); then
        fail "RUST_MIN_VER mutated after inherit cargo should fail"
    fi
    assert_contains "${out}" "matches final RUST_MIN_VER" \
        "mutated RUST_MIN_VER fails equality check"

    cat << 'EOF' > "${no_cargo_dir}/nocargo-pkg-1.0.ebuild"
EAPI=8
RUST_MIN_VER="1.85.0"
inherit systemd
EOF

    rc=0
    out="$(
        assert_rust_min_ver_before_inherit_cargo \
            "${no_cargo_dir}/nocargo-pkg-1.0.ebuild" 2>&1
    )" || rc="${?}"
    if (( rc == 0 )); then
        fail "ebuild without inherit cargo should fail"
    fi
    assert_contains "${out}" "got 'NOT_CALLED'" \
        "missing inherit cargo reports NOT_CALLED"
}

test_write_executable_stub() {
    local work="${TMP_DIR}/stubs"
    local stub="${work}/nested/bin/fake-tool"
    local out first_line

    write_executable_stub "${stub}" << 'EOF'
printf 'ARGS:%s\n' "${*}"
EOF

    if [[ ! -x "${stub}" ]]; then
        fail "write_executable_stub did not mark ${stub} executable"
    fi
    first_line="$(head --lines=1 "${stub}")"
    assert_eq "#!${BASH}" "${first_line}" \
        "write_executable_stub prepends BASH shebang"

    out="$(PATH="${work}/nested/bin" fake-tool alpha beta)"
    assert_eq "ARGS:alpha beta" "${out}" \
        "written stub runs cleanly under minimal PATH"
}

test_source_safety_and_idempotence
test_resolve_package_ebuild
test_subshell_isolation_and_read_ebuild_var
test_filesdir_entries_exist_positive_and_negative
test_metadata_maintainer_positive_and_negative
test_rust_min_ver_before_inherit_cargo_positive_and_negative
test_write_executable_stub
echo "All ebuild helper tests passed."
