#!/usr/bin/env bash
# Offline unit tests for .scripts/update-vaultwarden.sh and git_crates.py.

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

setup_vaultwarden_work() {
    local work="${1}"
    local repo_dir="${work}/repo"
    local pkg_dir="${repo_dir}/app-admin/vaultwarden"
    local fixtures_dir="${work}/fixtures"
    local src_stage="${work}/src-stage/vaultwarden-2.0.0"

    setup_mock_updater_repo "${SCRIPT_DIR}" "${repo_dir}" \
        "update-vaultwarden.sh"
    mkdir --parents "${pkg_dir}" "${fixtures_dir}" "${src_stage}"
    install_mock_curl "${work}/bin"

    printf 'EAPI=8\nRUST_MIN_VER="1.90.0"\n' \
        > "${pkg_dir}/vaultwarden-1.0.0.ebuild"
    printf 'DIST vaultwarden-1.0.0.tar.gz 10 BLAKE2B aa SHA512 bb\n' \
        > "${pkg_dir}/Manifest"

    printf '[workspace.package]\nrust-version = "1.99.0"\n' \
        > "${src_stage}/Cargo.toml"
    printf '[[package]]\nname = "vaultwarden"\nversion = "2.0.0"\n' \
        > "${src_stage}/Cargo.lock"
    tar --create --directory="${work}/src-stage" \
        --file="${fixtures_dir}/2.0.0.tar.gz" --gzip "vaultwarden-2.0.0"
    printf 'vaultwarden-crates-payload\n' \
        > "${fixtures_dir}/vaultwarden-2.0.0-crates.tar.xz"
    install_mock_git "${work}/bin" "${REAL_GIT}"
}

test_vaultwarden_happy_path_and_intersection() {
    local work="${TMP_DIR}/vw-ok"
    local pkg_dir="${work}/repo/app-admin/vaultwarden"
    local bin_dir="${work}/bin"
    local manifest_content
    local ebuild_content
    local rc=0

    setup_vaultwarden_work "${work}"
    cat << 'EOF' > "${bin_dir}/git"
#!/usr/bin/env bash
set -euo pipefail
if [[ "${1:-}" == "ls-remote" ]]; then
    repo_url="${*: -1}"
    if [[ "${repo_url}" == *"dani-garcia/vaultwarden"* ]]; then
        printf '1111111111111111111111111111111111111111\trefs/tags/1.0.0\n'
        printf '2222222222222222222222222222222222222222\trefs/tags/2.0.0\n'
        printf '3333333333333333333333333333333333333333\trefs/tags/2.1.0\n'
    elif [[ "${repo_url}" == *"gentoo-crate-dist/vaultwarden"* ]]; then
        printf '1111111111111111111111111111111111111111\trefs/tags/1.0.0\n'
        printf '2222222222222222222222222222222222222222\trefs/tags/2.0.0\n'
    fi
    exit 0
fi
exit 0
EOF
    chmod +x "${bin_dir}/git"

    CURL_FIXTURES_DIR="${work}/fixtures" \
    NET_CURL_RETRIES=0 \
    NET_GIT_RETRIES=0 \
    NET_RETRY_DELAY=0 \
    PATH="${bin_dir}:${PATH}" \
        "${work}/repo/.scripts/update-vaultwarden.sh" >/dev/null || rc="${?}"

    assert_eq "0" "${rc}" "update-vaultwarden.sh intersects tags and updates"
    if [[ -e "${pkg_dir}/vaultwarden-1.0.0.ebuild" ]]; then
        fail "update-vaultwarden.sh did not remove old ebuild"
    fi
    if [[ ! -f "${pkg_dir}/vaultwarden-2.0.0.ebuild" ]]; then
        fail "update-vaultwarden.sh did not create 2.0.0 ebuild"
    fi
    ebuild_content="$(cat "${pkg_dir}/vaultwarden-2.0.0.ebuild")"
    assert_contains "${ebuild_content}" 'RUST_MIN_VER="1.99.0"' \
        "update-vaultwarden.sh updates RUST_MIN_VER from Cargo.toml"
    manifest_content="$(cat "${pkg_dir}/Manifest")"
    assert_contains "${manifest_content}" \
        "DIST vaultwarden-2.0.0-deps.tar.xz " \
        "Manifest includes deps tarball entry"
    assert_contains "${manifest_content}" \
        "DIST vaultwarden-2.0.0.tar.gz " \
        "Manifest includes source tarball entry"
    assert_eq \
        "$(printf '%s\n' "${manifest_content}" | LC_ALL=C sort)" \
        "${manifest_content}" \
        "Manifest entries are LC_ALL=C sorted"
}

test_vaultwarden_download_failure_atomic() {
    local work="${TMP_DIR}/vw-fail"
    local pkg_dir="${work}/repo/app-admin/vaultwarden"
    local rc=0

    setup_vaultwarden_work "${work}"
    cp "${pkg_dir}/Manifest" "${work}/Manifest.orig"

    CURL_FAIL_ON="vaultwarden-2.0.0-crates.tar.xz" \
    CURL_FIXTURES_DIR="${work}/fixtures" \
    NET_CURL_RETRIES=0 \
    NET_RETRY_DELAY=0 \
    PATH="${work}/bin:${PATH}" \
        "${work}/repo/.scripts/update-vaultwarden.sh" "2.0.0" \
        >/dev/null 2>&1 || rc="${?}"

    if (( rc == 0 )); then
        fail "update-vaultwarden.sh should fail when crates download fails"
    fi
    if [[ ! -f "${pkg_dir}/vaultwarden-1.0.0.ebuild" ]]; then
        fail "update-vaultwarden.sh removed old ebuild on failure"
    fi
    if [[ -e "${pkg_dir}/vaultwarden-2.0.0.ebuild" ]]; then
        fail "update-vaultwarden.sh created new ebuild on failure"
    fi
    if ! cmp --quiet "${work}/Manifest.orig" "${pkg_dir}/Manifest"; then
        fail "update-vaultwarden.sh modified Manifest on failure"
    fi
}

