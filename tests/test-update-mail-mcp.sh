#!/usr/bin/env bash
# Offline unit tests for .scripts/update-mail-mcp.sh and cargo_crates.py.

set -euo pipefail

TESTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${TESTS_DIR}/.." && pwd)"
SCRIPT_DIR="${REPO_ROOT}/.scripts"
REAL_GIT="$(command -v git)"

# shellcheck source=tests/lib/assert.sh
source "${TESTS_DIR}/lib/assert.sh"
# shellcheck source=tests/lib/git-helpers.sh
source "${TESTS_DIR}/lib/git-helpers.sh"
# shellcheck source=tests/lib/mock-curl.sh
source "${TESTS_DIR}/lib/mock-curl.sh"
# shellcheck source=tests/lib/mock-gh.sh
source "${TESTS_DIR}/lib/mock-gh.sh"
# shellcheck source=tests/lib/mock-git.sh
source "${TESTS_DIR}/lib/mock-git.sh"

TMP_DIR="$(mktemp --directory)"
trap 'rm --force --recursive "${TMP_DIR}"' EXIT

setup_mail_mcp_work() {
    local work="${1}"
    local repo_dir="${work}/repo"
    local pkg_dir="${repo_dir}/net-mail/mail-mcp"
    local fixtures_dir="${work}/fixtures"
    local src_stage="${work}/src-stage/mail-mcp-0.7.5"
    local new_sha reused_sha

    setup_mock_updater_repo "${SCRIPT_DIR}" "${repo_dir}" \
        "update-mail-mcp.sh"
    mkdir --parents "${pkg_dir}" "${fixtures_dir}" "${src_stage}"
    install_mock_curl "${work}/bin"
    install_mock_git "${work}/bin" "${REAL_GIT}"

    printf 'new-crate-payload\n' > "${fixtures_dir}/new-crate-2.0.0.crate"
    new_sha="$(
        sha256sum "${fixtures_dir}/new-crate-2.0.0.crate" | awk '{print $1}'
    )"
    reused_sha="aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
    reused_sha+="aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"

    cat > "${pkg_dir}/mail-mcp-0.6.2.ebuild" << 'EOF'
EAPI=8
RUST_MIN_VER="1.85.0"
CRATES="
	reused-crate@1.0.0
"
inherit cargo
EOF
    printf 'DIST reused-crate-1.0.0.crate 42 BLAKE2B aa SHA512 bb\n' \
        > "${pkg_dir}/Manifest"
    printf '[package]\nname = "mail-mcp"\nrust-version = "1.89"\n' \
        > "${src_stage}/Cargo.toml"
    cat > "${src_stage}/Cargo.lock" << EOF
[[package]]
name = "mail-mcp"
version = "0.7.5"

[[package]]
name = "new-crate"
version = "2.0.0"
source = "registry+https://github.com/rust-lang/crates.io-index"
checksum = "${new_sha}"

[[package]]
name = "reused-crate"
version = "1.0.0"
source = "registry+https://github.com/rust-lang/crates.io-index"
checksum = "${reused_sha}"
EOF
    tar --create --directory="${work}/src-stage" \
        --file="${fixtures_dir}/v0.7.5.tar.gz" --gzip "mail-mcp-0.7.5"
}

test_cargo_crates_unit_tests() {
    PYTHONDONTWRITEBYTECODE=1 \
        python3 -m unittest "${TESTS_DIR}/test_cargo_crates.py"
}

