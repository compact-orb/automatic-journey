#!/usr/bin/env bash
# Offline unit tests for .scripts/publish-release.sh and
# .scripts/release_asset_digest.py.

set -euo pipefail

TESTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${TESTS_DIR}/.." && pwd)"
PUBLISH_SCRIPT="${REPO_ROOT}/.scripts/publish-release.sh"
WORKFLOW_SCRIPT="${REPO_ROOT}/.scripts/reusable-package-update.sh"

# shellcheck source=tests/lib/assert.sh
source "${TESTS_DIR}/lib/assert.sh"
# shellcheck source=tests/lib/mock-gh.sh
source "${TESTS_DIR}/lib/mock-gh.sh"

TMP_DIR="$(mktemp --directory)"
trap 'rm --force --recursive "${TMP_DIR}"' EXIT

run_under_ci_bash() {
    "${BASH}" --noprofile --norc -eo pipefail "$@"
}

test_release_asset_digest_unit_tests() {
    PYTHONDONTWRITEBYTECODE=1 \
        python3 -m unittest "${TESTS_DIR}/test_release_asset_digest.py"
}

_assert_publish_err() {
    local expected="${1}"
    local label="${2}"
    shift 2
    local err_out=""
    local rc=0

    err_out="$(
        env "$@" "${BASH}" --noprofile --norc -eo pipefail \
            "${PUBLISH_SCRIPT}" 2>&1
    )" || rc="${?}"
    if (( rc == 0 )); then
        fail "${label} (expected non-zero exit)"
    fi
    assert_contains "${err_out}" "${expected}" "${label}"
}

test_publish_release_cli_and_source_guard() {
    local flag=""
    local help_out=""
    for flag in --help -h; do
        help_out="$(run_under_ci_bash "${PUBLISH_SCRIPT}" "${flag}")"
        assert_contains "${help_out}" "Usage: publish-release.sh" \
            "publish-release.sh ${flag} prints usage"
        assert_contains "${help_out}" "Options:" \
            "publish-release.sh ${flag} includes Options section"
        assert_contains "${help_out}" "Environment:" \
            "publish-release.sh ${flag} includes Environment section"
    done

    local err_out=""
    local rc=0
    err_out="$(
        run_under_ci_bash "${PUBLISH_SCRIPT}" --unknown 2>&1
    )" || rc="${?}"
    assert_eq "1" "${rc}" "publish-release.sh rejects unexpected argument"
    assert_contains "${err_out}" "Error: Unexpected argument: --unknown" \
        "publish-release.sh reports unexpected argument"

    local sub_tmp="${TMP_DIR}/src-tmp-publish"
    local caller_dir="${TMP_DIR}/src-cwd-publish"
    mkdir --parents "${sub_tmp}" "${caller_dir}"

    local guard_out=""
    guard_out="$(
        TMPDIR="${sub_tmp}" bash --noprofile --norc -c '
            cd "${2}" || exit 1
            before_flags="$-"
            SCRIPT_DIR="/caller/scripts"
            REPO_ROOT="/caller/repo"
            source "${1}"
            same="$([[ "$-" == "${before_flags}" ]] && echo yes || echo no)"
            printf "same=%s|pf=%s|ng=%s|trap=%s|sd=%s|rr=%s|pwd=%s\n" \
                "${same}" \
                "$(shopt -qo pipefail && echo on || echo off)" \
                "$(shopt -q nullglob && echo on || echo off)" \
                "$(trap -p EXIT)" \
                "${SCRIPT_DIR}" \
                "${REPO_ROOT}" \
                "${PWD}"
        ' _ "${PUBLISH_SCRIPT}" "${caller_dir}"
    )"
    local expected="same=yes|pf=off|ng=off|trap="
    expected+="|sd=/caller/scripts|rr=/caller/repo|pwd=${caller_dir}"
    assert_eq "${expected}" "${guard_out}" \
        "sourcing publish-release.sh leaves options, trap, vars, cwd intact"
    assert_eq "" "$(find "${sub_tmp}" -mindepth 1)" \
        "sourcing publish-release.sh creates no temporary files"
}

