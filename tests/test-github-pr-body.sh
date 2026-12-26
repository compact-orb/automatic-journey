#!/usr/bin/env bash
# Offline unit tests for github-pr.sh PR body generation and size limits.

set -euo pipefail

TESTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${TESTS_DIR}/.." && pwd)"
SCRIPT_DIR="${REPO_ROOT}/.scripts"

# shellcheck source=tests/lib/assert.sh
source "${TESTS_DIR}/lib/assert.sh"
# shellcheck source=tests/lib/pr-helpers.sh
source "${TESTS_DIR}/lib/pr-helpers.sh"

TMP_DIR="$(mktemp --directory)"
trap 'rm --force --recursive "${TMP_DIR}"' EXIT

setup_pr_body_sections_repo() {
    local work="${1}"
    local repo_dir="${work}/repo"
    local ws_dir="${repo_dir}/net-vpn/windscribe-bin"
    local nc_dir="${repo_dir}/games-util/nightcap"
    local mc_dir="${repo_dir}/games-util/mcpelauncher"

    setup_pr_repo_with_mock_gh "${work}"
    mkdir --parents "${nc_dir}" "${mc_dir}"

    printf 'DIST ws-1.0.deb 10 BLAKE2B aa SHA512 bb\n' > "${ws_dir}/Manifest"
    printf 'EAPI=8\nEGIT_REPO_URI="https://example.invalid/nc.git"\n' \
        > "${nc_dir}/nightcap-1.0.0.ebuild"
    printf 'EGIT_COMMIT="1111111111111111111111111111111111111111"\n' \
        >> "${nc_dir}/nightcap-1.0.0.ebuild"
    printf 'EAPI=8\nEGIT_REPO_URI="https://example.invalid/mc.git"\n' \
        > "${mc_dir}/mcpelauncher-1.0.0.ebuild"
    printf 'EGIT_COMMIT="2222222222222222222222222222222222222222"\n' \
        >> "${mc_dir}/mcpelauncher-1.0.0.ebuild"
    printf 'DIST json-3.7.3.zip 20 BLAKE2B cc SHA512 dd\n' \
        > "${mc_dir}/Manifest"

    git -C "${repo_dir}" add --all
    git -C "${repo_dir}" commit --message="seed body tests" --quiet
    git -C "${repo_dir}" push --quiet origin main
}

setup_pr_body_limits_repo() {
    local work="${1}"
    local repo_dir="${work}/repo"
    local pkg_dir="${repo_dir}/net-mail/mail-mcp"
    local many_dir="${repo_dir}/dev-util/many-files"

    setup_pr_repo_with_mock_gh "${work}"
    mkdir --parents "${work}/tmp" "${pkg_dir}" "${many_dir}"
    printf 'EAPI=8\n' > "${pkg_dir}/mail-mcp-1.0.0.ebuild"
    printf 'EAPI=8\n' > "${many_dir}/many-files-1.0.0.ebuild"
    git -C "${repo_dir}" add --all
    git -C "${repo_dir}" commit --message="seed size limit packages" --quiet
    git -C "${repo_dir}" push --quiet origin main
}

write_large_manifest() {
    local manifest_path="${1}"
    local count="${2}"
    local hex128=""
    local i=0

    hex128="$(printf '%0128d' 0 | tr '0' 'a')"
    : > "${manifest_path}"
    for (( i = 1; i <= count; i++ )); do
        printf 'DIST crate-%03d-1.0.0.crate 12345 BLAKE2B %s SHA512 %s\n' \
            "${i}" "${hex128}" "${hex128}" >> "${manifest_path}"
    done
}

