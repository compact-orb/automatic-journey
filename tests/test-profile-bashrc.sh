#!/usr/bin/env bash
# Offline unit tests for profiles/features/optimize/profile.bashrc.

set -euo pipefail

TESTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${TESTS_DIR}/.." && pwd)"
PROFILE_BASHRC="${REPO_ROOT}/profiles/features/optimize/profile.bashrc"
PROFILE_PKG_ENV_LIB="${REPO_ROOT}/profiles/features/optimize/lib-package-env.sh"

# shellcheck source=tests/lib/assert.sh
source "${TESTS_DIR}/lib/assert.sh"

TMP_DIR="$(mktemp --directory)"
trap 'rm --force --recursive "${TMP_DIR}"' EXIT

stage_profile_dir() {
    local dest="${1}"

    mkdir --parents "${dest}"
    cp "${PROFILE_BASHRC}" "${dest}/profile.bashrc"
    cp "${PROFILE_PKG_ENV_LIB}" "${dest}/lib-package-env.sh"
}

test_opt_is_gcc() {
    local work="${TMP_DIR}/is-gcc"
    stage_profile_dir "${work}"

    if ! (
        CATEGORY="app-misc" PN="demo" P="demo-1.0" PF="demo-1.0" SLOT="0"
        tc-is-gcc() { return 0; }
        # shellcheck disable=SC1091
        source "${work}/profile.bashrc"
        _opt_is_gcc
    ); then
        fail "_opt_is_gcc should return 0 when tc-is-gcc succeeds"
    fi

    if ! (
        CATEGORY="app-misc" PN="demo" P="demo-1.0" PF="demo-1.0" SLOT="0"
        CC="/usr/bin/x86_64-pc-linux-gnu-gcc-14 -m64" CXX="clang++"
        # shellcheck disable=SC1091
        source "${work}/profile.bashrc"
        _opt_is_gcc
    ); then
        fail "_opt_is_gcc should detect versioned gcc in CC"
    fi

    if ! (
        CATEGORY="app-misc" PN="demo" P="demo-1.0" PF="demo-1.0" SLOT="0"
        CC="clang" CXX="x86_64-pc-linux-gnu-g++-14"
        # shellcheck disable=SC1091
        source "${work}/profile.bashrc"
        _opt_is_gcc
    ); then
        fail "_opt_is_gcc should detect versioned g++ in CXX"
    fi

    if (
        CATEGORY="app-misc" PN="demo" P="demo-1.0" PF="demo-1.0" SLOT="0"
        CC="clang" CXX="clang++"
        # shellcheck disable=SC1091
        source "${work}/profile.bashrc"
        _opt_is_gcc
    ); then
        fail "_opt_is_gcc should return non-zero for clang/clang++"
    fi
}

test_sanitize_flags_gcc() {
    local work="${TMP_DIR}/sanitize-gcc"
    local result

    stage_profile_dir "${work}"
    result="$(
        CATEGORY="app-misc" PN="demo" P="demo-1.0" PF="demo-1.0" SLOT="0"
        CC="gcc" CXX="g++"
        CFLAGS="-O2 -Xclang=-mllvm -Xclang=-polly-vectorizer=stripmine"
        CFLAGS+=" -mllvm -polly -flto=thin -pipe"
        CXXFLAGS="-O2 -polly-parallel -flto=thin"
        LDFLAGS="-Wl,-O1 -Wl,--lto-O3 -Wl,--undefined-version"
        LDFLAGS+=" -fuse-ld=lld -flto=thin"
        CGO_LDFLAGS="-Wl,--lto-O3 -fuse-ld=lld"
        # shellcheck disable=SC1091
        source "${work}/profile.bashrc"
        printf 'CFLAGS=%s\nCXXFLAGS=%s\nLDFLAGS=%s\nCGO_LDFLAGS=%s\n' \
            "${CFLAGS}" "${CXXFLAGS}" "${LDFLAGS}" "${CGO_LDFLAGS}"
    )"

    assert_contains "${result}" "CFLAGS=-O2 -flto=auto -pipe" \
        "sanitize_flags rewrites GCC CFLAGS"
    assert_contains "${result}" "CXXFLAGS=-O2 -flto=auto" \
        "sanitize_flags rewrites GCC CXXFLAGS"
    assert_contains "${result}" "LDFLAGS=-Wl,-O1 -fuse-ld=bfd -flto=auto" \
        "sanitize_flags rewrites GCC LDFLAGS"
    assert_contains "${result}" "CGO_LDFLAGS=-fuse-ld=bfd" \
        "sanitize_flags rewrites GCC CGO_LDFLAGS"
}

test_sanitize_flags_clang_noop() {
    local work="${TMP_DIR}/sanitize-clang"
    local result

    stage_profile_dir "${work}"
    result="$(
        CATEGORY="app-misc" PN="demo" P="demo-1.0" PF="demo-1.0" SLOT="0"
        CC="clang" CXX="clang++"
        CFLAGS="-O2 -mllvm -polly -flto=thin"
        LDFLAGS="-Wl,--lto-O3 -fuse-ld=lld -flto=thin"
        # shellcheck disable=SC1091
        source "${work}/profile.bashrc"
        printf 'CFLAGS=%s\nLDFLAGS=%s\n' "${CFLAGS}" "${LDFLAGS}"
    )"

    assert_contains "${result}" "CFLAGS=-O2 -mllvm -polly -flto=thin" \
        "sanitize_flags preserves Clang CFLAGS"
    assert_contains "${result}" "LDFLAGS=-Wl,--lto-O3 -fuse-ld=lld -flto=thin" \
        "sanitize_flags preserves Clang LDFLAGS"
}