test_vaultwarden_pr_branch_and_local_skip() {
    local work="${TMP_DIR}/vw-skip"
    local repo_dir="${work}/repo"
    local pkg_dir="${repo_dir}/app-admin/vaultwarden"
    local out

    init_test_repo_with_origin "${repo_dir}" "${work}/origin.git"
    setup_mock_updater_repo "${SCRIPT_DIR}" "${repo_dir}" \
        "update-vaultwarden.sh"
    mkdir --parents "${pkg_dir}" "${work}/bin"
    printf 'EAPI=8\nRUST_MIN_VER="1.90.0"\n' \
        > "${pkg_dir}/vaultwarden-1.0.0.ebuild"
    printf 'DIST vaultwarden-1.0.0.tar.gz 10 BLAKE2B aa SHA512 bb\n' \
        > "${pkg_dir}/Manifest"
    git -C "${repo_dir}" add --all
    git -C "${repo_dir}" commit --message="initial" --quiet
    git -C "${repo_dir}" push --quiet origin main

    out="$(
        "${repo_dir}/.scripts/update-vaultwarden.sh" "1.0.0"
    )"
    assert_contains "${out}" "already up to date (1.0.0)" \
        "update-vaultwarden.sh skips matching local version"

    push_pr_branch_ebuild "${repo_dir}" "auto-update/vaultwarden" \
        "app-admin/vaultwarden" "vaultwarden-1.0.0.ebuild" \
        "vaultwarden-2.0.0.ebuild"
    install_mock_gh "${work}/bin"
    out="$(
        GITHUB_REPOSITORY="owner/repo" \
        MOCK_GH_PR_OUT="44" \
        PATH="${work}/bin:${PATH}" \
        PR_BRANCH="auto-update/vaultwarden" \
            "${repo_dir}/.scripts/update-vaultwarden.sh" "2.0.0"
    )"
    assert_contains "${out}" \
        "already up to date on origin/auto-update/vaultwarden (2.0.0)" \
        "update-vaultwarden.sh skips version on open PR branch"
    if [[ ! -f "${pkg_dir}/vaultwarden-1.0.0.ebuild" ]]; then
        fail "update-vaultwarden.sh modified overlay on PR branch skip"
    fi
}

assert_vaultwarden_update_fails_atomic() {
    local work="${1}"
    local label="${2}"
    local expected_err="${3}"
    local pkg_dir="${work}/repo/app-admin/vaultwarden"
    local output
    local rc=0

    cp "${pkg_dir}/Manifest" "${work}/Manifest.orig"
    output="$(
        CURL_FIXTURES_DIR="${work}/fixtures" \
        NET_CURL_RETRIES=0 \
        NET_RETRY_DELAY=0 \
        PATH="${work}/bin:${PATH}" \
            "${work}/repo/.scripts/update-vaultwarden.sh" "2.0.0" 2>&1
    )" || rc="${?}"

    if (( rc == 0 )); then
        fail "${label}: expected non-zero exit"
    fi
    if [[ ! -f "${pkg_dir}/vaultwarden-1.0.0.ebuild" ]]; then
        fail "${label}: removed old ebuild on failure"
    fi
    if [[ -e "${pkg_dir}/vaultwarden-2.0.0.ebuild" ]]; then
        fail "${label}: created new ebuild on failure"
    fi
    if ! cmp --quiet "${work}/Manifest.orig" "${pkg_dir}/Manifest"; then
        fail "${label}: modified Manifest on failure"
    fi
    assert_contains "${output}" "${expected_err}" \
        "${label}: prints expected error to stderr"
}

test_vaultwarden_single_quoted_rust_version() {
    local work="${TMP_DIR}/vw-single-quote"
    local pkg_dir="${work}/repo/app-admin/vaultwarden"
    local src_stage="${work}/src-stage/vaultwarden-2.0.0"
    local ebuild_content
    local rc=0

    setup_vaultwarden_work "${work}"
    printf "[workspace.package]\n  rust-version = '1.99.1'  # MSRV\n" \
        > "${src_stage}/Cargo.toml"
    tar --create --directory="${work}/src-stage" \
        --file="${work}/fixtures/2.0.0.tar.gz" --gzip "vaultwarden-2.0.0"

    CURL_FIXTURES_DIR="${work}/fixtures" \
    NET_CURL_RETRIES=0 \
    NET_RETRY_DELAY=0 \
    PATH="${work}/bin:${PATH}" \
        "${work}/repo/.scripts/update-vaultwarden.sh" "2.0.0" >/dev/null ||
        rc="${?}"

    assert_eq "0" "${rc}" "single-quoted rust-version updates successfully"
    ebuild_content="$(cat "${pkg_dir}/vaultwarden-2.0.0.ebuild")"
    assert_contains "${ebuild_content}" 'RUST_MIN_VER="1.99.1"' \
        "single-quoted rust-version sets RUST_MIN_VER"
}

