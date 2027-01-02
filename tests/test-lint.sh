#!/usr/bin/env bash
# Offline unit tests for find_yaml_python, profile env checks, and lint.sh CLI.

set -euo pipefail

TESTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${TESTS_DIR}/.." && pwd)"
LINT_SCRIPT="${REPO_ROOT}/lint.sh"

# shellcheck source=tests/lib/assert.sh
source "${TESTS_DIR}/lib/assert.sh"

# shellcheck source=lint.sh
source "${REPO_ROOT}/lint.sh"

TMP_DIR="$(mktemp --directory)"
trap 'rm --force --recursive "${TMP_DIR}"' EXIT

test_find_yaml_python() {
    local py_bin
    py_bin="$(find_yaml_python)"
    if ! "${py_bin}" -c 'import yaml' 2>/dev/null; then
        fail "find_yaml_python returned interpreter without PyYAML"
    fi

    local mock_dir="${TMP_DIR}/mock-py"
    mkdir --parents "${mock_dir}"
    cat > "${mock_dir}/no-yaml" <<'EOF'
#!/usr/bin/env bash
exit 1
EOF
    cat > "${mock_dir}/with-yaml" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
    chmod +x "${mock_dir}/no-yaml" "${mock_dir}/with-yaml"

    local selected
    selected="$(
        find_yaml_python "${mock_dir}/missing" \
            "${mock_dir}/no-yaml" \
            "${mock_dir}/with-yaml"
    )"
    assert_eq "${mock_dir}/with-yaml" "${selected}" \
        "find_yaml_python falls back to working candidate"

    local output=""
    local rc=0
    output="$(
        find_yaml_python "${mock_dir}/missing" "${mock_dir}/no-yaml" 2>&1
    )" || rc="${?}"
    assert_eq "1" "${rc}" "find_yaml_python exits 1 when PyYAML is absent"
    assert_contains "${output}" \
        "ERROR: python3 with PyYAML (python3-yaml) is required" \
        "find_yaml_python prints clear error when PyYAML is absent"
}

assert_profile_env_check_fails() {
    local profile_dir="${1}"
    local expected="${2}"
    local label="${3}"
    local output=""
    local rc=0

    output="$(check_profile_env "${profile_dir}" 2>&1)" || rc="${?}"
    if (( rc == 0 )); then
        fail "${label}: expected non-zero exit status"
    fi
    assert_contains "${output}" "${expected}" "${label}"
}

test_check_profile_env_valid_and_ifs() {
    local file_profile="${TMP_DIR}/penv-valid-file"
    mkdir --parents "${file_profile}/env"
    printf 'CFLAGS="-O2"\n' > "${file_profile}/env/a.conf"
    printf 'CFLAGS="-O1"\n' > "${file_profile}/env/b.conf"
    cat > "${file_profile}/package.env" <<'EOF'
# comment line
app-misc/demo a.conf
app-misc/demo:2 b.conf # inline comment
=app-misc/demo-1.0 a.conf b.conf
=app-misc/demo-1.0-r1 a.conf
EOF

    local output
    output="$(IFS=':' check_profile_env "${file_profile}")"
    assert_contains "${output}" \
        "Checked 2 profile env files and 5 package.env targets." \
        "check_profile_env accepts valid file fixture under custom IFS"

    local dir_profile="${TMP_DIR}/penv-valid-dir"
    mkdir --parents "${dir_profile}/env" "${dir_profile}/package.env"
    printf 'CFLAGS="-O2"\n' > "${dir_profile}/env/one.conf"
    printf 'app-misc/demo\tone.conf\n' > "${dir_profile}/package.env/01-demo"

    output="$(check_profile_env "${dir_profile}")"
    assert_contains "${output}" \
        "Checked 1 profile env files and 1 package.env targets." \
        "check_profile_env accepts valid directory fixture"
}

test_check_profile_env_errors() {
    local no_env="${TMP_DIR}/penv-no-env"
    mkdir --parents "${no_env}/env"
    printf 'app-misc/demo a.conf\n' > "${no_env}/package.env"
    assert_profile_env_check_fails "${no_env}" \
        "ERROR: No profile env files found in" \
        "missing env/*.conf fails"

    local no_penv="${TMP_DIR}/penv-no-target"
    mkdir --parents "${no_penv}/env"
    printf 'CFLAGS="-O2"\n' > "${no_penv}/env/a.conf"
    assert_profile_env_check_fails "${no_penv}" \
        "ERROR: No package.env files found at" \
        "non-existent package.env target fails"

    local empty_dir="${TMP_DIR}/penv-empty-dir"
    mkdir --parents "${empty_dir}/env" "${empty_dir}/package.env"
    printf 'CFLAGS="-O2"\n' > "${empty_dir}/env/a.conf"
    assert_profile_env_check_fails "${empty_dir}" \
        "ERROR: No package.env files found at" \
        "empty package.env directory fails"

    local missing_target="${TMP_DIR}/penv-missing-target"
    mkdir --parents "${missing_target}/env"
    printf 'CFLAGS="-O2"\n' > "${missing_target}/env/a.conf"
    printf '\napp-misc/demo\n' > "${missing_target}/package.env"
    assert_profile_env_check_fails "${missing_target}" \
        "package.env:2: missing env target for app-misc/demo" \
        "missing env target reports file and line number"

    local missing_file="${TMP_DIR}/penv-missing-file"
    mkdir --parents "${missing_file}/env"
    printf 'CFLAGS="-O2"\n' > "${missing_file}/env/a.conf"
    printf 'app-misc/demo nope.conf\n' > "${missing_file}/package.env"
    assert_profile_env_check_fails "${missing_file}" \
        "package.env:1: missing profile env file" \
        "missing env file reports file and line number"

    local bad_atoms="${TMP_DIR}/penv-bad-atoms"
    mkdir --parents "${bad_atoms}/env"
    printf 'CFLAGS="-O2"\n' > "${bad_atoms}/env/a.conf"
    local bad_atom
    for bad_atom in \
        '>=app-misc/demo-1.0' \
        '<=app-misc/demo-1.0' \
        '~app-misc/demo-1.0' \
        '<app-misc/demo-1.0' \
        '>app-misc/demo-1.0' \
        'demo' \
        '=app-misc/demo' \
        'app-misc/demo:0/1'; do
        printf '%s a.conf\n' "${bad_atom}" > "${bad_atoms}/package.env"
        assert_profile_env_check_fails "${bad_atoms}" \
            "package.env:1: unsupported atom '${bad_atom}'" \
            "check_profile_env rejects ${bad_atom}"
        assert_profile_env_check_fails "${bad_atoms}" \
            "supported: cp, cp:slot, =cpv, =cpf" \
            "check_profile_env lists supported formats for ${bad_atom}"
    done
}