test_source_profile_package_env_file() {
    local work="${TMP_DIR}/penv-file"
    local result

    stage_profile_dir "${work}"
    mkdir --parents "${work}/env"
    printf 'ENV_APPLIED+="cp,"\n' > "${work}/env/a.conf"
    printf 'ENV_APPLIED+="slot,"\n' > "${work}/env/b.conf"
    printf 'ENV_APPLIED+="cpv,"\n' > "${work}/env/c.conf"
    printf 'ENV_APPLIED+="cpf,"\n' > "${work}/env/d.conf"
    printf 'ENV_APPLIED+="nope,"\n' > "${work}/env/nope.conf"

    cat << 'EOF' > "${work}/package.env"
# comment line
app-misc/demo a.conf
app-misc/demo:2 b.conf # inline comment
=app-misc/demo-1.0 c.conf
=app-misc/demo-1.0-r1 d.conf
app-misc/other nope.conf
EOF

    result="$(
        CATEGORY="app-misc" PN="demo" P="demo-1.0" PF="demo-1.0-r1"
        SLOT="2/3" CC="clang" CXX="clang++" ENV_APPLIED=""
        # shellcheck disable=SC1091
        source "${work}/profile.bashrc"
        printf '%s\n' "${ENV_APPLIED}"
    )"
    assert_eq "cp,slot,cpv,cpf," "${result}" \
        "_source_profile_package_env matches cp, slot, cpv, cpf"
}

test_webkit_gtk_r600_gcc_fallback() {
    local result
    local base_cflags="-O3 -Xclang=-mllvm -Xclang=-polly -flto=thin -pipe"
    local base_cxxflags="-O3 -mllvm -polly -flto=thin -pipe"
    local base_ldflags="-Wl,-O1 -Wl,--lto-O3 -Wl,--undefined-version"
    base_ldflags+=" -fuse-ld=lld -flto=thin"

    result="$(
        CATEGORY="net-libs" PN="webkit-gtk" P="webkit-gtk-2.54.3"
        PF="webkit-gtk-2.54.3-r600" SLOT="6"
        CHOST="x86_64-pc-linux-gnu"
        CC="clang" CXX="clang++" LD="ld.lld"
        CFLAGS="${base_cflags}"
        CXXFLAGS="${base_cxxflags}"
        LDFLAGS="${base_ldflags}"
        # shellcheck disable=SC1090,SC1091
        source "${PROFILE_BASHRC}"
        printf 'CC=%s\nCXX=%s\nLD=%s\n' "${CC}" "${CXX}" "${LD}"
        printf 'CFLAGS=%s\nCXXFLAGS=%s\nLDFLAGS=%s\n' \
            "${CFLAGS}" "${CXXFLAGS}" "${LDFLAGS}"
    )"

    assert_contains "${result}" "CC=x86_64-pc-linux-gnu-gcc" \
        "webkit-gtk-2.54.3-r600 selects GCC"
    assert_contains "${result}" "CXX=x86_64-pc-linux-gnu-g++" \
        "webkit-gtk-2.54.3-r600 selects G++"
    assert_contains "${result}" "LD=x86_64-pc-linux-gnu-ld.bfd" \
        "webkit-gtk-2.54.3-r600 selects ld.bfd"
    assert_contains "${result}" "CFLAGS=-O3 -flto=auto -pipe" \
        "webkit-gtk-2.54.3-r600 sanitizes CFLAGS for GCC"
    assert_contains "${result}" "CXXFLAGS=-O3 -flto=auto -pipe" \
        "webkit-gtk-2.54.3-r600 sanitizes CXXFLAGS for GCC"
    assert_contains "${result}" "LDFLAGS=-Wl,-O1 -fuse-ld=bfd -flto=auto" \
        "webkit-gtk-2.54.3-r600 sanitizes LDFLAGS for GCC"

    result="$(
        CATEGORY="net-libs" PN="webkit-gtk" P="webkit-gtk-2.54.3"
        PF="webkit-gtk-2.54.3-r410" SLOT="4.1"
        CHOST="x86_64-pc-linux-gnu"
        CC="clang" CXX="clang++" LD="ld.lld"
        CFLAGS="${base_cflags}"
        CXXFLAGS="${base_cxxflags}"
        LDFLAGS="${base_ldflags}"
        # shellcheck disable=SC1090,SC1091
        source "${PROFILE_BASHRC}"
        printf 'CC=%s\nCXX=%s\nLD=%s\n' "${CC}" "${CXX}" "${LD}"
        printf 'CFLAGS=%s\nCXXFLAGS=%s\nLDFLAGS=%s\n' \
            "${CFLAGS}" "${CXXFLAGS}" "${LDFLAGS}"
    )"

    assert_contains "${result}" "CC=clang" \
        "webkit-gtk-2.54.3-r410 stays on Clang"
    assert_contains "${result}" "CXX=clang++" \
        "webkit-gtk-2.54.3-r410 stays on Clang++"
    assert_contains "${result}" "LD=ld.lld" \
        "webkit-gtk-2.54.3-r410 stays on ld.lld"
    assert_contains "${result}" "CFLAGS=${base_cflags}" \
        "webkit-gtk-2.54.3-r410 preserves Polly and ThinLTO in CFLAGS"
    assert_contains "${result}" "CXXFLAGS=${base_cxxflags}" \
        "webkit-gtk-2.54.3-r410 preserves Polly and ThinLTO in CXXFLAGS"
    assert_contains "${result}" "LDFLAGS=${base_ldflags}" \
        "webkit-gtk-2.54.3-r410 preserves LLD and ThinLTO in LDFLAGS"
}