test_publish_release_validation() {
    local work="${TMP_DIR}/pub-val"
    local rel="${work}/rel"
    mkdir --parents "${rel}"

    _assert_publish_err "Error: TARGET is required." \
        "publish-release requires TARGET" \
        TARGET="" RELEASE_ASSETS_DIR="${rel}"
    _assert_publish_err "Error: RELEASE_ASSETS_DIR is required." \
        "publish-release requires RELEASE_ASSETS_DIR" \
        TARGET="app-misc/demo" RELEASE_ASSETS_DIR=""
    _assert_publish_err "Error: Release assets directory missing:" \
        "publish-release rejects missing dir" \
        TARGET="app-misc/demo" RELEASE_ASSETS_DIR="${work}/nope"
    _assert_publish_err "Error: Missing release metadata file:" \
        "publish-release rejects missing release.env" \
        TARGET="app-misc/demo" RELEASE_ASSETS_DIR="${rel}"

    ln --symbolic "/etc/hosts" "${rel}/bad-link"
    _assert_publish_err "Error: Refusing symlink in release assets:" \
        "publish-release rejects symlink in release dir" \
        TARGET="app-misc/demo" RELEASE_ASSETS_DIR="${rel}"
    rm --force "${rel}/bad-link"

    printf 'malformed\n' > "${rel}/release.env"
    _assert_publish_err "Error: Invalid release.env line: malformed" \
        "publish-release rejects line without =" \
        TARGET="app-misc/demo" RELEASE_ASSETS_DIR="${rel}"

    printf 'tag=deps/demo-1.0\ntag=deps/demo-1.1\n' > "${rel}/release.env"
    _assert_publish_err "Error: Duplicate tag in release.env." \
        "publish-release rejects duplicate tag" \
        TARGET="app-misc/demo" RELEASE_ASSETS_DIR="${rel}"

    printf 'foo=bar\n' > "${rel}/release.env"
    _assert_publish_err "Error: Unknown key in release.env: foo" \
        "publish-release rejects unknown key" \
        TARGET="app-misc/demo" RELEASE_ASSETS_DIR="${rel}"

    printf 'tag=\nasset=demo-1.0-deps.tar.xz\n' > "${rel}/release.env"
    _assert_publish_err "(expected deps/<name>-<version>)." \
        "publish-release reports missing tag with format hint" \
        TARGET="app-misc/demo" RELEASE_ASSETS_DIR="${rel}"

    printf 'tag=bad-tag\nasset=demo-1.0-deps.tar.xz\n' > "${rel}/release.env"
    _assert_publish_err \
        "Invalid release tag: bad-tag (expected deps/<name>-<version>)." \
        "publish-release reports invalid tag with format hint" \
        TARGET="app-misc/demo" RELEASE_ASSETS_DIR="${rel}"

    printf 'tag=deps/other-1.0\nasset=other-1.0-deps.tar.xz\n' \
        > "${rel}/release.env"
    _assert_publish_err \
        "does not match target app-misc/demo (expected deps/demo-<version>)." \
        "publish-release binds tag to TARGET package" \
        TARGET="app-misc/demo" RELEASE_ASSETS_DIR="${rel}"

    printf 'tag=deps/demo-1.0\nasset=\n' > "${rel}/release.env"
    _assert_publish_err "(expected <name>-deps.tar.xz)." \
        "publish-release reports missing asset with format hint" \
        TARGET="app-misc/demo" RELEASE_ASSETS_DIR="${rel}"

    printf 'tag=deps/demo-1.0\nasset=demo-2.0-deps.tar.xz\n' \
        > "${rel}/release.env"
    _assert_publish_err \
        "does not match tag deps/demo-1.0 (expected demo-1.0-deps.tar.xz)." \
        "publish-release binds asset to tag" \
        TARGET="app-misc/demo" RELEASE_ASSETS_DIR="${rel}"

    printf 'tag=deps/demo-1.0\nasset=demo-1.0-deps.tar.xz\n' \
        > "${rel}/release.env"
    _assert_publish_err "Error: Release asset file missing:" \
        "publish-release rejects missing tarball" \
        TARGET="app-misc/demo" RELEASE_ASSETS_DIR="${rel}"
}

setup_publish_release_work() {
    local work="${1}"
    local rel="${work}/rel"
    local asset="demo-1.0-deps.tar.xz"

    mkdir --parents "${rel}"
    install_mock_gh "${work}/bin"
    printf 'payload\n' > "${rel}/${asset}"
    printf 'tag=deps/demo-1.0\nasset=%s\n' "${asset}" > "${rel}/release.env"
}