assert_lint_cli_help() {
    local flag="${1}"
    local stdout_file="${TMP_DIR}/lint-help.out"
    local stderr_file="${TMP_DIR}/lint-help.err"
    local out
    local rc=0

    "${LINT_SCRIPT}" "${flag}" \
        >"${stdout_file}" 2>"${stderr_file}" || rc="${?}"
    assert_eq "0" "${rc}" "lint.sh ${flag} exits 0"
    out="$(cat "${stdout_file}")"
    assert_contains "${out}" "Usage: lint.sh" \
        "lint.sh ${flag} prints usage to stdout"
    assert_contains "${out}" "Environment:" \
        "lint.sh ${flag} prints Environment section"
    assert_contains "${out}" "LINT_JOBS" \
        "lint.sh ${flag} documents LINT_JOBS"
    assert_contains "${out}" "EBUILD_REVISION_BASE_REF" \
        "lint.sh ${flag} documents EBUILD_REVISION_BASE_REF"
    assert_eq "" "$(cat "${stderr_file}")" \
        "lint.sh ${flag} writes nothing to stderr"
}

assert_lint_cli_error() {
    local expected_err="${1}"
    local label="${2}"
    shift 2
    local stdout_file="${TMP_DIR}/lint-err.out"
    local stderr_file="${TMP_DIR}/lint-err.err"
    local rc=0

    "${LINT_SCRIPT}" "$@" \
        >"${stdout_file}" 2>"${stderr_file}" || rc="${?}"
    assert_eq "2" "${rc}" "${label} exits 2"
    assert_eq "" "$(cat "${stdout_file}")" "${label} writes nothing to stdout"
    local err_out
    err_out="$(cat "${stderr_file}")"
    assert_contains "${err_out}" "${expected_err}" "${label} prints error"
    assert_contains "${err_out}" "Usage: lint.sh" "${label} prints usage"
}

test_lint_cli_flags() {
    assert_lint_cli_help "-h"
    assert_lint_cli_help "--help"
    assert_lint_cli_error "ERROR: Unknown argument: --unknown" \
        "lint.sh --unknown" --unknown
    assert_lint_cli_error "ERROR: Unknown argument: extra" \
        "lint.sh extra" extra
    assert_lint_cli_error "ERROR: Unexpected argument: extra" \
        "lint.sh --help extra" --help extra
    assert_lint_cli_error "ERROR: Unexpected argument: --bad" \
        "lint.sh -h --bad" -h --bad
}

test_lint_missing_shellcheck() {
    local bin_dir="${TMP_DIR}/no-shellcheck-bin"
    local stdout_file="${TMP_DIR}/lint-no-sc.out"
    local stderr_file="${TMP_DIR}/lint-no-sc.err"
    local rc=0

    mkdir --parents "${bin_dir}"
    ln --symbolic "$(command -v bash)" "${bin_dir}/bash"
    ln --symbolic "$(command -v dirname)" "${bin_dir}/dirname"

    PATH="${bin_dir}" "${LINT_SCRIPT}" \
        >"${stdout_file}" 2>"${stderr_file}" || rc="${?}"
    assert_eq "1" "${rc}" "lint.sh without shellcheck exits 1"
    assert_eq "" "$(cat "${stdout_file}")" \
        "lint.sh without shellcheck writes nothing to stdout"
    local err_out
    err_out="$(cat "${stderr_file}")"
    assert_contains "${err_out}" "ERROR:" \
        "lint.sh without shellcheck prints ERROR message"
    assert_not_contains "${err_out}" "command not found" \
        "lint.sh without shellcheck omits raw command not found"
}

test_run_offline_tests_parallel_and_sorted() {
    local suite_dir="${TMP_DIR}/offline-parallel"
    local sync_dir="${TMP_DIR}/offline-parallel-sync"
    local stdout_file="${TMP_DIR}/offline-parallel.out"
    local stderr_file="${TMP_DIR}/offline-parallel.err"
    mkdir --parents "${suite_dir}" "${sync_dir}"

    cat > "${suite_dir}/test-a.sh" <<EOF
#!/usr/bin/env bash
set -euo pipefail
: > "${sync_dir}/a.started"
for (( i = 0; i < 100; i++ )); do
    if [[ -f "${sync_dir}/b.done" ]]; then
        break
    fi
    sleep 0.05
done
if [[ -f "${sync_dir}/b.started" ]]; then
    : > "${sync_dir}/a.saw_b"
fi
echo "a-out-1"
echo "a-out-2"
echo "a-err-1" >&2
EOF

    cat > "${suite_dir}/test-b.sh" <<EOF
#!/usr/bin/env bash
set -euo pipefail
# Padding comments so test-b.sh is larger than test-a.sh and is scheduled
# first by largest-first ordering while finishing before test-a.sh.
# ------------------------------------------------------------------------
# ------------------------------------------------------------------------
: > "${sync_dir}/b.started"
for (( i = 0; i < 100; i++ )); do
    if [[ -f "${sync_dir}/a.started" ]]; then
        : > "${sync_dir}/b.saw_a"
        break
    fi
    sleep 0.05
done
echo "b-out-1"
echo "b-out-2"
echo "b-err-1" >&2
: > "${sync_dir}/b.done"
EOF
    chmod +x "${suite_dir}/test-a.sh" "${suite_dir}/test-b.sh"

    local trap_before
    trap_before="$(trap -p EXIT)"

    LINT_JOBS=2 run_offline_tests "${suite_dir}" \
        >"${stdout_file}" 2>"${stderr_file}"

    local trap_after
    trap_after="$(trap -p EXIT)"
    assert_eq "${trap_before}" "${trap_after}" \
        "run_offline_tests preserves caller EXIT trap"

    if [[ ! -f "${sync_dir}/a.saw_b" || ! -f "${sync_dir}/b.saw_a" ]]; then
        fail "LINT_JOBS=2 did not run test suites concurrently"
    fi

    local expected_out
    expected_out="$(printf 'a-out-1\na-out-2\nb-out-1\nb-out-2')"
    assert_eq "${expected_out}" "$(cat "${stdout_file}")" \
        "run_offline_tests replays stdout in LC_ALL=C sorted order"

    local expected_err
    expected_err="$(printf 'a-err-1\nb-err-1')"
    assert_eq "${expected_err}" "$(cat "${stderr_file}")" \
        "run_offline_tests replays stderr in LC_ALL=C sorted order"
}

test_run_offline_tests_serial() {
    local suite_dir="${TMP_DIR}/offline-serial"
    local sync_dir="${TMP_DIR}/offline-serial-sync"
    local stdout_file="${TMP_DIR}/offline-serial.out"
    local stderr_file="${TMP_DIR}/offline-serial.err"
    mkdir --parents "${suite_dir}" "${sync_dir}"

    local name
    for name in a b; do
        cat > "${suite_dir}/test-${name}.sh" <<EOF
#!/usr/bin/env bash
set -euo pipefail
if [[ -f "${sync_dir}/active" ]]; then
    : > "${sync_dir}/overlap"
fi
: > "${sync_dir}/active"
sleep 0.15
rm --force "${sync_dir}/active"
echo "serial-${name}"
EOF
        chmod +x "${suite_dir}/test-${name}.sh"
    done

    LINT_JOBS=1 run_offline_tests "${suite_dir}" \
        >"${stdout_file}" 2>"${stderr_file}"

    if [[ -f "${sync_dir}/overlap" ]]; then
        fail "LINT_JOBS=1 ran test suites concurrently"
    fi
    assert_eq "$(printf 'serial-a\nserial-b')" "$(cat "${stdout_file}")" \
        "LINT_JOBS=1 replays sorted stdout"
    assert_eq "" "$(cat "${stderr_file}")" \
        "LINT_JOBS=1 writes nothing to stderr on success"
}