test_openal_1_25_2_gcc_fallback() {
    local result
    local base_cflags="-O3 -Xclang=-mllvm -Xclang=-polly -flto=thin -pipe"
    local base_cxxflags="-O3 -mllvm -polly -flto=thin -pipe"
    local base_ldflags="-Wl,-O1 -Wl,--lto-O3 -Wl,--undefined-version"
    base_ldflags+=" -fuse-ld=lld -flto=thin"

    result="$(
        CATEGORY="media-libs" PN="openal" P="openal-1.25.2"
        PF="openal-1.25.2" SLOT="0"
        CHOST="x86_64-pc-linux-gnu"
        CC="clang" CXX="clang++" LD="ld.lld"
        CFLAGS="${base_cflags}"
        CXXFLAGS="${base_cxxflags}"
        LDFLAGS="${base_ldflags}"
        # shellcheck disable=SC1090,SC1091
        source "${PROFILE_BASHRC}"
        printf 'CC=%s\nCXX=%s\nLD=%s\n' "${CC}" "${CXX}" "${LD}"
        printf 'CFLAGS=%s\nCXXFLAGS=%s\nLDFLAGS=%s\n' \
            "${CFLAGS}" "${CXXFLAGS}" "${LDFLAGS}"
    )"

    assert_contains "${result}" "CC=x86_64-pc-linux-gnu-gcc" \
        "openal-1.25.2 selects GCC"
    assert_contains "${result}" "CXX=x86_64-pc-linux-gnu-g++" \
        "openal-1.25.2 selects G++"
    assert_contains "${result}" "LD=x86_64-pc-linux-gnu-ld.bfd" \
        "openal-1.25.2 selects ld.bfd"
    assert_contains "${result}" "CFLAGS=-O3 -flto=auto -pipe" \
        "openal-1.25.2 sanitizes CFLAGS for GCC"
    assert_contains "${result}" "CXXFLAGS=-O3 -flto=auto -pipe" \
        "openal-1.25.2 sanitizes CXXFLAGS for GCC"
    assert_contains "${result}" "LDFLAGS=-Wl,-O1 -fuse-ld=bfd -flto=auto" \
        "openal-1.25.2 sanitizes LDFLAGS for GCC"

    result="$(
        CATEGORY="media-libs" PN="openal" P="openal-1.25.3"
        PF="openal-1.25.3" SLOT="0"
        CHOST="x86_64-pc-linux-gnu"
        CC="clang" CXX="clang++" LD="ld.lld"
        CFLAGS="${base_cflags}"
        CXXFLAGS="${base_cxxflags}"
        LDFLAGS="${base_ldflags}"
        # shellcheck disable=SC1090,SC1091
        source "${PROFILE_BASHRC}"
        printf 'CC=%s\nCXX=%s\nLD=%s\n' "${CC}" "${CXX}" "${LD}"
        printf 'CFLAGS=%s\nCXXFLAGS=%s\nLDFLAGS=%s\n' \
            "${CFLAGS}" "${CXXFLAGS}" "${LDFLAGS}"
    )"

    assert_contains "${result}" "CC=clang" \
        "openal-1.25.3 stays on Clang"
    assert_contains "${result}" "CXX=clang++" \
        "openal-1.25.3 stays on Clang++"
    assert_contains "${result}" "LD=ld.lld" \
        "openal-1.25.3 stays on ld.lld"
    assert_contains "${result}" "CFLAGS=${base_cflags}" \
        "openal-1.25.3 preserves Polly and ThinLTO in CFLAGS"
    assert_contains "${result}" "CXXFLAGS=${base_cxxflags}" \
        "openal-1.25.3 preserves Polly and ThinLTO in CXXFLAGS"
    assert_contains "${result}" "LDFLAGS=${base_ldflags}" \
        "openal-1.25.3 preserves LLD and ThinLTO in LDFLAGS"
}

test_source_profile_package_env_dir() {
    local work="${TMP_DIR}/penv-dir"
    local result

    stage_profile_dir "${work}"
    mkdir --parents "${work}/env" "${work}/package.env"
    printf 'ENV_APPLIED+="one,"\n' > "${work}/env/one.conf"
    printf 'ENV_APPLIED+="two,"\n' > "${work}/env/two.conf"
    printf 'app-misc/demo one.conf two.conf\n' > "${work}/package.env/01-demo"

    result="$(
        CATEGORY="app-misc" PN="demo" P="demo-1.0" PF="demo-1.0"
        SLOT="0" CC="clang" CXX="clang++" ENV_APPLIED=""
        # shellcheck disable=SC1091
        source "${work}/profile.bashrc"
        printf '%s\n' "${ENV_APPLIED}"
    )"
    assert_eq "one,two," "${result}" \
        "_source_profile_package_env loads multi-env from directory"
}