test_publish_release_create_and_recovery() {
    local work="${TMP_DIR}/pub-api-create"
    local bin_dir="${work}/bin"
    local rel="${work}/rel"
    local gh_log="${work}/gh.log"
    local gh_state="${work}/gh-state"
    local asset="demo-1.0-deps.tar.xz"

    setup_publish_release_work "${work}"

    : > "${gh_log}"
    rm --force --recursive "${gh_state}"
    PATH="${bin_dir}:${PATH}" GH_LOG="${gh_log}" \
    MOCK_GH_STATE_DIR="${gh_state}" \
    MOCK_GH_API_MODE="404" GITHUB_REPOSITORY="org/repo" \
    NET_GH_RETRIES=3 NET_RETRY_DELAY=0 NET_GH_TIMEOUT=0 \
    TARGET="app-misc/demo/" RELEASE_ASSETS_DIR="${rel}" \
        run_under_ci_bash "${WORKFLOW_SCRIPT}" publish-release >/dev/null
    assert_contains "$(cat "${gh_log}")" \
        "api repos/org/repo/releases/tags/deps/demo-1.0" \
        "publish-release queries REST endpoint with GITHUB_REPOSITORY"
    assert_contains "$(cat "${gh_log}")" \
        "release create deps/demo-1.0 --notes" \
        "publish-release creates release on HTTP 404"
    assert_not_contains "$(grep 'release create' "${gh_log}")" \
        "${rel}/${asset}" \
        "publish-release creates release without attaching asset"
    assert_contains "$(cat "${gh_log}")" \
        "release upload deps/demo-1.0 ${rel}/${asset}" \
        "publish-release uploads asset after creating release"
    assert_eq "3" "$(cat "${gh_state}/all")" \
        "publish-release separates create and upload after HTTP 404"

    : > "${gh_log}"
    rm --force --recursive "${gh_state}"
    PATH="${bin_dir}:${PATH}" GH_LOG="${gh_log}" \
    MOCK_GH_STATE_DIR="${gh_state}" \
    MOCK_GH_API_MODE="404" MOCK_GH_RELEASE_CREATE_FAIL_ONCE=1 \
    MOCK_GH_API_JSON_AFTER_CREATE='{"assets":[]}' \
    GITHUB_REPOSITORY="org/repo" \
    NET_GH_RETRIES=3 NET_RETRY_DELAY=0 NET_GH_TIMEOUT=0 \
    TARGET="app-misc/demo" RELEASE_ASSETS_DIR="${rel}" \
        run_under_ci_bash "${PUBLISH_SCRIPT}" >/dev/null 2>&1
    assert_eq "1" "$(grep --count 'release create' "${gh_log}")" \
        "publish-release does not retry create once release exists"
    assert_contains "$(cat "${gh_log}")" \
        "release upload deps/demo-1.0 ${rel}/${asset}" \
        "publish-release uploads asset after create recovery"
    assert_eq "4" "$(cat "${gh_state}/all")" \
        "publish-release recovers from failed create via re-query"

    : > "${gh_log}"
    rm --force --recursive "${gh_state}"
    (
        unset GITHUB_REPOSITORY
        PATH="${bin_dir}:${PATH}" GH_LOG="${gh_log}" \
        MOCK_GH_STATE_DIR="${gh_state}" MOCK_GH_API_MODE="404" \
        NET_GH_RETRIES=1 NET_RETRY_DELAY=0 NET_GH_TIMEOUT=0 \
        TARGET="app-misc/demo" RELEASE_ASSETS_DIR="${rel}" \
            run_under_ci_bash "${PUBLISH_SCRIPT}" >/dev/null
    )
    assert_contains "$(cat "${gh_log}")" \
        "api repos/{owner}/{repo}/releases/tags/deps/demo-1.0" \
        "publish-release falls back to {owner}/{repo}"
}

test_publish_release_api_errors_and_retries() {
    local work="${TMP_DIR}/pub-api-errors"
    local bin_dir="${work}/bin"
    local rel="${work}/rel"
    local gh_log="${work}/gh.log"
    local gh_state="${work}/gh-state"
    local asset="demo-1.0-deps.tar.xz"
    local sha ok_json out

    setup_publish_release_work "${work}"
    sha="$(sha256sum "${rel}/${asset}" | awk '{print $1}')"

    : > "${gh_log}"
    rm --force --recursive "${gh_state}"
    _assert_publish_err "Internal Server Error (HTTP 500)" \
        "publish-release surfaces stderr on persistent 500" \
        PATH="${bin_dir}:${PATH}" GH_LOG="${gh_log}" \
        MOCK_GH_STATE_DIR="${gh_state}" MOCK_GH_API_MODE="500" \
        NET_GH_RETRIES=2 NET_RETRY_DELAY=0 NET_GH_TIMEOUT=0 \
        TARGET="app-misc/demo" RELEASE_ASSETS_DIR="${rel}"
    assert_not_contains "$(cat "${gh_log}")" "release create" \
        "publish-release does not create release on 500"
    assert_eq "2" "$(cat "${gh_state}/all")" \
        "publish-release retries 500 lookup up to NET_GH_RETRIES"

    : > "${gh_log}"
    rm --force --recursive "${gh_state}"
    _assert_publish_err "Error: Failed to query release deps/demo-1.0" \
        "publish-release remaps non-404 exit 75" \
        PATH="${bin_dir}:${PATH}" GH_LOG="${gh_log}" \
        MOCK_GH_STATE_DIR="${gh_state}" MOCK_GH_API_MODE="exit75" \
        NET_GH_RETRIES=2 NET_RETRY_DELAY=0 NET_GH_TIMEOUT=0 \
        TARGET="app-misc/demo" RELEASE_ASSETS_DIR="${rel}"
    assert_not_contains "$(cat "${gh_log}")" "release create" \
        "non-404 exit 75 does not trigger release create"
    assert_eq "2" "$(cat "${gh_state}/all")" \
        "non-404 exit 75 is retried"

    : > "${gh_log}"
    rm --force --recursive "${gh_state}"
    ok_json="$(printf '{"assets":[{"name":"%s","digest":"sha256:%s"}]}' \
        "${asset}" "${sha}")"
    out="$(
        PATH="${bin_dir}:${PATH}" GH_LOG="${gh_log}" \
        MOCK_GH_STATE_DIR="${gh_state}" MOCK_GH_API_MODE="flaky_ok" \
        MOCK_GH_API_JSON="${ok_json}" NET_GH_RETRIES=2 NET_RETRY_DELAY=0 \
        NET_GH_TIMEOUT=0 TARGET="app-misc/demo" RELEASE_ASSETS_DIR="${rel}" \
            run_under_ci_bash "${PUBLISH_SCRIPT}" 2>&1
    )"
    assert_contains "${out}" "skipping upload." \
        "publish-release skips upload when remote digest matches"
    assert_eq "2" "$(cat "${gh_state}/all")" \
        "publish-release retried transient 502 before succeeding"
}

