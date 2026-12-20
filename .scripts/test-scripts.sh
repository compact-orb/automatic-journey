#!/usr/bin/env bash
# Offline test suite for overlay automation scripts.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REAL_GIT="$(command -v git)"

tmp_dir="$(mktemp --directory)"
trap 'rm --force --recursive "${tmp_dir}"' EXIT

fail() {
    printf 'FAIL: %s\n' "${1}" >&2
    exit 1
}

assert_eq() {
    local expected="${1}"
    local actual="${2}"
    local label="${3}"

    if [[ "${expected}" != "${actual}" ]]; then
        printf 'FAIL (%s): expected %q, got %q\n' \
            "${label}" "${expected}" "${actual}" >&2
        exit 1
    fi
}

assert_contains() {
    local haystack="${1}"
    local needle="${2}"
    local label="${3}"

    if ! grep --fixed-strings --quiet -- "${needle}" <<< "${haystack}"; then
        printf 'FAIL (%s): expected output to contain %q\n' \
            "${label}" "${needle}" >&2
        printf 'Output was:\n%s\n' "${haystack}" >&2
        exit 1
    fi
}

assert_not_contains() {
    local haystack="${1}"
    local needle="${2}"
    local label="${3}"

    if grep --fixed-strings --quiet -- "${needle}" <<< "${haystack}"; then
        printf 'FAIL (%s): unexpected %q in output\n' \
            "${label}" "${needle}" >&2
        printf 'Output was:\n%s\n' "${haystack}" >&2
        exit 1
    fi
}

expected_dist_line() {
    local file_path="${1}"
    local dist_name="${2}"
    local size
    local b2
    local sha512

    size="$(stat --format=%s "${file_path}")"
    b2="$(b2sum "${file_path}" | awk '{print $1}')"
    sha512="$(sha512sum "${file_path}" | awk '{print $1}')"
    printf 'DIST %s %s BLAKE2B %s SHA512 %s\n' \
        "${dist_name}" "${size}" "${b2}" "${sha512}"
}

init_test_repo() {
    local repo_dir="${1}"

    mkdir --parents "${repo_dir}"
    git -C "${repo_dir}" init --initial-branch=main --quiet
    git -C "${repo_dir}" config user.name "Test Maintainer"
    git -C "${repo_dir}" config user.email "test@example.invalid"
}