test_apply_profile_patches_and_namespace() {
    local work="${TMP_DIR}/patches"
    local applied_log="${work}/applied.log"

    stage_profile_dir "${work}"
    mkdir --parents \
        "${work}/patches/app-misc/demo" \
        "${work}/patches/app-misc/demo-1.0" \
        "${work}/patches/app-misc/demo-1.0-r1" \
        "${work}/patches/ps4/app-misc/demo"
    : > "${work}/patches/app-misc/demo/01-pn.patch"
    : > "${work}/patches/app-misc/demo-1.0/02-p.diff"
    : > "${work}/patches/app-misc/demo-1.0-r1/03-pf.patch"
    : > "${work}/patches/ps4/app-misc/demo/04-ns.patch"

    (
        set +e
        export CATEGORY="app-misc" PN="demo" P="demo-1.0" PF="demo-1.0-r1"
        export SLOT="0" CC="clang" CXX="clang++" PROFILE_PATCH_NAMESPACE="ps4"
        einfo() { :; }
        die() { printf 'DIE:%s\n' "${1}" >&2; exit 1; }
        eapply() { printf '%s\n' "$(basename "${1}")" >> "${applied_log}"; }
        # shellcheck disable=SC1091
        source "${work}/profile.bashrc"
        _apply_profile_patches
    )

    local expected
    expected="$(printf '01-pn.patch\n02-p.diff\n03-pf.patch\n04-ns.patch')"
    assert_eq "${expected}" "$(cat "${applied_log}")" \
        "_apply_profile_patches applies PN, P, PF, and namespace patches"

    local err_out
    local rc=0
    err_out="$(
        set +e
        export CATEGORY="app-misc" PN="demo" P="demo-1.0" PF="demo-1.0-r1"
        export SLOT="0" CC="clang" CXX="clang++"
        einfo() { :; }
        die() { printf 'DIE:%s\n' "${1}" >&2; exit 1; }
        eapply() { return 1; }
        # shellcheck disable=SC1091
        source "${work}/profile.bashrc"
        _apply_profile_patches 2>&1
    )" || rc="${?}"
    assert_eq "1" "${rc}" "_apply_profile_patches fails when eapply fails"
    assert_contains "${err_out}" "DIE:Failed to apply profile patch" \
        "_apply_profile_patches calls die on eapply failure"
}

test_post_src_prepare_kernel_config_merge() {
    local work="${TMP_DIR}/kconfig"
    local src_dir="${work}/src"
    local merge_log="${work}/merge.log"

    stage_profile_dir "${work}"
    mkdir --parents "${work}/kernel-config.d" "${src_dir}/scripts/kconfig"
    printf 'CONFIG_FOO=y\n' > "${work}/kernel-config.d/01-foo.config"
    printf 'CONFIG_BAR=y\n' > "${work}/kernel-config.d/02-bar.config"
    printf '# base config\n' > "${src_dir}/.config"

    cat << EOF > "${src_dir}/scripts/kconfig/merge_config.sh"
#!/usr/bin/env bash
printf '%s\n' "\${*}" > "${merge_log}"
EOF
    chmod +x "${src_dir}/scripts/kconfig/merge_config.sh"

    (
        set +e
        cd "${src_dir}"
        CATEGORY="sys-kernel" PN="gentoo-kernel"
        P="gentoo-kernel-6.12" PF="gentoo-kernel-6.12"
        SLOT="6.12" CC="clang" CXX="clang++"
        einfo() { :; }
        die() { exit 1; }
        eapply() { :; }
        # shellcheck disable=SC1091
        source "${work}/profile.bashrc"
        post_src_prepare
    )

    local logged
    logged="$(cat "${merge_log}")"
    assert_contains "${logged}" "-m -r .config" \
        "post_src_prepare invokes merge_config.sh with -m -r .config"
    assert_contains "${logged}" "01-foo.config" \
        "post_src_prepare passes 01-foo.config snippet"
    assert_contains "${logged}" "02-bar.config" \
        "post_src_prepare passes 02-bar.config snippet"

    rm --force "${merge_log}"
    (
        set +e
        cd "${src_dir}"
        export CATEGORY="app-misc" PN="demo" P="demo-1.0" PF="demo-1.0"
        export SLOT="0" CC="clang" CXX="clang++"
        einfo() { :; }
        die() { exit 1; }
        eapply() { :; }
        # shellcheck disable=SC1091
        source "${work}/profile.bashrc"
        post_src_prepare
    )
    if [[ -e "${merge_log}" ]]; then
        fail "post_src_prepare should not merge kernel configs for non-kernel"
    fi
}

