#!/usr/bin/env bash
# Offline direct helper unit tests for .scripts/fetch-chrome-tree.sh.

set -euo pipefail

TESTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${TESTS_DIR}/.." && pwd)"
SCRIPT_DIR="${REPO_ROOT}/.scripts"
REAL_GIT="$(command -v git)"

# shellcheck source=tests/lib/assert.sh
source "${TESTS_DIR}/lib/assert.sh"
# shellcheck source=tests/lib/chrome-tree-helpers.sh
source "${TESTS_DIR}/lib/chrome-tree-helpers.sh"

TMP_DIR="$(mktemp --directory)"
trap 'rm --force --recursive "${TMP_DIR}"' EXIT

test_fetch_chrome_tree_source_preserves_stubs() {
    # Generic source-safety invariants are enforced by lint.sh.
    local guard_out

    guard_out="$(
        bash -c '
            set -euo pipefail
            net_retry() { printf "stub-net-retry\n"; }
            gpg_verify_pinned_commit() { printf "stub-gpg-verify\n"; }
            source "'"${SCRIPT_DIR}/fetch-chrome-tree.sh"'"
            net_retry
            gpg_verify_pinned_commit
        '
    )"
    assert_eq "$(printf 'stub-net-retry\nstub-gpg-verify')" "${guard_out}" \
        "sourcing fetch-chrome-tree.sh preserves pre-defined stubs"
}

test_fetch_chrome_tree_resolve_verified_child_tree_direct() {
    local work="${TMP_DIR}/fetch-chrome-direct"
    local bare_git="${work}/verify.git"
    local child_oid="1111111111111111111111111111111111111111"
    local parent_oid valid_json out=""
    local rc=0

    mkdir --parents "${bare_git}"
    git init --bare --quiet "${bare_git}"

    parent_oid="$(
        printf '040000 tree %s\twww-client\0' "${child_oid}" |
            GIT_DIR="${bare_git}" git mktree --missing -z
    )"
    valid_json="$(
        printf '{"truncated":false,"tree":[{"mode":"040000",'
        printf '"type":"tree","sha":"%s","path":"www-client"}]}' \
            "${child_oid}"
    )"

    # 1. Verified child tree resolves cleanly
    out="$(
        # shellcheck source=.scripts/fetch-chrome-tree.sh
        source "${SCRIPT_DIR}/fetch-chrome-tree.sh"
        net_gh() { printf '%s' "${valid_json}"; }
        resolve_verified_child_tree \
            "${parent_oid}" "www-client" "${bare_git}"
    )"
    assert_eq "${child_oid}" "${out}" \
        "resolve_verified_child_tree returns verified child OID"

    # 2. Transient API error returns 2
    rc=0
    (
        # shellcheck source=.scripts/fetch-chrome-tree.sh
        source "${SCRIPT_DIR}/fetch-chrome-tree.sh"
        net_gh() { return 1; }
        resolve_verified_child_tree \
            "${parent_oid}" "www-client" "${bare_git}"
    ) || rc="${?}"
    assert_eq "2" "${rc}" \
        "resolve_verified_child_tree returns 2 on API error"

    # 3. Truncated JSON fails closed with exit 1
    rc=0
    out="$(
        # shellcheck source=.scripts/fetch-chrome-tree.sh
        source "${SCRIPT_DIR}/fetch-chrome-tree.sh"
        net_gh() { printf '{"truncated":true,"tree":[]}'; }
        resolve_verified_child_tree \
            "${parent_oid}" "www-client" "${bare_git}" 2>&1
    )" || rc="${?}"
    assert_eq "1" "${rc}" \
        "resolve_verified_child_tree fails closed on truncated tree"
    assert_contains "${out}" "truncated or malformed" \
        "resolve_verified_child_tree reports truncated response"

    # 4. Tampered tree hash fails closed with exit 1
    rc=0
    out="$(
        # shellcheck source=.scripts/fetch-chrome-tree.sh
        source "${SCRIPT_DIR}/fetch-chrome-tree.sh"
        net_gh() { printf '%s' "${valid_json}"; }
        resolve_verified_child_tree \
            "2222222222222222222222222222222222222222" \
            "www-client" "${bare_git}" 2>&1
    )" || rc="${?}"
    assert_eq "1" "${rc}" \
        "resolve_verified_child_tree fails closed on hash mismatch"
    assert_contains "${out}" "Tree hash mismatch" \
        "resolve_verified_child_tree reports tree hash mismatch"

    # 5. Missing child tree fails closed with exit 1
    rc=0
    out="$(
        # shellcheck source=.scripts/fetch-chrome-tree.sh
        source "${SCRIPT_DIR}/fetch-chrome-tree.sh"
        net_gh() { printf '%s' "${valid_json}"; }
        resolve_verified_child_tree \
            "${parent_oid}" "missing-child" "${bare_git}" 2>&1
    )" || rc="${?}"
    assert_eq "1" "${rc}" \
        "resolve_verified_child_tree fails closed on missing child"
    assert_contains "${out}" "Child tree 'missing-child' not found" \
        "resolve_verified_child_tree reports missing child tree"
}