test_github_pr_body_changed_manifest() {
    local work="${TMP_DIR}/pr-body-manifest-changed"
    local repo_dir="${work}/repo"
    local bin_dir="${work}/bin"
    local body_file="${work}/pr-body.txt"
    local ws_dir="${repo_dir}/net-vpn/windscribe-bin"
    local body=""

    setup_pr_body_sections_repo "${work}"
    printf 'EAPI=8\n# updated with manifest\n' \
        > "${ws_dir}/windscribe-bin-1.0.0.ebuild"
    printf 'DIST ws-1.1.deb 12 BLAKE2B ee SHA512 ff\n' > "${ws_dir}/Manifest"

    (
        cd "${repo_dir}"
        GITHUB_REF_NAME="main" \
        GITHUB_REPOSITORY="compact-orb/automatic-journey" \
        PATH="${bin_dir}:${PATH}" \
        PR_BODY_FILE="${body_file}" \
            "${SCRIPT_DIR}/github-pr.sh" \
                --branch "auto-update/ws-manifest-changed" \
                --message "net-vpn/windscribe-bin: update to 1.1.0" \
                --target "net-vpn/windscribe-bin" >/dev/null 2>&1
    )
    body="$(cat "${body_file}")"
    assert_contains "${body}" "### Manifest Checksums" \
        "changed Manifest includes Manifest Checksums heading"
    assert_contains "${body}" "DIST ws-1.1.deb" \
        "changed Manifest includes Manifest content"
    assert_contains "${body}" "diff and checksums before merging" \
        "changed Manifest mentions checksums in review line"
}

test_github_pr_body_unchanged_manifest() {
    local work="${TMP_DIR}/pr-body-manifest-unchanged"
    local repo_dir="${work}/repo"
    local bin_dir="${work}/bin"
    local body_file="${work}/pr-body.txt"
    local ws_dir="${repo_dir}/net-vpn/windscribe-bin"
    local body=""

    setup_pr_body_sections_repo "${work}"
    printf 'EAPI=8\n# ebuild only change\n' \
        > "${ws_dir}/windscribe-bin-1.0.0.ebuild"

    (
        cd "${repo_dir}"
        GITHUB_REF_NAME="main" \
        GITHUB_REPOSITORY="compact-orb/automatic-journey" \
        PATH="${bin_dir}:${PATH}" \
        PR_BODY_FILE="${body_file}" \
            "${SCRIPT_DIR}/github-pr.sh" \
                --branch "auto-update/ws-manifest-unchanged" \
                --message "net-vpn/windscribe-bin: tweak ebuild" \
                --target "net-vpn/windscribe-bin" >/dev/null 2>&1
    )
    body="$(cat "${body_file}")"
    assert_not_contains "${body}" "### Manifest Checksums" \
        "unchanged Manifest omits Manifest Checksums heading"
    assert_not_contains "${body}" "DIST ws-1.0.deb" \
        "unchanged Manifest omits unchanged Manifest content"
    assert_not_contains "${body}" "checksums" \
        "unchanged Manifest omits checksums review text"
    assert_contains "${body}" "Review the upstream release diff before" \
        "unchanged Manifest uses neutral diff review line"
}

test_github_pr_body_git_r3_without_manifest() {
    local work="${TMP_DIR}/pr-body-git-r3"
    local repo_dir="${work}/repo"
    local bin_dir="${work}/bin"
    local body_file="${work}/pr-body.txt"
    local nc_dir="${repo_dir}/games-util/nightcap"
    local body=""

    setup_pr_body_sections_repo "${work}"
    printf 'EAPI=8\nEGIT_REPO_URI="https://example.invalid/nc.git"\n' \
        > "${nc_dir}/nightcap-1.0.0.ebuild"
    printf 'EGIT_COMMIT="3333333333333333333333333333333333333333"\n' \
        >> "${nc_dir}/nightcap-1.0.0.ebuild"

    (
        cd "${repo_dir}"
        GITHUB_REF_NAME="main" \
        GITHUB_REPOSITORY="compact-orb/automatic-journey" \
        PATH="${bin_dir}:${PATH}" \
        PR_BODY_FILE="${body_file}" \
            "${SCRIPT_DIR}/github-pr.sh" \
                --branch "auto-update/nightcap" \
                --message "games-util/nightcap: update to 1.0.0" \
                --target "games-util/nightcap" >/dev/null 2>&1
    )
    body="$(cat "${body_file}")"
    assert_not_contains "${body}" "### Manifest Checksums" \
        "git-r3 package without Manifest omits Manifest Checksums"
    assert_not_contains "${body}" "checksums" \
        "git-r3 package without Manifest omits checksums text"
    assert_contains "${body}" "### Pinned Upstream Commit" \
        "git-r3 package includes Pinned Upstream Commit heading"
    assert_contains "${body}" "3333333333333333333333333333333333333333" \
        "git-r3 package includes pinned commit SHA"
    assert_contains "${body}" "diff and pinned commit before merging" \
        "git-r3 package mentions pinned commit in review line"
}