test_publish_release_linear_recovery_lookups() {
    local work="${TMP_DIR}/pub-api-linear"
    local bin_dir="${work}/bin"
    local rel="${work}/rel"
    local gh_log="${work}/gh.log"
    local gh_state="${work}/gh-state"

    setup_publish_release_work "${work}"

    : > "${gh_log}"
    rm --force --recursive "${gh_state}"
    _assert_publish_err "Internal Server Error (HTTP 500)" \
        "publish-release surfaces 500 during create recovery" \
        PATH="${bin_dir}:${PATH}" GH_LOG="${gh_log}" \
        MOCK_GH_STATE_DIR="${gh_state}" MOCK_GH_API_MODE="404" \
        MOCK_GH_RELEASE_CREATE_FAIL=1 MOCK_GH_API_MODE_AFTER_CREATE="500" \
        GITHUB_REPOSITORY="org/repo" \
        NET_GH_RETRIES=4 NET_RETRY_DELAY=0 NET_GH_TIMEOUT=0 \
        TARGET="app-misc/demo" RELEASE_ASSETS_DIR="${rel}"
    assert_eq "4" "$(grep --count 'release create' "${gh_log}")" \
        "publish-release retries create NET_GH_RETRIES times on failure"
    assert_eq "9" "$(cat "${gh_state}/all")" \
        "publish-release avoids nested retries during create recovery"

    : > "${gh_log}"
    rm --force --recursive "${gh_state}"
    _assert_publish_err "Internal Server Error (HTTP 500)" \
        "publish-release surfaces 500 during upload refetch" \
        PATH="${bin_dir}:${PATH}" GH_LOG="${gh_log}" \
        MOCK_GH_STATE_DIR="${gh_state}" MOCK_GH_API_MODE="ok" \
        MOCK_GH_API_JSON='{"assets":[]}' MOCK_GH_RELEASE_UPLOAD_FAIL_ONCE=1 \
        MOCK_GH_API_MODE_AFTER_UPLOAD="500" \
        GITHUB_REPOSITORY="org/repo" \
        NET_GH_RETRIES=4 NET_RETRY_DELAY=0 NET_GH_TIMEOUT=0 \
        TARGET="app-misc/demo" RELEASE_ASSETS_DIR="${rel}"
    assert_eq "1" "$(grep --count 'release upload' "${gh_log}")" \
        "publish-release stops uploading when refetch fails with 500"
    assert_eq "5" "$(cat "${gh_state}/all")" \
        "publish-release avoids nested retries during upload refetch"
}

test_publish_release_digest_validation_errors() {
    local work="${TMP_DIR}/pub-digests-err"
    local bin_dir="${work}/bin"
    local rel="${work}/rel"
    local gh_log="${work}/gh.log"
    local gh_state="${work}/gh-state"
    local asset="demo-1.0-deps.tar.xz"
    local sha other bad_json no_digest_json

    setup_publish_release_work "${work}"
    sha="$(sha256sum "${rel}/${asset}" | awk '{print $1}')"
    other="0000000000000000000000000000000000000000000000000000000000000000"

    bad_json="$(printf '{"assets":[{"name":"%s","digest":"sha256:%s"}]}' \
        "${asset}" "${other}")"
    _assert_publish_err "local: ${sha}, remote: ${other}" \
        "publish-release reports local and remote digests on mismatch" \
        PATH="${bin_dir}:${PATH}" GH_LOG="${gh_log}" \
        MOCK_GH_STATE_DIR="${gh_state}" MOCK_GH_API_MODE="ok" \
        MOCK_GH_API_JSON="${bad_json}" NET_GH_RETRIES=1 NET_RETRY_DELAY=0 \
        NET_GH_TIMEOUT=0 TARGET="app-misc/demo" RELEASE_ASSETS_DIR="${rel}"

    no_digest_json="{\"assets\":[{\"name\":\"${asset}\"}]}"
    _assert_publish_err "is missing a sha256 digest." \
        "publish-release fails closed when remote digest is absent" \
        PATH="${bin_dir}:${PATH}" GH_LOG="${gh_log}" \
        MOCK_GH_STATE_DIR="${gh_state}" MOCK_GH_API_MODE="ok" \
        MOCK_GH_API_JSON="${no_digest_json}" NET_GH_RETRIES=1 \
        NET_RETRY_DELAY=0 NET_GH_TIMEOUT=0 \
        TARGET="app-misc/demo" RELEASE_ASSETS_DIR="${rel}"

    # Malformed REST JSON fails closed and surfaces parser stderr.
    local bad_json_err=""
    local bad_json_rc=0
    bad_json_err="$(
        PATH="${bin_dir}:${PATH}" GH_LOG="${gh_log}" \
        MOCK_GH_STATE_DIR="${gh_state}" MOCK_GH_API_MODE="ok" \
        MOCK_GH_API_JSON="not-json" NET_GH_RETRIES=1 NET_RETRY_DELAY=0 \
        NET_GH_TIMEOUT=0 TARGET="app-misc/demo" RELEASE_ASSETS_DIR="${rel}" \
            run_under_ci_bash "${PUBLISH_SCRIPT}" 2>&1 >/dev/null
    )" || bad_json_rc="${?}"
    assert_eq "1" "${bad_json_rc}" \
        "publish-release exits non-zero on malformed REST JSON"
    assert_contains "${bad_json_err}" "Error: invalid release API JSON" \
        "publish-release surfaces parser stderr on malformed REST JSON"
    assert_contains "${bad_json_err}" \
        "Error: Invalid release API response for deps/demo-1.0." \
        "publish-release rejects malformed REST JSON"
}