test_syntax_all_scripts() {
    local script
    local count=0

    for script in "${SCRIPT_DIR}"/*.sh; do
        [[ -f "${script}" ]] || continue
        bash -n "${script}"
        count=$((count + 1))
    done

    if (( count == 0 )); then
        fail "no scripts found in ${SCRIPT_DIR}"
    fi
}

test_github_pr_missing_option_values() {
    local flag
    local output
    local rc

    for flag in --base --branch --message --target; do
        rc=0
        output="$("${SCRIPT_DIR}/github-pr.sh" "${flag}" 2>&1)" || rc="${?}"
        assert_eq "1" "${rc}" "github-pr.sh ${flag} missing value exit"
        assert_contains "${output}" "${flag}" \
            "github-pr.sh ${flag} mentions flag"
        assert_contains "${output}" "Usage:" \
            "github-pr.sh ${flag} prints usage"
        assert_not_contains "${output}" "unbound variable" \
            "github-pr.sh ${flag} no unbound variable"
    done
}

test_github_pr_protected_branch_and_happy_path() {
    local output
    local rc=0

    output="$("${SCRIPT_DIR}/github-pr.sh" \
        --branch main \
        --message "test update" \
        --target net-vpn/windscribe-bin 2>&1)" || rc="${?}"
    assert_eq "1" "${rc}" "github-pr.sh refuses main branch"
    assert_contains "${output}" "protected branch" \
        "github-pr.sh protected main message"

    rc=0
    output="$("${SCRIPT_DIR}/github-pr.sh" \
        --base release \
        --branch release \
        --message "test update" \
        --target net-vpn/windscribe-bin 2>&1)" || rc="${?}"
    assert_eq "1" "${rc}" "github-pr.sh refuses branch matching base"
    assert_contains "${output}" "protected branch" \
        "github-pr.sh protected base message"

    local work="${tmp_dir}/pr-happy"
    local origin_dir="${work}/origin.git"
    local repo_dir="${work}/repo"
    local bin_dir="${work}/bin"
    local gh_log="${work}/gh.log"

    mkdir --parents "${origin_dir}" "${bin_dir}"
    git -C "${origin_dir}" init --bare --initial-branch=main --quiet
    init_test_repo "${repo_dir}"
    mkdir --parents "${repo_dir}/net-vpn/windscribe-bin"
    printf 'EAPI=8\n' \
        > "${repo_dir}/net-vpn/windscribe-bin/windscribe-bin-1.0.0.ebuild"
    git -C "${repo_dir}" add --all
    git -C "${repo_dir}" commit --message="initial" --quiet
    git -C "${repo_dir}" remote add origin "${origin_dir}"
    git -C "${repo_dir}" push --quiet origin main

    printf 'EAPI=8\n# updated\n' \
        > "${repo_dir}/net-vpn/windscribe-bin/windscribe-bin-1.0.0.ebuild"

    cat << 'EOF' > "${bin_dir}/gh"
#!/usr/bin/env bash
set -euo pipefail
printf '%s\n' "${*}" >> "${GH_LOG}"
if [[ "${1:-}" == "pr" && "${2:-}" == "list" ]]; then
    exit 0
fi
exit 0
EOF
    chmod +x "${bin_dir}/gh"

    (
        cd "${repo_dir}"
        GH_LOG="${gh_log}" \
        GITHUB_REF_NAME="main" \
        GITHUB_REPOSITORY="compact-orb/automatic-journey" \
        PATH="${bin_dir}:${PATH}" \
            "${SCRIPT_DIR}/github-pr.sh" \
                --branch "auto-update/windscribe-bin" \
                --message "net-vpn/windscribe-bin: update to 1.0.0" \
                --target "net-vpn/windscribe-bin" >/dev/null 2>&1
    )

    if ! git -C "${origin_dir}" rev-parse --quiet --verify \
        "refs/heads/auto-update/windscribe-bin" >/dev/null; then
        fail "github-pr.sh did not push update branch to origin"
    fi

    local gh_calls
    gh_calls="$(cat "${gh_log}")"
    assert_contains "${gh_calls}" "pr create" \
        "github-pr.sh invokes gh pr create"
}

test_github_pr_ephemeral_git_auth() {
    local work="${tmp_dir}/pr-ephemeral-auth"
    local origin_dir="${work}/origin.git"
    local repo_dir="${work}/repo"
    local bin_dir="${work}/bin"
    local git_auth_log="${work}/git-auth.log"
    local token="ghs_test_ephemeral_token_value"
    local expected_b64
    local output

    expected_b64="$(printf 'x-access-token:%s' "${token}" | base64 --wrap=0)"

    mkdir --parents "${origin_dir}" "${bin_dir}"
    git -C "${origin_dir}" init --bare --initial-branch=main --quiet
    init_test_repo "${repo_dir}"
    mkdir --parents "${repo_dir}/net-vpn/windscribe-bin"
    printf 'EAPI=8\n' \
        > "${repo_dir}/net-vpn/windscribe-bin/windscribe-bin-1.0.0.ebuild"
    git -C "${repo_dir}" add --all
    git -C "${repo_dir}" commit --message="initial" --quiet
    git -C "${repo_dir}" remote add origin "${origin_dir}"
    git -C "${repo_dir}" push --quiet origin main

    printf 'EAPI=8\n# updated with auth\n' \
        > "${repo_dir}/net-vpn/windscribe-bin/windscribe-bin-1.0.0.ebuild"

    cat << 'EOF' > "${bin_dir}/gh"
#!/usr/bin/env bash
set -euo pipefail
exit 0
EOF
    chmod +x "${bin_dir}/gh"

    cat << EOF > "${bin_dir}/git"
#!/usr/bin/env bash
set -euo pipefail
if [[ "\${1:-}" == "fetch" || "\${1:-}" == "push" ]]; then
    printf '%s|prompt=%s|count=%s|key=%s|val=%s\n' \
        "\${1}" \
        "\${GIT_TERMINAL_PROMPT:-}" \
        "\${GIT_CONFIG_COUNT:-}" \
        "\${GIT_CONFIG_KEY_0:-}" \
        "\${GIT_CONFIG_VALUE_0:-}" >> "\${GIT_AUTH_LOG}"
fi
exec "${REAL_GIT}" "\${@}"
EOF
    chmod +x "${bin_dir}/git"

    output="$(
        cd "${repo_dir}"
        GH_TOKEN="${token}" \
        GIT_AUTH_LOG="${git_auth_log}" \
        GITHUB_REF_NAME="main" \
        GITHUB_REPOSITORY="compact-orb/automatic-journey" \
        PATH="${bin_dir}:${PATH}" \
            "${SCRIPT_DIR}/github-pr.sh" \
                --branch "auto-update/windscribe-bin" \
                --message "net-vpn/windscribe-bin: update to 1.0.0" \
                --target "net-vpn/windscribe-bin" 2>&1
    )"

    local auth_log_contents
    auth_log_contents="$(cat "${git_auth_log}")"
    local expected_fetch="fetch|prompt=0|count=1|"
    expected_fetch+="key=http.https://github.com/.extraheader|"
    expected_fetch+="val=AUTHORIZATION: basic ${expected_b64}"
    local expected_push="push|prompt=0|count=1|"
    expected_push+="key=http.https://github.com/.extraheader|"
    expected_push+="val=AUTHORIZATION: basic ${expected_b64}"

    assert_contains "${auth_log_contents}" "${expected_fetch}" \
        "github-pr.sh passes ephemeral auth to git fetch"
    assert_contains "${auth_log_contents}" "${expected_push}" \
        "github-pr.sh passes ephemeral auth to git push"

    local git_config_contents
    git_config_contents="$(cat "${repo_dir}/.git/config")"
    assert_not_contains "${git_config_contents}" "extraheader" \
        ".git/config must not persist extraheader"
    assert_not_contains "${git_config_contents}" "${token}" \
        ".git/config must not persist GH_TOKEN"
    assert_not_contains "${git_config_contents}" "${expected_b64}" \
        ".git/config must not persist base64 auth"

    assert_not_contains "${output}" "${token}" \
        "github-pr.sh output must not log GH_TOKEN"
    assert_not_contains "${output}" "${expected_b64}" \
        "github-pr.sh output must not log base64 auth"
}

test_github_commit_verified_upstream() {
    local work="${tmp_dir}/commit-test"
    local repo_dir="${work}/repo"
    local bin_dir="${work}/bin"
    local graphql_file="${work}/graphql.json"
    local output
    local rc=0

    mkdir --parents "${bin_dir}"
    init_test_repo "${repo_dir}"
    mkdir --parents "${repo_dir}/www-client/google-chrome"
    printf 'EAPI=8\n' \
        > "${repo_dir}/www-client/google-chrome/google-chrome-1.0.ebuild"
    git -C "${repo_dir}" add --all
    git -C "${repo_dir}" commit --message="initial" --quiet

    printf 'EAPI=8\n# bumped\n' \
        > "${repo_dir}/www-client/google-chrome/google-chrome-1.0.ebuild"

    output="$(
        cd "${repo_dir}"
        GITHUB_REF_NAME="main" \
            "${SCRIPT_DIR}/github-commit.sh" \
                "www-client/google-chrome" \
                "www-client/google-chrome: update" 2>&1
    )" || rc="${?}"
    assert_eq "1" "${rc}" "github-commit.sh refuses main without flag"
    assert_contains "${output}" "--verified-upstream" \
        "github-commit.sh mentions --verified-upstream"

    cat << 'EOF' > "${bin_dir}/gh"
#!/usr/bin/env bash
set -euo pipefail
if [[ "${1:-}" == "api" && "${2:-}" == "graphql" ]]; then
    cat > "${GRAPHQL_OUT}"
    printf '{"data":{"createCommitOnBranch":{"commit":{"oid":"abc"}}}}\n'
    exit 0
fi
exit 1
EOF
    chmod +x "${bin_dir}/gh"

    (
        cd "${repo_dir}"
        GITHUB_REF_NAME="main" \
        GITHUB_REPOSITORY="compact-orb/automatic-journey" \
        GRAPHQL_OUT="${graphql_file}" \
        PATH="${bin_dir}:${PATH}" \
            "${SCRIPT_DIR}/github-commit.sh" \
                --verified-upstream \
                "www-client/google-chrome" \
                "www-client/google-chrome: update" >/dev/null
    )

    local payload_branch
    payload_branch="$(jq --raw-output '.variables.input.branch.branchName' \
        "${graphql_file}")"
    assert_eq "main" "${payload_branch}" \
        "github-commit.sh GraphQL branchName"
}

setup_mock_updater_repo() {
    local dest="${1}"
    local updater="${2}"

    mkdir --parents "${dest}/.scripts"
    cp "${SCRIPT_DIR}/lib-net.sh" \
        "${SCRIPT_DIR}/ebuild-common.sh" \
        "${SCRIPT_DIR}/lib-pr-branch.sh" \
        "${SCRIPT_DIR}/${updater}" \
        "${dest}/.scripts/"
}

test_windscribe_atomicity_and_happy_path() {
    local work="${tmp_dir}/windscribe-test"
    local repo_dir="${work}/repo"
    local pkg_dir="${repo_dir}/net-vpn/windscribe-bin"
    local bin_dir="${work}/bin"
    local fixtures_dir="${work}/fixtures"
    local old_ebuild="${pkg_dir}/windscribe-bin-1.0.0.ebuild"
    local new_ebuild="${pkg_dir}/windscribe-bin-2.0.0.ebuild"
    local manifest="${pkg_dir}/Manifest"
    local orig_manifest="${work}/Manifest.orig"
    local rc=0

    setup_mock_updater_repo "${repo_dir}" "update-windscribe.sh"
    mkdir --parents "${pkg_dir}" "${bin_dir}" "${fixtures_dir}"

    printf 'EAPI=8\n# windscribe template\n' > "${old_ebuild}"
    printf 'DIST windscribe_1.0.0_amd64.deb 10 BLAKE2B aa SHA512 bb\n' \
        > "${manifest}"
    cp "${manifest}" "${orig_manifest}"

    printf 'windscribe-amd64-payload\n' \
        > "${fixtures_dir}/windscribe_2.0.0_amd64.deb"
    printf 'windscribe-arm64-payload\n' \
        > "${fixtures_dir}/windscribe_2.0.0_arm64.deb"

    cat << 'EOF' > "${bin_dir}/curl"
#!/usr/bin/env bash
set -euo pipefail
out=""
url=""
while (( ${#} > 0 )); do
    case "${1}" in
        --output)
            out="${2}"
            shift 2
            ;;
        --connect-timeout|--header|--max-time|--retry|--retry-delay)
            shift 2
            ;;
        -*)
            shift
            ;;
        *)
            url="${1}"
            shift
            ;;
    esac
done
file_name="${url##*/}"
if [[ "${CURL_FAIL_ON:-}" == "${file_name}" ]]; then
    exit 22