test_mail_mcp_happy_path_and_failures_atomic() {
    local work="${TMP_DIR}/mm-ok"
    local pkg_dir="${work}/repo/net-mail/mail-mcp"
    local src_stage="${work}/src-stage/mail-mcp-0.7.5"
    local curl_log="${work}/curl.log"
    local ebuild_content manifest_content output tags
    local rc=0

    setup_mail_mcp_work "${work}"
    tags='1111111111111111111111111111111111111111\trefs/tags/v0.6.2\n'
    tags+='2222222222222222222222222222222222222222\trefs/tags/v0.7.5\n'

    CURL_FIXTURES_DIR="${work}/fixtures" \
    CURL_LOG="${curl_log}" \
    MOCK_GIT_LS_REMOTE_OUT="${tags}" \
    NET_CURL_RETRIES=0 \
    NET_GIT_RETRIES=0 \
    NET_RETRY_DELAY=0 \
    PATH="${work}/bin:${PATH}" \
        "${work}/repo/.scripts/update-mail-mcp.sh" >/dev/null || rc="${?}"

    assert_eq "0" "${rc}" "update-mail-mcp.sh updates from tags"
    if [[ -e "${pkg_dir}/mail-mcp-0.6.2.ebuild" ]]; then
        fail "update-mail-mcp.sh did not remove old ebuild"
    fi
    ebuild_content="$(cat "${pkg_dir}/mail-mcp-0.7.5.ebuild")"
    assert_contains "${ebuild_content}" 'RUST_MIN_VER="1.89.0"' \
        "update-mail-mcp.sh normalizes rust-version 1.89 -> 1.89.0"
    assert_contains "${ebuild_content}" "new-crate@2.0.0" \
        "update-mail-mcp.sh adds new crate to CRATES"
    assert_contains "${ebuild_content}" "reused-crate@1.0.0" \
        "update-mail-mcp.sh preserves reused crate in CRATES"
    manifest_content="$(cat "${pkg_dir}/Manifest")"
    assert_contains "${manifest_content}" \
        "DIST reused-crate-1.0.0.crate 42 BLAKE2B aa SHA512 bb" \
        "update-mail-mcp.sh reuses existing Manifest hash"
    assert_contains "${manifest_content}" "DIST new-crate-2.0.0.crate " \
        "update-mail-mcp.sh adds fetched new crate to Manifest"
    assert_not_contains "$(cat "${curl_log}")" "reused-crate-1.0.0.crate" \
        "update-mail-mcp.sh skips downloading reused crate"
    python3 "${SCRIPT_DIR}/check-manifests.py" "${work}/repo" >/dev/null

    work="${TMP_DIR}/mm-fail"
    pkg_dir="${work}/repo/net-mail/mail-mcp"
    setup_mail_mcp_work "${work}"
    cp "${pkg_dir}/Manifest" "${work}/Manifest.orig"
    rc=0
    CURL_FAIL_ON="new-crate-2.0.0.crate" \
    CURL_FIXTURES_DIR="${work}/fixtures" \
    NET_CURL_RETRIES=0 \
    NET_RETRY_DELAY=0 \
    PATH="${work}/bin:${PATH}" \
        "${work}/repo/.scripts/update-mail-mcp.sh" "v0.7.5" \
        >/dev/null 2>&1 || rc="${?}"
    if (( rc == 0 )); then
        fail "update-mail-mcp.sh should fail on crate download error"
    fi
    if [[ ! -f "${pkg_dir}/mail-mcp-0.6.2.ebuild" || \
        -e "${pkg_dir}/mail-mcp-0.7.5.ebuild" ]]; then
        fail "update-mail-mcp.sh mutated ebuilds on download failure"
    fi
    if ! cmp --quiet "${work}/Manifest.orig" "${pkg_dir}/Manifest"; then
        fail "update-mail-mcp.sh modified Manifest on download failure"
    fi

    work="${TMP_DIR}/mm-gitdep"
    pkg_dir="${work}/repo/net-mail/mail-mcp"
    src_stage="${work}/src-stage/mail-mcp-0.7.5"
    setup_mail_mcp_work "${work}"
    cp "${pkg_dir}/Manifest" "${work}/Manifest.orig"
    cat >> "${src_stage}/Cargo.lock" << 'EOF'

[[package]]
name = "evil-git"
version = "0.1.0"
source = "git+https://github.com/org/evil-git#111111111111"
EOF
    tar --create --directory="${work}/src-stage" \
        --file="${work}/fixtures/v0.7.5.tar.gz" --gzip "mail-mcp-0.7.5"
    rc=0
    output="$(
        CURL_FIXTURES_DIR="${work}/fixtures" \
        NET_CURL_RETRIES=0 \
        NET_RETRY_DELAY=0 \
        PATH="${work}/bin:${PATH}" \
            "${work}/repo/.scripts/update-mail-mcp.sh" "v0.7.5" 2>&1
    )" || rc="${?}"
    if (( rc == 0 )); then
        fail "update-mail-mcp.sh should reject non-crates.io dep"
    fi
    assert_contains "${output}" "unsupported non-crates.io dep" \
        "update-mail-mcp.sh explains non-crates.io rejection"
    if [[ ! -f "${pkg_dir}/mail-mcp-0.6.2.ebuild" || \
        -e "${pkg_dir}/mail-mcp-0.7.5.ebuild" ]]; then
        fail "update-mail-mcp.sh mutated ebuilds on git dep error"
    fi
    if ! cmp --quiet "${work}/Manifest.orig" "${pkg_dir}/Manifest"; then
        fail "update-mail-mcp.sh modified Manifest on git dep error"
    fi

    work="${TMP_DIR}/mm-sha-mismatch"
    pkg_dir="${work}/repo/net-mail/mail-mcp"
    setup_mail_mcp_work "${work}"
    cp "${pkg_dir}/Manifest" "${work}/Manifest.orig"
    printf 'corrupted-crate-payload\n' \
        > "${work}/fixtures/new-crate-2.0.0.crate"
    rc=0
    output="$(
        CURL_FIXTURES_DIR="${work}/fixtures" \
        NET_CURL_RETRIES=0 \
        NET_RETRY_DELAY=0 \
        PATH="${work}/bin:${PATH}" \
            "${work}/repo/.scripts/update-mail-mcp.sh" "v0.7.5" 2>&1
    )" || rc="${?}"
    if (( rc == 0 )); then
        fail "update-mail-mcp.sh should reject crate SHA-256 mismatch"
    fi
    assert_contains "${output}" "SHA-256 mismatch for new-crate-2.0.0.crate" \
        "update-mail-mcp.sh reports crate SHA-256 mismatch"
    if [[ ! -f "${pkg_dir}/mail-mcp-0.6.2.ebuild" || \
        -e "${pkg_dir}/mail-mcp-0.7.5.ebuild" ]]; then
        fail "update-mail-mcp.sh mutated ebuilds on SHA-256 mismatch"
    fi
    if ! cmp --quiet "${work}/Manifest.orig" "${pkg_dir}/Manifest"; then
        fail "update-mail-mcp.sh modified Manifest on SHA-256 mismatch"
    fi

    work="${TMP_DIR}/mm-no-sha"
    pkg_dir="${work}/repo/net-mail/mail-mcp"
    src_stage="${work}/src-stage/mail-mcp-0.7.5"
    setup_mail_mcp_work "${work}"
    cp "${pkg_dir}/Manifest" "${work}/Manifest.orig"
    cat > "${src_stage}/Cargo.lock" << 'EOF'