test_vaultwarden_decoy_table_and_two_part_rust_version() {
    local work pkg_dir src_stage ebuild_content rc

    work="${TMP_DIR}/vw-decoy-table"
    pkg_dir="${work}/repo/app-admin/vaultwarden"
    src_stage="${work}/src-stage/vaultwarden-2.0.0"
    setup_vaultwarden_work "${work}"
    cat > "${src_stage}/Cargo.toml" << 'EOF'
[workspace.metadata.tooling]
rust-version = "1.70.0"

[workspace.package]
rust-version = "1.99.0"
EOF
    tar --create --directory="${work}/src-stage" \
        --file="${work}/fixtures/2.0.0.tar.gz" --gzip "vaultwarden-2.0.0"

    rc=0
    CURL_FIXTURES_DIR="${work}/fixtures" \
    NET_CURL_RETRIES=0 \
    NET_RETRY_DELAY=0 \
    PATH="${work}/bin:${PATH}" \
        "${work}/repo/.scripts/update-vaultwarden.sh" "2.0.0" >/dev/null ||
        rc="${?}"

    assert_eq "0" "${rc}" "decoy table before [workspace.package] succeeds"
    ebuild_content="$(cat "${pkg_dir}/vaultwarden-2.0.0.ebuild")"
    assert_contains "${ebuild_content}" 'RUST_MIN_VER="1.99.0"' \
        "decoy table rust-version is ignored in favor of [workspace.package]"

    work="${TMP_DIR}/vw-two-part-ver"
    pkg_dir="${work}/repo/app-admin/vaultwarden"
    src_stage="${work}/src-stage/vaultwarden-2.0.0"
    setup_vaultwarden_work "${work}"
    printf '[workspace.package]\nrust-version = "1.98"\n' \
        > "${src_stage}/Cargo.toml"
    tar --create --directory="${work}/src-stage" \
        --file="${work}/fixtures/2.0.0.tar.gz" --gzip "vaultwarden-2.0.0"

    rc=0
    CURL_FIXTURES_DIR="${work}/fixtures" \
    NET_CURL_RETRIES=0 \
    NET_RETRY_DELAY=0 \
    PATH="${work}/bin:${PATH}" \
        "${work}/repo/.scripts/update-vaultwarden.sh" "2.0.0" >/dev/null ||
        rc="${?}"

    assert_eq "0" "${rc}" "two-part rust-version updates successfully"
    ebuild_content="$(cat "${pkg_dir}/vaultwarden-2.0.0.ebuild")"
    assert_contains "${ebuild_content}" 'RUST_MIN_VER="1.98.0"' \
        "two-part rust-version 1.98 normalizes to 1.98.0"
}

test_vaultwarden_rust_version_and_template_failures_atomic() {
    local work src_stage
    local extract_err="Error: Failed to extract rust-version"
    extract_err+=" from vaultwarden-2.0.0.tar.gz."
    local template_err="Error: Failed to update RUST_MIN_VER"
    template_err+=" in vaultwarden-2.0.0.ebuild."

    work="${TMP_DIR}/vw-corrupt-tar"
    setup_vaultwarden_work "${work}"
    printf 'not a valid gzip archive\n' > "${work}/fixtures/2.0.0.tar.gz"
    assert_vaultwarden_update_fails_atomic "${work}" "corrupt tarball" \
        "${extract_err}"

    work="${TMP_DIR}/vw-missing-cargo"
    setup_vaultwarden_work "${work}"
    src_stage="${work}/src-stage/vaultwarden-2.0.0"
    rm --force "${src_stage}/Cargo.toml"
    printf 'readme\n' > "${src_stage}/README.md"
    tar --create --directory="${work}/src-stage" \
        --file="${work}/fixtures/2.0.0.tar.gz" --gzip "vaultwarden-2.0.0"
    assert_vaultwarden_update_fails_atomic "${work}" "missing Cargo.toml" \
        "${extract_err}"

    work="${TMP_DIR}/vw-missing-cargo-rust-ver"
    setup_vaultwarden_work "${work}"
    src_stage="${work}/src-stage/vaultwarden-2.0.0"
    printf '[workspace.package]\nname = "vaultwarden"\n' \
        > "${src_stage}/Cargo.toml"
    tar --create --directory="${work}/src-stage" \
        --file="${work}/fixtures/2.0.0.tar.gz" --gzip "vaultwarden-2.0.0"
    assert_vaultwarden_update_fails_atomic "${work}" "missing rust-version" \
        "Error: missing rust-version in Cargo.toml"

    work="${TMP_DIR}/vw-bad-rust-ver"
    setup_vaultwarden_work "${work}"
    src_stage="${work}/src-stage/vaultwarden-2.0.0"
    printf '[workspace.package]\nrust-version = "nightly"\n' \
        > "${src_stage}/Cargo.toml"
    tar --create --directory="${work}/src-stage" \
        --file="${work}/fixtures/2.0.0.tar.gz" --gzip "vaultwarden-2.0.0"
    assert_vaultwarden_update_fails_atomic "${work}" "malformed rust-version" \
        "Error: invalid rust-version: 'nightly'"

    work="${TMP_DIR}/vw-four-part-rust-ver"
    setup_vaultwarden_work "${work}"
    src_stage="${work}/src-stage/vaultwarden-2.0.0"
    printf '[workspace.package]\nrust-version = "1.98.0.1"\n' \
        > "${src_stage}/Cargo.toml"
    tar --create --directory="${work}/src-stage" \
        --file="${work}/fixtures/2.0.0.tar.gz" --gzip "vaultwarden-2.0.0"
    assert_vaultwarden_update_fails_atomic "${work}" \
        "four-part rust-version" \
        "Error: invalid rust-version: '1.98.0.1'"

    work="${TMP_DIR}/vw-missing-rust-min-var"
    setup_vaultwarden_work "${work}"
    printf 'EAPI=8\n# missing RUST_MIN_VER\n' \
        > "${work}/repo/app-admin/vaultwarden/vaultwarden-1.0.0.ebuild"
    assert_vaultwarden_update_fails_atomic "${work}" \
        "template missing RUST_MIN_VER" "${template_err}"
}