test_run_offline_tests_failure_and_errors() {
    local suite_dir="${TMP_DIR}/offline-fail"
    local stdout_file="${TMP_DIR}/offline-fail.out"
    local stderr_file="${TMP_DIR}/offline-fail.err"
    mkdir --parents "${suite_dir}"

    cat > "${suite_dir}/test-a.sh" <<'EOF'
#!/usr/bin/env bash
echo "a-passed"
EOF
    cat > "${suite_dir}/test-b.sh" <<'EOF'
#!/usr/bin/env bash
echo "b-failed" >&2
exit 1
EOF
    cat > "${suite_dir}/test-c.sh" <<'EOF'
#!/usr/bin/env bash
echo "c-passed"
EOF
    chmod +x "${suite_dir}/test-a.sh" "${suite_dir}/test-b.sh" \
        "${suite_dir}/test-c.sh"

    local rc=0
    LINT_JOBS=2 run_offline_tests "${suite_dir}" \
        >"${stdout_file}" 2>"${stderr_file}" || rc="${?}"
    assert_eq "1" "${rc}" "run_offline_tests propagates suite failure"
    assert_eq "$(printf 'a-passed\nc-passed')" "$(cat "${stdout_file}")" \
        "run_offline_tests replays passing stdout when another suite fails"
    assert_eq "b-failed" "$(cat "${stderr_file}")" \
        "run_offline_tests replays failing stderr"

    local bad_jobs
    for bad_jobs in "0" "-1" "abc" ""; do
        rc=0
        LINT_JOBS="${bad_jobs}" run_offline_tests "${suite_dir}" \
            >"${stdout_file}" 2>"${stderr_file}" || rc="${?}"
        assert_eq "1" "${rc}" \
            "run_offline_tests rejects LINT_JOBS=${bad_jobs}"
        assert_eq "" "$(cat "${stdout_file}")" \
            "invalid LINT_JOBS=${bad_jobs} writes nothing to stdout"
        assert_contains "$(cat "${stderr_file}")" "ERROR: LINT_JOBS" \
            "invalid LINT_JOBS=${bad_jobs} prints error to stderr"
    done

    local empty_dir="${TMP_DIR}/offline-empty"
    mkdir --parents "${empty_dir}"
    rc=0
    run_offline_tests "${empty_dir}" \
        >"${stdout_file}" 2>"${stderr_file}" || rc="${?}"
    assert_eq "1" "${rc}" "run_offline_tests fails when no suites exist"
    assert_eq "" "$(cat "${stdout_file}")" \
        "missing suites writes nothing to stdout"
    assert_contains "$(cat "${stderr_file}")" \
        "ERROR: No test scripts found in ${empty_dir}/" \
        "missing suites prints error to stderr"
}

test_check_script_source_guards_valid_and_missing() {
    local ok_dir="${TMP_DIR}/guards-ok"
    local bad_dir="${TMP_DIR}/guards-bad"
    local output=""
    local rc=0

    mkdir --parents "${ok_dir}" "${bad_dir}"

    cat > "${ok_dir}/guarded.sh" << 'EOF'
#!/usr/bin/env bash
main() { :; }
if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    main "${@}"
fi
EOF
    chmod +x "${ok_dir}/guarded.sh"

    cat > "${ok_dir}/lib-helper.sh" << 'EOF'
# shellcheck shell=bash
helper_fn() { :; }
EOF
    chmod -x "${ok_dir}/lib-helper.sh"

    output="$(check_script_source_guards "${ok_dir}" 2>&1)" || rc="${?}"
    assert_eq "0" "${rc}" \
        "check_script_source_guards passes guarded exec and non-exec lib"
    assert_eq "" "${output}" \
        "check_script_source_guards emits no output on success"

    cp "${ok_dir}/guarded.sh" "${bad_dir}/guarded.sh"
    cp "${ok_dir}/lib-helper.sh" "${bad_dir}/lib-helper.sh"
    cat > "${bad_dir}/unguarded.sh" << 'EOF'
#!/usr/bin/env bash
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
echo "${SCRIPT_DIR}"
EOF
    chmod +x "${bad_dir}/unguarded.sh"

    rc=0
    output="$(check_script_source_guards "${bad_dir}" 2>&1)" || rc="${?}"
    assert_eq "1" "${rc}" \
        "check_script_source_guards fails on unguarded executable script"
    assert_contains "${output}" \
        "ERROR: ${bad_dir}/unguarded.sh: executable script missing" \
        "check_script_source_guards reports offending script path"
    assert_contains "${output}" "BASH_SOURCE[0] source guard" \
        "check_script_source_guards reports missing BASH_SOURCE[0] guard"
    assert_not_contains "${output}" "lib-helper.sh" \
        "check_script_source_guards exempts non-executable library scripts"
}

test_check_script_source_guards_mutations_and_repo() {
    local bad_opts_dir="${TMP_DIR}/guards-bad-opts"
    local bad_var_dir="${TMP_DIR}/guards-bad-var"
    local bad_tmp_dir="${TMP_DIR}/guards-bad-tmp"
    local output=""
    local rc=0

    mkdir --parents "${bad_opts_dir}" "${bad_var_dir}" "${bad_tmp_dir}"

    cat > "${bad_opts_dir}/mutates-opts.sh" << 'EOF'
#!/usr/bin/env bash
set -euo pipefail
main() { :; }
if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    main "${@}"
fi
EOF
    chmod +x "${bad_opts_dir}/mutates-opts.sh"

    output="$(check_script_source_guards "${bad_opts_dir}" 2>&1)" || rc="${?}"
    assert_eq "1" "${rc}" \
        "check_script_source_guards rejects top-level set -euo pipefail"
    assert_contains "${output}" \
        "ERROR: ${bad_opts_dir}/mutates-opts.sh: mutated shell flags" \
        "check_script_source_guards reports shell flag mutation"
    assert_contains "${output}" \
        "ERROR: ${bad_opts_dir}/mutates-opts.sh: mutated pipefail" \
        "check_script_source_guards reports pipefail mutation"

    cat > "${bad_var_dir}/clobbers-script-dir.sh" << 'EOF'
#!/usr/bin/env bash
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
main() { echo "${SCRIPT_DIR}"; }
if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    main "${@}"
fi
EOF
    chmod +x "${bad_var_dir}/clobbers-script-dir.sh"

    rc=0
    output="$(check_script_source_guards "${bad_var_dir}" 2>&1)" || rc="${?}"
    assert_eq "1" "${rc}" \
        "check_script_source_guards rejects unprefixed SCRIPT_DIR mutation"
    assert_contains "${output}" \
        "ERROR: ${bad_var_dir}/clobbers-script-dir.sh: mutated SCRIPT_DIR" \
        "check_script_source_guards reports SCRIPT_DIR clobber"

    cat > "${bad_tmp_dir}/leaks-tmp.sh" << 'EOF'
#!/usr/bin/env bash
mktemp "${TMPDIR}/leak.XXXXXX" >/dev/null
main() { :; }
if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    main "${@}"
fi
EOF
    chmod +x "${bad_tmp_dir}/leaks-tmp.sh"

    rc=0
    output="$(check_script_source_guards "${bad_tmp_dir}" 2>&1)" || rc="${?}"
    assert_eq "1" "${rc}" \
        "check_script_source_guards rejects top-level TMPDIR writes"
    assert_contains "${output}" \
        "ERROR: ${bad_tmp_dir}/leaks-tmp.sh: sourcing created files in TMPDIR" \
        "check_script_source_guards reports TMPDIR leak"

    rc=0
    output="$(
        check_script_source_guards "${REPO_ROOT}/.scripts" 2>&1
    )" || rc="${?}"
    assert_eq "0" "${rc}" \
        "check_script_source_guards passes on repository .scripts/"
}

