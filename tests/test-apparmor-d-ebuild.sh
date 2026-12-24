#!/usr/bin/env bash
# Offline unit tests for sec-policy/apparmor-d ebuild hooks.

set -euo pipefail

TESTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${TESTS_DIR}/.." && pwd)"
EBUILD_DIR="${REPO_ROOT}/sec-policy/apparmor-d"

# shellcheck source=tests/lib/assert.sh
source "${TESTS_DIR}/lib/assert.sh"
# shellcheck source=.scripts/ebuild-common.sh
source "${REPO_ROOT}/.scripts/ebuild-common.sh"

if ! EBUILD="$(select_latest_ebuild "${EBUILD_DIR}" "apparmor-d")" ||
    [[ -z "${EBUILD}" ]]; then
    fail "could not resolve apparmor-d ebuild in ${EBUILD_DIR}"
fi
EBUILD_VERSION="$(extract_version "${EBUILD_DIR}" "${EBUILD}")"
EBUILD_PV="${EBUILD_VERSION%-r[0-9]*}"
EBUILD_P="apparmor-d-${EBUILD_PV}"

TMP_DIR="$(mktemp --directory)"
trap 'rm --force --recursive "${TMP_DIR}"' EXIT

SSHD_PROFILES=(
    apparmor.d/groups/ssh/sshd
    apparmor.d/groups/ssh/sshd-session
    apparmor.d/groups/ssh/sshd-auth
)
SSH_HELPER_PROFILES=(
    apparmor.d/groups/ssh/ssh
    apparmor.d/groups/ssh/ssh-keygen
    apparmor.d/groups/ssh/ssh-sk-helper
)

stage_prepare_tree() {
    local work="${1}"
    local f

    mkdir --parents \
        "${work}/apparmor.d/groups/ssh" \
        "${work}/apparmor.d/tunables/multiarch.d"

    for f in "${SSHD_PROFILES[@]}"; do
        printf '  /usr/lib/{openssh,ssh}/sftp-server Px,\n' > "${work}/${f}"
    done
    for f in "${SSH_HELPER_PROFILES[@]}"; do
        printf '  /usr/lib/{,ssh/}ssh-sk-helper Px,\n' > "${work}/${f}"
    done
    printf '@{arch}=x86[-_]64 x64 amd64 i386 i686\n' \
        > "${work}/apparmor.d/tunables/multiarch.d/system"
}

run_src_prepare() {
    local work="${1}"

    (
        set +e
        cd "${work}" || exit 1
        export PV="${EBUILD_PV}" P="${EBUILD_P}"
        export WORKDIR="${work}" FILESDIR="${work}/files"
        export EGO_SUM_SRC_URI=""
        inherit() { :; }
        go-module_set_globals() { :; }
        default() { :; }
        die() { printf 'DIE:%s\n' "${1}" >&2; exit 42; }
        # shellcheck disable=SC1090
        source "${EBUILD}"
        src_prepare
    )
}

test_src_prepare_passes() {
    local work="${TMP_DIR}/prepare-pass"
    local f

    stage_prepare_tree "${work}"
    run_src_prepare "${work}"

    for f in "${SSHD_PROFILES[@]}"; do
        assert_contains "$(cat "${work}/${f}")" "{openssh,ssh,misc}" \
            "src_prepare patches ${f}"
    done
    for f in "${SSH_HELPER_PROFILES[@]}"; do
        assert_contains "$(cat "${work}/${f}")" "{,ssh/,misc/}" \
            "src_prepare patches ${f}"
    done
    assert_contains \
        "$(cat "${work}/apparmor.d/tunables/multiarch.d/system")" \
        "aarch64 arm64" \
        "src_prepare patches @{arch}"
}