test_fetch_chrome_tree_parse_args_direct() {
    local out=""
    local rc=0

    # 1. Missing mirror_dir fails with exit 1 and prints usage
    rc=0
    out="$(
        # shellcheck source=.scripts/fetch-chrome-tree.sh
        source "${SCRIPT_DIR}/fetch-chrome-tree.sh"
        parse_args 2>&1
    )" || rc="${?}"
    assert_eq "1" "${rc}" "parse_args requires explicit mirror_dir"
    assert_contains "${out}" "Error: Missing required argument: mirror_dir" \
        "parse_args reports missing mirror_dir"
    assert_contains "${out}" "Usage: fetch-chrome-tree.sh" \
        "parse_args prints usage when mirror_dir is omitted"

    # 2. Explicit positional mirror directory
    out="$(
        # shellcheck source=.scripts/fetch-chrome-tree.sh
        source "${SCRIPT_DIR}/fetch-chrome-tree.sh"
        SHOW_HELP=0
        MIRROR_ARG=""
        parse_args "/custom/mirror"
        printf 'help=%s|mirror=%s\n' "${SHOW_HELP}" "${MIRROR_ARG}"
    )"
    assert_eq "help=0|mirror=/custom/mirror" "${out}" \
        "parse_args accepts positional mirror_dir"

    # 3. End-of-options marker allows dash-prefixed mirror_dir
    out="$(
        # shellcheck source=.scripts/fetch-chrome-tree.sh
        source "${SCRIPT_DIR}/fetch-chrome-tree.sh"
        SHOW_HELP=0
        MIRROR_ARG=""
        parse_args -- -dash-mirror
        printf 'help=%s|mirror=%s\n' "${SHOW_HELP}" "${MIRROR_ARG}"
    )"
    assert_eq "help=0|mirror=-dash-mirror" "${out}" \
        "parse_args supports -- separator"

    # 4. Help flags set SHOW_HELP=1 and exit 0
    local flag
    for flag in -h --help; do
        out="$(
            # shellcheck source=.scripts/fetch-chrome-tree.sh
            source "${SCRIPT_DIR}/fetch-chrome-tree.sh"
            SHOW_HELP=0
            MIRROR_ARG=""
            parse_args "${flag}"
            printf 'help=%s\n' "${SHOW_HELP}"
        )"
        assert_eq "help=1" "${out}" \
            "parse_args ${flag} sets SHOW_HELP=1"
    done

    # 5. Unknown option fails with exit 1 and prints usage to stderr
    rc=0
    out="$(
        # shellcheck source=.scripts/fetch-chrome-tree.sh
        source "${SCRIPT_DIR}/fetch-chrome-tree.sh"
        parse_args --bogus 2>&1
    )" || rc="${?}"
    assert_eq "1" "${rc}" "parse_args rejects unknown option with exit 1"
    assert_contains "${out}" "Error: Unknown option: --bogus" \
        "parse_args reports unknown option"
    assert_contains "${out}" "Usage: fetch-chrome-tree.sh" \
        "parse_args prints usage on unknown option"
}