test_source_profile_package_env_missing_target_fails() {
    local work="${TMP_DIR}/penv-missing"
    local err_out
    local rc=0

    stage_profile_dir "${work}"
    mkdir --parents "${work}/env"
    printf 'app-misc/demo missing.conf\n' > "${work}/package.env"

    err_out="$(
        set +e
        CATEGORY="app-misc" PN="demo" P="demo-1.0" PF="demo-1.0"
        SLOT="0" CC="clang" CXX="clang++"
        # shellcheck disable=SC1091
        source "${work}/profile.bashrc" 2>&1
    )" || rc="${?}"
    assert_eq "1" "${rc}" \
        "_source_profile_package_env fails when env target is missing"
    assert_contains "${err_out}" "Missing profile env file:" \
        "_source_profile_package_env logs missing env file to stderr"

    rc=0
    err_out="$(
        set +e
        CATEGORY="app-misc" PN="demo" P="demo-1.0" PF="demo-1.0"
        SLOT="0" CC="clang" CXX="clang++"
        die() { printf 'DIE:%s\n' "${1}" >&2; exit 42; }
        # shellcheck disable=SC1091
        source "${work}/profile.bashrc" 2>&1
    )" || rc="${?}"
    assert_eq "42" "${rc}" \
        "_source_profile_package_env invokes die when env target is missing"
    assert_contains "${err_out}" "DIE:Missing profile env file:" \
        "_source_profile_package_env passes missing env message to die"
}

test_source_profile_package_env_broken_source_fails() {
    local work="${TMP_DIR}/penv-broken"
    local err_out
    local rc=0

    stage_profile_dir "${work}"
    mkdir --parents "${work}/env"
    printf 'return 1\n' > "${work}/env/broken.conf"
    printf 'if then\n' > "${work}/env/syntax.conf"
    printf 'app-misc/demo broken.conf\n' > "${work}/package.env"

    err_out="$(
        set +e
        CATEGORY="app-misc" PN="demo" P="demo-1.0" PF="demo-1.0"
        SLOT="0" CC="clang" CXX="clang++"
        # shellcheck disable=SC1091
        source "${work}/profile.bashrc" 2>&1
    )" || rc="${?}"
    assert_eq "1" "${rc}" \
        "_source_profile_package_env fails when env source returns non-zero"
    assert_contains "${err_out}" "Failed to source profile env file:" \
        "_source_profile_package_env logs failed source to stderr"

    rc=0
    err_out="$(
        set +e
        CATEGORY="app-misc" PN="demo" P="demo-1.0" PF="demo-1.0"
        SLOT="0" CC="clang" CXX="clang++"
        die() { printf 'DIE:%s\n' "${1}" >&2; exit 42; }
        # shellcheck disable=SC1091
        source "${work}/profile.bashrc" 2>&1
    )" || rc="${?}"
    assert_eq "42" "${rc}" \
        "_source_profile_package_env invokes die on failed env source"
    assert_contains "${err_out}" "DIE:Failed to source profile env file:" \
        "_source_profile_package_env passes failed source message to die"

    printf 'app-misc/demo syntax.conf\n' > "${work}/package.env"
    rc=0
    err_out="$(
        set +e
        CATEGORY="app-misc" PN="demo" P="demo-1.0" PF="demo-1.0"
        SLOT="0" CC="clang" CXX="clang++"
        # shellcheck disable=SC1091
        source "${work}/profile.bashrc" 2>&1
    )" || rc="${?}"
    assert_eq "1" "${rc}" \
        "_source_profile_package_env fails on env file syntax error"
    assert_contains "${err_out}" "Failed to source profile env file:" \
        "_source_profile_package_env logs syntax error failure"
}

test_gnu_objcopy_exports_objcopy_to_children() {
    local work="${TMP_DIR}/gnu-objcopy"
    local child_objcopy

    stage_profile_dir "${work}"
    mkdir --parents "${work}/env"
    cp "${REPO_ROOT}/profiles/features/optimize/env/gnu-objcopy.conf" \
        "${work}/env/gnu-objcopy.conf"
    printf 'sys-apps/fwupd-efi gnu-objcopy.conf\n' > "${work}/package.env"

    child_objcopy="$(
        unset OBJCOPY
        CATEGORY="sys-apps" PN="fwupd-efi" P="fwupd-efi-1.0"
        PF="fwupd-efi-1.0" SLOT="0"
        export CHOST="x86_64-pc-linux-gnu"
        CC="clang" CXX="clang++"
        # shellcheck disable=SC1091
        source "${work}/profile.bashrc"
        bash -c 'printf "%s\n" "${OBJCOPY-}"'
    )"
    assert_eq "x86_64-pc-linux-gnu-objcopy" "${child_objcopy}" \
        "gnu-objcopy.conf exports OBJCOPY to child processes"
}

test_opt_translate_flag_glob_safe() {
    local work="${TMP_DIR}/glob-safe"
    local result

    stage_profile_dir "${work}"
    mkdir --parents "${work}/cwd"
    : > "${work}/cwd/alpha.txt"
    : > "${work}/cwd/beta.txt"

    result="$(
        cd "${work}/cwd"
        CATEGORY="app-misc" PN="demo" P="demo-1.0" PF="demo-1.0" SLOT="0"
        CC="clang" CXX="clang++"
        # shellcheck disable=SC1091
        source "${work}/profile.bashrc"
        FLAGS="-O2 *.txt -DGLOB=* -flto=thin -Wl,--version-script=*.txt"
        _opt_translate_flag FLAGS "-flto=thin" "-flto=full"
        _opt_strip_flag FLAGS "-O2"
        unset EMPTY_VAR
        _opt_translate_flag EMPTY_VAR "-flto=thin" "-flto=full"
        printf 'FLAGS=%s\nEMPTY_VAR=%s\n' "${FLAGS}" "${EMPTY_VAR}"
    )"

    assert_contains "${result}" \
        "FLAGS=*.txt -DGLOB=* -flto=full -Wl,--version-script=*.txt" \
        "_opt_translate_flag preserves wildcards without glob expansion"
    assert_not_contains "${result}" "alpha.txt" \
        "_opt_translate_flag does not expand *.txt to alpha.txt"
    assert_contains "${result}" "EMPTY_VAR=" \
        "_opt_translate_flag handles unset variables cleanly"
}

