# shellcheck shell=bash
# Shared PR test fixtures and mock helpers for offline shell test suites.

if [[ -n "${_PR_HELPERS_LOADED:-}" ]]; then
    return 0
fi
_PR_HELPERS_LOADED=1

_PR_HELPERS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# shellcheck source=tests/lib/git-helpers.sh
source "${_PR_HELPERS_DIR}/git-helpers.sh"
# shellcheck source=tests/lib/mock-gh.sh
source "${_PR_HELPERS_DIR}/mock-gh.sh"

setup_pr_repo() {
    local work="${1}"
    local origin_dir="${work}/origin.git"
    local repo_dir="${work}/repo"

    init_test_repo_with_origin "${repo_dir}" "${origin_dir}"
    mkdir --parents "${repo_dir}/net-vpn/windscribe-bin"
    printf 'EAPI=8\n' \
        > "${repo_dir}/net-vpn/windscribe-bin/windscribe-bin-1.0.0.ebuild"
    git -C "${repo_dir}" add --all
    git -C "${repo_dir}" commit --message="initial" --quiet
    git -C "${repo_dir}" push --quiet origin main
}

setup_pr_repo_with_mock_gh() {
    local work="${1}"

    setup_pr_repo "${work}"
    install_mock_gh "${work}/bin"
}