setup_resolve_chrome_tree_fixture() {
    local bare_git="${1}"
    local chrome_oid="${2}"

    mkdir --parents "${bare_git}"
    git init --bare --quiet "${bare_git}"

    FIXTURE_WWW_OID="$(
        printf '040000 tree %s\tgoogle-chrome\0' "${chrome_oid}" |
            GIT_DIR="${bare_git}" git mktree --missing -z
    )"
    FIXTURE_ROOT_OID="$(
        printf '040000 tree %s\twww-client\0' "${FIXTURE_WWW_OID}" |
            GIT_DIR="${bare_git}" git mktree --missing -z
    )"
    FIXTURE_ROOT_JSON="$(
        printf '{"truncated":false,"tree":[{"mode":"040000",'
        printf '"type":"tree","sha":"%s","path":"www-client"}]}' \
            "${FIXTURE_WWW_OID}"
    )"
    FIXTURE_WWW_JSON="$(
        printf '{"truncated":false,"tree":[{"mode":"040000",'
        printf '"type":"tree","sha":"%s","path":"google-chrome"}]}' \
            "${chrome_oid}"
    )"
}

test_fetch_chrome_tree_resolve_oid_happy_and_api_errors() {
    local work="${TMP_DIR}/fetch-chrome-resolve-oid-api"
    local bare_git="${work}/verify.git"
    local chrome_oid="3333333333333333333333333333333333333333"
    local out=""
    local rc=0

    setup_resolve_chrome_tree_fixture "${bare_git}" "${chrome_oid}"

    out="$(
        # shellcheck source=.scripts/fetch-chrome-tree.sh
        source "${SCRIPT_DIR}/fetch-chrome-tree.sh"
        net_gh() {
            case "${2}" in
                *"/${FIXTURE_ROOT_OID}") printf '%s' "${FIXTURE_ROOT_JSON}" ;;
                *"/${FIXTURE_WWW_OID}") printf '%s' "${FIXTURE_WWW_JSON}" ;;
                *) return 1 ;;
            esac
        }
        resolve_chrome_tree_oid "${FIXTURE_ROOT_OID}" "${bare_git}"
    )"
    assert_eq "${chrome_oid}" "${out}" \
        "resolve_chrome_tree_oid resolves two-hop chrome tree OID"

    rc=0
    (
        # shellcheck source=.scripts/fetch-chrome-tree.sh
        source "${SCRIPT_DIR}/fetch-chrome-tree.sh"
        net_gh() { return 1; }
        resolve_chrome_tree_oid "${FIXTURE_ROOT_OID}" "${bare_git}"
    ) || rc="${?}"
    assert_eq "2" "${rc}" \
        "resolve_chrome_tree_oid returns 2 on first-hop API error"

    rc=0
    (
        # shellcheck source=.scripts/fetch-chrome-tree.sh
        source "${SCRIPT_DIR}/fetch-chrome-tree.sh"
        net_gh() {
            case "${2}" in
                *"/${FIXTURE_ROOT_OID}") printf '%s' "${FIXTURE_ROOT_JSON}" ;;
                *) return 1 ;;
            esac
        }
        resolve_chrome_tree_oid "${FIXTURE_ROOT_OID}" "${bare_git}"
    ) || rc="${?}"
    assert_eq "2" "${rc}" \
        "resolve_chrome_tree_oid returns 2 on second-hop API error"
}