fi
cp "${FIXTURES_DIR}/${file_name}" "${out}"
EOF
    chmod +x "${bin_dir}/curl"

    # Mid-run failure: amd64 succeeds, arm64 fails
    CURL_FAIL_ON="windscribe_2.0.0_arm64.deb" \
    FIXTURES_DIR="${fixtures_dir}" \
    NET_CURL_RETRIES=0 \
    NET_RETRY_DELAY=0 \
    PATH="${bin_dir}:${PATH}" \
        "${repo_dir}/.scripts/update-windscribe.sh" "2.0.0" \
        >/dev/null 2>&1 || rc="${?}"

    if (( rc == 0 )); then
        fail "update-windscribe.sh should exit non-zero on download failure"
    fi
    if [[ ! -f "${old_ebuild}" ]]; then
        fail "update-windscribe.sh removed old ebuild on download failure"
    fi
    if [[ -e "${new_ebuild}" ]]; then
        fail "update-windscribe.sh created new ebuild on download failure"
    fi
    if ! cmp --quiet "${orig_manifest}" "${manifest}"; then
        fail "update-windscribe.sh modified Manifest on download failure"
    fi

    # Happy path with local mock fixtures
    FIXTURES_DIR="${fixtures_dir}" \
    NET_CURL_RETRIES=0 \
    NET_RETRY_DELAY=0 \
    PATH="${bin_dir}:${PATH}" \
        "${repo_dir}/.scripts/update-windscribe.sh" "2.0.0" >/dev/null

    if [[ -e "${old_ebuild}" ]]; then
        fail "update-windscribe.sh did not remove old ebuild on success"
    fi
    if [[ ! -f "${new_ebuild}" ]]; then
        fail "update-windscribe.sh did not create new ebuild on success"
    fi

    local expected_manifest="${work}/Manifest.expected"
    {
        expected_dist_line "${fixtures_dir}/windscribe_2.0.0_amd64.deb" \
            "windscribe_2.0.0_amd64.deb"
        expected_dist_line "${fixtures_dir}/windscribe_2.0.0_arm64.deb" \
            "windscribe_2.0.0_arm64.deb"
    } | sort --unique > "${expected_manifest}"

    if ! cmp --quiet "${expected_manifest}" "${manifest}"; then
        fail "update-windscribe.sh produced unexpected Manifest contents"
    fi
}

test_amneziawg_atomicity_and_happy_path() {
    local work="${tmp_dir}/amneziawg-test"
    local repo_dir="${work}/repo"
    local pkg_dir="${repo_dir}/net-vpn/amneziawg-modules"
    local bin_dir="${work}/bin"
    local fixtures_dir="${work}/fixtures"
    local old_ebuild="${pkg_dir}/amneziawg-modules-1.0.0.ebuild"
    local new_ebuild="${pkg_dir}/amneziawg-modules-2.0.0_p1.ebuild"
    local manifest="${pkg_dir}/Manifest"
    local orig_manifest="${work}/Manifest.orig"
    local rc=0

    setup_mock_updater_repo "${repo_dir}" "update-amneziawg-modules.sh"
    mkdir --parents "${pkg_dir}" "${bin_dir}" "${fixtures_dir}"

    printf 'EAPI=8\n# amneziawg template\n' > "${old_ebuild}"
    printf 'DIST amneziawg-modules-1.0.0.tar.gz 10 BLAKE2B aa SHA512 bb\n' \
        > "${manifest}"
    cp "${manifest}" "${orig_manifest}"

    printf 'amneziawg-tarball-payload\n' > "${fixtures_dir}/v2.0.0-1.tar.gz"

    cat << 'EOF' > "${bin_dir}/curl"
#!/usr/bin/env bash
set -euo pipefail
out=""
url=""
while (( ${#} > 0 )); do
    case "${1}" in
        --output)
            out="${2}"
            shift 2
            ;;
        --connect-timeout|--header|--max-time|--retry|--retry-delay)
            shift 2
            ;;
        -*)
            shift
            ;;
        *)
            url="${1}"
            shift
            ;;
    esac
done
if [[ "${CURL_SHOULD_FAIL:-0}" == "1" ]]; then
    exit 22
fi
file_name="${url##*/}"
cp "${FIXTURES_DIR}/${file_name}" "${out}"
EOF
    chmod +x "${bin_dir}/curl"

    cat << EOF > "${bin_dir}/git"
#!/usr/bin/env bash
set -euo pipefail
if [[ "\${1:-}" == "ls-remote" ]]; then
    printf 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\trefs/tags/v2.0.0-1\n'
    exit 0
fi
exec "${REAL_GIT}" "\${@}"
EOF
    chmod +x "${bin_dir}/git"

    # Failure path: curl fails
    CURL_SHOULD_FAIL=1 \
    FIXTURES_DIR="${fixtures_dir}" \
    NET_CURL_RETRIES=0 \
    NET_RETRY_DELAY=0 \
    PATH="${bin_dir}:${PATH}" \
        "${repo_dir}/.scripts/update-amneziawg-modules.sh" "v2.0.0-1" \
        >/dev/null 2>&1 || rc="${?}"

    if (( rc == 0 )); then
        fail "update-amneziawg-modules.sh should fail when curl fails"
    fi
    if [[ ! -f "${old_ebuild}" ]]; then
        fail "update-amneziawg-modules.sh removed old ebuild on failure"
    fi
    if [[ -e "${new_ebuild}" ]]; then
        fail "update-amneziawg-modules.sh created new ebuild on failure"
    fi
    if ! cmp --quiet "${orig_manifest}" "${manifest}"; then
        fail "update-amneziawg-modules.sh modified Manifest on failure"
    fi

    # Happy path using stubbed git ls-remote and local tarball fixture
    CURL_SHOULD_FAIL=0 \
    FIXTURES_DIR="${fixtures_dir}" \
    NET_CURL_RETRIES=0 \
    NET_GIT_RETRIES=1 \
    NET_RETRY_DELAY=0 \
    PATH="${bin_dir}:${PATH}" \
        "${repo_dir}/.scripts/update-amneziawg-modules.sh" >/dev/null

    if [[ -e "${old_ebuild}" ]]; then
        fail "update-amneziawg-modules.sh did not remove old ebuild"
    fi
    if [[ ! -f "${new_ebuild}" ]]; then
        fail "update-amneziawg-modules.sh did not create new ebuild"
    fi

    local expected_manifest="${work}/Manifest.expected"
    expected_dist_line "${fixtures_dir}/v2.0.0-1.tar.gz" \
        "amneziawg-modules-2.0.0_p1.tar.gz" > "${expected_manifest}"

    if ! cmp --quiet "${expected_manifest}" "${manifest}"; then
        fail "update-amneziawg-modules.sh produced unexpected Manifest"
    fi
}