test_check_functions_return_without_exiting() {
    local empty_dir="${TMP_DIR}/empty-repo"
    local bad_py_dir="${TMP_DIR}/bad-py-repo"
    local stdout_file="${TMP_DIR}/check-empty.out"
    local stderr_file="${TMP_DIR}/check-empty.err"
    local saved_pwd="${PWD}"
    local rc=0

    mkdir --parents "${empty_dir}" "${bad_py_dir}/.scripts"
    cd "${empty_dir}"

    rc=0
    check_shell_scripts >"${stdout_file}" 2>"${stderr_file}" || rc="${?}"
    assert_eq "1" "${rc}" \
        "check_shell_scripts returns 1 in empty directory"
    assert_contains "$(cat "${stderr_file}")" \
        "ERROR: No shell scripts found" \
        "check_shell_scripts reports missing shell scripts"

    rc=0
    check_python_scripts >"${stdout_file}" 2>"${stderr_file}" || rc="${?}"
    assert_eq "1" "${rc}" \
        "check_python_scripts returns 1 in empty directory"
    assert_contains "$(cat "${stderr_file}")" \
        "ERROR: No Python scripts found in .scripts/, tests/," \
        "check_python_scripts reports missing Python scripts"

    rc=0
    check_ebuild_syntax >"${stdout_file}" 2>"${stderr_file}" || rc="${?}"
    assert_eq "1" "${rc}" \
        "check_ebuild_syntax returns 1 in empty directory"
    assert_contains "$(cat "${stderr_file}")" \
        "ERROR: No .ebuild files found" \
        "check_ebuild_syntax reports missing ebuild files"

    rc=0
    check_metadata_xml >"${stdout_file}" 2>"${stderr_file}" || rc="${?}"
    assert_eq "1" "${rc}" \
        "check_metadata_xml returns 1 in empty directory"
    assert_contains "$(cat "${stderr_file}")" \
        "ERROR: No metadata.xml files found" \
        "check_metadata_xml reports missing metadata.xml files"

    printf 'def broken(:\n' > "${bad_py_dir}/.scripts/bad.py"
    cd "${bad_py_dir}"

    rc=0
    check_python_scripts >"${stdout_file}" 2>"${stderr_file}" || rc="${?}"
    assert_eq "1" "${rc}" \
        "check_python_scripts returns 1 on syntax error without exiting"

    cd "${saved_pwd}"
}

test_check_python_scripts_flake8_and_mypy() {
    local py_repo="${TMP_DIR}/py-lint-repo"
    local no_flake8_bin="${TMP_DIR}/no-flake8-bin"
    local no_mypy_bin="${TMP_DIR}/no-mypy-bin"
    local stdout_file="${TMP_DIR}/py-lint.out"
    local stderr_file="${TMP_DIR}/py-lint.err"
    local saved_pwd="${PWD}"
    local rc=0

    mkdir --parents "${py_repo}/.scripts" "${no_flake8_bin}" "${no_mypy_bin}"
    cat > "${py_repo}/.scripts/ok.py" << 'EOF'
def add(a: int, b: int) -> int:
    return a + b
EOF

    local cmd
    local py_real=""
    if command -v /usr/bin/python3 >/dev/null 2>&1; then
        py_real="/usr/bin/python3"
    else
        py_real="$(command -v python3)"
    fi
    for cmd in awk mktemp rm; do
        ln --symbolic "$(command -v "${cmd}")" "${no_flake8_bin}/${cmd}"
        ln --symbolic "$(command -v "${cmd}")" "${no_mypy_bin}/${cmd}"
    done
    ln --symbolic "${py_real}" "${no_flake8_bin}/python3"
    ln --symbolic "${py_real}" "${no_mypy_bin}/python3"
    ln --symbolic "$(command -v mypy)" "${no_flake8_bin}/mypy"
    ln --symbolic "$(command -v flake8)" "${no_mypy_bin}/flake8"

    cd "${py_repo}"

    rc=0
    check_python_scripts >"${stdout_file}" 2>"${stderr_file}" || rc="${?}"
    assert_eq "0" "${rc}" "check_python_scripts passes on clean Python file"
    assert_contains "$(cat "${stdout_file}")" "Checked 1 Python scripts." \
        "check_python_scripts reports checked count"
    if [[ -d "${py_repo}/.mypy_cache" ||
        -d "${py_repo}/.scripts/__pycache__" ]]; then
        fail "check_python_scripts left cache directories in repo"
    fi

    rc=0
    PATH="${no_flake8_bin}" check_python_scripts \
        >"${stdout_file}" 2>"${stderr_file}" || rc="${?}"
    assert_eq "1" "${rc}" "check_python_scripts fails when flake8 is missing"
    assert_contains "$(cat "${stderr_file}")" "ERROR: flake8 is required" \
        "missing flake8 prints clear ERROR message"
    assert_not_contains "$(cat "${stderr_file}")" "command not found" \
        "missing flake8 omits raw command not found"

    rc=0
    PATH="${no_mypy_bin}" check_python_scripts \
        >"${stdout_file}" 2>"${stderr_file}" || rc="${?}"
    assert_eq "1" "${rc}" "check_python_scripts fails when mypy is missing"
    assert_contains "$(cat "${stderr_file}")" "ERROR: mypy is required" \
        "missing mypy prints clear ERROR message"
    assert_not_contains "$(cat "${stderr_file}")" "command not found" \
        "missing mypy omits raw command not found"

    printf 'import os\n' > "${py_repo}/.scripts/ok.py"
    rc=0
    check_python_scripts >"${stdout_file}" 2>"${stderr_file}" || rc="${?}"
    assert_eq "1" "${rc}" "check_python_scripts fails on flake8 unused import"
    assert_contains "$(cat "${stdout_file}" "${stderr_file}")" "F401" \
        "flake8 violation reports F401"

    printf 'x: int = "bad"\n' > "${py_repo}/.scripts/ok.py"
    rc=0
    check_python_scripts >"${stdout_file}" 2>"${stderr_file}" || rc="${?}"
    assert_eq "1" "${rc}" "check_python_scripts fails on mypy type error"
    assert_contains "$(cat "${stdout_file}" "${stderr_file}")" "error:" \
        "mypy violation reports type error"
    if [[ -d "${py_repo}/.mypy_cache" ||
        -d "${py_repo}/.scripts/__pycache__" ]]; then
        fail "check_python_scripts left cache directories after failure"
    fi

    printf 'def untyped(x):\n    return x\n' > "${py_repo}/.scripts/ok.py"
    rc=0
    check_python_scripts >"${stdout_file}" 2>"${stderr_file}" || rc="${?}"
    assert_eq "1" "${rc}" \
        "check_python_scripts enforces mypy --strict on untyped functions"
    assert_contains "$(cat "${stdout_file}" "${stderr_file}")" \
        "no-untyped-def" \
        "mypy --strict reports no-untyped-def"

    cat > "${py_repo}/.scripts/ok.py" << 'EOF'
def add(a: int, b: int) -> int:
    return a + b
EOF
    local chrome_files_dir="${py_repo}/www-client/google-chrome/files"
    mkdir --parents "${chrome_files_dir}"
    printf 'import os\n' > "${chrome_files_dir}/patch.py"
    rc=0
    check_python_scripts >"${stdout_file}" 2>"${stderr_file}" || rc="${?}"
    assert_eq "1" "${rc}" \
        "check_python_scripts checks www-client/google-chrome/files/*.py"
    assert_contains "$(cat "${stdout_file}" "${stderr_file}")" "F401" \
        "google-chrome files/*.py flake8 violation reports F401"

    cat > "${chrome_files_dir}/patch.py" << 'EOF'
def helper() -> int:
    return 1
EOF
    rc=0
    check_python_scripts >"${stdout_file}" 2>"${stderr_file}" || rc="${?}"
    assert_eq "0" "${rc}" \
        "check_python_scripts passes with clean google-chrome files/*.py"
    assert_contains "$(cat "${stdout_file}")" "Checked 2 Python scripts." \
        "check_python_scripts counts google-chrome files/*.py"

    cd "${saved_pwd}"
}