test_src_prepare_fails_on_unmatched_ssh_profiles() {
    local f work err_out rc

    for f in "${SSHD_PROFILES[@]}"; do
        work="${TMP_DIR}/prepare-fail-$(basename "${f}")"
        stage_prepare_tree "${work}"
        printf '  /usr/lib/other/sftp-server Px,\n' > "${work}/${f}"

        rc=0
        err_out="$(run_src_prepare "${work}" 2>&1)" || rc="${?}"
        assert_eq "42" "${rc}" "src_prepare dies when ${f} misses sed edit"
        assert_contains "${err_out}" \
            "DIE:failed to verify sshd path patch in ${f}" \
            "src_prepare reports missing sshd patch in ${f}"
    done

    for f in "${SSH_HELPER_PROFILES[@]}"; do
        work="${TMP_DIR}/prepare-fail-$(basename "${f}")"
        stage_prepare_tree "${work}"
        printf '  /usr/lib/other/ssh-sk-helper Px,\n' > "${work}/${f}"

        rc=0
        err_out="$(run_src_prepare "${work}" 2>&1)" || rc="${?}"
        assert_eq "42" "${rc}" "src_prepare dies when ${f} misses sed edit"
        assert_contains "${err_out}" \
            "DIE:failed to verify ssh helper path patch in ${f}" \
            "src_prepare reports missing ssh helper patch in ${f}"
    done
}

stage_postinst_env() {
    local work="${1}"
    local staged="${work}/apparmor-d.ebuild"

    mkdir --parents \
        "${work}/bin" \
        "${work}/etc/apparmor" \
        "${work}/usr/bin" \
        "${work}/usr/share/apparmor"

    assert_contains "$(cat "${EBUILD}")" "/etc/apparmor/install.db" \
        "ebuild references /etc/apparmor/install.db"
    assert_contains "$(cat "${EBUILD}")" "/usr/bin/aa-install" \
        "ebuild references /usr/bin/aa-install"
    assert_contains "$(cat "${EBUILD}")" \
        "/usr/share/apparmor/apparmor_load.sh" \
        "ebuild references /usr/share/apparmor/apparmor_load.sh"

    local load_sh="/usr/share/apparmor/apparmor_load.sh"
    sed \
        -e "s|/etc/apparmor/install.db|${work}/etc/apparmor/install.db|g" \
        -e "s|/usr/bin/aa-install|${work}/usr/bin/aa-install|g" \
        -e "s|${load_sh}|${work}${load_sh}|g" \
        "${EBUILD}" > "${staged}"
}

write_postinst_stubs() {
    local work="${1}"
    local aa_rc="${2}"
    local load_rc="${3}"
    local active_rc="${4}"
    local reload_rc="${5}"

    cat << EOF > "${work}/usr/bin/aa-install"
#!/usr/bin/env bash
printf 'aa-install DISTRIBUTION=%s args=%s\n' "\${DISTRIBUTION-}" "\${*}" \
    >> "${work}/calls.log"
exit ${aa_rc}
EOF
    chmod +x "${work}/usr/bin/aa-install"

    cat << EOF > "${work}/usr/share/apparmor/apparmor_load.sh"
#!/usr/bin/env bash
printf 'apparmor_load.sh\n' >> "${work}/calls.log"
exit ${load_rc}
EOF
    chmod +x "${work}/usr/share/apparmor/apparmor_load.sh"

    cat << EOF > "${work}/bin/systemctl"
#!/usr/bin/env bash
printf 'systemctl %s\n' "\${*}" >> "${work}/calls.log"
if [[ "\${1-}" == "is-active" ]]; then
    exit ${active_rc}
fi
if [[ "\${1-}" == "daemon-reload" ]]; then
    exit ${reload_rc}
fi
exit 0
EOF
    chmod +x "${work}/bin/systemctl"
}

