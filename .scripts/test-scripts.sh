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

test_syntax_all_scripts
test_github_pr_missing_option_values
test_github_pr_protected_branch_and_happy_path
test_github_pr_ephemeral_git_auth
test_github_commit_verified_upstream
test_windscribe_atomicity_and_happy_path
test_amneziawg_atomicity_and_happy_path

echo "All script tests passed."