test_vaultwarden_empty_tag_intersection() {
    local work="${TMP_DIR}/vw-empty-intersect"
    local pkg_dir="${work}/repo/app-admin/vaultwarden"
    local bin_dir="${work}/bin"
    local output
    local rc=0

    setup_vaultwarden_work "${work}"
    cp "${pkg_dir}/Manifest" "${work}/Manifest.orig"
    cat << 'EOF' > "${bin_dir}/git"
#!/usr/bin/env bash
set -euo pipefail
if [[ "${1:-}" == "ls-remote" ]]; then
    repo_url="${*: -1}"
    if [[ "${repo_url}" == *"dani-garcia/vaultwarden"* ]]; then
        printf '1111111111111111111111111111111111111111\trefs/tags/2.0.0\n'
    elif [[ "${repo_url}" == *"gentoo-crate-dist/vaultwarden"* ]]; then
        printf '2222222222222222222222222222222222222222\trefs/tags/1.5.0\n'
    fi
    exit 0
fi
exit 0
EOF
    chmod +x "${bin_dir}/git"

    output="$(
        CURL_FIXTURES_DIR="${work}/fixtures" \
        NET_CURL_RETRIES=0 \
        NET_GIT_RETRIES=0 \
        NET_RETRY_DELAY=0 \
        PATH="${bin_dir}:${PATH}" \
            "${work}/repo/.scripts/update-vaultwarden.sh" 2>&1
    )" || rc="${?}"

    assert_eq "1" "${rc}" "empty tag intersection exits 1"
    assert_contains "${output}" "Error: Could not determine version." \
        "empty tag intersection reports version determination error"
    if [[ ! -f "${pkg_dir}/vaultwarden-1.0.0.ebuild" ]]; then
        fail "empty tag intersection removed existing ebuild"
    fi
    if ! cmp --quiet "${work}/Manifest.orig" "${pkg_dir}/Manifest"; then
        fail "empty tag intersection modified Manifest"
    fi
}

write_vaultwarden_git_crates_template() {
    local ebuild="${1}"
    local old_a="aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
    local old_b="bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
    local gh="https://github.com"
    local m_dir="mimalloc-%commit%/contrib/rust"
    local o_dir="openidconnect-rs-%commit%"

    cat > "${ebuild}" << EOF
EAPI=8
RUST_MIN_VER="1.90.0"

declare -A GIT_CRATES=(
	[mimalloc]="${gh}/microsoft/mimalloc;${old_a};${m_dir}"
	[mimalloc-sys]="${gh}/microsoft/mimalloc;${old_a};${m_dir}/sys"
	[openidconnect]="${gh}/ramosbugs/openidconnect-rs;${old_b};${o_dir}"
)

inherit cargo
EOF
}