test_run_offline_tests_python_discovery_and_replay() {
    local suite_dir="${TMP_DIR}/offline-py"
    local stdout_file="${TMP_DIR}/offline-py.out"
    local stderr_file="${TMP_DIR}/offline-py.err"
    local rc=0

    mkdir --parents "${suite_dir}"

    cat > "${suite_dir}/helper_mod.py" << 'EOF'
MSG = "alpha-ok"
EOF

    cat > "${suite_dir}/test-alpha.sh" << 'EOF'
#!/usr/bin/env bash
set -euo pipefail
dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
python3 - "${dir}" << 'PY'
import sys

sys.path.insert(0, sys.argv[1])
import helper_mod

print(helper_mod.MSG)
PY
EOF
    chmod +x "${suite_dir}/test-alpha.sh"

    cat > "${suite_dir}/test_beta.py" << 'EOF'
import unittest


class BetaTest(unittest.TestCase):
    def test_ok(self) -> None:
        print("beta-ok")
        self.assertEqual(1, 1)
EOF
    chmod -x "${suite_dir}/test_beta.py"

    cat > "${suite_dir}/test_gamma.py" << 'EOF'
import unittest


class GammaTest(unittest.TestCase):
    def test_ok(self) -> None:
        print("gamma-ok")
        self.assertEqual(2, 2)
EOF
    chmod -x "${suite_dir}/test_gamma.py"

    (
        unset PYTHONDONTWRITEBYTECODE
        LINT_JOBS=2 run_offline_tests "${suite_dir}"
    ) >"${stdout_file}" 2>"${stderr_file}" || rc="${?}"
    assert_eq "0" "${rc}" \
        "run_offline_tests passes with mixed shell and non-exec Python suites"
    assert_eq "$(printf 'alpha-ok\nbeta-ok\ngamma-ok')" \
        "$(cat "${stdout_file}")" \
        "run_offline_tests replays mixed shell and Python stdout in C order"
    if [[ -d "${suite_dir}/__pycache__" ]]; then
        fail "run_offline_tests created __pycache__ in test directory"
    fi

    cat > "${suite_dir}/test_fail.py" << 'EOF'
import unittest


class FailTest(unittest.TestCase):
    def test_fail(self) -> None:
        self.fail("py-boom")
EOF
    chmod -x "${suite_dir}/test_fail.py"

    rc=0
    (
        unset PYTHONDONTWRITEBYTECODE
        LINT_JOBS=2 run_offline_tests "${suite_dir}"
    ) >"${stdout_file}" 2>"${stderr_file}" || rc="${?}"
    assert_eq "1" "${rc}" \
        "run_offline_tests propagates failing Python unittest suite"
    assert_contains "$(cat "${stderr_file}")" "AssertionError: py-boom" \
        "run_offline_tests replays failing Python unittest stderr"
    assert_eq "$(printf 'alpha-ok\nbeta-ok\ngamma-ok')" \
        "$(cat "${stdout_file}")" \
        "run_offline_tests still replays passing stdout on Python failure"
    if [[ -d "${suite_dir}/__pycache__" ]]; then
        fail "run_offline_tests created __pycache__ after Python failure"
    fi
}

test_run_shellcheck_parallel_concurrent_and_ordered() {
    local sc_dir="${TMP_DIR}/sc-parallel"
    local sync_dir="${TMP_DIR}/sc-parallel-sync"
    local mock_bin="${TMP_DIR}/sc-parallel-bin"
    local stdout_file="${TMP_DIR}/sc-parallel.out"
    local stderr_file="${TMP_DIR}/sc-parallel.err"
    mkdir --parents "${sc_dir}" "${sync_dir}" "${mock_bin}"

    printf '#!/usr/bin/env bash\necho a\n' > "${sc_dir}/a.sh"
    cat > "${sc_dir}/b.sh" <<'EOF'
#!/usr/bin/env bash
# Padding comments so b.sh is larger than a.sh and is scheduled first
# by largest-first ordering while finishing before a.sh.
# ------------------------------------------------------------------------
# ------------------------------------------------------------------------
echo b
EOF

    cat > "${mock_bin}/shellcheck" <<EOF
#!/usr/bin/env bash
set -euo pipefail
if [[ "\${1:-}" != "--external-sources" ||
    "\${2:-}" != "--severity=warning" || \$# -ne 3 ]]; then
    echo "unexpected args: \$*" >&2
    exit 2
fi
target="\${3}"
case "\$(basename "\${target}")" in
    a.sh)
        : > "${sync_dir}/a.started"
        for (( i = 0; i < 100; i++ )); do
            if [[ -f "${sync_dir}/b.done" ]]; then
                break
            fi
            sleep 0.05
        done
        if [[ -f "${sync_dir}/b.started" ]]; then
            : > "${sync_dir}/a.saw_b"
        fi
        echo "a-out-1"
        echo "a-out-2"
        echo "a-err-1" >&2
        ;;
    b.sh)
        : > "${sync_dir}/b.started"
        for (( i = 0; i < 100; i++ )); do
            if [[ -f "${sync_dir}/a.started" ]]; then
                : > "${sync_dir}/b.saw_a"
                break
            fi
            sleep 0.05
        done
        echo "b-out-1"
        echo "b-out-2"
        echo "b-err-1" >&2
        : > "${sync_dir}/b.done"
        ;;
    *)
        echo "unexpected target: \${target}" >&2
        exit 2
        ;;