run_pkg_postinst() {
    local work="${1}"
    local root_val="${2}"
    local replacing="${3}"
    local use_tools="${4}"
    local booted_rc="${5}"

    (
        set +e
        export PATH="${work}/bin:${PATH}"
        export PV="${EBUILD_PV}" P="${EBUILD_P}"
        export WORKDIR="${work}" FILESDIR="${work}/files"
        export EGO_SUM_SRC_URI=""
        export ROOT="${root_val}"
        export REPLACING_VERSIONS="${replacing}"
        inherit() { :; }
        go-module_set_globals() { :; }
        elog() { printf 'ELOG:%s\n' "${*}"; }
        ewarn() { printf 'EWARN:%s\n' "${*}"; }
        use() { [[ "${1}" == "tools" && "${use_tools}" == "1" ]]; }
        systemd_is_booted() { return "${booted_rc}"; }
        # shellcheck disable=SC1091
        source "${work}/apparmor-d.ebuild"
        pkg_postinst
    )
}

test_postinst_fresh_install() {
    local work="${TMP_DIR}/postinst-fresh"
    local out calls

    stage_postinst_env "${work}"
    write_postinst_stubs "${work}" 0 0 0 0
    : > "${work}/etc/apparmor/install.db"

    out="$(run_pkg_postinst "${work}" "" "" "1" 0)"
    calls="$(cat "${work}/calls.log")"

    assert_contains "${out}" "ELOG:apparmor.d profiles have been installed." \
        "fresh install prints setup instructions"
    assert_contains "${calls}" "systemctl daemon-reload" \
        "fresh install runs systemctl daemon-reload"
    assert_not_contains "${calls}" "aa-install" \
        "fresh install does not run aa-install"
    assert_not_contains "${calls}" "apparmor_load.sh" \
        "fresh install does not run apparmor_load.sh"
}

test_postinst_upgrade_success_active() {
    local work="${TMP_DIR}/postinst-upgrade-ok"
    local out calls

    stage_postinst_env "${work}"
    write_postinst_stubs "${work}" 0 0 0 0
    : > "${work}/etc/apparmor/install.db"

    out="$(run_pkg_postinst "${work}" "" "0.4917.0" "1" 0)"
    calls="$(cat "${work}/calls.log")"

    assert_contains "${calls}" "systemctl daemon-reload" \
        "upgrade runs systemctl daemon-reload"
    assert_contains "${calls}" \
        "aa-install DISTRIBUTION=arch args=--install --no-reload" \
        "upgrade runs aa-install"
    assert_contains "${calls}" "systemctl is-active --quiet apparmor.service" \
        "upgrade checks apparmor.service status"
    assert_contains "${calls}" "apparmor_load.sh" \
        "upgrade reloads profiles when aa-install succeeds and service active"
    assert_not_contains "${out}" "EWARN:" \
        "successful upgrade emits no warnings"
}

test_postinst_upgrade_success_inactive() {
    local work="${TMP_DIR}/postinst-upgrade-inactive"
    local out calls

    stage_postinst_env "${work}"
    write_postinst_stubs "${work}" 0 0 3 0
    : > "${work}/etc/apparmor/install.db"

    out="$(run_pkg_postinst "${work}" "" "0.4917.0" "1" 0)"
    calls="$(cat "${work}/calls.log")"

    assert_contains "${calls}" "aa-install" \
        "upgrade runs aa-install when service is inactive"
    assert_not_contains "${calls}" "apparmor_load.sh" \
        "upgrade skips apparmor_load.sh when service is inactive"
    assert_not_contains "${out}" "EWARN:" \
        "inactive service upgrade emits no warnings"
}

test_postinst_upgrade_aa_install_failure_skips_reload() {
    local work="${TMP_DIR}/postinst-upgrade-fail"
    local out calls

    stage_postinst_env "${work}"
    write_postinst_stubs "${work}" 1 0 0 0
    : > "${work}/etc/apparmor/install.db"

    out="$(run_pkg_postinst "${work}" "" "0.4917.0" "1" 0)"
    calls="$(cat "${work}/calls.log")"

    assert_contains "${calls}" "systemctl daemon-reload" \
        "failed upgrade still runs systemctl daemon-reload"
    assert_contains "${calls}" "aa-install" \
        "failed upgrade invokes aa-install"
    assert_not_contains "${calls}" "apparmor_load.sh" \
        "failed aa-install must not run apparmor_load.sh"
    assert_contains "${out}" "EWARN:aa-install failed; run manually:" \
        "failed aa-install logs warning"
}

