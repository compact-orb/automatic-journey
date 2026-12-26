# shellcheck shell=bash
# Shared fetch-chrome-tree mock and mirror fixtures for offline shell tests.

if [[ -n "${_CHROME_TREE_HELPERS_LOADED:-}" ]]; then
    return 0
fi
_CHROME_TREE_HELPERS_LOADED=1

_CHROME_TREE_HELPERS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# shellcheck source=tests/lib/git-helpers.sh
source "${_CHROME_TREE_HELPERS_DIR}/git-helpers.sh"
# shellcheck source=tests/lib/mock-gh.sh
source "${_CHROME_TREE_HELPERS_DIR}/mock-gh.sh"
# shellcheck source=tests/lib/mock-git.sh
source "${_CHROME_TREE_HELPERS_DIR}/mock-git.sh"

install_mock_chrome_tree_tools() {
    local bin_dir="${1}"
    local root_oid="${2}"
    local www_oid="${3}"
    local chrome_oid="${4}"
    local map_dir="${5}"
    local root_json www_json

    root_json="$(
        printf '{"truncated":false,"tree":[{"mode":"040000",'
        printf '"type":"tree","sha":"%s","path":"www-client"}]}' \
            "${www_oid}"
    )"
    www_json="$(
        printf '{"truncated":false,"tree":[{"mode":"040000",'
        printf '"type":"tree","sha":"%s","path":"google-chrome"}]}' \
            "${chrome_oid}"
    )"

    mkdir --parents "${map_dir}"
    printf '%s\n' "${root_json}" > "${map_dir}/${root_oid}"
    printf '%s\n' "${www_json}" > "${map_dir}/${www_oid}"

    install_mock_gh "${bin_dir}"
    install_mock_git "${bin_dir}" "${REAL_GIT}"
}

setup_fetch_chrome_tree_work() {
    local work="${1}"
    local origin_dir="${work}/origin.git"
    local seed_dir="${work}/seed"
    local bin_dir="${work}/bin"
    local map_dir="${work}/gh-api-map"
    local root_oid www_oid chrome_oid

    mkdir --parents "${bin_dir}"
    init_test_repo_with_origin "${seed_dir}" "${origin_dir}"
    git -C "${origin_dir}" config uploadpack.allowFilter true
    git -C "${origin_dir}" config uploadpack.allowAnySHA1InWant true

    mkdir --parents "${seed_dir}/www-client/google-chrome"
    printf 'EAPI=8\n# verified chrome\n' \
        > "${seed_dir}/www-client/google-chrome/google-chrome-130.0.0.1.ebuild"
    printf 'DIST google-chrome.deb 1 BLAKE2B aa SHA512 bb\n' \
        > "${seed_dir}/www-client/google-chrome/Manifest"
    git -C "${seed_dir}" add --all
    git -C "${seed_dir}" commit --message="seed chrome" --quiet
    git -C "${seed_dir}" push --quiet origin main

    root_oid="$(git -C "${origin_dir}" rev-parse 'HEAD^{tree}')"
    www_oid="$(git -C "${origin_dir}" rev-parse 'HEAD:www-client')"
    chrome_oid="$(
        git -C "${origin_dir}" rev-parse 'HEAD:www-client/google-chrome'
    )"
    install_mock_chrome_tree_tools \
        "${bin_dir}" "${root_oid}" "${www_oid}" "${chrome_oid}" "${map_dir}"
}

clone_partial_chrome_mirror() {
    local origin_dir="${1}"
    local mirror_dir="${2}"

    rm --force --recursive "${mirror_dir}"
    "${REAL_GIT}" clone \
        --depth=1 \
        --filter=tree:0 \
        --no-checkout \
        --quiet \
        "file://${origin_dir}" \
        "${mirror_dir}"
}