test_publish_release_starter_and_retry_uploads() {
    local work="${TMP_DIR}/pub-digests-upload"
    local bin_dir="${work}/bin"
    local rel="${work}/rel"
    local gh_log="${work}/gh.log"
    local gh_state="${work}/gh-state"
    local asset="demo-1.0-deps.tar.xz"
    local sha starter_json retry_starter_json uploaded_ok_json retry_out

    setup_publish_release_work "${work}"
    sha="$(sha256sum "${rel}/${asset}" | awk '{print $1}')"

    : > "${gh_log}"
    rm --force --recursive "${gh_state}"
    PATH="${bin_dir}:${PATH}" GH_LOG="${gh_log}" \
    MOCK_GH_STATE_DIR="${gh_state}" \
    MOCK_GH_API_MODE="ok" MOCK_GH_API_JSON='{"assets":[]}' \
    MOCK_GH_RELEASE_UPLOAD_FAIL_ONCE=1 \
    NET_GH_RETRIES=2 NET_RETRY_DELAY=0 NET_GH_TIMEOUT=0 \
    TARGET="app-misc/demo" RELEASE_ASSETS_DIR="${rel}" \
        run_under_ci_bash "${PUBLISH_SCRIPT}" >/dev/null 2>&1
    assert_contains "$(cat "${gh_log}")" \
        "release upload deps/demo-1.0 ${rel}/${asset}" \
        "publish-release uploads missing asset to existing release"
    assert_eq "4" "$(cat "${gh_state}/all")" \
        "publish-release re-fetches release state before retrying upload"

    : > "${gh_log}"
    rm --force --recursive "${gh_state}"
    starter_json="$(printf \
        '{"assets":[{"id":42,"name":"%s","state":"starter","digest":null}]}' \
        "${asset}")"
    PATH="${bin_dir}:${PATH}" GH_LOG="${gh_log}" \
    MOCK_GH_STATE_DIR="${gh_state}" \
    MOCK_GH_API_MODE="ok" MOCK_GH_API_JSON="${starter_json}" \
    GITHUB_REPOSITORY="org/repo" \
    NET_GH_RETRIES=2 NET_RETRY_DELAY=0 NET_GH_TIMEOUT=0 \
    TARGET="app-misc/demo" RELEASE_ASSETS_DIR="${rel}" \
        run_under_ci_bash "${PUBLISH_SCRIPT}" >/dev/null 2>&1
    assert_contains "$(cat "${gh_log}")" \
        "api --method DELETE repos/org/repo/releases/assets/42" \
        "publish-release deletes initial starter asset before upload"
    assert_contains "$(cat "${gh_log}")" \
        "release upload deps/demo-1.0 ${rel}/${asset}" \
        "publish-release uploads after deleting starter asset"
    assert_not_contains "$(cat "${gh_log}")" "--clobber" \
        "publish-release never uses --clobber on upload"
    assert_eq "3" "$(cat "${gh_state}/all")" \
        "publish-release queries, deletes starter, and uploads"

    : > "${gh_log}"
    rm --force --recursive "${gh_state}"
    retry_starter_json="$(printf \
        '{"assets":[{"id":99,"name":"%s","state":"starter","digest":null}]}' \
        "${asset}")"
    PATH="${bin_dir}:${PATH}" GH_LOG="${gh_log}" \
    MOCK_GH_STATE_DIR="${gh_state}" \
    MOCK_GH_API_MODE="ok" MOCK_GH_API_JSON='{"assets":[]}' \
    MOCK_GH_RELEASE_UPLOAD_FAIL_ONCE=1 \
    MOCK_GH_API_JSON_AFTER_UPLOAD="${retry_starter_json}" \
    GITHUB_REPOSITORY="org/repo" \
    NET_GH_RETRIES=2 NET_RETRY_DELAY=0 NET_GH_TIMEOUT=0 \
    TARGET="app-misc/demo" RELEASE_ASSETS_DIR="${rel}" \
        run_under_ci_bash "${PUBLISH_SCRIPT}" >/dev/null 2>&1
    assert_contains "$(cat "${gh_log}")" \
        "api --method DELETE repos/org/repo/releases/assets/99" \
        "publish-release deletes starter asset left by failed upload"
    assert_not_contains "$(cat "${gh_log}")" "--clobber" \
        "publish-release omits --clobber on starter retry"
    assert_eq "5" "$(cat "${gh_state}/all")" \
        "publish-release re-fetches, deletes starter, and re-uploads"

    : > "${gh_log}"
    rm --force --recursive "${gh_state}"
    uploaded_ok_json="$(printf \
        '{"assets":[{"name":"%s","state":"uploaded","digest":"sha256:%s"}]}' \
        "${asset}" "${sha}")"
    retry_out="$(
        PATH="${bin_dir}:${PATH}" GH_LOG="${gh_log}" \
        MOCK_GH_STATE_DIR="${gh_state}" MOCK_GH_API_MODE="ok" \
        MOCK_GH_API_JSON='{"assets":[]}' MOCK_GH_RELEASE_UPLOAD_FAIL_ONCE=1 \
        MOCK_GH_API_JSON_AFTER_UPLOAD="${uploaded_ok_json}" \
        NET_GH_RETRIES=2 NET_RETRY_DELAY=0 NET_GH_TIMEOUT=0 \
        TARGET="app-misc/demo" RELEASE_ASSETS_DIR="${rel}" \
            run_under_ci_bash "${PUBLISH_SCRIPT}" 2>&1
    )"
    assert_contains "${retry_out}" "skipping upload." \
        "publish-release skips retry upload if server already has asset"
    assert_eq "3" "$(cat "${gh_state}/all")" \
        "publish-release stops after re-fetch sees matching digest"
}