esac
EOF
    chmod +x "${mock_bin}/shellcheck"

    local trap_before
    trap_before="$(trap -p EXIT)"

    PATH="${mock_bin}:${PATH}" LINT_JOBS=2 \
        _run_shellcheck_parallel "${sc_dir}/a.sh" "${sc_dir}/b.sh" \
        >"${stdout_file}" 2>"${stderr_file}"

    local trap_after
    trap_after="$(trap -p EXIT)"
    assert_eq "${trap_before}" "${trap_after}" \
        "_run_shellcheck_parallel preserves caller EXIT trap"

    if [[ ! -f "${sync_dir}/a.saw_b" || ! -f "${sync_dir}/b.saw_a" ]]; then
        fail "LINT_JOBS=2 did not run shellcheck workers concurrently"
    fi

    local expected_out
    expected_out="$(printf 'a-out-1\na-out-2\nb-out-1\nb-out-2')"
    assert_eq "${expected_out}" "$(cat "${stdout_file}")" \
        "_run_shellcheck_parallel replays stdout in original script order"

    local expected_err
    expected_err="$(printf 'a-err-1\nb-err-1')"
    assert_eq "${expected_err}" "$(cat "${stderr_file}")" \
        "_run_shellcheck_parallel replays stderr in original script order"
}

test_run_shellcheck_parallel_serial() {
    local sc_dir="${TMP_DIR}/sc-serial"
    local sync_dir="${TMP_DIR}/sc-serial-sync"
    local mock_bin="${TMP_DIR}/sc-serial-bin"
    local stdout_file="${TMP_DIR}/sc-serial.out"
    local stderr_file="${TMP_DIR}/sc-serial.err"
    mkdir --parents "${sc_dir}" "${sync_dir}" "${mock_bin}"

    printf '#!/usr/bin/env bash\necho a\n' > "${sc_dir}/a.sh"
    printf '#!/usr/bin/env bash\necho b\n' > "${sc_dir}/b.sh"

    cat > "${mock_bin}/shellcheck" <<EOF
#!/usr/bin/env bash
set -euo pipefail
if [[ -f "${sync_dir}/active" ]]; then
    : > "${sync_dir}/overlap"
fi
: > "${sync_dir}/active"
sleep 0.1
rm --force "${sync_dir}/active"
printf '%s\n' "\$*" >> "${sync_dir}/calls"
echo "serial-ok"
EOF
    chmod +x "${mock_bin}/shellcheck"

    PATH="${mock_bin}:${PATH}" LINT_JOBS=1 \
        _run_shellcheck_parallel "${sc_dir}/a.sh" "${sc_dir}/b.sh" \
        >"${stdout_file}" 2>"${stderr_file}"

    if [[ -f "${sync_dir}/overlap" ]]; then
        fail "LINT_JOBS=1 ran shellcheck concurrently"
    fi
    local expected_call="--external-sources --severity=warning"
    expected_call+=" ${sc_dir}/a.sh ${sc_dir}/b.sh"
    assert_eq "${expected_call}" \
        "$(cat "${sync_dir}/calls")" \
        "LINT_JOBS=1 invokes shellcheck directly in serial mode"
    assert_eq "serial-ok" "$(cat "${stdout_file}")" \
        "LINT_JOBS=1 preserves shellcheck stdout"
    assert_eq "" "$(cat "${stderr_file}")" \
        "LINT_JOBS=1 writes nothing to stderr on success"
}

test_run_shellcheck_parallel_failure_and_invalid_jobs() {
    local sc_dir="${TMP_DIR}/sc-fail"
    local mock_bin="${TMP_DIR}/sc-fail-bin"
    local stdout_file="${TMP_DIR}/sc-fail.out"
    local stderr_file="${TMP_DIR}/sc-fail.err"
    mkdir --parents "${sc_dir}" "${mock_bin}"

    printf '#!/usr/bin/env bash\necho a\n' > "${sc_dir}/a.sh"
    printf '#!/usr/bin/env bash\necho b\n' > "${sc_dir}/b.sh"
    printf '#!/usr/bin/env bash\necho c\n' > "${sc_dir}/c.sh"

    cat > "${mock_bin}/shellcheck" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
if [[ "${1:-}" != "--external-sources" ||
    "${2:-}" != "--severity=warning" ]]; then
    echo "unexpected args: $*" >&2
    exit 2
fi
shift 2
rc=0
for target in "$@"; do
    case "$(basename "${target}")" in
        a.sh)
            echo "a-passed"
            ;;
        b.sh)
            echo "b-failed" >&2
            rc=1
            ;;
        c.sh)
            echo "c-passed"
            ;;
    esac
done
exit "${rc}"
EOF
    chmod +x "${mock_bin}/shellcheck"

    local rc=0
    PATH="${mock_bin}:${PATH}" LINT_JOBS=2 \
        _run_shellcheck_parallel \
            "${sc_dir}/a.sh" "${sc_dir}/b.sh" "${sc_dir}/c.sh" \
        >"${stdout_file}" 2>"${stderr_file}" || rc="${?}"
    assert_eq "1" "${rc}" \
        "_run_shellcheck_parallel propagates failure under LINT_JOBS=2"
    assert_eq "$(printf 'a-passed\nc-passed')" "$(cat "${stdout_file}")" \
        "_run_shellcheck_parallel replays passing stdout on failure"
    assert_eq "b-failed" "$(cat "${stderr_file}")" \
        "_run_shellcheck_parallel replays failing stderr"

    rc=0
    PATH="${mock_bin}:${PATH}" LINT_JOBS=1 \
        _run_shellcheck_parallel \
            "${sc_dir}/a.sh" "${sc_dir}/b.sh" "${sc_dir}/c.sh" \
        >"${stdout_file}" 2>"${stderr_file}" || rc="${?}"
    assert_eq "1" "${rc}" \
        "_run_shellcheck_parallel propagates failure under LINT_JOBS=1"

    local bad_jobs
    for bad_jobs in "0" "-1" "abc" ""; do
        rc=0
        PATH="${mock_bin}:${PATH}" LINT_JOBS="${bad_jobs}" \
            _run_shellcheck_parallel "${sc_dir}/a.sh" "${sc_dir}/b.sh" \
            >"${stdout_file}" 2>"${stderr_file}" || rc="${?}"
        assert_eq "1" "${rc}" \
            "_run_shellcheck_parallel rejects LINT_JOBS=${bad_jobs}"
        assert_eq "" "$(cat "${stdout_file}")" \
            "invalid shellcheck LINT_JOBS=${bad_jobs} writes no stdout"
        assert_contains "$(cat "${stderr_file}")" "ERROR: LINT_JOBS" \
            "invalid shellcheck LINT_JOBS=${bad_jobs} prints stderr error"
    done
}

test_check_metadata_xml() {
    local xml_repo="${TMP_DIR}/xml-repo"
    local stdout_file="${TMP_DIR}/xml-check.out"
    local stderr_file="${TMP_DIR}/xml-check.err"
    local saved_pwd="${PWD}"
    local rc=0

    mkdir --parents "${xml_repo}/net-misc/demo" "${xml_repo}/.git"
    cat > "${xml_repo}/net-misc/demo/metadata.xml" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<pkgmetadata>
  <maintainer type="person">
    <email>demo@example.invalid</email>
  </maintainer>
</pkgmetadata>
EOF
    printf '<broken>\n' > "${xml_repo}/.git/metadata.xml"

    cd "${xml_repo}"
    check_metadata_xml >"${stdout_file}" 2>"${stderr_file}" || rc="${?}"
    assert_eq "0" "${rc}" \
        "check_metadata_xml passes on valid XML and ignores .git"
    assert_contains "$(cat "${stdout_file}")" \
        "Checked 1 metadata.xml files." \
        "check_metadata_xml reports checked count"

    printf '<pkgmetadata><unclosed></pkgmetadata>\n' \
        > "${xml_repo}/net-misc/demo/metadata.xml"
    rc=0
    check_metadata_xml >"${stdout_file}" 2>"${stderr_file}" || rc="${?}"
    assert_eq "1" "${rc}" \
        "check_metadata_xml fails on malformed metadata.xml"
    assert_contains "$(cat "${stderr_file}")" \
        "net-misc/demo/metadata.xml: invalid XML:" \
        "check_metadata_xml reports offending file path and parse error"

    cd "${saved_pwd}"
}