test_vaultwarden_git_crates_update_and_dedup() {
    local work="${TMP_DIR}/vw-git-crates-ok"
    local pkg_dir="${work}/repo/app-admin/vaultwarden"
    local src_stage="${work}/src-stage/vaultwarden-2.0.0"
    local new_a="1111111111111111111111111111111111111111"
    local new_b="2222222222222222222222222222222222222222"
    local gh="https://github.com"
    local m_dir="mimalloc-%commit%/contrib/rust"
    local o_dir="openidconnect-rs-%commit%"
    local ebuild_content manifest_content curl_log_content
    local mimalloc_fetches expected_line
    local rc=0

    setup_vaultwarden_work "${work}"
    write_vaultwarden_git_crates_template \
        "${pkg_dir}/vaultwarden-1.0.0.ebuild"
    cat > "${src_stage}/Cargo.lock" << EOF
[[package]]
name = "mimalloc"
version = "0.1.48"
source = "git+${gh}/microsoft/mimalloc?rev=${new_a}#${new_a}"

[[package]]
name = "mimalloc-sys"
version = "0.1.48"
source = "git+${gh}/microsoft/mimalloc.git?branch=main#${new_a}"

[[package]]
name = "openidconnect"
version = "4.0.0"
source = "git+${gh}/ramosbugs/openidconnect-rs#${new_b}"

[[package]]
name = "serde"
version = "1.0.0"
source = "registry+https://github.com/rust-lang/crates.io-index"
EOF
    tar --create --directory="${work}/src-stage" \
        --file="${work}/fixtures/2.0.0.tar.gz" --gzip "vaultwarden-2.0.0"
    printf 'mimalloc-archive-payload\n' \
        > "${work}/fixtures/${new_a}.tar.gz"
    printf 'openidconnect-archive-payload\n' \
        > "${work}/fixtures/${new_b}.tar.gz"

    CURL_FIXTURES_DIR="${work}/fixtures" \
    CURL_LOG="${work}/curl.log" \
    NET_CURL_RETRIES=0 \
    NET_RETRY_DELAY=0 \
    PATH="${work}/bin:${PATH}" \
        "${work}/repo/.scripts/update-vaultwarden.sh" "2.0.0" >/dev/null ||
        rc="${?}"

    assert_eq "0" "${rc}" "GIT_CRATES update succeeds"
    ebuild_content="$(cat "${pkg_dir}/vaultwarden-2.0.0.ebuild")"
    expected_line="[mimalloc]=\"${gh}/microsoft/mimalloc;${new_a};${m_dir}\""
    assert_contains "${ebuild_content}" "${expected_line}" \
        "mimalloc commit pin updated and basedir preserved"
    expected_line="[mimalloc-sys]=\"${gh}/microsoft/mimalloc;${new_a}"
    expected_line+=";${m_dir}/sys\""
    assert_contains "${ebuild_content}" "${expected_line}" \
        "mimalloc-sys commit pin updated and basedir preserved"
    expected_line="[openidconnect]=\"${gh}/ramosbugs/openidconnect-rs"
    expected_line+=";${new_b};${o_dir}\""
    assert_contains "${ebuild_content}" "${expected_line}" \
        "openidconnect commit pin updated and basedir preserved"

    curl_log_content="$(cat "${work}/curl.log")"
    mimalloc_fetches="$(
        grep --count --fixed-strings \
            "${gh}/microsoft/mimalloc/archive/${new_a}.tar.gz" \
            <<< "${curl_log_content}"
    )"
    assert_eq "1" "${mimalloc_fetches}" \
        "shared microsoft/mimalloc repo archive is downloaded once"

    manifest_content="$(cat "${pkg_dir}/Manifest")"
    assert_eq "4" \
        "$(wc --lines < "${pkg_dir}/Manifest" | tr --delete ' ')" \
        "Manifest contains 4 DIST entries"
    assert_contains "${manifest_content}" \
        "DIST mimalloc-${new_a}.gh.tar.gz " \
        "Manifest includes deduplicated mimalloc distfile"
    assert_contains "${manifest_content}" \
        "DIST openidconnect-rs-${new_b}.gh.tar.gz " \
        "Manifest includes openidconnect-rs distfile"
    assert_eq \
        "$(printf '%s\n' "${manifest_content}" | LC_ALL=C sort)" \
        "${manifest_content}" \
        "Manifest with git crates is LC_ALL=C sorted"
    python3 "${SCRIPT_DIR}/check-manifests.py" "${work}/repo" >/dev/null
}

test_vaultwarden_git_crates_dropped() {
    local work src_stage pkg_dir ebuild_content manifest_content
    local new_a="3333333333333333333333333333333333333333"
    local gh="https://github.com"
    local rc=0

    work="${TMP_DIR}/vw-git-crates-partial-drop"
    pkg_dir="${work}/repo/app-admin/vaultwarden"
    src_stage="${work}/src-stage/vaultwarden-2.0.0"
    setup_vaultwarden_work "${work}"
    write_vaultwarden_git_crates_template \
        "${pkg_dir}/vaultwarden-1.0.0.ebuild"
    cat > "${src_stage}/Cargo.lock" << EOF
[[package]]
name = "mimalloc"
version = "0.1.48"
source = "git+${gh}/microsoft/mimalloc#${new_a}"

[[package]]
name = "mimalloc-sys"
version = "0.1.48"
source = "git+${gh}/microsoft/mimalloc#${new_a}"

[[package]]
name = "openidconnect"
version = "4.0.1"
source = "registry+https://github.com/rust-lang/crates.io-index"
EOF
    tar --create --directory="${work}/src-stage" \
        --file="${work}/fixtures/2.0.0.tar.gz" --gzip "vaultwarden-2.0.0"
    printf 'mimalloc-payload\n' > "${work}/fixtures/${new_a}.tar.gz"

    CURL_FIXTURES_DIR="${work}/fixtures" \
    NET_CURL_RETRIES=0 \
    NET_RETRY_DELAY=0 \
    PATH="${work}/bin:${PATH}" \
        "${work}/repo/.scripts/update-vaultwarden.sh" "2.0.0" >/dev/null ||
        rc="${?}"

    assert_eq "0" "${rc}" "partial GIT_CRATES drop succeeds"
    ebuild_content="$(cat "${pkg_dir}/vaultwarden-2.0.0.ebuild")"
    assert_not_contains "${ebuild_content}" "[openidconnect]=" \
        "dropped openidconnect entry is removed from GIT_CRATES"
    assert_contains "${ebuild_content}" "[mimalloc]=" \
        "remaining mimalloc entry stays in GIT_CRATES"
    manifest_content="$(cat "${pkg_dir}/Manifest")"
    assert_not_contains "${manifest_content}" "openidconnect-rs-" \
        "dropped crate distfile is omitted from Manifest"
    assert_contains "${manifest_content}" \
        "DIST mimalloc-${new_a}.gh.tar.gz " \
        "remaining crate distfile is present in Manifest"
    bash -n "${pkg_dir}/vaultwarden-2.0.0.ebuild"
    python3 "${SCRIPT_DIR}/check-manifests.py" "${work}/repo" >/dev/null

    work="${TMP_DIR}/vw-git-crates-all-dropped"
    pkg_dir="${work}/repo/app-admin/vaultwarden"
    src_stage="${work}/src-stage/vaultwarden-2.0.0"
    setup_vaultwarden_work "${work}"
    write_vaultwarden_git_crates_template \
        "${pkg_dir}/vaultwarden-1.0.0.ebuild"
    cat > "${src_stage}/Cargo.lock" << 'EOF'
[[package]]
name = "vaultwarden"
version = "2.0.0"
EOF
    tar --create --directory="${work}/src-stage" \
        --file="${work}/fixtures/2.0.0.tar.gz" --gzip "vaultwarden-2.0.0"

    rc=0
    CURL_FIXTURES_DIR="${work}/fixtures" \
    NET_CURL_RETRIES=0 \
    NET_RETRY_DELAY=0 \
    PATH="${work}/bin:${PATH}" \
        "${work}/repo/.scripts/update-vaultwarden.sh" "2.0.0" >/dev/null ||
        rc="${?}"

    assert_eq "0" "${rc}" "dropping all GIT_CRATES succeeds"
    ebuild_content="$(cat "${pkg_dir}/vaultwarden-2.0.0.ebuild")"
    assert_not_contains "${ebuild_content}" "GIT_CRATES" \
        "empty GIT_CRATES block is removed when all git crates drop"
    assert_eq "2" \
        "$(wc --lines < "${pkg_dir}/Manifest" | tr --delete ' ')" \
        "Manifest has only src and deps when all git crates drop"
    bash -n "${pkg_dir}/vaultwarden-2.0.0.ebuild"
    python3 "${SCRIPT_DIR}/check-manifests.py" "${work}/repo" >/dev/null
}