[[package]]
name = "mail-mcp"
version = "0.7.5"

[[package]]
name = "new-crate"
version = "2.0.0"
source = "registry+https://github.com/rust-lang/crates.io-index"
EOF
    tar --create --directory="${work}/src-stage" \
        --file="${work}/fixtures/v0.7.5.tar.gz" --gzip "mail-mcp-0.7.5"
    rc=0
    output="$(
        CURL_FIXTURES_DIR="${work}/fixtures" \
        NET_CURL_RETRIES=0 \
        NET_RETRY_DELAY=0 \
        PATH="${work}/bin:${PATH}" \
            "${work}/repo/.scripts/update-mail-mcp.sh" "v0.7.5" 2>&1
    )" || rc="${?}"
    if (( rc == 0 )); then
        fail "update-mail-mcp.sh should reject missing crate checksum"
    fi
    assert_contains "${output}" "invalid or missing SHA-256 checksum" \
        "update-mail-mcp.sh reports missing crate checksum"
    if [[ ! -f "${pkg_dir}/mail-mcp-0.6.2.ebuild" || \
        -e "${pkg_dir}/mail-mcp-0.7.5.ebuild" ]]; then
        fail "update-mail-mcp.sh mutated ebuilds on missing checksum"
    fi
    if ! cmp --quiet "${work}/Manifest.orig" "${pkg_dir}/Manifest"; then
        fail "update-mail-mcp.sh modified Manifest on missing checksum"
    fi

    work="${TMP_DIR}/mm-bad-sha"
    pkg_dir="${work}/repo/net-mail/mail-mcp"
    src_stage="${work}/src-stage/mail-mcp-0.7.5"
    setup_mail_mcp_work "${work}"
    cp "${pkg_dir}/Manifest" "${work}/Manifest.orig"
    cat > "${src_stage}/Cargo.lock" << 'EOF'