test_check_profile_accept_keywords() {
    local ok_repo="${TMP_DIR}/kw-ok"
    local bad_repo="${TMP_DIR}/kw-bad"
    local output=""
    local rc=0

    mkdir --parents "${ok_repo}/profiles/features/optimize" \
        "${ok_repo}/net-misc/demo" \
        "${ok_repo}/app-misc/stable"
    printf 'net-misc/demo ~amd64 ~arm64\n' \
        > "${ok_repo}/profiles/features/optimize/package.accept_keywords"
    printf 'EAPI=8\nKEYWORDS="~amd64 ~arm64"\n' \
        > "${ok_repo}/net-misc/demo/demo-1.0.ebuild"
    printf 'EAPI=8\nKEYWORDS="-* amd64"\n' \
        > "${ok_repo}/app-misc/stable/stable-1.0.ebuild"

    output="$(
        check_profile_accept_keywords \
            "${ok_repo}/profiles/features/optimize" "${ok_repo}" 2>&1
    )" || rc="${?}"
    assert_eq "0" "${rc}" "check_profile_accept_keywords passes when covered"
    assert_contains "${output}" \
        "Checked 1 testing-keyworded ebuilds against package.accept_keywords." \
        "check_profile_accept_keywords reports checked ebuild count"

    mkdir --parents "${bad_repo}/profiles/features/optimize" \
        "${bad_repo}/net-misc/unlisted"
    printf 'net-misc/other ~amd64\n' \
        > "${bad_repo}/profiles/features/optimize/package.accept_keywords"
    printf 'EAPI=8\nKEYWORDS="~amd64 ~arm64"\n' \
        > "${bad_repo}/net-misc/unlisted/unlisted-1.0.ebuild"

    rc=0
    output="$(
        check_profile_accept_keywords \
            "${bad_repo}/profiles/features/optimize" "${bad_repo}" 2>&1
    )" || rc="${?}"
    assert_eq "1" "${rc}" \
        "check_profile_accept_keywords fails on missing testing keyword"
    assert_contains "${output}" \
        "net-misc/unlisted missing keyword ~amd64" \
        "check_profile_accept_keywords reports missing ~amd64"
    assert_contains "${output}" \
        "net-misc/unlisted missing keyword ~arm64" \
        "check_profile_accept_keywords reports missing ~arm64"
}

test_check_systemd_units() {
    local ok_dir="${TMP_DIR}/units-ok"
    local bad_dir="${TMP_DIR}/units-bad"
    local output=""
    local rc=0

    local los_unit="${ok_dir}/net-misc/laughing-octo-spork/files"
    los_unit+="/laughing-octo-spork.service"
    mkdir --parents "${ok_dir}/net-misc/laughing-octo-spork/files" \
        "${ok_dir}/app-admin/vaultwarden/files"
    cat > "${los_unit}" <<'EOF'
[Unit]
Description=Valid test unit
StartLimitBurst=5
StartLimitIntervalSec=60s

[Service]
ExecStart=/usr/bin/laughing-octo-spork
Type=simple

[Install]
WantedBy=multi-user.target
EOF
    cat > "${ok_dir}/app-admin/vaultwarden/files/vaultwarden-1.33.2.service" \
        <<'EOF'
[Unit]
Description=Versioned unit test

[Service]
ExecStart=/usr/bin/%N
User=%N
Group=%N

[Install]
WantedBy=multi-user.target
EOF

    output="$(check_systemd_units "${ok_dir}" 2>&1)" || rc="${?}"
    assert_eq "0" "${rc}" \
        "check_systemd_units passes valid and versioned systemd units"
    assert_contains "${output}" "Verified 2 systemd unit files." \
        "check_systemd_units reports verified unit count"

    mkdir --parents "${bad_dir}/net-misc/broken/files"
    cat > "${bad_dir}/net-misc/broken/files/broken.service" <<'EOF'
[Unit]
Description=Broken test unit

[Service]
BogusDirective=yes
ExecStart=/bin/true
EOF
    cat > "${bad_dir}/net-misc/broken/files/other-1.2.3.service" <<'EOF'
[Unit]
Description=Broken versioned test unit

[Service]
AnotherBogusDirective=yes
ExecStart=/bin/true
EOF

    local stage_tmp="${TMP_DIR}/systemd-stage-tmp"
    mkdir --parents "${stage_tmp}"
    rc=0
    output="$(
        TMPDIR="${stage_tmp}" check_systemd_units "${bad_dir}" 2>&1
    )" || rc="${?}"
    assert_eq "1" "${rc}" \
        "check_systemd_units fails on unknown systemd directive"
    assert_contains "${output}" "BogusDirective" \
        "check_systemd_units reports unknown directive"
    assert_contains "${output}" \
        "${bad_dir}/net-misc/broken/files/broken.service" \
        "check_systemd_units rewrites staged path to source path"
    assert_contains "${output}" \
        "${bad_dir}/net-misc/broken/files/other-1.2.3.service" \
        "check_systemd_units rewrites versioned staged path to source path"
    assert_not_contains "${output}" "${stage_tmp}" \
        "check_systemd_units does not expose deleted mktemp staging path"
    assert_not_contains "${output}" "/other.service:" \
        "check_systemd_units does not expose unversioned staged filename"
}