test_postinst_upgrade_reload_failure_warns() {
    local work="${TMP_DIR}/postinst-reload-fail"
    local out calls

    stage_postinst_env "${work}"
    write_postinst_stubs "${work}" 0 1 0 0
    : > "${work}/etc/apparmor/install.db"

    out="$(run_pkg_postinst "${work}" "" "0.4917.0" "1" 0)"
    calls="$(cat "${work}/calls.log")"

    assert_contains "${calls}" "apparmor_load.sh" \
        "upgrade runs apparmor_load.sh after successful aa-install"
    assert_contains "${out}" \
        "EWARN:AppArmor profile reload failed; reload manually:" \
        "failed apparmor_load.sh logs warning"
}

test_postinst_root_and_non_systemd_guards() {
    local work="${TMP_DIR}/postinst-root"
    local out

    stage_postinst_env "${work}"
    write_postinst_stubs "${work}" 0 0 0 0
    : > "${work}/etc/apparmor/install.db"

    out="$(run_pkg_postinst "${work}" "/mnt/gentoo" "0.4917.0" "1" 0)"
    if [[ -e "${work}/calls.log" ]]; then
        fail "non-empty ROOT should not call systemctl or aa-install"
    fi
    assert_not_contains "${out}" "EWARN:" \
        "non-empty ROOT emits no warnings"

    work="${TMP_DIR}/postinst-no-systemd"
    stage_postinst_env "${work}"
    write_postinst_stubs "${work}" 0 0 0 0
    : > "${work}/etc/apparmor/install.db"

    out="$(run_pkg_postinst "${work}" "" "" "1" 1)"
    if [[ -e "${work}/calls.log" ]]; then
        fail "non-booted systemd should not call systemctl daemon-reload"
    fi
    assert_contains "${out}" "ELOG:apparmor.d profiles have been installed." \
        "non-booted systemd still prints setup instructions"
}

test_postinst_daemon_reload_failure_warns_only() {
    local work="${TMP_DIR}/postinst-daemon-reload-fail"
    local out calls

    stage_postinst_env "${work}"
    write_postinst_stubs "${work}" 0 0 0 1
    : > "${work}/etc/apparmor/install.db"

    out="$(run_pkg_postinst "${work}" "" "" "1" 0)"
    calls="$(cat "${work}/calls.log")"

    assert_contains "${calls}" "systemctl daemon-reload" \
        "attempts systemctl daemon-reload"
    assert_contains "${out}" "EWARN:systemctl daemon-reload failed" \
        "failed systemctl daemon-reload logs warning"
    assert_contains "${out}" "ELOG:apparmor.d profiles have been installed." \
        "failed systemctl daemon-reload does not abort pkg_postinst"
}

stage_install_tree() {
    local work="${1}"

    mkdir --parents \
        "${work}/.build/apparmor.d/abstractions" \
        "${work}/.build/apparmor.d/tunables" \
        "${work}/.build/apparmor.d/groups" \
        "${work}/.build/apparmor.d/mappings" \
        "${work}/.build/apparmor.d/namespaces" \
        "${work}/.build/apparmor.d/profiles-a" \
        "${work}/.build/share/apparmor" \
        "${work}/.build/systemd/system" \
        "${work}/.build/systemd/user"

    : > "${work}/.build/apparmor.d/abstractions/base"
    : > "${work}/.build/apparmor.d/tunables/global"
    : > "${work}/.build/apparmor.d/groups/dummy"
    : > "${work}/.build/apparmor.d/mappings/dummy"
    : > "${work}/.build/apparmor.d/namespaces/dummy"
    : > "${work}/.build/apparmor.d/profiles-a/dummy"
    : > "${work}/.build/share/apparmor/modes"
    : > "${work}/.build/systemd/system/sshd.service"
    : > "${work}/.build/systemd/user/gpg-agent.service"
}