[[package]]
name = "mail-mcp"
version = "0.7.5"

[[package]]
name = "new-crate"
version = "2.0.0"
source = "registry+https://github.com/rust-lang/crates.io-index"
checksum = "not-a-valid-sha256"
EOF
    tar --create --directory="${work}/src-stage" \
        --file="${work}/fixtures/v0.7.5.tar.gz" --gzip "mail-mcp-0.7.5"
    rc=0
    output="$(
        CURL_FIXTURES_DIR="${work}/fixtures" \
        NET_CURL_RETRIES=0 \
        NET_RETRY_DELAY=0 \
        PATH="${work}/bin:${PATH}" \
            "${work}/repo/.scripts/update-mail-mcp.sh" "v0.7.5" 2>&1
    )" || rc="${?}"
    if (( rc == 0 )); then
        fail "update-mail-mcp.sh should reject malformed crate checksum"
    fi
    assert_contains "${output}" "invalid or missing SHA-256 checksum" \
        "update-mail-mcp.sh reports malformed crate checksum"
    if [[ ! -f "${pkg_dir}/mail-mcp-0.6.2.ebuild" || \
        -e "${pkg_dir}/mail-mcp-0.7.5.ebuild" ]]; then
        fail "update-mail-mcp.sh mutated ebuilds on malformed checksum"
    fi
    if ! cmp --quiet "${work}/Manifest.orig" "${pkg_dir}/Manifest"; then
        fail "update-mail-mcp.sh modified Manifest on malformed checksum"
    fi
}

test_mail_mcp_cargo_lock_validation_atomic() {
    local work pkg_dir src_stage canary output rc sha
    local ok_sha="bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
    ok_sha+="bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"

    work="${TMP_DIR}/mm-rel-traversal"
    pkg_dir="${work}/repo/net-mail/mail-mcp"
    src_stage="${work}/src-stage/mail-mcp-0.7.5"
    setup_mail_mcp_work "${work}"
    cp "${pkg_dir}/Manifest" "${work}/Manifest.orig"
    canary="${TMP_DIR}/canary-0.0.1.crate"
    printf 'keep-me\n' > "${canary}"
    cat > "${src_stage}/Cargo.lock" << EOF
[[package]]
name = "mail-mcp"
version = "0.7.5"

[[package]]
name = "../../canary"
version = "0.0.1"
source = "registry+https://github.com/rust-lang/crates.io-index"
checksum = "${ok_sha}"
EOF
    tar --create --directory="${work}/src-stage" \
        --file="${work}/fixtures/v0.7.5.tar.gz" --gzip "mail-mcp-0.7.5"
    rc=0
    output="$(
        CURL_FIXTURES_DIR="${work}/fixtures" \
        NET_CURL_RETRIES=0 \
        NET_RETRY_DELAY=0 \
        PATH="${work}/bin:${PATH}" \
            "${work}/repo/.scripts/update-mail-mcp.sh" "v0.7.5" 2>&1
    )" || rc="${?}"
    if (( rc == 0 )); then
        fail "update-mail-mcp.sh should reject relative path traversal"
    fi
    assert_contains "${output}" "invalid Cargo.lock crate name" \
        "update-mail-mcp.sh rejects relative traversal crate name"
    if [[ ! -f "${canary}" ]]; then
        fail "update-mail-mcp.sh deleted canary on relative traversal"
    fi
    if [[ ! -f "${pkg_dir}/mail-mcp-0.6.2.ebuild" || \
        -e "${pkg_dir}/mail-mcp-0.7.5.ebuild" ]]; then
        fail "update-mail-mcp.sh mutated ebuilds on relative traversal"
    fi
    if ! cmp --quiet "${work}/Manifest.orig" "${pkg_dir}/Manifest"; then
        fail "update-mail-mcp.sh modified Manifest on relative traversal"
    fi

    work="${TMP_DIR}/mm-abs-traversal"
    pkg_dir="${work}/repo/net-mail/mail-mcp"
    src_stage="${work}/src-stage/mail-mcp-0.7.5"
    setup_mail_mcp_work "${work}"
    cp "${pkg_dir}/Manifest" "${work}/Manifest.orig"
    mkdir --parents "${work}/outside"
    canary="${work}/outside/canary-0.0.1.crate"
    printf 'keep-me\n' > "${canary}"
    cat > "${src_stage}/Cargo.lock" << EOF
