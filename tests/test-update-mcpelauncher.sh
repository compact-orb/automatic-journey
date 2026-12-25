#!/usr/bin/env bash
# Offline unit tests for .scripts/update-mcpelauncher.sh.

set -euo pipefail

TESTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${TESTS_DIR}/.." && pwd)"
SCRIPT_DIR="${REPO_ROOT}/.scripts"
REAL_GIT="$(command -v git)"

# shellcheck source=tests/lib/assert.sh
source "${TESTS_DIR}/lib/assert.sh"
# shellcheck source=tests/lib/git-helpers.sh
source "${TESTS_DIR}/lib/git-helpers.sh"
# shellcheck source=tests/lib/mock-git.sh
source "${TESTS_DIR}/lib/mock-git.sh"

TMP_DIR="$(mktemp --directory)"
trap 'rm --force --recursive "${TMP_DIR}"' EXIT

test_mcpelauncher_all_mode_rollback() {
    local work="${TMP_DIR}/mcpe-rollback"
    local repo_dir="${work}/repo"
    local bin_dir="${work}/bin"
    local m_dir="${repo_dir}/games-util/mcpelauncher"
    local ui_dir="${repo_dir}/games-util/mcpelauncher-ui-qt"
    local sha="3333333333333333333333333333333333333333"
    local rc=0

    setup_mock_updater_repo "${SCRIPT_DIR}" "${repo_dir}" \
        "update-mcpelauncher.sh"
    mkdir --parents "${bin_dir}" "${m_dir}" "${ui_dir}"

    printf 'EAPI=8\nEGIT_COMMIT="0000000000000000000000000000000000000000"\n' \
        > "${m_dir}/mcpelauncher-1.0.0.ebuild"
    printf 'EAPI=8\n# intentionally missing EGIT_COMMIT\n' \
        > "${ui_dir}/mcpelauncher-ui-qt-1.0.0.ebuild"

    install_mock_git "${bin_dir}" "${REAL_GIT}"

    MOCK_GIT_LS_REMOTE_OUT="${sha}\trefs/tags/v2.0.0-qt6\n" \
    NET_GIT_RETRIES=1 \
    NET_RETRY_DELAY=0 \
    PATH="${bin_dir}:${PATH}" \
        "${repo_dir}/.scripts/update-mcpelauncher.sh" "all" "v2.0.0-qt6" \
        >/dev/null 2>&1 || rc="${?}"

    if (( rc == 0 )); then
        fail "update-mcpelauncher.sh all mode should fail on ui-qt error"
    fi
    if [[ ! -f "${m_dir}/mcpelauncher-1.0.0.ebuild" ]]; then
        fail "all-mode failure removed mcpelauncher old ebuild"
    fi
    if [[ -e "${m_dir}/mcpelauncher-2.0.0.ebuild" ]]; then
        fail "all-mode failure left mcpelauncher updated"
    fi
    if [[ ! -f "${ui_dir}/mcpelauncher-ui-qt-1.0.0.ebuild" ]]; then
        fail "all-mode failure removed mcpelauncher-ui-qt old ebuild"
    fi
    if [[ -e "${ui_dir}/mcpelauncher-ui-qt-2.0.0.ebuild" ]]; then
        fail "all-mode failure created mcpelauncher-ui-qt new ebuild"
    fi
}

test_mcpelauncher_all_mode_rollback
echo "All update-mcpelauncher tests passed."