test_fetch_chrome_tree_resolve_oid_integrity_errors() {
    local work="${TMP_DIR}/fetch-chrome-resolve-oid-integrity"
    local bare_git="${work}/verify.git"
    local chrome_oid="3333333333333333333333333333333333333333"
    local out=""
    local rc=0

    setup_resolve_chrome_tree_fixture "${bare_git}" "${chrome_oid}"

    out="$(
        # shellcheck source=.scripts/fetch-chrome-tree.sh
        source "${SCRIPT_DIR}/fetch-chrome-tree.sh"
        net_gh() { printf '{"truncated":true,"tree":[]}'; }
        resolve_chrome_tree_oid "${FIXTURE_ROOT_OID}" "${bare_git}" 2>&1
    )" || rc="${?}"
    assert_eq "1" "${rc}" \
        "resolve_chrome_tree_oid fails closed on first-hop error"
    assert_contains "${out}" "truncated or malformed" \
        "resolve_chrome_tree_oid reports first-hop integrity error"

    rc=0
    out="$(
        # shellcheck source=.scripts/fetch-chrome-tree.sh
        source "${SCRIPT_DIR}/fetch-chrome-tree.sh"
        net_gh() {
            case "${2}" in
                *"/${FIXTURE_ROOT_OID}") printf '%s' "${FIXTURE_ROOT_JSON}" ;;
                *) printf '{"truncated":true,"tree":[]}' ;;
            esac
        }
        resolve_chrome_tree_oid "${FIXTURE_ROOT_OID}" "${bare_git}" 2>&1
    )" || rc="${?}"
    assert_eq "1" "${rc}" \
        "resolve_chrome_tree_oid fails closed on second-hop error"
    assert_contains "${out}" "truncated or malformed" \
        "resolve_chrome_tree_oid reports second-hop integrity error"
}

test_fetch_chrome_tree_fetch_oid_direct() {
    local work="${TMP_DIR}/fetch-chrome-fetch-oid"
    local mirror_dir="${work}/mirror"
    local log_file="${work}/fetch.log"
    local count_file="${work}/fetch.count"
    local oid="4444444444444444444444444444444444444444"
    local rc=0

    mkdir --parents "${mirror_dir}"

    # 1. Explicit mirror_dir passes -C and pipes tree OID on stdin
    : > "${log_file}"
    (
        # shellcheck source=.scripts/fetch-chrome-tree.sh
        source "${SCRIPT_DIR}/fetch-chrome-tree.sh"
        net_git() {
            local stdin_val
            stdin_val="$(cat)"
            printf 'lazy=%s|stdin=%s|args=%s\n' \
                "${GIT_NO_LAZY_FETCH:-}" "${stdin_val}" "${*}" \
                >> "${log_file}"
        }
        _fetch_chrome_tree_oid "${oid}" "${mirror_dir}"
    )
    local expected_args="-C ${mirror_dir} -c fetch.negotiationAlgorithm=noop"
    expected_args+=" fetch --no-filter --no-tags --no-write-fetch-head"
    expected_args+=" --stdin origin"
    assert_eq "lazy=1|stdin=${oid}|args=${expected_args}" \
        "$(cat "${log_file}")" \
        "_fetch_chrome_tree_oid passes -C mirror_dir and pipes OID"

    # 2. Omitted mirror_dir defaults to -C .
    : > "${log_file}"
    (
        # shellcheck source=.scripts/fetch-chrome-tree.sh
        source "${SCRIPT_DIR}/fetch-chrome-tree.sh"
        net_git() {
            cat >/dev/null
            printf '%s\n' "${*}" >> "${log_file}"
        }
        _fetch_chrome_tree_oid "${oid}"
    )
    assert_contains "$(cat "${log_file}")" "-C . -c " \
        "_fetch_chrome_tree_oid defaults mirror_dir to ."

    # 3. Retrying via net_retry re-pipes OID and succeeds on second attempt
    : > "${log_file}"
    rm --force "${count_file}"
    (
        # shellcheck source=.scripts/fetch-chrome-tree.sh
        source "${SCRIPT_DIR}/fetch-chrome-tree.sh"
        net_git() {
            local stdin_val count=0
            stdin_val="$(cat)"
            if [[ -f "${count_file}" ]]; then
                count="$(cat "${count_file}")"
            fi
            count=$(( count + 1 ))
            printf '%d\n' "${count}" > "${count_file}"
            printf '%d:%s\n' "${count}" "${stdin_val}" >> "${log_file}"
            if (( count == 1 )); then
                return 128
            fi
        }
        NET_GIT_RETRIES=2 NET_RETRY_DELAY=0 \
            net_retry _fetch_chrome_tree_oid "${oid}" "${mirror_dir}" \
            2>/dev/null
    )
    assert_eq "2" "$(cat "${count_file}")" \
        "_fetch_chrome_tree_oid retries once through net_retry"
    assert_eq "$(printf '1:%s\n2:%s' "${oid}" "${oid}")" \
        "$(cat "${log_file}")" \
        "_fetch_chrome_tree_oid re-pipes tree OID on retry"

    # 4. Persistent failure returns non-zero after NET_GIT_RETRIES attempts
    rm --force "${count_file}"
    rc=0
    (
        # shellcheck source=.scripts/fetch-chrome-tree.sh
        source "${SCRIPT_DIR}/fetch-chrome-tree.sh"
        net_git() {
            local count=0
            cat >/dev/null
            if [[ -f "${count_file}" ]]; then
                count="$(cat "${count_file}")"
            fi
            count=$(( count + 1 ))
            printf '%d\n' "${count}" > "${count_file}"
            return 128
        }
        NET_GIT_RETRIES=2 NET_RETRY_DELAY=0 \
            net_retry _fetch_chrome_tree_oid "${oid}" "${mirror_dir}" \
            2>/dev/null
    ) || rc="${?}"
    assert_eq "128" "${rc}" \
        "_fetch_chrome_tree_oid propagates persistent fetch failure"
    assert_eq "2" "$(cat "${count_file}")" \
        "_fetch_chrome_tree_oid exhausts NET_GIT_RETRIES on failure"
}