[[package]]
name = "mail-mcp"
version = "0.7.5"

[[package]]
name = "${work}/outside/canary"
version = "0.0.1"
source = "registry+https://github.com/rust-lang/crates.io-index"
checksum = "${ok_sha}"
EOF
    tar --create --directory="${work}/src-stage" \
        --file="${work}/fixtures/v0.7.5.tar.gz" --gzip "mail-mcp-0.7.5"
    rc=0
    output="$(
        CURL_FAIL_ON="canary-0.0.1.crate" \
        CURL_FIXTURES_DIR="${work}/fixtures" \
        NET_CURL_RETRIES=0 \
        NET_RETRY_DELAY=0 \
        PATH="${work}/bin:${PATH}" \
            "${work}/repo/.scripts/update-mail-mcp.sh" "v0.7.5" 2>&1
    )" || rc="${?}"
    if (( rc == 0 )); then
        fail "update-mail-mcp.sh should reject absolute path traversal"
    fi
    assert_contains "${output}" "invalid Cargo.lock crate name" \
        "update-mail-mcp.sh rejects absolute traversal crate name"
    if [[ ! -f "${canary}" ]]; then
        fail "update-mail-mcp.sh deleted canary on absolute traversal"
    fi
    if [[ ! -f "${pkg_dir}/mail-mcp-0.6.2.ebuild" || \
        -e "${pkg_dir}/mail-mcp-0.7.5.ebuild" ]]; then
        fail "update-mail-mcp.sh mutated ebuilds on absolute traversal"
    fi
    if ! cmp --quiet "${work}/Manifest.orig" "${pkg_dir}/Manifest"; then
        fail "update-mail-mcp.sh modified Manifest on absolute traversal"
    fi

    work="${TMP_DIR}/mm-shell-inject"
    pkg_dir="${work}/repo/net-mail/mail-mcp"
    src_stage="${work}/src-stage/mail-mcp-0.7.5"
    setup_mail_mcp_work "${work}"
    cp "${pkg_dir}/Manifest" "${work}/Manifest.orig"
    cat > "${src_stage}/Cargo.lock" << EOF
[[package]]
name = "mail-mcp"
version = "0.7.5"