test_vaultwarden_git_crates_mapping_and_url_failures_atomic() {
    local work src_stage pkg_dir
    local sha="4444444444444444444444444444444444444444"
    local gh="https://github.com"

    work="${TMP_DIR}/vw-unmapped-crate"
    pkg_dir="${work}/repo/app-admin/vaultwarden"
    src_stage="${work}/src-stage/vaultwarden-2.0.0"
    setup_vaultwarden_work "${work}"
    write_vaultwarden_git_crates_template \
        "${pkg_dir}/vaultwarden-1.0.0.ebuild"
    cat > "${src_stage}/Cargo.lock" << EOF
[[package]]
name = "new-git-crate"
version = "0.1.0"
source = "git+${gh}/org/new-git-crate#${sha}"
EOF
    tar --create --directory="${work}/src-stage" \
        --file="${work}/fixtures/2.0.0.tar.gz" --gzip "vaultwarden-2.0.0"
    assert_vaultwarden_update_fails_atomic "${work}" \
        "unmapped git crate with GIT_CRATES" \
        "Error: Unmapped git crate in Cargo.lock: new-git-crate"

    work="${TMP_DIR}/vw-unmapped-no-block"
    src_stage="${work}/src-stage/vaultwarden-2.0.0"
    setup_vaultwarden_work "${work}"
    cat > "${src_stage}/Cargo.lock" << EOF
[[package]]
name = "new-git-crate"
version = "0.1.0"
source = "git+${gh}/org/new-git-crate#${sha}"
EOF
    tar --create --directory="${work}/src-stage" \
        --file="${work}/fixtures/2.0.0.tar.gz" --gzip "vaultwarden-2.0.0"
    assert_vaultwarden_update_fails_atomic "${work}" \
        "unmapped git crate without GIT_CRATES" \
        "Error: Unmapped git crate in Cargo.lock: new-git-crate"

    work="${TMP_DIR}/vw-repo-changed"
    pkg_dir="${work}/repo/app-admin/vaultwarden"
    src_stage="${work}/src-stage/vaultwarden-2.0.0"
    setup_vaultwarden_work "${work}"
    write_vaultwarden_git_crates_template \
        "${pkg_dir}/vaultwarden-1.0.0.ebuild"
    cat > "${src_stage}/Cargo.lock" << EOF
[[package]]
name = "mimalloc"
version = "0.1.48"
source = "git+${gh}/other-org/mimalloc#${sha}"
EOF
    tar --create --directory="${work}/src-stage" \
        --file="${work}/fixtures/2.0.0.tar.gz" --gzip "vaultwarden-2.0.0"
    assert_vaultwarden_update_fails_atomic "${work}" \
        "changed crate repo URL" \
        "Error: GIT_CRATES repo URL changed for mimalloc:"

    work="${TMP_DIR}/vw-non-github"
    pkg_dir="${work}/repo/app-admin/vaultwarden"
    src_stage="${work}/src-stage/vaultwarden-2.0.0"
    setup_vaultwarden_work "${work}"
    write_vaultwarden_git_crates_template \
        "${pkg_dir}/vaultwarden-1.0.0.ebuild"
    cat > "${src_stage}/Cargo.lock" << EOF
[[package]]
name = "mimalloc"
version = "0.1.48"
source = "git+https://gitlab.com/microsoft/mimalloc#${sha}"
EOF
    tar --create --directory="${work}/src-stage" \
        --file="${work}/fixtures/2.0.0.tar.gz" --gzip "vaultwarden-2.0.0"
    assert_vaultwarden_update_fails_atomic "${work}" \
        "non-GitHub git crate host" \
        "Error: Unsupported non-GitHub git crate URL for mimalloc:"
}

