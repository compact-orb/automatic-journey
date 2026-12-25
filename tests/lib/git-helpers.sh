# shellcheck shell=bash
# Shared temporary Git repository helpers for offline shell test suites.

init_test_repo() {
    local repo_dir="${1}"

    mkdir --parents "${repo_dir}"
    git -C "${repo_dir}" init --initial-branch=main --quiet
    git -C "${repo_dir}" config user.name "Test Maintainer"
    git -C "${repo_dir}" config user.email "test@example.invalid"
}

init_test_repo_with_origin() {
    local repo_dir="${1}"
    local origin_dir="${2}"

    mkdir --parents "${origin_dir}"
    git -C "${origin_dir}" init --bare --initial-branch=main --quiet
    init_test_repo "${repo_dir}"
    git -C "${repo_dir}" remote add origin "${origin_dir}"
}

setup_mock_updater_repo() {
    local script_dir="${1}"
    local dest="${2}"
    shift 2

    mkdir --parents "${dest}/.scripts"
    cp "${script_dir}/lib-net.sh" \
        "${script_dir}/ebuild-common.sh" \
        "${script_dir}/lib-pr-branch.sh" \
        "${script_dir}/cargo_crates.py" \
        "${script_dir}/git_crates.py" \
        "${script_dir}/select-latest-ebuild.py" \
        "${dest}/.scripts/"

    local updater
    for updater in "${@}"; do
        cp "${script_dir}/${updater}" "${dest}/.scripts/"
    done
}

push_pr_branch_ebuild() {
    local repo_dir="${1}"
    local branch="${2}"
    local pkg_rel="${3}"
    local old_name="${4}"
    local new_name="${5}"
    local content="${6:-EAPI=8}"

    git -C "${repo_dir}" checkout --quiet -b "${branch}"
    rm --force "${repo_dir}/${pkg_rel}/${old_name}"
    printf '%s\n' "${content}" > "${repo_dir}/${pkg_rel}/${new_name}"
    git -C "${repo_dir}" add --all
    git -C "${repo_dir}" commit --message="pr ${new_name}" --quiet
    git -C "${repo_dir}" push --quiet origin "${branch}"
    git -C "${repo_dir}" checkout --quiet main
    git -C "${repo_dir}" branch -D "${branch}" >/dev/null
}