[[package]]
name = "demo"
version = '1.0.0?\$(inert_marker)'
source = "registry+https://github.com/rust-lang/crates.io-index"
checksum = "${ok_sha}"
EOF
    tar --create --directory="${work}/src-stage" \
        --file="${work}/fixtures/v0.7.5.tar.gz" --gzip "mail-mcp-0.7.5"
    rc=0
    output="$(
        CURL_FIXTURES_DIR="${work}/fixtures" \
        NET_CURL_RETRIES=0 \
        NET_RETRY_DELAY=0 \
        PATH="${work}/bin:${PATH}" \
            "${work}/repo/.scripts/update-mail-mcp.sh" "v0.7.5" 2>&1
    )" || rc="${?}"
    if (( rc == 0 )); then
        fail "update-mail-mcp.sh should reject shell-injection version"
    fi
    assert_contains "${output}" "invalid Cargo.lock crate version" \
        "update-mail-mcp.sh rejects shell-injection crate version"
    if [[ ! -f "${pkg_dir}/mail-mcp-0.6.2.ebuild" || \
        -e "${pkg_dir}/mail-mcp-0.7.5.ebuild" ]]; then
        fail "update-mail-mcp.sh mutated ebuilds on shell-injection version"
    fi
    if ! cmp --quiet "${work}/Manifest.orig" "${pkg_dir}/Manifest"; then
        fail "update-mail-mcp.sh modified Manifest on shell-injection version"
    fi

    work="${TMP_DIR}/mm-nonstring"
    pkg_dir="${work}/repo/net-mail/mail-mcp"
    src_stage="${work}/src-stage/mail-mcp-0.7.5"
    setup_mail_mcp_work "${work}"
    cp "${pkg_dir}/Manifest" "${work}/Manifest.orig"
    cat > "${src_stage}/Cargo.lock" << EOF
[[package]]
name = "mail-mcp"
version = "0.7.5"

[[package]]
name = 123
version = "1.0.0"
source = "registry+https://github.com/rust-lang/crates.io-index"
checksum = "${ok_sha}"
EOF
    tar --create --directory="${work}/src-stage" \
        --file="${work}/fixtures/v0.7.5.tar.gz" --gzip "mail-mcp-0.7.5"
    rc=0
    output="$(
        CURL_FIXTURES_DIR="${work}/fixtures" \
        NET_CURL_RETRIES=0 \
        NET_RETRY_DELAY=0 \
        PATH="${work}/bin:${PATH}" \
            "${work}/repo/.scripts/update-mail-mcp.sh" "v0.7.5" 2>&1
    )" || rc="${?}"
    if (( rc == 0 )); then
        fail "update-mail-mcp.sh should reject non-string crate name"
    fi
    assert_contains "${output}" "invalid Cargo.lock crate name" \
        "update-mail-mcp.sh rejects non-string TOML crate name"
    if [[ ! -f "${pkg_dir}/mail-mcp-0.6.2.ebuild" || \
        -e "${pkg_dir}/mail-mcp-0.7.5.ebuild" ]]; then
        fail "update-mail-mcp.sh mutated ebuilds on non-string crate name"
    fi
    if ! cmp --quiet "${work}/Manifest.orig" "${pkg_dir}/Manifest"; then
        fail "update-mail-mcp.sh modified Manifest on non-string crate name"
    fi

    work="${TMP_DIR}/mm-bad-semver"
    pkg_dir="${work}/repo/net-mail/mail-mcp"
    src_stage="${work}/src-stage/mail-mcp-0.7.5"
    setup_mail_mcp_work "${work}"
    cp "${pkg_dir}/Manifest" "${work}/Manifest.orig"
    cat > "${src_stage}/Cargo.lock" << EOF
[[package]]
name = "mail-mcp"
version = "0.7.5"

