#!/usr/bin/env bash
# Run offline lint, syntax, Manifest, and test suites for automatic-journey.

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# shellcheck source=tests/lib/assert.sh
source "${REPO_ROOT}/tests/lib/assert.sh"

check_line_length() {
    awk '
        length($0) > 80 {
            printf "ERROR: %s:%d exceeds 80 columns (%d)\n",
                FILENAME, FNR, length($0) > "/dev/stderr"
            failed = 1
        }
        END { exit failed }
    ' "$@"
}

# shellcheck disable=SC2120
check_script_source_guards() {
    local scripts_dir="${1:-.scripts}"
    local had_nullglob=0
    shopt -q nullglob && had_nullglob=1
    shopt -s nullglob
    local -a scripts=("${scripts_dir}"/*.sh)
    (( had_nullglob )) || shopt -u nullglob

    local failed=0
    local script
    local guard_re='^[[:space:]]*if[[:space:]]+\[\[.*BASH_SOURCE\[0\]'
    guard_re+='.*==.*(\$\{0\}|\$0).*\]\]'
    for script in "${scripts[@]}"; do
        if [[ ! -x "${script}" ]]; then
            continue
        fi
        if ! grep --quiet --extended-regexp "${guard_re}" "${script}"; then
            printf 'ERROR: %s: executable script missing BASH_SOURCE[0] ' \
                "${script}" >&2
            printf 'source guard\n' >&2
            failed=1
        fi
    done

    if (( failed != 0 )); then
        return 1
    fi
}

check_shell_scripts() {
    shopt -s nullglob
    local -a scripts=(
        lint.sh
        .scripts/*.sh
        profiles/features/optimize/env/*.conf
        profiles/features/optimize/lib-package-env.sh
        profiles/features/optimize/profile.bashrc
        tests/*.sh
        tests/lib/*.sh
    )
    if (( ${#scripts[@]} == 0 )); then
        echo "ERROR: No shell scripts found" >&2
        exit 1
    fi

    local script
    for script in "${scripts[@]}"; do
        bash -n "${script}"
    done
    if ! command -v shellcheck >/dev/null 2>&1; then
        echo "ERROR: shellcheck is required" >&2
        return 1
    fi
    shellcheck --severity=warning "${scripts[@]}"
    check_line_length "${scripts[@]}"
    check_script_source_guards
    echo "Checked ${#scripts[@]} shell scripts."
}

check_python_scripts() {
    shopt -s nullglob
    local -a py_scripts=(.scripts/*.py tests/*.py)
    if (( ${#py_scripts[@]} == 0 )); then
        echo "ERROR: No Python scripts found in .scripts/ or tests/" >&2
        exit 1
    fi

    (
        pycache_dir="$(mktemp --directory)"
        trap 'rm --force --recursive "${pycache_dir}"' EXIT
        PYTHONPYCACHEPREFIX="${pycache_dir}" \
            python3 -m py_compile "${py_scripts[@]}"
    ) || exit 1
    check_line_length "${py_scripts[@]}"
    echo "Checked ${#py_scripts[@]} Python scripts."
}

_lint_pkg_env_error() {
    local penv_file="${1}"
    local lineno="${2}"
    local msg="${3}"

    printf 'ERROR: %s:%d: %s\n' "${penv_file}" "${lineno}" "${msg}" >&2
    _lint_penv_failed=1
    return 0
}

_lint_pkg_env_entry() {
    local penv_file="${1}"
    local lineno="${2}"
    shift 3

    local env_name
    for env_name in "$@"; do
        _lint_penv_target_count=$(( _lint_penv_target_count + 1 ))
        if [[ ! -f "${_lint_penv_env_dir}/${env_name}" ]]; then
            printf 'ERROR: %s:%d: missing profile env file %s/%s\n' \
                "${penv_file}" "${lineno}" \
                "${_lint_penv_env_dir}" "${env_name}" >&2
            _lint_penv_failed=1
        fi
    done
}

# shellcheck disable=SC2120
check_profile_env() {
    local profile_dir="${1:-profiles/features/optimize}"
    local _lint_penv_env_dir="${profile_dir}/env"
    local penv_target="${profile_dir}/package.env"

    # shellcheck source=profiles/features/optimize/lib-package-env.sh
    source "${REPO_ROOT}/profiles/features/optimize/lib-package-env.sh"

    local had_nullglob=0
    shopt -q nullglob && had_nullglob=1
    shopt -s nullglob
    local -a env_files=("${_lint_penv_env_dir}"/*.conf)
    (( had_nullglob )) || shopt -u nullglob

    if (( ${#env_files[@]} == 0 )); then
        echo "ERROR: No profile env files found in ${_lint_penv_env_dir}" >&2
        return 1
    fi

    local -a penv_files=()
    _opt_pkg_env_discover "${penv_target}" penv_files

    if (( ${#penv_files[@]} == 0 )); then
        echo "ERROR: No package.env files found at ${penv_target}" >&2
        return 1
    fi

    local _lint_penv_failed=0
    local _lint_penv_target_count=0
    local penv_file
    for penv_file in "${penv_files[@]}"; do
        _opt_pkg_env_parse_file "${penv_file}" \
            _lint_pkg_env_entry \
            _lint_pkg_env_error
    done

    if (( _lint_penv_failed != 0 )); then
        return 1
    fi
    echo "Checked ${#env_files[@]} profile env files and" \
        "${_lint_penv_target_count} package.env targets."
}

check_workflow_yaml() {
    local py_bin
    py_bin="$(find_yaml_python)"
    "${py_bin}" .scripts/check-workflow-yaml.py
}

check_ebuild_syntax() {
    local count=0
    local ebuild
    while IFS= read -r -d '' ebuild; do
        bash -n "${ebuild}"
        count=$(( count + 1 ))
    done < <(find . -name '*.ebuild' -not -path './.git/*' -print0)
    if (( count == 0 )); then
        echo "ERROR: No .ebuild files found" >&2
        exit 1
    fi
    echo "Checked ${count} ebuild files."
}

check_manifests() {
    python3 .scripts/check-manifests.py
}

# shellcheck disable=SC2120
run_offline_tests() {
    local tests_dir="${1:-tests}"
    local jobs=""
    if [[ -n "${LINT_JOBS+x}" ]]; then
        jobs="${LINT_JOBS}"
        if [[ ! "${jobs}" =~ ^[1-9][0-9]*$ ]]; then
            printf 'ERROR: LINT_JOBS must be a positive integer (got %q)\n' \
                "${jobs}" >&2
            return 1
        fi
    else
        if command -v nproc >/dev/null 2>&1; then
            jobs="$(nproc 2>/dev/null || true)"
        fi
        if [[ ! "${jobs}" =~ ^[1-9][0-9]*$ ]]; then
            jobs=1
        fi
    fi

    local had_nullglob=0
    shopt -q nullglob && had_nullglob=1
    shopt -s nullglob
    local -a discovered=("${tests_dir}"/test-*.sh)
    (( had_nullglob )) || shopt -u nullglob

    if (( ${#discovered[@]} == 0 )); then
        echo "ERROR: No test scripts found in ${tests_dir}/" >&2
        return 1
    fi

    local -a test_scripts=()
    mapfile -t test_scripts < <(
        printf '%s\n' "${discovered[@]}" | LC_ALL=C sort
    )

    local total="${#test_scripts[@]}"
    if (( jobs > total )); then
        jobs="${total}"
    fi

    # Schedule largest test scripts first using file size as a runtime proxy
    # to cut tail latency; logs are replayed below in LC_ALL=C order.
    local -a schedule_indices=()
    local idx
    local size
    while IFS=' ' read -r _ idx; do
        schedule_indices+=("${idx}")
    done < <(
        for idx in "${!test_scripts[@]}"; do
            size="$(stat --format=%s "${test_scripts[${idx}]}")"
            printf '%s %d\n' "${size}" "${idx}"
        done | LC_ALL=C sort --key=1,1nr --key=2,2n
    )

    (
        log_dir="$(mktemp --directory)"
        trap 'rm --force --recursive "${log_dir}"' EXIT

        local active=0
        local i
        local script
        for i in "${schedule_indices[@]}"; do
            script="${test_scripts[${i}]}"
            (
                rc=0
                "${script}" \
                    >"${log_dir}/${i}.out" \
                    2>"${log_dir}/${i}.err" || rc="${?}"
                printf '%d\n' "${rc}" >"${log_dir}/${i}.rc"
            ) &
            active=$(( active + 1 ))
            if (( active >= jobs )); then
                wait -n || true
                active=$(( active - 1 ))
            fi
        done

        wait || true

        local failed=0
        local suite_rc
        for i in "${!test_scripts[@]}"; do
            if [[ -s "${log_dir}/${i}.out" ]]; then
                cat "${log_dir}/${i}.out"
            fi
            if [[ -s "${log_dir}/${i}.err" ]]; then
                cat "${log_dir}/${i}.err" >&2
            fi
            suite_rc=1
            if [[ -f "${log_dir}/${i}.rc" ]]; then
                suite_rc="$(cat "${log_dir}/${i}.rc")"
            fi
            if (( suite_rc != 0 )); then
                failed=1
            fi
        done

        exit "${failed}"
    )
}

usage() {
    cat << 'EOF'
Usage: lint.sh [options]

Run offline lint, syntax, Manifest, and test suites for automatic-journey.

Options:
  --help, -h  Show this help message and exit

Environment:
  LINT_JOBS  Positive integer worker limit for offline test suites
             (default: nproc or 1)

Exit codes:
  0  All checks passed
  1  One or more checks failed or required tools are missing
  2  Invalid command-line arguments
EOF
}

parse_args() {
    if (( $# == 0 )); then
        return 0
    fi
    case "${1}" in
        -h|--help)
            shift
            if (( $# > 0 )); then
                printf 'ERROR: Unexpected argument: %s\n' "${1}" >&2
                usage >&2
                exit 2
            fi
            usage
            exit 0
            ;;
        *)
            printf 'ERROR: Unknown argument: %s\n' "${1}" >&2
            usage >&2
            exit 2
            ;;
    esac
}

main() {
    parse_args "$@"
    cd "${REPO_ROOT}"
    check_shell_scripts
    check_python_scripts
    check_profile_env
    check_workflow_yaml
    check_ebuild_syntax
    check_manifests
    run_offline_tests
    echo "All checks passed."
}

if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    main "$@"
fi