test_github_pr_body_git_r3_with_unchanged_manifest() {
    local work="${TMP_DIR}/pr-body-git-r3-manifest"
    local repo_dir="${work}/repo"
    local bin_dir="${work}/bin"
    local body_file="${work}/pr-body.txt"
    local mc_dir="${repo_dir}/games-util/mcpelauncher"
    local body=""

    setup_pr_body_sections_repo "${work}"
    printf 'EAPI=8\nEGIT_REPO_URI="https://example.invalid/mc.git"\n' \
        > "${mc_dir}/mcpelauncher-1.0.0.ebuild"
    printf 'EGIT_COMMIT="4444444444444444444444444444444444444444"\n' \
        >> "${mc_dir}/mcpelauncher-1.0.0.ebuild"

    (
        cd "${repo_dir}"
        GITHUB_REF_NAME="main" \
        GITHUB_REPOSITORY="compact-orb/automatic-journey" \
        PATH="${bin_dir}:${PATH}" \
        PR_BODY_FILE="${body_file}" \
            "${SCRIPT_DIR}/github-pr.sh" \
                --branch "auto-update/mcpelauncher" \
                --message "games-util/mcpelauncher: update to 1.0.0" \
                --target "games-util/mcpelauncher" >/dev/null 2>&1
    )
    body="$(cat "${body_file}")"
    assert_not_contains "${body}" "### Manifest Checksums" \
        "git-r3 package with unchanged Manifest omits Manifest Checksums"
    assert_not_contains "${body}" "checksums" \
        "git-r3 package with unchanged Manifest omits checksums text"
    assert_contains "${body}" "### Pinned Upstream Commit" \
        "git-r3 package with unchanged Manifest includes pinned commit"
    assert_contains "${body}" "diff and pinned commit before merging" \
        "git-r3 package with unchanged Manifest mentions pinned commit"
}

test_github_pr_body_small_manifest_uses_body_file() {
    local work="${TMP_DIR}/pr-body-small"
    local repo_dir="${work}/repo"
    local bin_dir="${work}/bin"
    local gh_log="${work}/gh.log"
    local body_file="${work}/pr-body.txt"
    local sub_tmp="${work}/tmp"
    local pkg_dir="${repo_dir}/net-mail/mail-mcp"
    local hex128=""
    local body=""
    local gh_calls=""

    hex128="$(printf '%0128d' 0 | tr '0' 'a')"
    setup_pr_body_limits_repo "${work}"

    printf 'EAPI=8\n# small manifest update\n' \
        > "${pkg_dir}/mail-mcp-1.0.0.ebuild"
    printf 'DIST small-1.0.tar.gz 1234 BLAKE2B %s SHA512 %s\n' \
        "${hex128}" "${hex128}" > "${pkg_dir}/Manifest"
    (
        cd "${repo_dir}"
        GH_LOG="${gh_log}" \
        GITHUB_REF_NAME="main" \
        GITHUB_REPOSITORY="compact-orb/automatic-journey" \
        PATH="${bin_dir}:${PATH}" \
        PR_BODY_FILE="${body_file}" \
        TMPDIR="${sub_tmp}" \
            "${SCRIPT_DIR}/github-pr.sh" \
                --branch "auto-update/mail-mcp-small" \
                --message "net-mail/mail-mcp: small update" \
                --target "net-mail/mail-mcp" >/dev/null 2>&1
    )
    body="$(cat "${body_file}")"
    gh_calls="$(cat "${gh_log}")"
    assert_contains "${gh_calls}" "--body-file " \
        "small Manifest passes PR body via --body-file"
    assert_not_contains "${gh_calls}" "--body " \
        "small Manifest does not pass PR body via --body"
    assert_contains "${body}" "### Manifest Checksums" \
        "small Manifest includes Manifest Checksums heading"
    assert_contains "${body}" "DIST small-1.0.tar.gz" \
        "small Manifest embeds full Manifest content verbatim"
    assert_not_contains "${body}" "exceeding the inline PR body limit" \
        "small Manifest does not trigger large-Manifest summary"
    assert_eq "" "$(find "${sub_tmp}" -mindepth 1)" \
        "github-pr.sh cleans temp files including PR body file on exit"
}