[[package]]
name = "demo"
version = "1.0.0-alpha..1"
source = "registry+https://github.com/rust-lang/crates.io-index"
checksum = "${ok_sha}"
EOF
    tar --create --directory="${work}/src-stage" \
        --file="${work}/fixtures/v0.7.5.tar.gz" --gzip "mail-mcp-0.7.5"
    rc=0
    output="$(
        CURL_FIXTURES_DIR="${work}/fixtures" \
        NET_CURL_RETRIES=0 \
        NET_RETRY_DELAY=0 \
        PATH="${work}/bin:${PATH}" \
            "${work}/repo/.scripts/update-mail-mcp.sh" "v0.7.5" 2>&1
    )" || rc="${?}"
    if (( rc == 0 )); then
        fail "update-mail-mcp.sh should reject dotted traversal in SemVer"
    fi
    assert_contains "${output}" "invalid Cargo.lock crate version" \
        "update-mail-mcp.sh rejects .. in SemVer prerelease"
    if [[ ! -f "${pkg_dir}/mail-mcp-0.6.2.ebuild" || \
        -e "${pkg_dir}/mail-mcp-0.7.5.ebuild" ]]; then
        fail "update-mail-mcp.sh mutated ebuilds on invalid SemVer"
    fi

    work="${TMP_DIR}/mm-valid-semver"
    pkg_dir="${work}/repo/net-mail/mail-mcp"
    src_stage="${work}/src-stage/mail-mcp-0.7.5"
    setup_mail_mcp_work "${work}"
    printf 'rc-crate-payload\n' \
        > "${work}/fixtures/rc_crate-1.0.0-rc.1+build.2.crate"
    sha="$(
        sha256sum "${work}/fixtures/rc_crate-1.0.0-rc.1+build.2.crate" \
            | awk '{print $1}'
    )"
    cat >> "${src_stage}/Cargo.lock" << EOF

[[package]]
name = "rc_crate"
version = "1.0.0-rc.1+build.2"
source = "registry+https://github.com/rust-lang/crates.io-index"
checksum = "${sha}"
EOF
    tar --create --directory="${work}/src-stage" \
        --file="${work}/fixtures/v0.7.5.tar.gz" --gzip "mail-mcp-0.7.5"
    rc=0
    CURL_FIXTURES_DIR="${work}/fixtures" \
    NET_CURL_RETRIES=0 \
    NET_RETRY_DELAY=0 \
    PATH="${work}/bin:${PATH}" \
        "${work}/repo/.scripts/update-mail-mcp.sh" "v0.7.5" \
        >/dev/null 2>&1 || rc="${?}"
    assert_eq "0" "${rc}" \
        "update-mail-mcp.sh accepts valid SemVer prerelease and build metadata"
    assert_contains "$(cat "${pkg_dir}/mail-mcp-0.7.5.ebuild")" \
        "rc_crate@1.0.0-rc.1+build.2" \
        "update-mail-mcp.sh writes valid prerelease+build crate to CRATES"
}

test_mail_mcp_pr_branch_and_local_skip() {
    local work="${TMP_DIR}/mm-skip"
    local repo_dir="${work}/repo"
    local pkg_dir="${repo_dir}/net-mail/mail-mcp"
    local out

    init_test_repo_with_origin "${repo_dir}" "${work}/origin.git"
    setup_mock_updater_repo "${SCRIPT_DIR}" "${repo_dir}" "update-mail-mcp.sh"
    mkdir --parents "${pkg_dir}" "${work}/bin"
    printf 'EAPI=8\nRUST_MIN_VER="1.85.0"\n' \
        > "${pkg_dir}/mail-mcp-0.6.2.ebuild"
    git -C "${repo_dir}" add --all
    git -C "${repo_dir}" commit --message="initial" --quiet
    git -C "${repo_dir}" push --quiet origin main

    out="$("${repo_dir}/.scripts/update-mail-mcp.sh" "v0.6.2")"
    assert_contains "${out}" "already up to date (0.6.2)" \
        "update-mail-mcp.sh skips matching local version"

    push_pr_branch_ebuild "${repo_dir}" "auto-update/mail-mcp" \
        "net-mail/mail-mcp" "mail-mcp-0.6.2.ebuild" "mail-mcp-0.7.5.ebuild"
    install_mock_gh "${work}/bin"
    out="$(
        GITHUB_REPOSITORY="owner/repo" \
        MOCK_GH_PR_OUT="46" \
        PATH="${work}/bin:${PATH}" \
        PR_BRANCH="auto-update/mail-mcp" \
            "${repo_dir}/.scripts/update-mail-mcp.sh" "v0.7.5"
    )"
    assert_contains "${out}" \
        "already up to date on origin/auto-update/mail-mcp (0.7.5)" \
        "update-mail-mcp.sh skips version on open PR branch"
}