test_publish_release_uploaded_asset_fail_closed() {
    local work="${TMP_DIR}/pub-digests-closed"
    local bin_dir="${work}/bin"
    local rel="${work}/rel"
    local gh_log="${work}/gh.log"
    local gh_state="${work}/gh-state"
    local asset="demo-1.0-deps.tar.xz"
    local sha other uploaded_null_json uploaded_bad_json bad_id bad_id_json

    setup_publish_release_work "${work}"
    sha="$(sha256sum "${rel}/${asset}" | awk '{print $1}')"
    other="0000000000000000000000000000000000000000000000000000000000000000"

    : > "${gh_log}"
    rm --force --recursive "${gh_state}"
    uploaded_null_json="$(printf \
        '{"assets":[{"id":7,"name":"%s","state":"uploaded","digest":null}]}' \
        "${asset}")"
    _assert_publish_err "is missing a sha256 digest." \
        "publish-release fails closed on uploaded asset with null digest" \
        PATH="${bin_dir}:${PATH}" GH_LOG="${gh_log}" \
        MOCK_GH_STATE_DIR="${gh_state}" MOCK_GH_API_MODE="ok" \
        MOCK_GH_API_JSON="${uploaded_null_json}" NET_GH_RETRIES=3 \
        NET_RETRY_DELAY=0 NET_GH_TIMEOUT=0 \
        TARGET="app-misc/demo" RELEASE_ASSETS_DIR="${rel}"
    assert_not_contains "$(cat "${gh_log}")" "DELETE" \
        "publish-release does not delete uploaded asset with null digest"
    assert_eq "1" "$(cat "${gh_state}/all")" \
        "publish-release does not retry missing-digest error"

    : > "${gh_log}"
    rm --force --recursive "${gh_state}"
    uploaded_bad_json="$(printf \
        '{"assets":[{"id":8,"name":"%s","state":"uploaded","digest":"%s"}]}' \
        "${asset}" "sha256:${other}")"
    _assert_publish_err "local: ${sha}, remote: ${other}" \
        "publish-release fails closed on uploaded asset digest mismatch" \
        PATH="${bin_dir}:${PATH}" GH_LOG="${gh_log}" \
        MOCK_GH_STATE_DIR="${gh_state}" MOCK_GH_API_MODE="ok" \
        MOCK_GH_API_JSON="${uploaded_bad_json}" NET_GH_RETRIES=3 \
        NET_RETRY_DELAY=0 NET_GH_TIMEOUT=0 \
        TARGET="app-misc/demo" RELEASE_ASSETS_DIR="${rel}"
    assert_not_contains "$(cat "${gh_log}")" "DELETE" \
        "publish-release does not delete mismatched uploaded asset"
    assert_eq "1" "$(cat "${gh_state}/all")" \
        "publish-release does not retry digest mismatch error"

    # Starter asset with boolean or non-positive ID fails closed.
    local bad_id_err bad_id_rc
    for bad_id in true 0; do
        bad_id_json="$(printf \
            '{"assets":[{"id":%s,"name":"%s","state":"starter"}]}' \
            "${bad_id}" "${asset}")"
        : > "${gh_log}"
        rm --force --recursive "${gh_state}"
        bad_id_err=""
        bad_id_rc=0
        bad_id_err="$(
            PATH="${bin_dir}:${PATH}" GH_LOG="${gh_log}" \
            MOCK_GH_STATE_DIR="${gh_state}" MOCK_GH_API_MODE="ok" \
            MOCK_GH_API_JSON="${bad_id_json}" NET_GH_RETRIES=2 \
            NET_RETRY_DELAY=0 NET_GH_TIMEOUT=0 \
            TARGET="app-misc/demo" RELEASE_ASSETS_DIR="${rel}" \
                run_under_ci_bash "${PUBLISH_SCRIPT}" 2>&1 >/dev/null
        )" || bad_id_rc="${?}"
        assert_eq "1" "${bad_id_rc}" \
            "publish-release exits non-zero on invalid starter asset id"
        assert_contains "${bad_id_err}" "Error: invalid starter asset id" \
            "publish-release surfaces stderr on invalid starter asset id"
        assert_contains "${bad_id_err}" \
            "Error: Invalid release API response for deps/demo-1.0." \
            "publish-release rejects invalid starter asset id"
        assert_not_contains "$(cat "${gh_log}")" "DELETE" \
            "publish-release does not delete starter with invalid id"
        assert_eq "1" "$(cat "${gh_state}/all")" \
            "publish-release does not retry invalid starter id"
    done
}

