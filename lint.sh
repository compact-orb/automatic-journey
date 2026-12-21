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
    echo "Checked ${#scripts[@]} shell scripts."
}

check_python_scripts() {
    shopt -s nullglob
    local -a py_scripts=(.scripts/*.py)
    if (( ${#py_scripts[@]} == 0 )); then
        echo "ERROR: No Python scripts found in .scripts/" >&2
        exit 1
    fi

    local pycache_dir
    pycache_dir="$(mktemp --directory)"
    if ! PYTHONPYCACHEPREFIX="${pycache_dir}" \
        python3 -m py_compile "${py_scripts[@]}"; then
        rm --force --recursive "${pycache_dir}"
        exit 1
    fi
    rm --force --recursive "${pycache_dir}"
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

run_offline_tests() {
    shopt -s nullglob
    local -a discovered=(tests/test-*.sh)
    if (( ${#discovered[@]} == 0 )); then
        echo "ERROR: No test scripts found in tests/" >&2
        exit 1
    fi

    local -a test_scripts=()
    mapfile -t test_scripts < <(
        printf '%s\n' "${discovered[@]}" | LC_ALL=C sort
    )

    local test_script
    for test_script in "${test_scripts[@]}"; do
        "${test_script}"
    done
}

usage() {
    cat << 'EOF'
Usage: lint.sh [options]

Run offline lint, syntax, Manifest, and test suites for automatic-journey.

Options:
  --help, -h  Show this help message and exit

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