test_fetch_chrome_tree_fallback_clone_happy_and_retry() {
    local work="${TMP_DIR}/fetch-chrome-fallback-happy"
    local origin_dir="${work}/origin.git"
    local mirror_dir="${work}/gentoo-mirror"
    local caller_dir="${work}/caller-cwd"
    local bin_dir="${work}/bin"
    local state_dir="${work}/git-state"
    local verify_log="${work}/verify.log"
    local key_file="${work}/custom-key.asc"
    local extracted="${mirror_dir}/www-client/google-chrome"
    local out=""

    setup_fetch_chrome_tree_work "${work}"
    mkdir --parents "${caller_dir}"
    printf 'dummy key\n' > "${key_file}"

    clone_partial_chrome_mirror "${origin_dir}" "${mirror_dir}"
    : > "${verify_log}"
    out="$(
        cd "${caller_dir}"
        PATH="${bin_dir}:${PATH}"
        # shellcheck source=.scripts/fetch-chrome-tree.sh
        source "${SCRIPT_DIR}/fetch-chrome-tree.sh"
        gpg_verify_pinned_commit() {
            printf 'args=%s\n' "${*}" >> "${verify_log}"
            return 0
        }
        fallback_sparse_clone \
            "${mirror_dir}" \
            "file://${origin_dir}" \
            "Custom fallback reason" \
            "${key_file}" \
            custom_gpg_track 2>&1
        printf 'PWD=%s\n' "${PWD}"
    )"
    assert_contains "${out}" \
        "Warning: Custom fallback reason; falling back to sparse-checkout" \
        "fallback_sparse_clone logs custom reason"
    assert_contains "${out}" "PWD=${caller_dir}" \
        "fallback_sparse_clone preserves caller working directory"
    local verify_line=""
    verify_line="$(cat "${verify_log}")"
    assert_contains "${verify_line}" \
        " HEAD ${key_file} custom_gpg_track" \
        "fallback_sparse_clone forwards key_file and gpg_track_var"
    assert_not_contains "${verify_line}" "args=${mirror_dir} " \
        "fallback_sparse_clone verifies staged clone before updating target"
    if [[ ! -f "${extracted}/google-chrome-130.0.0.1.ebuild" ]]; then
        fail "fallback_sparse_clone did not check out chrome ebuild"
    fi

    clone_partial_chrome_mirror "${origin_dir}" "${mirror_dir}"
    rm --force --recursive "${state_dir}"
    (
        cd "${caller_dir}"
        MOCK_GIT_CLONE_PARTIAL_TARGET=1 \
        MOCK_GIT_FAIL_ONCE_SUBS="clone" \
        MOCK_GIT_STATE_DIR="${state_dir}" \
        NET_GIT_RETRIES=2 \
        NET_RETRY_DELAY=0 \
        PATH="${bin_dir}:${PATH}" \
            bash -c '
                set -euo pipefail
                source "'"${SCRIPT_DIR}/fetch-chrome-tree.sh"'"
                gpg_verify_pinned_commit() { return 0; }
                fallback_sparse_clone "'"${mirror_dir}"'" \
                    "file://'"${origin_dir}"'"
            ' >/dev/null 2>&1
    )
    assert_eq "2" "$(cat "${state_dir}/clone")" \
        "fallback_sparse_clone retries transient clone failure"
    if [[ -e "${mirror_dir}/partial.tmp" ]]; then
        fail "fallback_sparse_clone left partial file after retry"
    fi
    if [[ ! -f "${extracted}/google-chrome-130.0.0.1.ebuild" ]]; then
        fail "fallback_sparse_clone retry did not check out chrome ebuild"
    fi
}