test_vaultwarden_git_crates_lock_and_download_failures_atomic() {
    local work src_stage pkg_dir
    local sha="4444444444444444444444444444444444444444"
    local gh="https://github.com"

    work="${TMP_DIR}/vw-missing-lock"
    src_stage="${work}/src-stage/vaultwarden-2.0.0"
    setup_vaultwarden_work "${work}"
    rm --force "${src_stage}/Cargo.lock"
    tar --create --directory="${work}/src-stage" \
        --file="${work}/fixtures/2.0.0.tar.gz" --gzip "vaultwarden-2.0.0"
    assert_vaultwarden_update_fails_atomic "${work}" \
        "missing Cargo.lock" \
        "Error: Failed to extract Cargo.lock from vaultwarden-2.0.0.tar.gz."

    work="${TMP_DIR}/vw-crate-dl-fail"
    pkg_dir="${work}/repo/app-admin/vaultwarden"
    src_stage="${work}/src-stage/vaultwarden-2.0.0"
    setup_vaultwarden_work "${work}"
    write_vaultwarden_git_crates_template \
        "${pkg_dir}/vaultwarden-1.0.0.ebuild"
    cat > "${src_stage}/Cargo.lock" << EOF
[[package]]
name = "mimalloc"
version = "0.1.48"
source = "git+${gh}/microsoft/mimalloc#${sha}"
EOF
    tar --create --directory="${work}/src-stage" \
        --file="${work}/fixtures/2.0.0.tar.gz" --gzip "vaultwarden-2.0.0"
    cp "${pkg_dir}/Manifest" "${work}/Manifest.orig"

    local rc=0
    CURL_FAIL_ON="${sha}.tar.gz" \
    CURL_FIXTURES_DIR="${work}/fixtures" \
    NET_CURL_RETRIES=0 \
    NET_RETRY_DELAY=0 \
    PATH="${work}/bin:${PATH}" \
        "${work}/repo/.scripts/update-vaultwarden.sh" "2.0.0" \
        >/dev/null 2>&1 || rc="${?}"
    if (( rc == 0 )); then
        fail "git crate download failure should exit non-zero"
    fi
    if [[ ! -f "${pkg_dir}/vaultwarden-1.0.0.ebuild" ]]; then
        fail "git crate download failure removed old ebuild"
    fi
    if [[ -e "${pkg_dir}/vaultwarden-2.0.0.ebuild" ]]; then
        fail "git crate download failure created new ebuild"
    fi
    if ! cmp --quiet "${work}/Manifest.orig" "${pkg_dir}/Manifest"; then
        fail "git crate download failure modified Manifest"
    fi
}

test_git_crates_unit_tests() {
    PYTHONDONTWRITEBYTECODE=1 \
        python3 -m unittest "${TESTS_DIR}/test_git_crates.py"
}

test_update_rust_min_ver_direct() {
    local work="${TMP_DIR}/vw-direct-rust-ver"
    local src_stage="${work}/src-stage/vaultwarden-2.0.0"
    local tarball="${work}/vaultwarden-2.0.0.tar.gz"
    local ebuild="${work}/vaultwarden-2.0.0.ebuild"
    local out rc=0

    mkdir --parents "${src_stage}"
    printf '[workspace.package]\nrust-version = "1.99.0"\n' \
        > "${src_stage}/Cargo.toml"
    tar --create --directory="${work}/src-stage" \
        --file="${tarball}" --gzip "vaultwarden-2.0.0"
    printf 'EAPI=8\nRUST_MIN_VER="1.90.0"\n' > "${ebuild}"

    out="$(
        # shellcheck source=.scripts/update-vaultwarden.sh
        source "${SCRIPT_DIR}/update-vaultwarden.sh"
        update_rust_min_ver "${tarball}" "2.0.0" "${ebuild}"
    )"
    assert_contains "${out}" 'Setting RUST_MIN_VER="1.99.0"' \
        "update_rust_min_ver logs updated RUST_MIN_VER directly"
    assert_contains "$(cat "${ebuild}")" 'RUST_MIN_VER="1.99.0"' \
        "update_rust_min_ver rewrites RUST_MIN_VER in staged ebuild"

    printf '[workspace.package]\nrust-version = "1.98"\n' \
        > "${src_stage}/Cargo.toml"
    tar --create --directory="${work}/src-stage" \
        --file="${tarball}" --gzip "vaultwarden-2.0.0"
    (
        # shellcheck source=.scripts/update-vaultwarden.sh
        source "${SCRIPT_DIR}/update-vaultwarden.sh"
        update_rust_min_ver "${tarball}" "2.0.0" "${ebuild}" >/dev/null
    )
    assert_contains "$(cat "${ebuild}")" 'RUST_MIN_VER="1.98.0"' \
        "update_rust_min_ver normalizes two-part rust-version"

    printf 'EAPI=8\n' > "${ebuild}"
    rc=0
    out="$(
        # shellcheck source=.scripts/update-vaultwarden.sh
        source "${SCRIPT_DIR}/update-vaultwarden.sh"
        update_rust_min_ver "${tarball}" "2.0.0" "${ebuild}" 2>&1
    )" || rc="${?}"
    assert_eq "1" "${rc}" \
        "update_rust_min_ver fails when RUST_MIN_VER is absent"
    assert_contains "${out}" \
        "Error: Failed to update RUST_MIN_VER in vaultwarden-2.0.0.ebuild." \
        "update_rust_min_ver reports missing RUST_MIN_VER line"

    printf 'not a gzip archive\n' > "${tarball}"
    rc=0
    out="$(
        # shellcheck source=.scripts/update-vaultwarden.sh
        source "${SCRIPT_DIR}/update-vaultwarden.sh"
        update_rust_min_ver "${tarball}" "2.0.0" "${ebuild}" 2>&1
    )" || rc="${?}"
    assert_eq "1" "${rc}" "update_rust_min_ver fails on corrupt tarball"
    assert_contains "${out}" \
        "Error: Failed to extract rust-version from vaultwarden-2.0.0.tar.gz." \
        "update_rust_min_ver reports extraction failure"
}