test_pr_branch_helper() {
    local work="${tmp_dir}/pr-branch-helper"
    local origin_dir="${work}/origin.git"
    local repo_dir="${work}/repo"
    local bin_dir="${work}/bin"
    local git_auth_log="${work}/git-auth.log"
    local token="ghs_test_pr_helper_token"
    local expected_b64
    local output
    local err_output
    local rc=0

    expected_b64="$(printf 'x-access-token:%s' "${token}" | base64 --wrap=0)"

    mkdir --parents "${origin_dir}" "${bin_dir}"
    git -C "${origin_dir}" init --bare --initial-branch=main --quiet
    init_test_repo "${repo_dir}"
    mkdir --parents "${repo_dir}/www-client/google-chrome"
    printf 'EAPI=8\n' \
        > "${repo_dir}/www-client/google-chrome/google-chrome-130.0.0.1.ebuild"
    git -C "${repo_dir}" add --all
    git -C "${repo_dir}" commit --message="initial" --quiet
    git -C "${repo_dir}" remote add origin "${origin_dir}"
    git -C "${repo_dir}" push --quiet origin main

    local chrome_dir="${repo_dir}/www-client/google-chrome"
    git -C "${repo_dir}" checkout --quiet -b "auto-update/google-chrome"
    rm --force "${chrome_dir}/google-chrome-130.0.0.1.ebuild"
    printf 'EAPI=8\n' \
        > "${chrome_dir}/google-chrome-131.0.0.2.ebuild"
    printf 'EAPI=8\n' \
        > "${chrome_dir}/google-chrome-131.0.0.1-r1.ebuild"
    git -C "${repo_dir}" add --all
    git -C "${repo_dir}" commit --message="pr update" --quiet
    git -C "${repo_dir}" push --quiet origin "auto-update/google-chrome"
    git -C "${repo_dir}" checkout --quiet main
    git -C "${repo_dir}" branch -D "auto-update/google-chrome" >/dev/null

    # shellcheck source=.scripts/lib-pr-branch.sh
    source "${SCRIPT_DIR}/lib-pr-branch.sh"

    # Existing PR branch lists sorted ebuilds and matches exact and -rN
    output="$(
        pr_branch_list_ebuilds "${repo_dir}" "auto-update/google-chrome" \
            "www-client/google-chrome" "google-chrome"
    )"
    local expected_list
    expected_list="$(printf '%s\n%s' \
        "google-chrome-131.0.0.1-r1.ebuild" \
        "google-chrome-131.0.0.2.ebuild")"
    assert_eq "${expected_list}" "${output}" "pr_branch_list_ebuilds sorted"

    if ! pr_branch_has_ebuild_version "${repo_dir}" \
        "auto-update/google-chrome" "www-client/google-chrome" \
        "google-chrome" "131.0.0.2"; then
        fail "pr_branch_has_ebuild_version should match exact version"
    fi
    if ! pr_branch_has_ebuild_version "${repo_dir}" \
        "origin/auto-update/google-chrome" "www-client/google-chrome" \
        "google-chrome" "131.0.0.1"; then
        fail "pr_branch_has_ebuild_version should match -r1 revision"
    fi
    if pr_branch_has_ebuild_version "${repo_dir}" \
        "auto-update/google-chrome" "www-client/google-chrome" \
        "google-chrome" "131.0.0.3"; then
        fail "pr_branch_has_ebuild_version should not match newer version"
    fi

    # Missing PR branch returns non-zero cleanly with no warning
    rc=0
    err_output="$(
        pr_branch_list_ebuilds "${repo_dir}" "auto-update/nonexistent" \
            "www-client/google-chrome" "google-chrome" 2>&1
    )" || rc="${?}"
    assert_eq "1" "${rc}" "missing PR branch returns 1"
    assert_eq "" "${err_output}" "missing PR branch logs no warning"

    # Ephemeral GH_TOKEN auth is passed and not persisted
    cat << EOF > "${bin_dir}/git"
#!/usr/bin/env bash
set -euo pipefail
for arg in "\${@}"; do
    if [[ "\${arg}" == "fetch" ]]; then
        printf 'fetch|prompt=%s|count=%s|key=%s|val=%s\n' \
            "\${GIT_TERMINAL_PROMPT:-}" \
            "\${GIT_CONFIG_COUNT:-}" \
            "\${GIT_CONFIG_KEY_0:-}" \
            "\${GIT_CONFIG_VALUE_0:-}" >> "\${GIT_AUTH_LOG}"
        break
    fi
done
exec "${REAL_GIT}" "\${@}"
EOF
    chmod +x "${bin_dir}/git"

    GH_TOKEN="${token}" \
    GIT_AUTH_LOG="${git_auth_log}" \
    PATH="${bin_dir}:${PATH}" \
        pr_branch_fetch "${repo_dir}" "auto-update/google-chrome"

    local auth_log_contents
    auth_log_contents="$(cat "${git_auth_log}")"
    local expected_fetch="fetch|prompt=0|count=1|"
    expected_fetch+="key=http.https://github.com/.extraheader|"
    expected_fetch+="val=AUTHORIZATION: basic ${expected_b64}"
    assert_contains "${auth_log_contents}" "${expected_fetch}" \
        "pr_branch_fetch passes ephemeral auth"
    assert_not_contains "$(cat "${repo_dir}/.git/config")" "${token}" \
        "pr_branch_fetch must not persist GH_TOKEN"

    # Fetch error (broken remote) logs warning and fails open
    git -C "${repo_dir}" remote set-url origin "file://${work}/missing.git"
    rc=0
    err_output="$(
        pr_branch_fetch "${repo_dir}" "auto-update/google-chrome" 2>&1
    )" || rc="${?}"
    assert_eq "1" "${rc}" "fetch error fails open with rc 1"
    assert_contains "${err_output}" "Warning:" \
        "fetch error logs warning"
}

