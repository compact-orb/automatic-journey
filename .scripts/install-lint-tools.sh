#!/usr/bin/env bash
# Install CI validation tools (python3-yaml and shellcheck) if missing.

set -euo pipefail

usage() {
    cat << 'EOF'
Usage: install-lint-tools.sh [options]

Install python3-yaml and shellcheck via apt-get with bounded timeouts and
retries when either tool is missing.

Options:
  --help, -h  Show this help message
EOF
}

while (( ${#} > 0 )); do
    case "${1}" in
        -h|--help)
            usage
            exit 0
            ;;
        *)
            echo "Error: Unknown argument: ${1}" >&2
            usage >&2
            exit 1
            ;;
    esac
done

if ! command -v shellcheck >/dev/null 2>&1 ||
    ! python3 -c 'import yaml' 2>/dev/null; then
    apt_opts=(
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
        python3-yaml \
        shellcheck
fi
