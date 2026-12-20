#!/usr/bin/env bash
# Offline unit tests for automatic-journey .scripts/ helpers.

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMP_DIR="$(mktemp --directory)"
trap 'rm --force --recursive "${TMP_DIR}"' EXIT

PASS_COUNT=0

pass() {
    PASS_COUNT=$(( PASS_COUNT + 1 ))
    printf 'PASS: %s\n' "${1}"
}

fail() {
    printf 'FAIL: %s\n' "${1}" >&2
    exit 1
}

test_lib_net_retry_and_curl() {
    local mock_bin="${TMP_DIR}/bin-net"
    local state_file="${TMP_DIR}/git-attempts"
    local curl_args="${TMP_DIR}/curl-args"
    mkdir --parents "${mock_bin}"

    cat << EOF > "${mock_bin}/curl"
#!/usr/bin/env bash
printf '%s\n' "\${@}" > "${curl_args}"
EOF
    cat << EOF > "${mock_bin}/git"
#!/usr/bin/env bash
count=0
if [[ -f "${state_file}" ]]; then
    count="\$(cat "${state_file}")"
fi
count=\$(( count + 1 ))
printf '%s\n' "\${count}" > "${state_file}"
if (( count < 2 )); then
    exit 128
fi
printf 'deadbeef\trefs/heads/main\n'
EOF
    chmod +x "${mock_bin}/curl" "${mock_bin}/git"

    local out
    out="$(
        PATH="${mock_bin}:${PATH}" \
        NET_RETRY_DELAY=0 \
        NET_GIT_RETRIES=3 \
        bash -c '
            source "'"${REPO_ROOT}"'/.scripts/lib-net.sh"
            net_curl "https://example.invalid/file"
            net_git_ls_remote "https://example.invalid/repo.git" HEAD
        ' 2>/dev/null
    )"
    if [[ "${out}" != *"deadbeef"* ]]; then
        fail "net_git_ls_remote did not return mocked ref after retry"
    fi
    if [[ "$(cat "${state_file}")" != "2" ]]; then
        fail "net_git_ls_remote expected 2 attempts, got $(cat "${state_file}")"
    fi
    if ! grep --fixed-strings --quiet -- "--retry-all-errors" \
        "${curl_args}"; then
        fail "net_curl missing --retry-all-errors flag"
    fi
    pass "lib-net.sh net_curl flags and net_git_ls_remote retry"
}

test_github_pr_validation() {
    if "${REPO_ROOT}/.scripts/github-pr.sh" \
        --branch main \
        --message "test" \
        --target "www-client/google-chrome" >/dev/null 2>&1; then
        fail "github-pr.sh should reject main as PR head branch"
    fi

    if "${REPO_ROOT}/.scripts/github-pr.sh" \
        --base release \
        --branch release \
        --message "test" \
        --target "www-client/google-chrome" >/dev/null 2>&1; then
        fail "github-pr.sh should reject PR head matching --base"
    fi

    if "${REPO_ROOT}/.scripts/github-pr.sh" \
        --branch auto-update/test >/dev/null 2>&1; then
        fail "github-pr.sh should require --message and --target"
    fi

    local repo_dir="${TMP_DIR}/clean-repo"
    mkdir --parents "${repo_dir}/pkg"
    git -C "${repo_dir}" init --quiet
    git -C "${repo_dir}" config user.name "Test"
    git -C "${repo_dir}" config user.email "test@example.invalid"
    printf 'placeholder\n' > "${repo_dir}/pkg/file.txt"
    git -C "${repo_dir}" add pkg/file.txt
    git -C "${repo_dir}" commit --message "init" --quiet

    local msg
    msg="$(
        cd "${repo_dir}"
        "${REPO_ROOT}/.scripts/github-pr.sh" \
            --branch auto-update/pkg \
            --message "pkg: update" \
            --target pkg
    )"
    if [[ "${msg}" != "No changes in pkg." ]]; then
        fail "github-pr.sh clean tree output mismatch: ${msg}"
    fi
    pass "github-pr.sh validation and clean-tree no-op"
}