test_publish_release_parse_and_validate_direct() {
    local work="${TMP_DIR}/publish-parse-direct"
    local valid_env="${work}/valid.env"
    local bad_line_env="${work}/bad-line.env"
    local dup_tag_env="${work}/dup-tag.env"
    local unknown_key_env="${work}/unknown-key.env"
    local out=""

    mkdir --parents "${work}"
    printf 'tag=deps/demo-1.2.3\nasset=demo-1.2.3-deps.tar.xz\n' \
        > "${valid_env}"
    printf 'not-a-kv-line\n' > "${bad_line_env}"
    printf 'tag=deps/demo-1.0\ntag=deps/demo-2.0\n' > "${dup_tag_env}"
    printf 'foo=bar\n' > "${unknown_key_env}"

    out="$(
        bash --noprofile --norc -c '
            source "${1}"
            parsed_tag="" parsed_asset=""
            _parse_release_env "${2}" parsed_tag parsed_asset
            printf "ok=%s|%s\n" "${parsed_tag}" "${parsed_asset}"
            rc1=0
            _parse_release_env "${3}" parsed_tag parsed_asset 2>/dev/null \
                || rc1="${?}"
            rc2=0
            _parse_release_env "${4}" parsed_tag parsed_asset 2>/dev/null \
                || rc2="${?}"
            rc3=0
            _parse_release_env "${5}" parsed_tag parsed_asset 2>/dev/null \
                || rc3="${?}"
            printf "rc=%d,%d,%d|alive=yes\n" "${rc1}" "${rc2}" "${rc3}"
        ' _ "${PUBLISH_SCRIPT}" "${valid_env}" "${bad_line_env}" \
            "${dup_tag_env}" "${unknown_key_env}"
    )"
    assert_contains "${out}" "ok=deps/demo-1.2.3|demo-1.2.3-deps.tar.xz" \
        "_parse_release_env parses valid release.env via namerefs"
    assert_contains "${out}" "rc=1,1,1|alive=yes" \
        "_parse_release_env returns 1 on errors without killing caller"

    out="$(
        bash --noprofile --norc -c '
            source "${1}"
            rc_ok=0
            _validate_release_meta "app-misc/demo" \
                "deps/demo-1.2.3" "demo-1.2.3-deps.tar.xz" || rc_ok="${?}"
            rc_bad_tag=0
            _validate_release_meta "app-misc/demo" \
                "deps/other-1.2.3" "other-1.2.3-deps.tar.xz" \
                2>/dev/null || rc_bad_tag="${?}"
            rc_bad_asset=0
            _validate_release_meta "app-misc/demo" \
                "deps/demo-1.2.3" "wrong-deps.tar.xz" \
                2>/dev/null || rc_bad_asset="${?}"
            printf "ok=%d|tag=%d|asset=%d|alive=yes\n" \
                "${rc_ok}" "${rc_bad_tag}" "${rc_bad_asset}"
        ' _ "${PUBLISH_SCRIPT}"
    )"
    assert_eq "ok=0|tag=1|asset=1|alive=yes" "${out}" \
        "_validate_release_meta returns status without killing caller"
}