test_check_ebuild_revisions() {
    local output=""
    local rc=0
    local zero_sha="0000000000000000000000000000000000000000"
    local missing_sha="1111111111111111111111111111111111111111"

    output="$(
        CI="" GITHUB_EVENT_NAME="" EBUILD_REVISION_BASE_REF="" \
            check_ebuild_revisions "" 2>&1
    )" || rc="${?}"
    assert_eq "0" "${rc}" \
        "check_ebuild_revisions skips cleanly locally when no base ref is set"
    assert_contains "${output}" "Skipped ebuild revision check" \
        "check_ebuild_revisions reports skip when base ref is empty locally"

    rc=0
    output="$(
        CI="true" GITHUB_EVENT_NAME="push" EBUILD_REVISION_BASE_REF="" \
            check_ebuild_revisions "" 2>&1
    )" || rc="${?}"
    assert_eq "1" "${rc}" \
        "check_ebuild_revisions fails closed in CI when base ref is empty"
    assert_contains "${output}" \
        "ERROR: EBUILD_REVISION_BASE_REF is required in CI." \
        "check_ebuild_revisions prints clear CI error when base ref is empty"

    local repo="${TMP_DIR}/rev-check-repo"
    mkdir --parents "${repo}/net-misc/demo/files"
    git -C "${repo}" init --initial-branch=main >/dev/null 2>&1
    printf 'EAPI=8\n' > "${repo}/net-misc/demo/demo-1.0.0.ebuild"
    printf 'v1\n' > "${repo}/net-misc/demo/files/demo.service"
    git -C "${repo}" add --all
    git -C "${repo}" \
        -c user.name=Test \
        -c user.email=test@example.invalid \
        -c commit.gpgsign=false \
        commit -m "init" >/dev/null 2>&1

    rc=0
    output="$(
        CI="true" GITHUB_EVENT_NAME="push" \
            EBUILD_REVISION_BASE_REF="${zero_sha}" \
            check_ebuild_revisions "" "${repo}" 2>&1
    )" || rc="${?}"
    assert_eq "0" "${rc}" \
        "check_ebuild_revisions skips cleanly on all-zero ref without parent"
    assert_contains "${output}" "all-zero base ref has no parent commit" \
        "check_ebuild_revisions logs diagnostic for root all-zero base ref"

    rc=0
    output="$(
        CI="true" GITHUB_EVENT_NAME="push" \
            EBUILD_REVISION_BASE_REF="${missing_sha}" \
            check_ebuild_revisions "" "${repo}" 2>&1
    )" || rc="${?}"
    assert_eq "0" "${rc}" \
        "check_ebuild_revisions skips unreachable push SHA without parent"
    assert_contains "${output}" \
        "unreachable push base ref ${missing_sha} has no parent commit" \
        "check_ebuild_revisions logs diagnostic for root unreachable push SHA"

    git -C "${repo}" checkout -b feature >/dev/null 2>&1
    printf 'v2\n' > "${repo}/net-misc/demo/files/demo.service"

    rc=0
    output="$(
        CI="" GITHUB_EVENT_NAME="" EBUILD_REVISION_BASE_REF="main" \
            check_ebuild_revisions "" "${repo}" 2>&1
    )" || rc="${?}"
    assert_eq "1" "${rc}" \
        "check_ebuild_revisions fails when files/ changes without bump"
    assert_contains "${output}" "net-misc/demo" \
        "check_ebuild_revisions reports unbumped package"

    git -C "${repo}" add --all
    git -C "${repo}" \
        -c user.name=Test \
        -c user.email=test@example.invalid \
        -c commit.gpgsign=false \
        commit -m "edit files without bump" >/dev/null 2>&1

    rc=0
    output="$(
        CI="true" GITHUB_EVENT_NAME="push" \
            EBUILD_REVISION_BASE_REF="${zero_sha}" \
            check_ebuild_revisions "" "${repo}" 2>&1
    )" || rc="${?}"
    assert_eq "1" "${rc}" \
        "check_ebuild_revisions resolves all-zero ref to parent and fails"
    assert_contains "${output}" "Resolved all-zero base ref to parent commit" \
        "check_ebuild_revisions logs parent resolution for all-zero base ref"
    assert_contains "${output}" "net-misc/demo" \
        "all-zero base ref check reports unbumped package"

    rc=0
    output="$(
        CI="true" GITHUB_EVENT_NAME="push" \
            EBUILD_REVISION_BASE_REF="${missing_sha}" \
            check_ebuild_revisions "" "${repo}" 2>&1
    )" || rc="${?}"
    assert_eq "1" "${rc}" \
        "check_ebuild_revisions resolves unreachable push SHA to parent"
    assert_contains "${output}" \
        "Resolved unreachable push base ref ${missing_sha} to parent commit" \
        "check_ebuild_revisions logs parent fallback for unreachable push SHA"
    assert_contains "${output}" "net-misc/demo" \
        "unreachable push SHA check reports unbumped package"

    rc=0
    output="$(
        CI="" GITHUB_EVENT_NAME="push" \
            EBUILD_REVISION_BASE_REF="${missing_sha}" \
            check_ebuild_revisions "" "${repo}" 2>&1
    )" || rc="${?}"
    assert_eq "1" "${rc}" \
        "check_ebuild_revisions fails closed on missing SHA when CI is unset"
    assert_contains "${output}" "rev-parse --verify" \
        "local missing SHA check reports git rev-parse failure"

    rc=0
    output="$(
        CI="true" GITHUB_EVENT_NAME="pull_request" \
            EBUILD_REVISION_BASE_REF="${missing_sha}" \
            check_ebuild_revisions "" "${repo}" 2>&1
    )" || rc="${?}"
    assert_eq "1" "${rc}" \
        "check_ebuild_revisions fails closed on missing pull_request base SHA"
    assert_contains "${output}" "rev-parse --verify" \
        "pull_request missing SHA check reports git rev-parse failure"

    rc=0
    output="$(
        CI="true" GITHUB_EVENT_NAME="push" \
            EBUILD_REVISION_BASE_REF="missing-branch" \
            check_ebuild_revisions "" "${repo}" 2>&1
    )" || rc="${?}"
    assert_eq "1" "${rc}" \
        "check_ebuild_revisions fails closed on missing non-SHA push ref"
    assert_contains "${output}" "rev-parse --verify" \
        "non-SHA missing ref check reports git rev-parse failure"

    mv "${repo}/net-misc/demo/demo-1.0.0.ebuild" \
        "${repo}/net-misc/demo/demo-1.0.0-r1.ebuild"
    rc=0
    output="$(
        CI="" GITHUB_EVENT_NAME="" EBUILD_REVISION_BASE_REF="main" \
            check_ebuild_revisions "" "${repo}" 2>&1
    )" || rc="${?}"
    assert_eq "0" "${rc}" \
        "check_ebuild_revisions passes when revision is bumped"
    assert_contains "${output}" "Checked ebuild revisions for 1 package(s)" \
        "check_ebuild_revisions reports checked package count"

    rc=0
    output="$(
        CI="true" GITHUB_EVENT_NAME="push" \
            EBUILD_REVISION_BASE_REF="${missing_sha}" \
            check_ebuild_revisions "" "${repo}" 2>&1
    )" || rc="${?}"
    assert_eq "0" "${rc}" \
        "check_ebuild_revisions passes after bump on unreachable push SHA"
    assert_contains "${output}" \
        "Resolved unreachable push base ref ${missing_sha} to parent commit" \
        "unreachable push SHA bump check logs parent fallback"
    assert_contains "${output}" "Checked ebuild revisions for 1 package(s)" \
        "unreachable push SHA bump check reports checked package count"
}

test_find_yaml_python
test_check_profile_env_valid_and_ifs
test_check_profile_env_errors
test_check_profile_accept_keywords
test_check_systemd_units
test_check_ebuild_revisions
test_lint_cli_flags
test_lint_missing_shellcheck
test_run_shellcheck_parallel_concurrent_and_ordered
test_run_shellcheck_parallel_serial
test_run_shellcheck_parallel_failure_and_invalid_jobs
test_run_offline_tests_parallel_and_sorted
test_run_offline_tests_serial
test_run_offline_tests_failure_and_errors
test_check_script_source_guards_valid_and_missing
test_check_script_source_guards_mutations_and_repo
test_check_functions_return_without_exiting
test_check_metadata_xml
test_check_python_scripts_flake8_and_mypy
test_run_offline_tests_python_discovery_and_replay
echo "All lint tests passed."