test_update_chrome_offline_render() {
    local mock_bin="${TMP_DIR}/bin-chrome"
    local upstream_dir="${TMP_DIR}/upstream-chrome"
    local overlay_dir="${TMP_DIR}/overlay-chrome"
    mkdir --parents "${mock_bin}" "${upstream_dir}" "${overlay_dir}"

    cat << 'EOF' > "${mock_bin}/curl"
#!/usr/bin/env bash
out=""
while (( ${#} > 0 )); do
    case "${1}" in
        --output)
            out="${2}"
            shift 2
            ;;
        *)
            shift
            ;;
    esac
done
if [[ -n "${out}" ]]; then
    printf 'mock-widevine-binary\n' > "${out}"
fi
EOF
    chmod +x "${mock_bin}/curl"

    cat << 'EOF' > "${upstream_dir}/metadata.xml"
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE pkgmetadata SYSTEM "https://www.gentoo.org/dtd/metadata.dtd">
<pkgmetadata>
	<maintainer type="project">
		<email>chromium@gentoo.org</email>
		<name>Chromium in Gentoo Project</name>
	</maintainer>
</pkgmetadata>
EOF

    cat << 'EOF' > "${upstream_dir}/google-chrome-130.0.6723.58.ebuild"
# Copyright 2026 Gentoo Authors
EAPI=8

KEYWORDS="-* ~amd64"
SRC_URI="
	https://dl.google.com/linux/chrome/deb/pool/main/g/${MY_PN}/${MY_P}_amd64.deb
"

pkg_nofetch() {
	eerror "Please wait 24 hours and sync your tree before reporting."
}

pkg_pretend() {
	# Protect against people using autounmask overzealously
	use amd64 || use arm64 || die "${PN} only works on (amd64, arm64)."
}

src_install() {
	echo "upstream"
}
EOF

    printf 'DIST google-chrome-stable_130.0.6723.58-1_amd64.deb 1024 %s\n' \
        "BLAKE2B deadbeef SHA512 cafebabe" > "${upstream_dir}/Manifest"

    PATH="${mock_bin}:${PATH}" \
        "${REPO_ROOT}/.scripts/update-chrome.sh" \
        "${upstream_dir}" \
        "${overlay_dir}" \
        "https://example.invalid/libwidevinecdm.so" >/dev/null

    local rendered="${overlay_dir}/google-chrome-130.0.6723.58.ebuild"
    if [[ ! -f "${rendered}" ]]; then
        fail "update-chrome.sh did not write rendered ebuild"
    fi
    bash -n "${rendered}"

    if grep --fixed-strings --quiet "CHROME_OS_UA" "${rendered}"; then
        fail "rendered ebuild still references undefined CHROME_OS_UA"
    fi
    if ! grep --fixed-strings --quiet 'CHROME_USER_AGENT="${chrome_ua}"' \
        "${rendered}"; then
        fail "rendered ebuild missing CHROME_USER_AGENT definition"
    fi
    if ! grep --fixed-strings --quiet 'Chrome/${PV%%.*}.0.0.0' \
        "${rendered}"; then
        fail "rendered ebuild missing Chrome PV expansion"
    fi
    if ! grep --fixed-strings --quiet 'KEYWORDS="-* amd64"' "${rendered}"; then
        fail "rendered ebuild missing rewritten KEYWORDS"
    fi
    if ! grep --fixed-strings --quiet 'sync the automatic-journey overlay' \
        "${rendered}"; then
        fail "rendered ebuild missing rewritten pkg_nofetch"
    fi
    if grep --fixed-strings --quiet 'arm64' "${rendered}" ||
        ! grep --fixed-strings --quiet \
            'use amd64 || die "${PN} only works on amd64."' "${rendered}"; then
        fail "rendered ebuild missing amd64-only pkg_pretend"
    fi
    if grep --fixed-strings --quiet 'chromium@gentoo.org' \
        "${overlay_dir}/metadata.xml" ||
        ! grep --fixed-strings --quiet \
            '<email>compact-orb@compact-orb.ovh</email>' \
            "${overlay_dir}/metadata.xml" ||
        ! grep --fixed-strings --quiet '<name>Compact Orb</name>' \
            "${overlay_dir}/metadata.xml"; then
        fail "rendered metadata.xml missing Compact Orb maintainer"
    fi
    if ! grep --fixed-strings --quiet "DIST libwidevinecdm.so " \
        "${overlay_dir}/Manifest"; then
        fail "update-chrome.sh did not record libwidevinecdm.so in Manifest"
    fi

    local rerun_out
    rerun_out="$(
        PATH="${mock_bin}:${PATH}" \
            "${REPO_ROOT}/.scripts/update-chrome.sh" \
            "${upstream_dir}" \
            "${overlay_dir}" \
            "https://example.invalid/libwidevinecdm.so"
    )"
    if [[ "${rerun_out}" != "Google Chrome is already up to date." ]]; then
        fail "update-chrome.sh did not early-exit on unchanged rerun"
    fi

    local bad_upstream="${TMP_DIR}/upstream-chrome-bad"
    mkdir --parents "${bad_upstream}"
    cp "${upstream_dir}/Manifest" \
        "${upstream_dir}/google-chrome-130.0.6723.58.ebuild" \
        "${bad_upstream}/"
    printf '<?xml version="1.0" encoding="UTF-8"?>\n<pkgmetadata/>\n' \
        > "${bad_upstream}/metadata.xml"
    if PATH="${mock_bin}:${PATH}" \
        "${REPO_ROOT}/.scripts/update-chrome.sh" \
        "${bad_upstream}" \
        "${overlay_dir}" \
        "https://example.invalid/libwidevinecdm.so" >/dev/null 2>&1; then
        fail "update-chrome.sh should fail fast on missing maintainer block"
    fi
    pass "update-chrome.sh offline render, rewrites, and idempotency"
}

test_scripts_help_flag() {
    local -a scripts=(
        "check-chrome-upstream.sh"
        "fetch-chrome-tree.sh"
        "github-commit.sh"
        "github-pr.sh"
        "update-amneziawg-modules.sh"
        "update-chrome.sh"
        "update-mcpelauncher.sh"
        "update-nightcap.sh"
        "update-windscribe.sh"
    )
    local script
    local out
    for script in "${scripts[@]}"; do
        out="$("${REPO_ROOT}/.scripts/${script}" --help)" || \
            fail "${script} --help exited non-zero"
        if ! grep --fixed-strings --quiet "Usage:" <<< "${out}"; then
            fail "${script} --help did not print Usage: to stdout"
        fi
        if grep --fixed-strings --quiet "Invalid version format" \
            <<< "${out}"; then
            fail "${script} --help misparsed --help as a version"
        fi
    done
    pass "all ${#scripts[@]} overlay scripts support --help"
}

test_lib_net_retry_and_curl
test_github_pr_validation
test_update_chrome_offline_render
test_scripts_help_flag
printf 'All %d tests passed.\n' "${PASS_COUNT}"