test_opt_strip_polly_flags() {
    local work="${TMP_DIR}/strip-polly"
    local result

    stage_profile_dir "${work}"
    mkdir --parents "${work}/cwd"
    : > "${work}/cwd/match.txt"

    result="$(
        cd "${work}/cwd"
        CATEGORY="app-misc" PN="demo" P="demo-1.0" PF="demo-1.0" SLOT="0"
        CC="clang" CXX="clang++"
        # shellcheck disable=SC1091
        source "${work}/profile.bashrc"
        FLAGS="-O3 -mllvm -inline-threshold=500"
        FLAGS+=" -Xclang=-mllvm -Xclang=-polly"
        FLAGS+=" -Xclang=-mllvm -Xclang=-polly-vectorizer=stripmine"
        FLAGS+=" -Xclang=-mllvm -Xclang=-unroll-threshold=300"
        FLAGS+=" -mllvm -polly -polly-parallel -Xclang=-polly-ast"
        FLAGS+=" *.txt -mllvm"
        _opt_strip_polly_flags FLAGS
        printf '%s\n' "${FLAGS}"
    )"

    local expected="-O3 -mllvm -inline-threshold=500"
    expected+=" -Xclang=-mllvm -Xclang=-unroll-threshold=300 *.txt -mllvm"
    assert_eq "${expected}" "${result}" \
        "_opt_strip_polly_flags removes Polly flags and keeps other -mllvm"
}

test_sanitize_flags_gcc_cgo_and_mllvm() {
    local work="${TMP_DIR}/sanitize-gcc-cgo"
    local result

    stage_profile_dir "${work}"
    result="$(
        CATEGORY="app-misc" PN="demo" P="demo-1.0" PF="demo-1.0" SLOT="0"
        CC="gcc" CXX="g++"
        CFLAGS="-O3 -mllvm -inline-threshold=500 -mllvm -polly -flto=thin"
        CXXFLAGS="-O3 -Xclang=-mllvm -Xclang=-polly -flto=thin"
        FFLAGS="-O3 -polly-parallel -flto=thin"
        FCFLAGS="-O3 -Xclang=-polly-ast -flto=thin"
        CGO_CFLAGS="-O3 -Xclang=-mllvm -Xclang=-polly -flto=thin"
        CGO_CXXFLAGS="-O3 -mllvm -inline-threshold=200 -mllvm -polly"
        unset CGO_FFLAGS
        LDFLAGS="-Wl,--lto-O3 -Wl,--undefined-version -fuse-ld=lld -flto=thin"
        CGO_LDFLAGS="-Wl,--lto-O3 -fuse-ld=lld -flto=thin"
        # shellcheck disable=SC1091
        source "${work}/profile.bashrc"
        printf 'CFLAGS=%s\nCXXFLAGS=%s\nFFLAGS=%s\nFCFLAGS=%s\n' \
            "${CFLAGS}" "${CXXFLAGS}" "${FFLAGS}" "${FCFLAGS}"
        printf 'CGO_CFLAGS=%s\nCGO_CXXFLAGS=%s\nCGO_FFLAGS=%s\n' \
            "${CGO_CFLAGS}" "${CGO_CXXFLAGS}" "${CGO_FFLAGS-unset}"
        printf 'LDFLAGS=%s\nCGO_LDFLAGS=%s\n' "${LDFLAGS}" "${CGO_LDFLAGS}"
    )"

    assert_contains "${result}" \
        "CFLAGS=-O3 -mllvm -inline-threshold=500 -flto=auto" \
        "sanitize_flags keeps non-Polly -mllvm in GCC CFLAGS"
    assert_contains "${result}" "CXXFLAGS=-O3 -flto=auto" \
        "sanitize_flags strips Polly in GCC CXXFLAGS"
    assert_contains "${result}" "FFLAGS=-O3 -flto=auto" \
        "sanitize_flags strips Polly in GCC FFLAGS"
    assert_contains "${result}" "FCFLAGS=-O3 -flto=auto" \
        "sanitize_flags strips Polly in GCC FCFLAGS"
    assert_contains "${result}" "CGO_CFLAGS=-O3 -flto=auto" \
        "sanitize_flags rewrites GCC CGO_CFLAGS"
    assert_contains "${result}" \
        "CGO_CXXFLAGS=-O3 -mllvm -inline-threshold=200" \
        "sanitize_flags preserves non-Polly -mllvm in GCC CGO_CXXFLAGS"
    assert_contains "${result}" "CGO_FFLAGS=unset" \
        "sanitize_flags leaves unset CGO_FFLAGS unset"
    assert_contains "${result}" "CGO_LDFLAGS=-fuse-ld=bfd -flto=auto" \
        "sanitize_flags rewrites GCC CGO_LDFLAGS"
}