test_pr_branch_skip_windscribe_and_amneziawg() {
    local work="${tmp_dir}/pr-skip-downloads"
    local origin_dir="${work}/origin.git"
    local repo_dir="${work}/repo"
    local bin_dir="${work}/bin"
    local fixtures_dir="${work}/fixtures"
    local curl_log="${work}/curl.log"
    local output

    mkdir --parents "${origin_dir}" "${bin_dir}" "${fixtures_dir}"
    git -C "${origin_dir}" init --bare --initial-branch=main --quiet
    init_test_repo "${repo_dir}"
    setup_mock_updater_repo "${repo_dir}" "update-windscribe.sh"
    cp "${SCRIPT_DIR}/update-amneziawg-modules.sh" "${repo_dir}/.scripts/"

    mkdir --parents \
        "${repo_dir}/net-vpn/windscribe-bin" \
        "${repo_dir}/net-vpn/amneziawg-modules"
    printf 'EAPI=8\n' \
        > "${repo_dir}/net-vpn/windscribe-bin/windscribe-bin-2.25.0.ebuild"
    printf 'DIST windscribe_2.25.0_amd64.deb 1 BLAKE2B aa SHA512 bb\n' \
        > "${repo_dir}/net-vpn/windscribe-bin/Manifest"
    printf 'EAPI=8\n' \
        > "${repo_dir}/net-vpn/amneziawg-modules/amneziawg-modules-1.0.0.ebuild"
    printf 'DIST amneziawg-modules-1.0.0.tar.gz 1 BLAKE2B aa SHA512 bb\n' \
        > "${repo_dir}/net-vpn/amneziawg-modules/Manifest"

    git -C "${repo_dir}" add --all
    git -C "${repo_dir}" commit --message="initial" --quiet
    git -C "${repo_dir}" remote add origin "${origin_dir}"
    git -C "${repo_dir}" push --quiet origin main

    # Push open PR branch for windscribe-bin 2.25.8
    git -C "${repo_dir}" checkout --quiet -b "auto-update/windscribe-bin"
    rm --force "${repo_dir}/net-vpn/windscribe-bin/windscribe-bin-2.25.0.ebuild"
    printf 'EAPI=8\n' \
        > "${repo_dir}/net-vpn/windscribe-bin/windscribe-bin-2.25.8.ebuild"
    git -C "${repo_dir}" add --all
    git -C "${repo_dir}" commit --message="windscribe 2.25.8" --quiet
    git -C "${repo_dir}" push --quiet origin "auto-update/windscribe-bin"
    git -C "${repo_dir}" checkout --quiet main
    git -C "${repo_dir}" branch -D "auto-update/windscribe-bin" >/dev/null

    # Push open PR branch for amneziawg-modules 2.0.0_p1
    local awg_dir="${repo_dir}/net-vpn/amneziawg-modules"
    git -C "${repo_dir}" checkout --quiet -b "auto-update/amneziawg-modules"
    rm --force "${awg_dir}/amneziawg-modules-1.0.0.ebuild"
    printf 'EAPI=8\n' \
        > "${awg_dir}/amneziawg-modules-2.0.0_p1.ebuild"
    git -C "${repo_dir}" add --all
    git -C "${repo_dir}" commit --message="amneziawg 2.0.0_p1" --quiet
    git -C "${repo_dir}" push --quiet origin "auto-update/amneziawg-modules"
    git -C "${repo_dir}" checkout --quiet main
    git -C "${repo_dir}" branch -D "auto-update/amneziawg-modules" >/dev/null

    printf 'ws-amd64\n' > "${fixtures_dir}/windscribe_2.25.8_amd64.deb"
    printf 'ws-arm64\n' > "${fixtures_dir}/windscribe_2.25.8_arm64.deb"
    printf 'ws-amd64-new\n' > "${fixtures_dir}/windscribe_2.26.0_amd64.deb"
    printf 'ws-arm64-new\n' > "${fixtures_dir}/windscribe_2.26.0_arm64.deb"
    printf 'awg-tar\n' > "${fixtures_dir}/v2.0.0-1.tar.gz"

    cat << 'EOF' > "${bin_dir}/curl"
#!/usr/bin/env bash
set -euo pipefail
out=""
url=""
while (( ${#} > 0 )); do
    case "${1}" in
        --output)
            out="${2}"
            shift 2
            ;;
        --connect-timeout|--header|--max-time|--retry|--retry-delay|\
        --proto|--proto-redir)
            shift 2
            ;;
        -*)
            shift
            ;;
        *)
            url="${1}"
            shift
            ;;
    esac
done
printf '%s\n' "${url}" >> "${CURL_LOG}"
file_name="${url##*/}"
cp "${FIXTURES_DIR}/${file_name}" "${out}"
EOF
    chmod +x "${bin_dir}/curl"

    # Scheduled run with matching PR branch skips downloads for Windscribe
    : > "${curl_log}"
    output="$(
        CURL_LOG="${curl_log}" \
        FIXTURES_DIR="${fixtures_dir}" \
        PR_BRANCH="auto-update/windscribe-bin" \
        PATH="${bin_dir}:${PATH}" \
            "${repo_dir}/.scripts/update-windscribe.sh" "2.25.8"
    )"
    assert_contains "${output}" \
        "already up to date on origin/auto-update/windscribe-bin" \
        "windscribe logs PR branch up-to-date"
    assert_eq "" "$(cat "${curl_log}")" \
        "windscribe skips all curl downloads when PR branch matches"

    # Scheduled run with matching PR branch skips downloads for AmneziaWG
    : > "${curl_log}"
    output="$(
        CURL_LOG="${curl_log}" \
        FIXTURES_DIR="${fixtures_dir}" \
        PR_BRANCH="auto-update/amneziawg-modules" \
        PATH="${bin_dir}:${PATH}" \
            "${repo_dir}/.scripts/update-amneziawg-modules.sh" "v2.0.0-1"
    )"
    assert_contains "${output}" \
        "already up to date on origin/auto-update/amneziawg-modules" \
        "amneziawg logs PR branch up-to-date"
    assert_eq "" "$(cat "${curl_log}")" \
        "amneziawg skips tarball download when PR branch matches"

    # Newer upstream version than PR branch proceeds with full download
    : > "${curl_log}"
    CURL_LOG="${curl_log}" \
    FIXTURES_DIR="${fixtures_dir}" \
    NET_CURL_RETRIES=0 \
    NET_RETRY_DELAY=0 \
    PR_BRANCH="auto-update/windscribe-bin" \
    PATH="${bin_dir}:${PATH}" \
        "${repo_dir}/.scripts/update-windscribe.sh" "2.26.0" >/dev/null
    assert_contains "$(cat "${curl_log}")" "windscribe_2.26.0_amd64.deb" \
        "newer upstream version downloads amd64 deb"
    assert_contains "$(cat "${curl_log}")" "windscribe_2.26.0_arm64.deb" \
        "newer upstream version downloads arm64 deb"
    local ws_dir="${repo_dir}/net-vpn/windscribe-bin"
    if [[ ! -f "${ws_dir}/windscribe-bin-2.26.0.ebuild" ]]; then
        fail "newer upstream version did not create 2.26.0 ebuild"
    fi

    # Reset working tree and test manual run (PR_BRANCH unset) downloads 2.25.8
    git -C "${repo_dir}" checkout -- .
    git -C "${repo_dir}" clean -fd -- net-vpn/windscribe-bin >/dev/null
    : > "${curl_log}"
    CURL_LOG="${curl_log}" \
    FIXTURES_DIR="${fixtures_dir}" \
    NET_CURL_RETRIES=0 \
    NET_RETRY_DELAY=0 \
    PATH="${bin_dir}:${PATH}" \
        "${repo_dir}/.scripts/update-windscribe.sh" "2.25.8" >/dev/null
    assert_contains "$(cat "${curl_log}")" "windscribe_2.25.8_amd64.deb" \
        "manual run without PR_BRANCH bypasses PR skip"
}

