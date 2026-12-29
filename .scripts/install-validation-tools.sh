#!/usr/bin/env bash
# Install flake8, mypy, python3-yaml, shellcheck, and systemd for linting.

usage() {
    printf '%s\n' \
        'Usage: install-validation-tools.sh [options]' \
        '' \
        'Install flake8, mypy, python3-yaml, shellcheck, and systemd for' \
        'repository linting.' \
        '' \
        'Options:' \
        '  --help, -h  Show this help message'
}

main() {
    set -euo pipefail

    while (( ${#} > 0 )); do
        case "${1}" in
            -h|--help)
                if (( ${#} > 1 )); then
                    echo "Error: Unexpected argument: ${2}" >&2
                    usage >&2
                    return 1
                fi
                usage
                return 0
                ;;
            *)
                echo "Error: Unknown argument: ${1}" >&2
                usage >&2
                return 1
                ;;
        esac
    done

    if ! command -v flake8 >/dev/null 2>&1 ||
        ! command -v mypy >/dev/null 2>&1 ||
        ! command -v shellcheck >/dev/null 2>&1 ||
        ! command -v systemd-analyze >/dev/null 2>&1 ||
        ! python3 -c 'import yaml' 2>/dev/null; then
        local -a apt_opts=(
            --option=Acquire::Retries=5
            --option=Acquire::http::Timeout=30
            --option=Acquire::https::Timeout=30
            --option=DPkg::Lock::Timeout=60
        )
        sudo apt-get "${apt_opts[@]}" update
        sudo DEBIAN_FRONTEND=noninteractive apt-get install \
            --no-install-recommends \
            "${apt_opts[@]}" \
            --yes \
            flake8 \
            mypy \
            python3-yaml \
            shellcheck \
            systemd
    fi
}

if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    main "$@"
fi