test_fetch_chrome_tree_fallback_clone_failures() {
    local work="${TMP_DIR}/fetch-chrome-fallback-fail"
    local origin_dir="${work}/origin.git"
    local mirror_dir="${work}/gentoo-mirror"
    local caller_dir="${work}/caller-cwd"
    local bin_dir="${work}/bin"
    local state_dir="${work}/git-state"
    local verify_log="${work}/verify.log"
    local extracted="${mirror_dir}/www-client/google-chrome"
    local rc=0

    setup_fetch_chrome_tree_work "${work}"
    mkdir --parents "${caller_dir}"

    clone_partial_chrome_mirror "${origin_dir}" "${mirror_dir}"
    rm --force --recursive "${state_dir}"
    : > "${verify_log}"
    (
        cd "${caller_dir}"
        MOCK_GIT_FAIL_SUBS="sparse-checkout" \
        MOCK_GIT_STATE_DIR="${state_dir}" \
        NET_GIT_RETRIES=2 \
        NET_RETRY_DELAY=0 \
        PATH="${bin_dir}:${PATH}" \
            bash -c '
                set -euo pipefail
                source "'"${SCRIPT_DIR}/fetch-chrome-tree.sh"'"
                gpg_verify_pinned_commit() {
                    printf "called\n" >> "'"${verify_log}"'"
                    return 0
                }
                fallback_sparse_clone "'"${mirror_dir}"'" \
                    "file://'"${origin_dir}"'"
            ' >/dev/null 2>&1
    ) || rc="${?}"
    assert_eq "128" "${rc}" \
        "fallback_sparse_clone propagates persistent clone exit code"
    assert_eq "" "$(cat "${verify_log}")" \
        "fallback_sparse_clone skips GPG verification after clone failure"

    clone_partial_chrome_mirror "${origin_dir}" "${mirror_dir}"
    rc=0
    (
        cd "${caller_dir}"
        PATH="${bin_dir}:${PATH}"
        # shellcheck source=.scripts/fetch-chrome-tree.sh
        source "${SCRIPT_DIR}/fetch-chrome-tree.sh"
        gpg_verify_pinned_commit() { return 1; }
        fallback_sparse_clone \
            "${mirror_dir}" "file://${origin_dir}" >/dev/null 2>&1
    ) || rc="${?}"
    assert_eq "1" "${rc}" \
        "fallback_sparse_clone returns 1 when GPG verification fails"
    if [[ -e "${extracted}" ]]; then
        fail "fallback_sparse_clone left chrome tree after failed GPG verify"
    fi
}

test_fetch_chrome_tree_source_preserves_stubs
test_fetch_chrome_tree_resolve_verified_child_tree_direct
test_fetch_chrome_tree_parse_args_direct
test_fetch_chrome_tree_resolve_oid_happy_and_api_errors
test_fetch_chrome_tree_resolve_oid_integrity_errors
test_fetch_chrome_tree_fetch_oid_direct
test_fetch_chrome_tree_fallback_clone_happy_and_retry
test_fetch_chrome_tree_fallback_clone_failures
echo "All fetch-chrome-tree helper tests passed."