run_src_install() {
    local work="${1}"
    local eprefix_val="${2}"

    (
        set +e
        cd "${work}" || exit 1
        export PV="${EBUILD_PV}" P="${EBUILD_P}"
        export WORKDIR="${work}" FILESDIR="${work}/files"
        export EGO_SUM_SRC_URI=""
        export EPREFIX="${eprefix_val}"
        inherit() { :; }
        go-module_set_globals() { :; }
        systemd_get_systemunitdir() {
            printf '%s/usr/lib/systemd/system\n' "${EPREFIX}"
        }
        systemd_get_userunitdir() {
            printf '%s/usr/lib/systemd/user\n' "${EPREFIX}"
        }
        insinto() { printf 'insinto %s\n' "${*}" >> "${work}/calls.log"; }
        doins() { printf 'doins %s\n' "${*}" >> "${work}/calls.log"; }
        newins() { printf 'newins %s\n' "${*}" >> "${work}/calls.log"; }
        keepdir() { printf 'keepdir %s\n' "${*}" >> "${work}/calls.log"; }
        use() { return 1; }
        die() { printf 'DIE:%s\n' "${1}" >&2; exit 42; }
        # shellcheck disable=SC1090
        source "${EBUILD}"
        src_install
    )
}

test_src_install_eprefix_systemd_dropins() {
    local work="${TMP_DIR}/install-eprefix"
    local calls rc=0

    stage_install_tree "${work}"
    run_src_install "${work}" "/opt/gentoo" || rc="${?}"
    calls="$(cat "${work}/calls.log")"

    assert_eq "0" "${rc}" "src_install exits 0 with non-empty EPREFIX"
    assert_contains "${calls}" \
        "insinto /usr/lib/systemd/system/sshd.service.d" \
        "src_install strips EPREFIX before system drop-in insinto"
    assert_contains "${calls}" \
        "newins .build/systemd/system/sshd.service apparmor.conf" \
        "src_install installs system drop-in as apparmor.conf"
    assert_contains "${calls}" \
        "insinto /usr/lib/systemd/user/gpg-agent.service.d" \
        "src_install strips EPREFIX before user drop-in insinto"
    assert_contains "${calls}" \
        "newins .build/systemd/user/gpg-agent.service apparmor.conf" \
        "src_install installs user drop-in as apparmor.conf"
    assert_not_contains "${calls}" "insinto /opt/gentoo/" \
        "src_install never passes EPREFIX to insinto"
}

test_src_install_empty_eprefix_systemd_dropins() {
    local work="${TMP_DIR}/install-no-eprefix"
    local calls rc=0

    stage_install_tree "${work}"
    run_src_install "${work}" "" || rc="${?}"
    calls="$(cat "${work}/calls.log")"

    assert_eq "0" "${rc}" "src_install exits 0 with empty EPREFIX"
    assert_contains "${calls}" \
        "insinto /usr/lib/systemd/system/sshd.service.d" \
        "src_install preserves system drop-in path when EPREFIX is empty"
    assert_contains "${calls}" \
        "insinto /usr/lib/systemd/user/gpg-agent.service.d" \
        "src_install preserves user drop-in path when EPREFIX is empty"
}

test_src_prepare_passes
test_src_prepare_fails_on_unmatched_ssh_profiles
test_src_install_eprefix_systemd_dropins
test_src_install_empty_eprefix_systemd_dropins
test_postinst_fresh_install
test_postinst_upgrade_success_active
test_postinst_upgrade_success_inactive
test_postinst_upgrade_aa_install_failure_skips_reload
test_postinst_upgrade_reload_failure_warns
test_postinst_root_and_non_systemd_guards
test_postinst_daemon_reload_failure_warns_only
echo "All apparmor-d ebuild tests passed."