test_sanitize_flags_clang_cgo_noop() {
    local work="${TMP_DIR}/sanitize-clang-cgo"
    local result

    stage_profile_dir "${work}"
    result="$(
        CATEGORY="app-misc" PN="demo" P="demo-1.0" PF="demo-1.0" SLOT="0"
        CC="clang" CXX="clang++"
        CGO_CFLAGS="-O3 -Xclang=-mllvm -Xclang=-polly -flto=thin"
        CGO_LDFLAGS="-Wl,--lto-O3 -fuse-ld=lld -flto=thin"
        # shellcheck disable=SC1091
        source "${work}/profile.bashrc"
        printf 'CGO_CFLAGS=%s\nCGO_LDFLAGS=%s\n' \
            "${CGO_CFLAGS}" "${CGO_LDFLAGS}"
    )"

    assert_contains "${result}" \
        "CGO_CFLAGS=-O3 -Xclang=-mllvm -Xclang=-polly -flto=thin" \
        "sanitize_flags preserves Clang CGO_CFLAGS"
    assert_contains "${result}" \
        "CGO_LDFLAGS=-Wl,--lto-O3 -fuse-ld=lld -flto=thin" \
        "sanitize_flags preserves Clang CGO_LDFLAGS"
}

test_env_snippets_cgo_and_polly() {
    local work="${TMP_DIR}/env-snippets"
    local env_src="${REPO_ROOT}/profiles/features/optimize/env"
    local result

    stage_profile_dir "${work}"
    mkdir --parents "${work}/env"
    cp "${env_src}/no-polly.conf" "${env_src}/full-lto.conf" \
        "${env_src}/unwind-tables.conf" "${work}/env/"
    cat << 'EOF' > "${work}/package.env"
app-misc/demo no-polly.conf full-lto.conf unwind-tables.conf
EOF

    result="$(
        CATEGORY="app-misc" PN="demo" P="demo-1.0" PF="demo-1.0" SLOT="0"
        CC="clang" CXX="clang++"
        CFLAGS="-O3 -mllvm -inline-threshold=500"
        CFLAGS+=" -Xclang=-mllvm -Xclang=-polly"
        CFLAGS+=" -flto=thin -fno-asynchronous-unwind-tables"
        CXXFLAGS="${CFLAGS}"
        FFLAGS="-O3 -mllvm -polly -flto=thin -fno-asynchronous-unwind-tables"
        FCFLAGS="${FFLAGS}"
        LDFLAGS="-Wl,--gc-sections -flto=thin"
        CGO_CFLAGS="${CFLAGS}"
        CGO_CXXFLAGS="${CXXFLAGS}"
        unset CGO_FFLAGS
        CGO_LDFLAGS="${LDFLAGS}"
        # shellcheck disable=SC1091
        source "${work}/profile.bashrc"
        printf 'CFLAGS=%s\nCXXFLAGS=%s\nFFLAGS=%s\nFCFLAGS=%s\n' \
            "${CFLAGS}" "${CXXFLAGS}" "${FFLAGS}" "${FCFLAGS}"
        printf 'LDFLAGS=%s\nCGO_CFLAGS=%s\nCGO_CXXFLAGS=%s\n' \
            "${LDFLAGS}" "${CGO_CFLAGS}" "${CGO_CXXFLAGS}"
        printf 'CGO_FFLAGS=%s\nCGO_LDFLAGS=%s\n' \
            "${CGO_FFLAGS-unset}" "${CGO_LDFLAGS}"
    )"

    local expected_c="-O3 -mllvm -inline-threshold=500 -flto=full"
    assert_contains "${result}" "CFLAGS=${expected_c}" \
        "env snippets update CFLAGS and preserve non-Polly -mllvm"
    assert_contains "${result}" "CXXFLAGS=${expected_c}" \
        "env snippets update CXXFLAGS and preserve non-Polly -mllvm"
    assert_contains "${result}" "FFLAGS=-O3 -flto=full" \
        "env snippets update FFLAGS"
    assert_contains "${result}" "FCFLAGS=-O3 -flto=full" \
        "env snippets update FCFLAGS"
    assert_contains "${result}" "LDFLAGS=-Wl,--gc-sections -flto=full" \
        "full-lto.conf updates LDFLAGS"
    assert_contains "${result}" "CGO_CFLAGS=${expected_c}" \
        "env snippets update CGO_CFLAGS"
    assert_contains "${result}" "CGO_CXXFLAGS=${expected_c}" \
        "env snippets update CGO_CXXFLAGS"
    assert_contains "${result}" "CGO_FFLAGS=unset" \
        "env snippets skip unset CGO_FFLAGS"
    assert_contains "${result}" "CGO_LDFLAGS=-Wl,--gc-sections -flto=full" \
        "full-lto.conf updates CGO_LDFLAGS"
}