test_pr_branch_skip_mcpelauncher_and_nightcap() {
    local work="${tmp_dir}/pr-skip-git-tag"
    local origin_dir="${work}/origin.git"
    local repo_dir="${work}/repo"
    local bin_dir="${work}/bin"
    local ls_remote_log="${work}/ls-remote.log"
    local output

    mkdir --parents "${origin_dir}" "${bin_dir}"
    git -C "${origin_dir}" init --bare --initial-branch=main --quiet
    init_test_repo "${repo_dir}"
    setup_mock_updater_repo "${repo_dir}" "update-mcpelauncher.sh"
    cp "${SCRIPT_DIR}/update-nightcap.sh" "${repo_dir}/.scripts/"

    mkdir --parents \
        "${repo_dir}/games-util/mcpelauncher" \
        "${repo_dir}/games-util/mcpelauncher-ui-qt" \
        "${repo_dir}/games-util/nightcap"
    printf 'EAPI=8\nEGIT_COMMIT="0000000000000000000000000000000000000000"\n' \
        > "${repo_dir}/games-util/mcpelauncher/mcpelauncher-1.0.0.ebuild"
    local ui_dir="${repo_dir}/games-util/mcpelauncher-ui-qt"
    printf 'EAPI=8\nEGIT_COMMIT="0000000000000000000000000000000000000000"\n' \
        > "${ui_dir}/mcpelauncher-ui-qt-1.0.0.ebuild"
    printf 'EAPI=8\nEGIT_COMMIT="0000000000000000000000000000000000000000"\n' \
        > "${repo_dir}/games-util/nightcap/nightcap-1.0.0.ebuild"

    git -C "${repo_dir}" add --all
    git -C "${repo_dir}" commit --message="initial" --quiet
    git -C "${repo_dir}" remote add origin "${origin_dir}"
    git -C "${repo_dir}" push --quiet origin main

    local pkg
    for pkg in mcpelauncher mcpelauncher-ui-qt nightcap; do
        git -C "${repo_dir}" checkout --quiet -b "auto-update/${pkg}"
        rm --force "${repo_dir}/games-util/${pkg}/${pkg}-1.0.0.ebuild"
        printf 'EAPI=8\nEGIT_COMMIT="%s"\n' \
            "1111111111111111111111111111111111111111" \
            > "${repo_dir}/games-util/${pkg}/${pkg}-1.2.0.ebuild"
        git -C "${repo_dir}" add --all
        git -C "${repo_dir}" commit --message="${pkg} 1.2.0" --quiet
        git -C "${repo_dir}" push --quiet origin "auto-update/${pkg}"
        git -C "${repo_dir}" checkout --quiet main
        git -C "${repo_dir}" branch -D "auto-update/${pkg}" >/dev/null
    done

    cat << EOF > "${bin_dir}/git"
#!/usr/bin/env bash
set -euo pipefail
if [[ "\${1:-}" == "ls-remote" ]]; then
    printf '%s\n' "\${*}" >> "\${LS_REMOTE_LOG}"
    printf '2222222222222222222222222222222222222222\trefs/tags/v1.2.0-qt6\n'
    printf '2222222222222222222222222222222222222222\trefs/tags/v1.2.0\n'
    exit 0
fi
exec "${REAL_GIT}" "\${@}"
EOF
    chmod +x "${bin_dir}/git"

    : > "${ls_remote_log}"
    output="$(
        LS_REMOTE_LOG="${ls_remote_log}" \
        PR_BRANCH="auto-update/mcpelauncher" \
        PATH="${bin_dir}:${PATH}" \
            "${repo_dir}/.scripts/update-mcpelauncher.sh" \
                "mcpelauncher" "v1.2.0-qt6"
    )"
    assert_contains "${output}" \
        "already up to date on origin/auto-update/mcpelauncher" \
        "mcpelauncher skips on PR branch match"
    assert_eq "" "$(cat "${ls_remote_log}")" \
        "mcpelauncher skips resolve_tag_commit"

    : > "${ls_remote_log}"
    output="$(
        LS_REMOTE_LOG="${ls_remote_log}" \
        PR_BRANCH="auto-update/mcpelauncher-ui-qt" \
        PATH="${bin_dir}:${PATH}" \
            "${repo_dir}/.scripts/update-mcpelauncher.sh" \
                "mcpelauncher-ui-qt" "v1.2.0-qt6"
    )"
    assert_contains "${output}" \
        "already up to date on origin/auto-update/mcpelauncher-ui-qt" \
        "mcpelauncher-ui-qt skips on PR branch match"
    assert_eq "" "$(cat "${ls_remote_log}")" \
        "mcpelauncher-ui-qt skips resolve_tag_commit"

    : > "${ls_remote_log}"
    output="$(
        LS_REMOTE_LOG="${ls_remote_log}" \
        PR_BRANCH="auto-update/nightcap" \
        PATH="${bin_dir}:${PATH}" \
            "${repo_dir}/.scripts/update-nightcap.sh" "v1.2.0"
    )"
    assert_contains "${output}" \
        "already up to date on origin/auto-update/nightcap" \
        "nightcap skips on PR branch match"
    assert_eq "" "$(cat "${ls_remote_log}")" \
        "nightcap skips resolve_tag_commit"
}

test_reusable_package_update_workflow() {
    local workflow="${SCRIPT_DIR}/../.github/workflows"
    workflow+="/reusable-package-update.yml"
    local py_bin=""
    local candidate

    for candidate in python3 /usr/bin/python3; do
        if command -v "${candidate}" >/dev/null 2>&1 &&
            "${candidate}" -c 'import yaml' 2>/dev/null; then
            py_bin="${candidate}"
            break
        fi
    done
    if [[ -z "${py_bin}" ]]; then
        fail "python3 with PyYAML is required for workflow verification"
    fi

    "${py_bin}" - "${workflow}" << 'EOF'
from pathlib import Path
import sys
import yaml

path = Path(sys.argv[1])
lines = path.read_text(encoding="utf-8").splitlines()
for lineno, line in enumerate(lines, start=1):
    if len(line) > 80:
        sys.exit(f"{path}:{lineno} exceeds 80 columns ({len(line)})")

data = yaml.safe_load("\n".join(lines))
jobs = data.get("jobs", {})
assert list(jobs.keys()) == ["update", "open-pr"], (
    f"unexpected jobs: {list(jobs.keys())}"
)

update_job = jobs["update"]
assert update_job.get("permissions") == {"contents": "read"}, (
    f"update permissions mismatch: {update_job.get('permissions')}"
)
assert update_job.get("outputs", {}).get("has-changes") == (
    "${{ steps.check-changes.outputs.has-changes }}"
), "update job must expose has-changes output"

update_steps = {s["name"]: s for s in update_job["steps"]}
checkout_u = update_steps["Checkout Repository"]
assert checkout_u["with"].get("persist-credentials") is False
run_step = update_steps["Run Update Script"]
assert run_step["env"].get("GH_TOKEN") == "${{ secrets.GITHUB_TOKEN }}"
val_step = update_steps["Validate Changes"]
assert "GH_TOKEN" not in (val_step.get("env") or {})
assert "./lint.sh" in val_step["run"]
upload_step = update_steps["Upload Updated Package"]
assert upload_step["with"].get("retention-days") == 1
assert "has-changes == 'true'" in upload_step["if"]

pr_job = jobs["open-pr"]
assert pr_job.get("needs") == "update"
assert pr_job.get("if") == "needs.update.outputs.has-changes == 'true'"
assert pr_job.get("permissions") == {
    "contents": "write",
    "pull-requests": "write",
}

pr_steps = {s["name"]: s for s in pr_job["steps"]}
checkout_p = pr_steps["Checkout Repository"]
assert checkout_p["with"].get("persist-credentials") is False
dl_step = pr_steps["Download Updated Package"]
assert dl_step["with"]["path"].startswith("${{ runner.temp }}/")
restore_step = pr_steps["Restore Updated Package"]
assert 'rm --force --recursive -- "${target}"' in restore_step["run"]
pr_step = pr_steps["Open Pull Request"]
assert pr_step["env"].get("GH_TOKEN") == "${{ secrets.GITHUB_TOKEN }}"
assert "./.scripts/github-pr.sh" in pr_step["run"]
EOF
}

