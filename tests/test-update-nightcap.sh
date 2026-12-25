#!/usr/bin/env bash
# Offline unit tests for .scripts/update-nightcap.sh.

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

test_nightcap_missing_egit_commit_atomic() {
    local work="${TMP_DIR}/nightcap-fail"
    local repo_dir="${work}/repo"
    local bin_dir="${work}/bin"
    local ndir="${repo_dir}/games-util/nightcap"
    local sha="4444444444444444444444444444444444444444"
    local rc=0

    setup_mock_updater_repo "${SCRIPT_DIR}" "${repo_dir}" "update-nightcap.sh"
    mkdir --parents "${bin_dir}" "${ndir}"
    printf 'EAPI=8\n# missing EGIT_COMMIT\n' > "${ndir}/nightcap-1.0.0.ebuild"

    install_mock_git "${bin_dir}" "${REAL_GIT}"

    MOCK_GIT_LS_REMOTE_OUT="${sha}\trefs/tags/v2.0.0\n" \
    NET_GIT_RETRIES=1 \
    NET_RETRY_DELAY=0 \
    PATH="${bin_dir}:${PATH}" \
        "${repo_dir}/.scripts/update-nightcap.sh" "v2.0.0" \
        >/dev/null 2>&1 || rc="${?}"

    if (( rc == 0 )); then
        fail "update-nightcap.sh should fail when EGIT_COMMIT is missing"
    fi
    if [[ ! -f "${ndir}/nightcap-1.0.0.ebuild" ]]; then
        fail "update-nightcap.sh removed old ebuild on pin failure"
    fi
    if [[ -e "${ndir}/nightcap-2.0.0.ebuild" ]]; then
        fail "update-nightcap.sh left new ebuild in overlay on pin failure"
    fi
}

test_nightcap_missing_egit_commit_atomic
echo "All update-nightcap tests passed."