setup_mail_mcp_parallel_work() {
    local work="${1}"
    local count="${2}"
    local src_stage="${work}/src-stage/mail-mcp-0.7.5"
    local i crate_name crate_file sha

    setup_mail_mcp_work "${work}"
    for (( i = 1; i <= count; i++ )); do
        crate_name="$(printf 'par-crate-%02d' "${i}")"
        crate_file="${work}/fixtures/${crate_name}-1.0.0.crate"
        printf 'parallel-payload-%02d\n' "${i}" > "${crate_file}"
        sha="$(sha256sum "${crate_file}" | awk '{print $1}')"
        cat >> "${src_stage}/Cargo.lock" << EOF

[[package]]
name = "${crate_name}"
version = "1.0.0"
source = "registry+https://github.com/rust-lang/crates.io-index"
checksum = "${sha}"
EOF
    done
    tar --create --directory="${work}/src-stage" \
        --file="${work}/fixtures/v0.7.5.tar.gz" --gzip "mail-mcp-0.7.5"
}

test_mail_mcp_parallel_downloads() {
    local work="${TMP_DIR}/mm-parallel-ok"
    local pkg_dir="${work}/repo/net-mail/mail-mcp"
    local ebuild_content manifest_content crate_name i
    local rc=0

    setup_mail_mcp_parallel_work "${work}" 12
    CURL_FIXTURES_DIR="${work}/fixtures" \
    NET_CURL_RETRIES=0 \
    NET_RETRY_DELAY=0 \
    PATH="${work}/bin:${PATH}" \
        "${work}/repo/.scripts/update-mail-mcp.sh" "v0.7.5" \
        >/dev/null || rc="${?}"
    assert_eq "0" "${rc}" \
        "update-mail-mcp.sh downloads >max_jobs crates in parallel"
    ebuild_content="$(cat "${pkg_dir}/mail-mcp-0.7.5.ebuild")"
    manifest_content="$(cat "${pkg_dir}/Manifest")"
    for (( i = 1; i <= 12; i++ )); do
        crate_name="$(printf 'par-crate-%02d' "${i}")"
        assert_contains "${ebuild_content}" "${crate_name}@1.0.0" \
            "update-mail-mcp.sh adds ${crate_name} to CRATES"
        assert_contains "${manifest_content}" \
            "DIST ${crate_name}-1.0.0.crate " \
            "update-mail-mcp.sh adds ${crate_name} to Manifest"
    done
    python3 "${SCRIPT_DIR}/check-manifests.py" "${work}/repo" >/dev/null

    work="${TMP_DIR}/mm-parallel-fail"
    pkg_dir="${work}/repo/net-mail/mail-mcp"
    setup_mail_mcp_parallel_work "${work}" 12
    cp "${pkg_dir}/Manifest" "${work}/Manifest.orig"
    rc=0
    CURL_FAIL_ON="par-crate-10-1.0.0.crate" \
    CURL_FIXTURES_DIR="${work}/fixtures" \
    NET_CURL_RETRIES=0 \
    NET_RETRY_DELAY=0 \
    PATH="${work}/bin:${PATH}" \
        "${work}/repo/.scripts/update-mail-mcp.sh" "v0.7.5" \
        >/dev/null 2>&1 || rc="${?}"
    if (( rc == 0 )); then
        fail "update-mail-mcp.sh should fail when a parallel crate fails"
    fi
    if [[ ! -f "${pkg_dir}/mail-mcp-0.6.2.ebuild" || \
        -e "${pkg_dir}/mail-mcp-0.7.5.ebuild" ]]; then
        fail "update-mail-mcp.sh mutated ebuilds on parallel download failure"
    fi
    if ! cmp --quiet "${work}/Manifest.orig" "${pkg_dir}/Manifest"; then
        fail "update-mail-mcp.sh modified Manifest on parallel failure"
    fi
}

test_cargo_crates_unit_tests
test_mail_mcp_happy_path_and_failures_atomic
test_mail_mcp_cargo_lock_validation_atomic
test_mail_mcp_pr_branch_and_local_skip
test_mail_mcp_parallel_downloads
echo "All update-mail-mcp tests passed."