test_check_chrome_upstream() {
    local work="${tmp_dir}/check-chrome-upstream"
    local origin_dir="${work}/origin.git"
    local repo_dir="${work}/repo"
    local bin_dir="${work}/bin"
    local gh_log="${work}/gh.log"
    local gh_out="${work}/github_output"
    local output

    mkdir --parents "${origin_dir}" "${bin_dir}"
    git -C "${origin_dir}" init --bare --initial-branch=main --quiet
    init_test_repo "${repo_dir}"

    local chrome_dir="${repo_dir}/www-client/google-chrome"
    mkdir --parents "${chrome_dir}"
    printf 'EAPI=8\n' > "${chrome_dir}/google-chrome-130.0.0.1.ebuild"
    git -C "${repo_dir}" add --all
    git -C "${repo_dir}" commit --message="initial" --quiet
    git -C "${repo_dir}" remote add origin "${origin_dir}"
    git -C "${repo_dir}" push --quiet origin main

    git -C "${repo_dir}" checkout --quiet -b "auto-update/google-chrome"
    rm --force "${chrome_dir}/google-chrome-130.0.0.1.ebuild"
    printf 'EAPI=8\n' > "${chrome_dir}/google-chrome-131.0.0.1.ebuild"
    git -C "${repo_dir}" add --all
    git -C "${repo_dir}" commit --message="pr bump" --quiet
    git -C "${repo_dir}" push --quiet origin "auto-update/google-chrome"
    git -C "${repo_dir}" checkout --quiet main
    git -C "${repo_dir}" branch -D "auto-update/google-chrome" >/dev/null

    cat << 'EOF' > "${bin_dir}/gh"
#!/usr/bin/env bash
set -euo pipefail
printf '%s\n' "${*}" >> "${GH_LOG}"
if [[ "${MOCK_GH_FAIL:-0}" == "1" ]]; then
    exit 1
fi
if [[ -n "${MOCK_GH_OUT:-}" ]]; then
    printf '%s\n' "${MOCK_GH_OUT}"
fi
EOF
    chmod +x "${bin_dir}/gh"

    # 1. Manual run skips API call and sets should_update=true
    : > "${gh_log}"
    : > "${gh_out}"
    output="$(
        cd "${repo_dir}"
        GH_LOG="${gh_log}" \
        GITHUB_EVENT_NAME="workflow_dispatch" \
        GITHUB_OUTPUT="${gh_out}" \
        PATH="${bin_dir}:${PATH}" \
            "${SCRIPT_DIR}/check-chrome-upstream.sh" 2>&1
    )"
    assert_eq "should_update=true" "$(cat "${gh_out}")" \
        "manual run emits should_update=true"
    assert_eq "" "$(cat "${gh_log}")" "manual run skips gh api"

    # 2. Scheduled run with API failure falls back to should_update=true
    : > "${gh_out}"
    output="$(
        cd "${repo_dir}"
        GH_LOG="${gh_log}" \
        GITHUB_EVENT_NAME="schedule" \
        GITHUB_OUTPUT="${gh_out}" \
        MOCK_GH_FAIL=1 \
        PATH="${bin_dir}:${PATH}" \
            "${SCRIPT_DIR}/check-chrome-upstream.sh" 2>&1
    )"
    assert_eq "should_update=true" "$(cat "${gh_out}")" \
        "API failure emits should_update=true"
    assert_contains "${output}" "Warning: GitHub API request failed" \
        "API failure logs warning"

    # 3. Scheduled run with empty API output falls back to should_update=true
    : > "${gh_out}"
    output="$(
        cd "${repo_dir}"
        GH_LOG="${gh_log}" \
        GITHUB_EVENT_NAME="schedule" \
        GITHUB_OUTPUT="${gh_out}" \
        MOCK_GH_OUT="" \
        PATH="${bin_dir}:${PATH}" \
            "${SCRIPT_DIR}/check-chrome-upstream.sh" 2>&1
    )"
    assert_eq "should_update=true" "$(cat "${gh_out}")" \
        "empty API response emits should_update=true"
    assert_contains "${output}" "No upstream google-chrome ebuilds" \
        "empty API response logs warning"

    # 4. Scheduled run matching local ebuilds skips update
    : > "${gh_out}"
    output="$(
        cd "${repo_dir}"
        GH_LOG="${gh_log}" \
        GITHUB_EVENT_NAME="schedule" \
        GITHUB_OUTPUT="${gh_out}" \
        MOCK_GH_OUT="google-chrome-130.0.0.1.ebuild" \
        PATH="${bin_dir}:${PATH}" \
            "${SCRIPT_DIR}/check-chrome-upstream.sh" 2>&1
    )"
    assert_eq "should_update=false" "$(cat "${gh_out}")" \
        "matching local ebuild emits should_update=false"

    # 5. Scheduled run matching open PR branch skips update
    : > "${gh_out}"
    output="$(
        cd "${repo_dir}"
        GH_LOG="${gh_log}" \
        GITHUB_EVENT_NAME="schedule" \
        GITHUB_OUTPUT="${gh_out}" \
        MOCK_GH_OUT="google-chrome-131.0.0.1.ebuild" \
        PATH="${bin_dir}:${PATH}" \
            "${SCRIPT_DIR}/check-chrome-upstream.sh" 2>&1
    )"
    assert_eq "should_update=false" "$(cat "${gh_out}")" \
        "matching PR branch emits should_update=false"
    assert_contains "${output}" "origin/auto-update/google-chrome" \
        "PR branch match logs branch name"

    # 6. Scheduled run with newer upstream triggers update
    : > "${gh_out}"
    output="$(
        cd "${repo_dir}"
        GH_LOG="${gh_log}" \
        GITHUB_EVENT_NAME="schedule" \
        GITHUB_OUTPUT="${gh_out}" \
        MOCK_GH_OUT="google-chrome-132.0.0.1.ebuild" \
        PATH="${bin_dir}:${PATH}" \
            "${SCRIPT_DIR}/check-chrome-upstream.sh" 2>&1
    )"
    assert_eq "should_update=true" "$(cat "${gh_out}")" \
        "newer upstream emits should_update=true"
}

test_fetch_chrome_tree() {
    local work="${tmp_dir}/fetch-chrome-tree"
    local origin_dir="${work}/origin.git"
    local seed_dir="${work}/seed"
    local mirror_dir="${work}/gentoo-mirror"
    local bin_dir="${work}/bin"
    local git_log="${work}/git.log"
    local output
    local rc=0

    mkdir --parents "${origin_dir}" "${bin_dir}"
    git -C "${origin_dir}" init --bare --initial-branch=main --quiet
    git -C "${origin_dir}" config uploadpack.allowFilter true
    git -C "${origin_dir}" config uploadpack.allowAnySHA1InWant true

    init_test_repo "${seed_dir}"
    mkdir --parents "${seed_dir}/www-client/google-chrome"
    printf 'EAPI=8\n# verified chrome\n' \
        > "${seed_dir}/www-client/google-chrome/google-chrome-130.0.0.1.ebuild"
    printf 'DIST google-chrome.deb 1 BLAKE2B aa SHA512 bb\n' \
        > "${seed_dir}/www-client/google-chrome/Manifest"
    git -C "${seed_dir}" add --all
    git -C "${seed_dir}" commit --message="seed chrome" --quiet
    git -C "${seed_dir}" remote add origin "${origin_dir}"
    git -C "${seed_dir}" push --quiet origin main

    local root_oid www_oid chrome_oid
    root_oid="$(git -C "${origin_dir}" rev-parse 'HEAD^{tree}')"
    www_oid="$(git -C "${origin_dir}" rev-parse 'HEAD:www-client')"
    chrome_oid="$(
        git -C "${origin_dir}" rev-parse 'HEAD:www-client/google-chrome'
    )"

    local root_json www_json bad_oid
    bad_oid="0000000000000000000000000000000000000000"
    root_json="$(
        printf '{"truncated":false,"tree":[{"mode":"040000",'
        printf '"type":"tree","sha":"%s","path":"www-client"}]}' \
            "${www_oid}"
    )"
    www_json="$(
        printf '{"truncated":false,"tree":[{"mode":"040000",'
        printf '"type":"tree","sha":"%s","path":"google-chrome"}]}' \
            "${chrome_oid}"
    )"

    cat << EOF > "${bin_dir}/gh"
