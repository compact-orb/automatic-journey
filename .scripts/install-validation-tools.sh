#!/usr/bin/env bash
# Install python3-yaml and shellcheck for repository linting.

set -euo pipefail

main() {
    if ! command -v shellcheck >/dev/null 2>&1 ||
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
            python3-yaml \
            shellcheck
    fi
}

if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    main "$@"
fi