test_source_profile_package_env_empty_dir_and_nullglob() {
    local work="${TMP_DIR}/penv-empty-dir"
    local result

    stage_profile_dir "${work}"
    mkdir --parents "${work}/env" "${work}/package.env"

    result="$(
        shopt -u nullglob
        CATEGORY="app-misc" PN="demo" P="demo-1.0" PF="demo-1.0"
        SLOT="0" CC="clang" CXX="clang++"
        # shellcheck disable=SC1091
        source "${work}/profile.bashrc"
        shopt -q nullglob && echo "on" || echo "off"
    )"
    assert_eq "off" "${result}" \
        "empty package.env dir succeeds and restores nullglob off"

    result="$(
        shopt -s nullglob
        CATEGORY="app-misc" PN="demo" P="demo-1.0" PF="demo-1.0"
        SLOT="0" CC="clang" CXX="clang++"
        # shellcheck disable=SC1091
        source "${work}/profile.bashrc"
        shopt -q nullglob && echo "on" || echo "off"
    )"
    assert_eq "on" "${result}" \
        "empty package.env dir succeeds and restores nullglob on"
}

test_source_profile_package_env_malformed_lines_fail() {
    local work="${TMP_DIR}/penv-malformed"
    local err_out
    local rc=0

    stage_profile_dir "${work}"
    mkdir --parents "${work}/env"
    printf 'ENV_APPLIED+="ok,"\n' > "${work}/env/a.conf"
    printf 'app-misc/demo\n' > "${work}/package.env"

    err_out="$(
        set +e
        CATEGORY="app-misc" PN="demo" P="demo-1.0" PF="demo-1.0"
        SLOT="0" CC="clang" CXX="clang++"
        # shellcheck disable=SC1091
        source "${work}/profile.bashrc" 2>&1
    )" || rc="${?}"
    assert_eq "1" "${rc}" \
        "_source_profile_package_env fails on missing env_names"
    assert_contains "${err_out}" "missing env target for app-misc/demo" \
        "_source_profile_package_env logs missing env target"

    rc=0
    err_out="$(
        set +e
        CATEGORY="app-misc" PN="demo" P="demo-1.0" PF="demo-1.0"
        SLOT="0" CC="clang" CXX="clang++"
        die() { printf 'DIE:%s\n' "${1}" >&2; exit 42; }
        # shellcheck disable=SC1091
        source "${work}/profile.bashrc" 2>&1
    )" || rc="${?}"
    assert_eq "42" "${rc}" \
        "_source_profile_package_env invokes die on missing env_names"
    assert_contains "${err_out}" "DIE:" \
        "_source_profile_package_env passes missing env target to die"

    local bad_atom
    for bad_atom in \
        '>=app-misc/demo-1.0' \
        '<=app-misc/demo-1.0' \
        '~app-misc/demo-1.0' \
        '<app-misc/demo-1.0' \
        '>app-misc/demo-1.0' \
        'demo' \
        '=app-misc/demo' \
        'app-misc/demo-1.0'; do
        printf '%s a.conf\n' "${bad_atom}" > "${work}/package.env"
        rc=0
        err_out="$(
            set +e
            CATEGORY="app-misc" PN="demo" P="demo-1.0" PF="demo-1.0"
            SLOT="0" CC="clang" CXX="clang++"
            # shellcheck disable=SC1091
            source "${work}/profile.bashrc" 2>&1
        )" || rc="${?}"
        assert_eq "1" "${rc}" \
            "_source_profile_package_env rejects unsupported atom ${bad_atom}"
        assert_contains "${err_out}" "unsupported atom '${bad_atom}'" \
            "_source_profile_package_env logs unsupported atom ${bad_atom}"
    done
}

test_source_profile_package_env_pinned_ifs() {
    local work="${TMP_DIR}/penv-ifs"
    local result

    stage_profile_dir "${work}"
    mkdir --parents "${work}/env"
    printf 'ENV_APPLIED+="one,"\n' > "${work}/env/one.conf"
    printf 'ENV_APPLIED+="two,"\n' > "${work}/env/two.conf"
    printf 'app-misc/demo\tone.conf  two.conf\n' > "${work}/package.env"

    result="$(
        IFS=':'
        CATEGORY="app-misc" PN="demo" P="demo-1.0" PF="demo-1.0"
        SLOT="0" CC="clang" CXX="clang++" ENV_APPLIED=""
        # shellcheck disable=SC1091
        source "${work}/profile.bashrc"
        printf '%s\n' "${ENV_APPLIED}"
    )"
    assert_eq "one,two," "${result}" \
        "_source_profile_package_env parses entries under custom IFS"
}

test_opt_is_gcc
test_opt_translate_flag_glob_safe
test_opt_strip_polly_flags
test_sanitize_flags_gcc
test_sanitize_flags_gcc_cgo_and_mllvm
test_sanitize_flags_clang_noop
test_sanitize_flags_clang_cgo_noop
test_env_snippets_cgo_and_polly
test_source_profile_package_env_file
test_webkit_gtk_r600_gcc_fallback
test_openal_1_25_2_gcc_fallback
test_source_profile_package_env_dir
test_source_profile_package_env_empty_dir_and_nullglob
test_source_profile_package_env_malformed_lines_fail
test_source_profile_package_env_pinned_ifs
test_source_profile_package_env_missing_target_fails
test_source_profile_package_env_broken_source_fails
test_gnu_objcopy_exports_objcopy_to_children
test_apply_profile_patches_and_namespace
test_post_src_prepare_kernel_config_merge
echo "All profile.bashrc tests passed."