test_github_pr_body_large_manifest_summarized() {
    local work="${TMP_DIR}/pr-body-large"
    local repo_dir="${work}/repo"
    local bin_dir="${work}/bin"
    local gh_log="${work}/gh.log"
    local body_file="${work}/pr-body.txt"
    local pkg_dir="${repo_dir}/net-mail/mail-mcp"
    local manifest_bytes=0
    local body=""
    local gh_calls=""

    setup_pr_body_limits_repo "${work}"
    printf 'EAPI=8\n# large manifest update\n' \
        > "${pkg_dir}/mail-mcp-1.0.0.ebuild"
    write_large_manifest "${pkg_dir}/Manifest" 410
    manifest_bytes="$(wc -c < "${pkg_dir}/Manifest" | tr -d '[:space:]')"
    if (( manifest_bytes <= 102400 )); then
        fail "test fixture Manifest should exceed 100 KiB (${manifest_bytes})"
    fi

    (
        cd "${repo_dir}"
        GH_LOG="${gh_log}" \
        GITHUB_REF_NAME="main" \
        GITHUB_REPOSITORY="compact-orb/automatic-journey" \
        PATH="${bin_dir}:${PATH}" \
        PR_BODY_FILE="${body_file}" \
            "${SCRIPT_DIR}/github-pr.sh" \
                --branch "auto-update/mail-mcp-large" \
                --message "net-mail/mail-mcp: update to 1.1.0" \
                --target "net-mail/mail-mcp" >/dev/null 2>&1
    )
    body="$(cat "${body_file}")"
    gh_calls="$(cat "${gh_log}")"
    if (( ${#body} >= 65536 )); then
        fail "large Manifest PR body (${#body} chars) exceeds GitHub limit"
    fi
    assert_contains "${gh_calls}" "pr create" \
        "large Manifest invokes gh pr create"
    assert_contains "${gh_calls}" "--body-file " \
        "large Manifest passes body via --body-file to gh pr create"
    assert_not_contains "${gh_calls}" "--body " \
        "large Manifest does not pass --body to gh pr create"
    assert_contains "${body}" "### Manifest Checksums" \
        "large Manifest includes Manifest Checksums heading"
    assert_contains "${body}" "410 entries (${manifest_bytes} bytes)" \
        "large Manifest reports entry count and byte size"
    assert_contains "${body}" "Review the full \`net-mail/mail-mcp/Manifest\`" \
        "large Manifest directs reviewers to PR diff"
    assert_contains "${body}" "diff and checksums before merging" \
        "large Manifest retains checksum review line"
    assert_not_contains "${body}" "DIST crate-001-1.0.0.crate" \
        "large Manifest omits verbatim checksum dump"
}

test_github_pr_body_large_manifest_edit_uses_body_file() {
    local work="${TMP_DIR}/pr-body-large-edit"
    local repo_dir="${work}/repo"
    local bin_dir="${work}/bin"
    local gh_log="${work}/gh.log"
    local body_file="${work}/pr-body.txt"
    local pkg_dir="${repo_dir}/net-mail/mail-mcp"
    local body=""
    local gh_calls=""

    setup_pr_body_limits_repo "${work}"
    printf 'EAPI=8\n# large manifest update\n' \
        > "${pkg_dir}/mail-mcp-1.0.0.ebuild"
    write_large_manifest "${pkg_dir}/Manifest" 411

    (
        cd "${repo_dir}"
        GH_LOG="${gh_log}" \
        GITHUB_REF_NAME="main" \
        GITHUB_REPOSITORY="compact-orb/automatic-journey" \
        MOCK_GH_PR_OUT="99" \
        PATH="${bin_dir}:${PATH}" \
        PR_BODY_FILE="${body_file}" \
            "${SCRIPT_DIR}/github-pr.sh" \
                --branch "auto-update/mail-mcp-large" \
                --message "net-mail/mail-mcp: update to 1.1.1" \
                --target "net-mail/mail-mcp" >/dev/null 2>&1
    )
    body="$(cat "${body_file}")"
    gh_calls="$(cat "${gh_log}")"
    if (( ${#body} >= 65536 )); then
        fail "large Manifest PR edit body (${#body} chars) exceeds limit"
    fi
    assert_contains "${gh_calls}" "pr edit 99" \
        "large Manifest update invokes gh pr edit"
    assert_contains "${gh_calls}" "--body-file " \
        "large Manifest update passes body via --body-file to gh pr edit"
    assert_not_contains "${gh_calls}" "--body " \
        "large Manifest update does not pass --body to gh pr edit"
    assert_contains "${body}" "411 entries" \
        "large Manifest update reflects updated entry count"
}

test_github_pr_body_hard_cap_truncation() {
    local work="${TMP_DIR}/pr-body-hard-cap"
    local repo_dir="${work}/repo"
    local bin_dir="${work}/bin"
    local gh_log="${work}/gh.log"
    local body_file="${work}/pr-body.txt"
    local many_dir="${repo_dir}/dev-util/many-files"
    local body=""

    setup_pr_body_limits_repo "${work}"
    python3 - "${many_dir}" << 'EOF'
import os
import sys

base = sys.argv[1]
files_dir = os.path.join(base, "files")
os.makedirs(files_dir, exist_ok=True)
for idx in range(1100):
    name = f"patch-{idx:04d}-" + ("x" * 40) + ".patch"
    with open(os.path.join(files_dir, name), "w", encoding="utf-8") as fh:
        fh.write("x\n")
EOF
    (
        cd "${repo_dir}"
        GH_LOG="${gh_log}" \
        GITHUB_REF_NAME="main" \
        GITHUB_REPOSITORY="compact-orb/automatic-journey" \
        PATH="${bin_dir}:${PATH}" \
        PR_BODY_FILE="${body_file}" \
            "${SCRIPT_DIR}/github-pr.sh" \
                --branch "auto-update/many-files" \
                --message "dev-util/many-files: bulk update" \
                --target "dev-util/many-files" >/dev/null 2>&1
    )
    body="$(cat "${body_file}")"
    if (( ${#body} >= 65536 )); then
        fail "extreme PR body (${#body} chars) exceeds GitHub 65536 limit"
    fi
    assert_contains "${body}" "truncated to fit GitHub PR body limit" \
        "extreme PR body includes truncation notice"
}

test_github_pr_body_changed_manifest
test_github_pr_body_unchanged_manifest
test_github_pr_body_git_r3_without_manifest
test_github_pr_body_git_r3_with_unchanged_manifest
test_github_pr_body_small_manifest_uses_body_file
test_github_pr_body_large_manifest_summarized
test_github_pr_body_large_manifest_edit_uses_body_file
test_github_pr_body_hard_cap_truncation
echo "All github-pr body tests passed."