test_publish_release_check_digest_direct() {
    local sha="aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
    local alt="bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
    local out=""

    out="$(
        bash --noprofile --norc -c '
            source "${1}"
            a="demo-1.0-deps.tar.xz"
            s="${2}"
            alt="${3}"
            j_ok="{\"assets\":[{\"name\":\"${a}\","
            j_ok+="\"digest\":\"sha256:${s}\"}]}"
            j_mis="{\"assets\":[{\"name\":\"${a}\","
            j_mis+="\"digest\":\"sha256:${alt}\"}]}"
            j_nodig="{\"assets\":[{\"name\":\"${a}\",\"digest\":null}]}"
            j_start="{\"assets\":[{\"name\":\"${a}\","
            j_start+="\"state\":\"starter\",\"id\":42}]}"
            j_empty="{\"assets\":[]}"
            r_ok="$(_check_release_asset_digest "${a}" "${s}" "${j_ok}")"
            r_mis="$(_check_release_asset_digest "${a}" "${s}" "${j_mis}")"
            r_nd="$(_check_release_asset_digest "${a}" "${s}" "${j_nodig}")"
            r_st="$(_check_release_asset_digest "${a}" "${s}" "${j_start}")"
            r_em="$(_check_release_asset_digest "${a}" "${s}" "${j_empty}")"
            printf "exists=%s\nmismatch=%s\nnodig=%s\nstarter=%s\n" \
                "${r_ok}" "${r_mis}" "${r_nd}" "${r_st}"
            printf "missing=%s\n" "${r_em}"
            rc_bad=0
            _check_release_asset_digest "${a}" "${s}" "not-json" \
                >/dev/null 2>&1 || rc_bad="${?}"
            printf "bad_rc=%d\n" "${rc_bad}"
        ' _ "${PUBLISH_SCRIPT}" "${sha}" "${alt}"
    )"
    assert_contains "${out}" "exists=exists" \
        "_check_release_asset_digest detects matching digest"
    assert_contains "${out}" "mismatch=mismatch ${alt}" \
        "_check_release_asset_digest detects mismatched digest"
    assert_contains "${out}" "nodig=missing-digest" \
        "_check_release_asset_digest detects missing digest"
    assert_contains "${out}" "starter=starter 42" \
        "_check_release_asset_digest detects starter asset"
    assert_contains "${out}" "missing=missing" \
        "_check_release_asset_digest detects missing asset"
    assert_contains "${out}" "bad_rc=1" \
        "_check_release_asset_digest returns 1 on invalid JSON"
}

test_publish_release_upload_and_stub_direct() {
    local work="${TMP_DIR}/publish-upload-stub"
    local rel_dir="${work}/release"
    local out=""

    mkdir --parents "${rel_dir}"

    out="$(
        bash --noprofile --norc -c '
            source "${1}"
            net_gh_once() { return 76; }
            rc76=0
            _upload_release_asset "deps/demo-1.0" "demo-1.0-deps.tar.xz" \
                "/tmp/a.tar.xz" >/dev/null || rc76="${?}"
            net_gh_once() { return 2; }
            rc2=0
            _upload_release_asset "deps/demo-1.0" "demo-1.0-deps.tar.xz" \
                "/tmp/a.tar.xz" >/dev/null || rc2="${?}"
            printf "rc76=%d|rc2=%d\n" "${rc76}" "${rc2}"
        ' _ "${PUBLISH_SCRIPT}"
    )"
    assert_eq "rc76=1|rc2=2" "${out}" \
        "_upload_release_asset remaps exit 76 to 1 and preserves other codes"

    printf 'tag=deps/demo-1.0\nasset=demo-1.0-deps.tar.xz\n' \
        > "${rel_dir}/release.env"
    printf 'payload\n' > "${rel_dir}/demo-1.0-deps.tar.xz"
    out="$(
        bash --noprofile --norc -c '
            source "${1}"
            net_retry() {
                printf "stub-net-retry:%s\n" "${1}"
                return 1
            }
            rc_pub=0
            TARGET="app-misc/demo" RELEASE_ASSETS_DIR="${2}" \
                publish_release 2>/dev/null || rc_pub="${?}"
            printf "pub_rc=%d|alive=yes\n" "${rc_pub}"
            net_retry "still-stub" || true
        ' _ "${PUBLISH_SCRIPT}" "${rel_dir}"
    )"
    assert_contains "${out}" "pub_rc=1|alive=yes" \
        "publish_release returns 1 without killing caller"
    assert_contains "${out}" "stub-net-retry:still-stub" \
        "publish_release preserves pre-defined net_retry stub"
}

test_release_asset_digest_unit_tests
test_publish_release_cli_and_source_guard
test_publish_release_validation
test_publish_release_create_and_recovery
test_publish_release_api_errors_and_retries
test_publish_release_linear_recovery_lookups
test_publish_release_digest_validation_errors
test_publish_release_starter_and_retry_uploads
test_publish_release_uploaded_asset_fail_closed
test_publish_release_parse_and_validate_direct
test_publish_release_check_digest_direct
test_publish_release_upload_and_stub_direct
echo "All publish-release tests passed."