#!/usr/bin/env bash
set -euo pipefail
endpoint="\${2:-}"
case "\${GH_MODE:-ok}" in
    ok)
        if [[ "\${endpoint}" == *"${root_oid}" ]]; then
            printf '%s\n' '${root_json}'
        elif [[ "\${endpoint}" == *"${www_oid}" ]]; then
            printf '%s\n' '${www_json}'
        else
            exit 1
        fi
        ;;
    mismatch)
        printf '{"truncated":false,"tree":[{"mode":"040000",'
        printf '"type":"tree","sha":"%s","path":"www-client"}]}\n' \
            "${bad_oid}"
        ;;
    truncated)
        printf '{"truncated":true,"tree":[]}\n'
        ;;
    api_fail)
        exit 1
        ;;
    *)
        exit 1
        ;;
esac
EOF
    chmod +x "${bin_dir}/gh"

    cat << EOF > "${bin_dir}/git"
#!/usr/bin/env bash
set -euo pipefail
if [[ "\${1:-}" == "verify-commit" ]]; then
    printf 'verify-commit %s\n' "\${2:-}" >> "\${GIT_LOG}"
    exit 0
fi
if [[ "\${1:-}" == "clone" ]]; then
    printf 'clone %s\n' "\${*}" >> "\${GIT_LOG}"
fi
exec "${REAL_GIT}" "\${@}"
EOF
    chmod +x "${bin_dir}/git"

    # Helper to create fresh partial clone
    clone_partial() {
        rm --force --recursive "${mirror_dir}"
        "${REAL_GIT}" clone \
            --depth=1 \
            --filter=tree:0 \
            --no-checkout \
            --quiet \
            "file://${origin_dir}" \
            "${mirror_dir}"
    }

    # 1. Happy path verifies tree hashes and extracts google-chrome
    clone_partial
    : > "${git_log}"
    GENTOO_MIRROR_URL="file://${origin_dir}" \
    GH_MODE="ok" \
    GIT_LOG="${git_log}" \
    PATH="${bin_dir}:${PATH}" \
        "${SCRIPT_DIR}/fetch-chrome-tree.sh" "${mirror_dir}" >/dev/null
    local extracted="${mirror_dir}/www-client/google-chrome"
    if [[ ! -f "${extracted}/google-chrome-130.0.0.1.ebuild" ]]; then
        fail "fetch-chrome-tree.sh did not extract chrome ebuild"
    fi
    assert_eq "" "$(cat "${git_log}")" \
        "happy path must not trigger fallback clone"

    # 2. Tree-hash mismatch fails closed without fallback
    clone_partial
    : > "${git_log}"
    rc=0
    output="$(
        GENTOO_MIRROR_URL="file://${origin_dir}" \
        GH_MODE="mismatch" \
        GIT_LOG="${git_log}" \
        PATH="${bin_dir}:${PATH}" \
            "${SCRIPT_DIR}/fetch-chrome-tree.sh" "${mirror_dir}" 2>&1
    )" || rc="${?}"
    assert_eq "1" "${rc}" "tree-hash mismatch exits 1"
    assert_contains "${output}" "Tree hash mismatch" \
        "tree-hash mismatch reports error"
    assert_eq "" "$(cat "${git_log}")" \
        "tree-hash mismatch must not fall back to sparse clone"
    if [[ -e "${extracted}" ]]; then
        fail "tree-hash mismatch must not extract chrome tree"
    fi

    # 3. Truncated JSON fails closed without fallback
    clone_partial
    : > "${git_log}"
    rc=0
    output="$(
        GENTOO_MIRROR_URL="file://${origin_dir}" \
        GH_MODE="truncated" \
        GIT_LOG="${git_log}" \
        PATH="${bin_dir}:${PATH}" \
            "${SCRIPT_DIR}/fetch-chrome-tree.sh" "${mirror_dir}" 2>&1
    )" || rc="${?}"
    assert_eq "1" "${rc}" "truncated JSON exits 1"
    assert_contains "${output}" "truncated or malformed" \
        "truncated JSON reports error"
    assert_eq "" "$(cat "${git_log}")" \
        "truncated JSON must not fall back to sparse clone"

    # 4. API failure triggers fallback_sparse_clone and verify-commit
    clone_partial
    : > "${git_log}"
    output="$(
        GENTOO_MIRROR_URL="file://${origin_dir}" \
        GH_MODE="api_fail" \
        GIT_LOG="${git_log}" \
        PATH="${bin_dir}:${PATH}" \
            "${SCRIPT_DIR}/fetch-chrome-tree.sh" "${mirror_dir}" 2>&1
    )"
    assert_contains "${output}" "falling back to sparse-checkout clone" \
        "API failure logs fallback warning"
    assert_contains "$(cat "${git_log}")" "--sparse" \
        "API failure runs sparse clone"
    assert_contains "$(cat "${git_log}")" "verify-commit HEAD" \
        "fallback clone verifies commit signature"
    if [[ ! -f "${extracted}/google-chrome-130.0.0.1.ebuild" ]]; then
        fail "fallback_sparse_clone did not check out chrome ebuild"
    fi
}

test_update_chrome_workflow() {
    local workflow="${SCRIPT_DIR}/../.github/workflows/update-chrome.yml"
    local py_bin=""
    local candidate

    for candidate in python3 /usr/bin/python3; do
        if command -v "${candidate}" >/dev/null 2>&1 &&
            "${candidate}" -c 'import yaml' 2>/dev/null; then
            py_bin="${candidate}"
            break
        fi
    done
    if [[ -z "${py_bin}" ]]; then
        fail "python3 with PyYAML is required for workflow verification"
    fi

    "${py_bin}" - "${workflow}" << 'EOF'
from pathlib import Path
import sys
import yaml

path = Path(sys.argv[1])
data = yaml.safe_load(path.read_text(encoding="utf-8"))
steps = {s["name"]: s for s in data["jobs"]["update-chrome"]["steps"]}

check_up = steps["Check Upstream Chrome Ebuilds"]
assert check_up["run"].strip() == "./.scripts/check-chrome-upstream.sh"

fetch_tree = steps["Fetch Verified Chrome Tree"]
assert fetch_tree["run"].strip() == "./.scripts/fetch-chrome-tree.sh"

check_chg = steps["Check for Changes"]
assert check_chg["id"] == "check-changes"
assert "git status --porcelain -- www-client/google-chrome" in check_chg["run"]
assert "has_changes=true" in check_chg["run"]
assert "has_changes=false" in check_chg["run"]

val_step = steps["Validate Changes"]
assert val_step["if"] == "steps.check-changes.outputs.has_changes == 'true'"

pr_step = steps["Open Pull Request"]
assert pr_step["if"] == "steps.check-changes.outputs.has_changes == 'true'"
EOF
}

test_syntax_all_scripts
test_github_pr_missing_option_values
test_github_pr_protected_branch_and_happy_path
test_github_pr_ephemeral_git_auth
test_github_commit_verified_upstream
test_windscribe_atomicity_and_happy_path
test_amneziawg_atomicity_and_happy_path
test_pr_branch_helper
test_pr_branch_skip_windscribe_and_amneziawg
test_pr_branch_skip_mcpelauncher_and_nightcap
test_reusable_package_update_workflow
test_check_chrome_upstream
test_fetch_chrome_tree
test_update_chrome_workflow

echo "All script tests passed."