test_collect_git_crate_manifest_entries_direct() {
    local work="${TMP_DIR}/vw-direct-git-crates"
    local src_stage="${work}/src-stage/vaultwarden-2.0.0"
    local tarball="${work}/vaultwarden-2.0.0.tar.gz"
    local ebuild="${work}/vaultwarden-2.0.0.ebuild"
    local out_manifest="${work}/git-crates.Manifest"
    local new_a="1111111111111111111111111111111111111111"
    local new_b="2222222222222222222222222222222222222222"
    local gh="https://github.com"
    local out entries rc=0

    mkdir --parents "${src_stage}"
    write_vaultwarden_git_crates_template "${ebuild}"
    cat > "${src_stage}/Cargo.lock" << EOF
[[package]]
name = "mimalloc"
version = "0.1.48"
source = "git+${gh}/microsoft/mimalloc#${new_a}"

[[package]]
name = "mimalloc-sys"
version = "0.1.48"
source = "git+${gh}/microsoft/mimalloc#${new_a}"

[[package]]
name = "openidconnect"
version = "4.0.0"
source = "git+${gh}/ramosbugs/openidconnect-rs#${new_b}"
EOF
    tar --create --directory="${work}/src-stage" \
        --file="${tarball}" --gzip "vaultwarden-2.0.0"

    out="$(
        # shellcheck source=.scripts/update-vaultwarden.sh
        source "${SCRIPT_DIR}/update-vaultwarden.sh"
        dist_manifest_entry() {
            local _url="${1}"
            local dest="${2}"
            local dist="${3}"
            printf 'payload-%s\n' "${dist}" > "${dest}"
            printf 'DIST %s 10 BLAKE2B aa SHA512 bb\n' "${dist}"
        }
        collect_git_crate_manifest_entries "${tarball}" "2.0.0" \
            "${ebuild}" "${work}" "${out_manifest}"
    )"
    assert_contains "${out}" \
        "Downloading mimalloc-${new_a}.gh.tar.gz to compute checksums..." \
        "collect_git_crate_manifest_entries logs mimalloc download"
    entries="$(cat "${out_manifest}")"
    assert_eq "2" \
        "$(wc --lines < "${out_manifest}" | tr --delete ' ')" \
        "collect_git_crate_manifest_entries deduplicates shared repo archive"
    assert_contains "${entries}" "DIST mimalloc-${new_a}.gh.tar.gz " \
        "collect_git_crate_manifest_entries records mimalloc entry"
    assert_contains "${entries}" "DIST openidconnect-rs-${new_b}.gh.tar.gz " \
        "collect_git_crate_manifest_entries records openidconnect entry"
    if [[ -e "${work}/mimalloc-${new_a}.gh.tar.gz" ]]; then
        fail "collect_git_crate_manifest_entries left downloaded archive"
    fi

    rc=0
    (
        # shellcheck source=.scripts/update-vaultwarden.sh
        source "${SCRIPT_DIR}/update-vaultwarden.sh"
        dist_manifest_entry() {
            printf 'partial' > "${2}"
            return 1
        }
        collect_git_crate_manifest_entries "${tarball}" "2.0.0" \
            "${ebuild}" "${work}" "${out_manifest}" >/dev/null 2>&1
    ) || rc="${?}"
    assert_eq "1" "${rc}" \
        "collect_git_crate_manifest_entries propagates download failure"
    if [[ -e "${work}/mimalloc-${new_a}.gh.tar.gz" ]]; then
        fail "collect_git_crate_manifest_entries left archive on failure"
    fi

    printf '[[package]]\nname = "vaultwarden"\nversion = "2.0.0"\n' \
        > "${src_stage}/Cargo.lock"
    tar --create --directory="${work}/src-stage" \
        --file="${tarball}" --gzip "vaultwarden-2.0.0"
    (
        # shellcheck source=.scripts/update-vaultwarden.sh
        source "${SCRIPT_DIR}/update-vaultwarden.sh"
        collect_git_crate_manifest_entries "${tarball}" "2.0.0" \
            "${ebuild}" "${work}" "${out_manifest}" >/dev/null
    )
    if [[ -s "${out_manifest}" ]]; then
        fail "collect_git_crate_manifest_entries should be empty without crates"
    fi
}

test_git_crates_unit_tests
test_update_rust_min_ver_direct
test_collect_git_crate_manifest_entries_direct
test_vaultwarden_happy_path_and_intersection
test_vaultwarden_download_failure_atomic
test_vaultwarden_pr_branch_and_local_skip
test_vaultwarden_single_quoted_rust_version
test_vaultwarden_decoy_table_and_two_part_rust_version
test_vaultwarden_rust_version_and_template_failures_atomic
test_vaultwarden_empty_tag_intersection
test_vaultwarden_git_crates_update_and_dedup
test_vaultwarden_git_crates_dropped
test_vaultwarden_git_crates_mapping_and_url_failures_atomic
test_vaultwarden_git_crates_lock_and_download_failures_atomic
echo "All update-vaultwarden tests passed."
