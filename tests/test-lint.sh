#!/usr/bin/env bash
# Offline unit tests for lint validators, find_yaml_python, and lint.sh CLI.

set -euo pipefail

TESTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${TESTS_DIR}/.." && pwd)"
LINT_SCRIPT="${REPO_ROOT}/lint.sh"
WORKFLOW_CHECK="${REPO_ROOT}/.scripts/check-workflow-yaml.py"
MANIFEST_CHECK="${REPO_ROOT}/.scripts/check-manifests.py"

# shellcheck source=tests/lib/assert.sh
source "${TESTS_DIR}/lib/assert.sh"

# shellcheck source=lint.sh
source "${REPO_ROOT}/lint.sh"

TMP_DIR="$(mktemp --directory)"
trap 'rm --force --recursive "${TMP_DIR}"' EXIT

write_valid_ci_workflow() {
    local dest="${1}"
    cat > "${dest}" <<'EOF'
name: CI
on:
  pull_request:
  push:
    branches:
      - main
concurrency:
  group: >-
    ${{ github.workflow }}-${{ github.event.pull_request.number || github.ref }}
  cancel-in-progress: ${{ github.event_name == 'pull_request' }}
jobs:
  ci:
    runs-on: ubuntu-26.04
    timeout-minutes: 15
    steps:
      - run: ./lint.sh
EOF
}

write_valid_scheduled_workflow() {
    local dest="${1}"
    cat > "${dest}" <<'EOF'
name: Scheduled
on:
  schedule:
    - cron: '0 20 * * *'
concurrency:
  group: scheduled
  cancel-in-progress: false
jobs:
  call:
    uses: ./.github/workflows/reusable.yml
EOF
}

write_valid_reusable_workflow() {
    local dest="${1}"
    cat > "${dest}" <<'EOF'
name: Reusable
on:
  workflow_call:
jobs:
  run:
    runs-on: ubuntu-26.04
    timeout-minutes: 10
    steps:
      - run: echo ok
EOF
}

assert_workflow_check_fails() {
    local py_bin="${1}"
    local root="${2}"
    local expected="${3}"
    local label="${4}"
    local output=""
    local rc=0

    output="$("${py_bin}" "${WORKFLOW_CHECK}" "${root}" 2>&1)" || rc="${?}"
    if (( rc == 0 )); then
        fail "${label}: expected non-zero exit status"
    fi
    assert_contains "${output}" "${expected}" "${label}"
}

assert_manifest_check_fails() {
    local root="${1}"
    local expected="${2}"
    local label="${3}"
    local output=""
    local rc=0

    output="$(python3 "${MANIFEST_CHECK}" "${root}" 2>&1)" || rc="${?}"
    if (( rc == 0 )); then
        fail "${label}: expected non-zero exit status"
    fi
    assert_contains "${output}" "${expected}" "${label}"
}

test_workflow_validator_valid_and_empty() {
    local py_bin
    py_bin="$(find_yaml_python)"

    local empty_root="${TMP_DIR}/wf-empty"
    mkdir --parents "${empty_root}/.github/workflows"
    assert_workflow_check_fails "${py_bin}" "${empty_root}" \
        "ERROR: No workflow YAML files found" \
        "empty workflow directory fails"

    local valid_root="${TMP_DIR}/wf-valid"
    local wf_dir="${valid_root}/.github/workflows"
    mkdir --parents "${wf_dir}"
    write_valid_ci_workflow "${wf_dir}/ci.yml"
    write_valid_scheduled_workflow "${wf_dir}/scheduled.yml"
    write_valid_reusable_workflow "${wf_dir}/reusable.yml"

    local output
    output="$("${py_bin}" "${WORKFLOW_CHECK}" "${valid_root}")"
    assert_contains "${output}" "Validated 3 workflow YAML files." \
        "valid workflow suite passes"
}

test_workflow_validator_concurrency_rules() {
    local py_bin
    py_bin="$(find_yaml_python)"

    local root="${TMP_DIR}/wf-ci-no-conc"
    mkdir --parents "${root}/.github/workflows"
    cat > "${root}/.github/workflows/ci.yml" <<'EOF'
name: CI
on:
  pull_request:
jobs:
  ci:
    runs-on: ubuntu-26.04
    timeout-minutes: 10
    steps:
      - run: echo ok
EOF
    assert_workflow_check_fails "${py_bin}" "${root}" \
        "must declare top-level concurrency" \
        "ci.yml without concurrency fails"

    root="${TMP_DIR}/wf-ci-bad-group"
    mkdir --parents "${root}/.github/workflows"
    cat > "${root}/.github/workflows/ci.yml" <<'EOF'
name: CI
on:
  pull_request:
concurrency:
  group: custom-ci
  cancel-in-progress: ${{ github.event_name == 'pull_request' }}
jobs:
  ci:
    runs-on: ubuntu-26.04
    timeout-minutes: 10
    steps:
      - run: echo ok
EOF
    local bad_group_out=""
    local bad_group_rc=0
    bad_group_out="$(
        "${py_bin}" "${WORKFLOW_CHECK}" "${root}" 2>&1
    )" || bad_group_rc="${?}"
    if (( bad_group_rc == 0 )); then
        fail "ci.yml with unexpected concurrency group should fail"
    fi
    assert_contains "${bad_group_out}" "'custom-ci'" \
        "ci.yml bad group prints actual group"
    assert_contains "${bad_group_out}" "github.workflow" \
        "ci.yml bad group prints expected group"

    root="${TMP_DIR}/wf-ci-bad-cancel"
    mkdir --parents "${root}/.github/workflows"
    cat > "${root}/.github/workflows/ci.yml" <<'EOF'
name: CI
on:
  pull_request:
concurrency:
  group: >-
    ${{ github.workflow }}-${{ github.event.pull_request.number || github.ref }}
  cancel-in-progress: true
jobs:
  ci:
    runs-on: ubuntu-26.04
    timeout-minutes: 10
    steps:
      - run: echo ok
EOF
    assert_workflow_check_fails "${py_bin}" "${root}" \
        "must cancel only pull_request runs" \
        "ci.yml with unconditional cancel-in-progress fails"

    root="${TMP_DIR}/wf-sched-cancel-true"
    mkdir --parents "${root}/.github/workflows"
    cat > "${root}/.github/workflows/update.yml" <<'EOF'
name: Update
on:
  schedule:
    - cron: '0 20 * * *'
concurrency:
  group: update
  cancel-in-progress: true
jobs:
  update:
    runs-on: ubuntu-26.04
    timeout-minutes: 10
    steps:
      - run: echo ok
EOF
    assert_workflow_check_fails "${py_bin}" "${root}" \
        "must set cancel-in-progress: false" \
        "non-reusable workflow with cancel-in-progress true fails"
}

test_workflow_validator_timeout_and_apt_rules() {
    local py_bin
    py_bin="$(find_yaml_python)"

    local root="${TMP_DIR}/wf-missing-timeout"
    mkdir --parents "${root}/.github/workflows"
    cat > "${root}/.github/workflows/reusable.yml" <<'EOF'
name: Reusable
on:
  workflow_call:
jobs:
  build:
    runs-on: ubuntu-26.04
    steps:
      - run: echo ok
EOF
    assert_workflow_check_fails "${py_bin}" "${root}" \
        "must set timeout-minutes" \
        "job without timeout-minutes fails"

    root="${TMP_DIR}/wf-bool-timeout"
    mkdir --parents "${root}/.github/workflows"
    cat > "${root}/.github/workflows/reusable.yml" <<'EOF'
name: Reusable
on:
  workflow_call:
jobs:
  build:
    runs-on: ubuntu-26.04
    timeout-minutes: true
    steps:
      - run: echo ok
EOF
    assert_workflow_check_fails "${py_bin}" "${root}" \
        "must set timeout-minutes" \
        "job with boolean timeout-minutes fails"

    root="${TMP_DIR}/wf-apt-missing-opt"
    mkdir --parents "${root}/.github/workflows" "${root}/.scripts"
    cat > "${root}/.github/workflows/reusable.yml" <<'EOF'
name: Reusable
on:
  workflow_call:
jobs:
  build:
    runs-on: ubuntu-26.04
    timeout-minutes: 10
    steps:
      - run: ./.scripts/install-validation-tools.sh
EOF
    cat > "${root}/.scripts/install-validation-tools.sh" <<'EOF'
#!/usr/bin/env bash
DEBIAN_FRONTEND=noninteractive apt-get \
  --option=Acquire::Retries=5 \
  --option=Acquire::http::Timeout=30 \
  --option=Acquire::https::Timeout=30 \
  install --yes shellcheck
EOF
    assert_workflow_check_fails "${py_bin}" "${root}" \
        "missing DPkg::Lock::Timeout=60" \
        "apt-get script missing lock timeout fails"

    root="${TMP_DIR}/wf-multiline-run"
    mkdir --parents "${root}/.github/workflows"
    cat > "${root}/.github/workflows/reusable.yml" <<'EOF'
name: Reusable
on:
  workflow_call:
jobs:
  build:
    runs-on: ubuntu-26.04
    timeout-minutes: 10
    steps:
      - run: |
          echo line1
          echo line2
EOF
    assert_workflow_check_fails "${py_bin}" "${root}" \
        "move shell logic into .scripts/" \
        "workflow with multi-line run block fails"

    root="${TMP_DIR}/wf-action-multiline-run"
    mkdir --parents "${root}/.github/workflows" \
        "${root}/.github/actions/install-validation-tools"
    write_valid_reusable_workflow "${root}/.github/workflows/reusable.yml"
    cat > "${root}/.github/actions/install-validation-tools/action.yml" <<'EOF'
name: Install Tools
runs:
  using: composite
  steps:
    - shell: bash
      run: |
        echo line1
        echo line2
EOF
    assert_workflow_check_fails "${py_bin}" "${root}" \
        "move shell logic into .scripts/" \
        "composite action with multi-line run block fails"
}

test_manifest_validator() {
    local empty_root="${TMP_DIR}/mf-none"
    mkdir --parents "${empty_root}"
    assert_manifest_check_fails "${empty_root}" \
        "ERROR: No Manifest files found" \
        "root without Manifest files fails"

    local valid_root="${TMP_DIR}/mf-valid"
    mkdir --parents "${valid_root}/app-misc/demo" "${valid_root}/.git"
    cat > "${valid_root}/app-misc/demo/Manifest" <<'EOF'
DIST demo-1.0.tar.gz 1234 BLAKE2B 0123abcd SHA512 4567ef89
AUX demo.patch 42 BLAKE2B deadbeef SHA512 cafebabe
EOF
    printf 'not a valid manifest line\n' > "${valid_root}/.git/Manifest"

    local output
    output="$(python3 "${MANIFEST_CHECK}" "${valid_root}")"
    assert_contains "${output}" "Validated 1 Manifest files." \
        "valid Manifest passes and ignores .git"

    local zero_root="${TMP_DIR}/mf-empty"
    mkdir --parents "${zero_root}/app-misc/demo"
    : > "${zero_root}/app-misc/demo/Manifest"
    assert_manifest_check_fails "${zero_root}" \
        "is empty" \
        "empty Manifest fails"

    local bad_root="${TMP_DIR}/mf-malformed"
    mkdir --parents "${bad_root}/app-misc/demo"
    printf 'BADTYPE demo-1.0.tar.gz 1234\n' \
        > "${bad_root}/app-misc/demo/Manifest"
    assert_manifest_check_fails "${bad_root}" \
        "invalid Manifest entry" \
        "malformed Manifest entry fails"

    local dup_root="${TMP_DIR}/mf-duplicate"
    mkdir --parents "${dup_root}/app-misc/demo"
    cat > "${dup_root}/app-misc/demo/Manifest" <<'EOF'
DIST demo-1.0.tar.gz 1234 BLAKE2B 0123abcd SHA512 4567ef89
DIST demo-1.0.tar.gz 1234 BLAKE2B 0123abcd SHA512 4567ef89
EOF
    assert_manifest_check_fails "${dup_root}" \
        "duplicate Manifest entry: DIST demo-1.0.tar.gz" \
        "duplicate Manifest entry fails"

    local sha_a="1111111111111111111111111111111111111111"
    local gh="https://github.com"

    local gc_ok="${TMP_DIR}/mf-git-crates-ok"
    mkdir --parents "${gc_ok}/app-misc/demo"
    cat > "${gc_ok}/app-misc/demo/demo-1.0.ebuild" << EOF
EAPI=8
declare -A GIT_CRATES=(
	[mimalloc]="${gh}/microsoft/mimalloc;${sha_a};mimalloc-%commit%/rs"
	[mimalloc-sys]="${gh}/microsoft/mimalloc;${sha_a};mimalloc-%commit%/sys"
)
EOF
    cat > "${gc_ok}/app-misc/demo/Manifest" << EOF
DIST demo-1.0.tar.gz 100 BLAKE2B 0123abcd SHA512 4567ef89
DIST mimalloc-${sha_a}.gh.tar.gz 200 BLAKE2B deadbeef SHA512 cafebabe
EOF
    output="$(python3 "${MANIFEST_CHECK}" "${gc_ok}")"
    assert_contains "${output}" "Validated 1 Manifest files." \
        "Manifest covering shared GIT_CRATES passes"

    local gc_missing="${TMP_DIR}/mf-git-crates-missing"
    mkdir --parents "${gc_missing}/app-misc/demo"
    cp "${gc_ok}/app-misc/demo/demo-1.0.ebuild" \
        "${gc_missing}/app-misc/demo/demo-1.0.ebuild"
    printf 'DIST demo-1.0.tar.gz 100 BLAKE2B 0123abcd SHA512 4567ef89\n' \
        > "${gc_missing}/app-misc/demo/Manifest"
    assert_manifest_check_fails "${gc_missing}" \
        "missing DIST entry mimalloc-${sha_a}.gh.tar.gz" \
        "missing GIT_CRATES distfile fails"

    local gc_bad_sha="${TMP_DIR}/mf-git-crates-bad-sha"
    mkdir --parents "${gc_bad_sha}/app-misc/demo"
    cat > "${gc_bad_sha}/app-misc/demo/demo-1.0.ebuild" << EOF
EAPI=8
declare -A GIT_CRATES=(
	[mimalloc]="${gh}/microsoft/mimalloc;notasha;mimalloc-%commit%"
)
EOF
    printf 'DIST demo-1.0.tar.gz 100 BLAKE2B 0123abcd SHA512 4567ef89\n' \
        > "${gc_bad_sha}/app-misc/demo/Manifest"
    assert_manifest_check_fails "${gc_bad_sha}" \
        "invalid GIT_CRATES commit for mimalloc" \
        "malformed GIT_CRATES commit SHA fails"

    local gc_non_gh="${TMP_DIR}/mf-git-crates-non-gh"
    mkdir --parents "${gc_non_gh}/app-misc/demo"
    cat > "${gc_non_gh}/app-misc/demo/demo-1.0.ebuild" << EOF
EAPI=8
declare -A GIT_CRATES=(
	[mimalloc]="https://gitlab.com/microsoft/mimalloc;${sha_a};dir"
)
EOF
    printf 'DIST demo-1.0.tar.gz 100 BLAKE2B 0123abcd SHA512 4567ef89\n' \
        > "${gc_non_gh}/app-misc/demo/Manifest"
    assert_manifest_check_fails "${gc_non_gh}" \
        "unsupported GIT_CRATES URL for mimalloc" \
        "non-GitHub GIT_CRATES URL fails"

    local gc_unterm="${TMP_DIR}/mf-git-crates-unterm"
    mkdir --parents "${gc_unterm}/app-misc/demo"
    cat > "${gc_unterm}/app-misc/demo/demo-1.0.ebuild" << EOF
EAPI=8
declare -A GIT_CRATES=(
	[mimalloc]="${gh}/microsoft/mimalloc;${sha_a};dir"
EOF
    printf 'DIST demo-1.0.tar.gz 100 BLAKE2B 0123abcd SHA512 4567ef89\n' \
        > "${gc_unterm}/app-misc/demo/Manifest"
    assert_manifest_check_fails "${gc_unterm}" \
        "unterminated GIT_CRATES declaration" \
        "unterminated GIT_CRATES block fails"

    local cc_ok="${TMP_DIR}/mf-cargo-crates-ok"
    mkdir --parents "${cc_ok}/app-misc/demo"
    cat > "${cc_ok}/app-misc/demo/demo-1.0.ebuild" <<'EOF'
EAPI=8
CRATES="
	adler2@2.0.1
	toml_datetime@1.1.3+spec-1.1.0
"
EOF
    cat > "${cc_ok}/app-misc/demo/Manifest" <<'EOF'
DIST adler2-2.0.1.crate 100 BLAKE2B 0123abcd SHA512 4567ef89
DIST demo-1.0.tar.gz 100 BLAKE2B 0123abcd SHA512 4567ef89
DIST toml_datetime-1.1.3+spec-1.1.0.crate 200 BLAKE2B deadbeef SHA512 cafebabe
EOF
    output="$(python3 "${MANIFEST_CHECK}" "${cc_ok}")"
    assert_contains "${output}" "Validated 1 Manifest files." \
        "Manifest covering Cargo CRATES passes"

    local cc_missing="${TMP_DIR}/mf-cargo-crates-missing"
    mkdir --parents "${cc_missing}/app-misc/demo"
    cp "${cc_ok}/app-misc/demo/demo-1.0.ebuild" \
        "${cc_missing}/app-misc/demo/demo-1.0.ebuild"
    cat > "${cc_missing}/app-misc/demo/Manifest" <<'EOF'
DIST demo-1.0.tar.gz 100 BLAKE2B 0123abcd SHA512 4567ef89
DIST toml_datetime-1.1.3+spec-1.1.0.crate 200 BLAKE2B deadbeef SHA512 cafebabe
EOF
    assert_manifest_check_fails "${cc_missing}" \
        "missing DIST entry adler2-2.0.1.crate required by demo-1.0.ebuild" \
        "missing Cargo CRATES distfile fails"

    local cc_bad="${TMP_DIR}/mf-cargo-crates-bad"
    mkdir --parents "${cc_bad}/app-misc/demo"
    cat > "${cc_bad}/app-misc/demo/demo-1.0.ebuild" <<'EOF'
EAPI=8
CRATES="
	adler2@2.0.1
	bad_crate_entry
"
EOF
    printf 'DIST demo-1.0.tar.gz 100 BLAKE2B 0123abcd SHA512 4567ef89\n' \
        > "${cc_bad}/app-misc/demo/Manifest"
    assert_manifest_check_fails "${cc_bad}" \
        "demo-1.0.ebuild:4: malformed CRATES entry" \
        "malformed Cargo CRATES entry fails with line number"

    local cc_unterm="${TMP_DIR}/mf-cargo-crates-unterm"
    mkdir --parents "${cc_unterm}/app-misc/demo"
    cat > "${cc_unterm}/app-misc/demo/demo-1.0.ebuild" <<'EOF'
EAPI=8
CRATES="
	adler2@2.0.1
EOF
    printf 'DIST demo-1.0.tar.gz 100 BLAKE2B 0123abcd SHA512 4567ef89\n' \
        > "${cc_unterm}/app-misc/demo/Manifest"
    assert_manifest_check_fails "${cc_unterm}" \
        "demo-1.0.ebuild:2: unterminated CRATES declaration" \
        "unterminated Cargo CRATES block fails with line number"
}

test_find_yaml_python() {
    local py_bin
    py_bin="$(find_yaml_python)"
    if ! "${py_bin}" -c 'import yaml' 2>/dev/null; then
        fail "find_yaml_python returned interpreter without PyYAML"
    fi

    local mock_dir="${TMP_DIR}/mock-py"
    mkdir --parents "${mock_dir}"
    cat > "${mock_dir}/no-yaml" <<'EOF'
#!/usr/bin/env bash
exit 1
EOF
    cat > "${mock_dir}/with-yaml" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
    chmod +x "${mock_dir}/no-yaml" "${mock_dir}/with-yaml"

    local selected
    selected="$(
        find_yaml_python "${mock_dir}/missing" \
            "${mock_dir}/no-yaml" \
            "${mock_dir}/with-yaml"
    )"
    assert_eq "${mock_dir}/with-yaml" "${selected}" \
        "find_yaml_python falls back to working candidate"

    local output=""
    local rc=0
    output="$(
        find_yaml_python "${mock_dir}/missing" "${mock_dir}/no-yaml" 2>&1
    )" || rc="${?}"
    assert_eq "1" "${rc}" "find_yaml_python exits 1 when PyYAML is absent"
    assert_contains "${output}" \
        "ERROR: python3 with PyYAML (python3-yaml) is required" \
        "find_yaml_python prints clear error when PyYAML is absent"
}

assert_profile_env_check_fails() {
    local profile_dir="${1}"
    local expected="${2}"
    local label="${3}"
    local output=""
    local rc=0

    output="$(check_profile_env "${profile_dir}" 2>&1)" || rc="${?}"
    if (( rc == 0 )); then
        fail "${label}: expected non-zero exit status"
    fi
    assert_contains "${output}" "${expected}" "${label}"
}

test_check_profile_env_valid_and_ifs() {
    local file_profile="${TMP_DIR}/penv-valid-file"
    mkdir --parents "${file_profile}/env"
    printf 'CFLAGS="-O2"\n' > "${file_profile}/env/a.conf"
    printf 'CFLAGS="-O1"\n' > "${file_profile}/env/b.conf"
    cat > "${file_profile}/package.env" <<'EOF'
# comment line
app-misc/demo a.conf
app-misc/demo:2 b.conf # inline comment
=app-misc/demo-1.0 a.conf b.conf
=app-misc/demo-1.0-r1 a.conf
EOF

    local output
    output="$(IFS=':' check_profile_env "${file_profile}")"
    assert_contains "${output}" \
        "Checked 2 profile env files and 5 package.env targets." \
        "check_profile_env accepts valid file fixture under custom IFS"

    local dir_profile="${TMP_DIR}/penv-valid-dir"
    mkdir --parents "${dir_profile}/env" "${dir_profile}/package.env"
    printf 'CFLAGS="-O2"\n' > "${dir_profile}/env/one.conf"
    printf 'app-misc/demo\tone.conf\n' > "${dir_profile}/package.env/01-demo"

    output="$(check_profile_env "${dir_profile}")"
    assert_contains "${output}" \
        "Checked 1 profile env files and 1 package.env targets." \
        "check_profile_env accepts valid directory fixture"
}

test_check_profile_env_errors() {
    local no_env="${TMP_DIR}/penv-no-env"
    mkdir --parents "${no_env}/env"
    printf 'app-misc/demo a.conf\n' > "${no_env}/package.env"
    assert_profile_env_check_fails "${no_env}" \
        "ERROR: No profile env files found in" \
        "missing env/*.conf fails"

    local no_penv="${TMP_DIR}/penv-no-target"
    mkdir --parents "${no_penv}/env"
    printf 'CFLAGS="-O2"\n' > "${no_penv}/env/a.conf"
    assert_profile_env_check_fails "${no_penv}" \
        "ERROR: No package.env files found at" \
        "non-existent package.env target fails"

    local empty_dir="${TMP_DIR}/penv-empty-dir"
    mkdir --parents "${empty_dir}/env" "${empty_dir}/package.env"
    printf 'CFLAGS="-O2"\n' > "${empty_dir}/env/a.conf"
    assert_profile_env_check_fails "${empty_dir}" \
        "ERROR: No package.env files found at" \
        "empty package.env directory fails"

    local missing_target="${TMP_DIR}/penv-missing-target"
    mkdir --parents "${missing_target}/env"
    printf 'CFLAGS="-O2"\n' > "${missing_target}/env/a.conf"
    printf '\napp-misc/demo\n' > "${missing_target}/package.env"
    assert_profile_env_check_fails "${missing_target}" \
        "package.env:2: missing env target for app-misc/demo" \
        "missing env target reports file and line number"

    local missing_file="${TMP_DIR}/penv-missing-file"
    mkdir --parents "${missing_file}/env"
    printf 'CFLAGS="-O2"\n' > "${missing_file}/env/a.conf"
    printf 'app-misc/demo nope.conf\n' > "${missing_file}/package.env"
    assert_profile_env_check_fails "${missing_file}" \
        "package.env:1: missing profile env file" \
        "missing env file reports file and line number"

    local bad_atoms="${TMP_DIR}/penv-bad-atoms"
    mkdir --parents "${bad_atoms}/env"
    printf 'CFLAGS="-O2"\n' > "${bad_atoms}/env/a.conf"
    local bad_atom
    for bad_atom in \
        '>=app-misc/demo-1.0' \
        '<=app-misc/demo-1.0' \
        '~app-misc/demo-1.0' \
        '<app-misc/demo-1.0' \
        '>app-misc/demo-1.0' \
        'demo' \
        '=app-misc/demo' \
        'app-misc/demo:0/1'; do
        printf '%s a.conf\n' "${bad_atom}" > "${bad_atoms}/package.env"
        assert_profile_env_check_fails "${bad_atoms}" \
            "package.env:1: unsupported atom '${bad_atom}'" \
            "check_profile_env rejects ${bad_atom}"
        assert_profile_env_check_fails "${bad_atoms}" \
            "supported: cp, cp:slot, =cpv, =cpf" \
            "check_profile_env lists supported formats for ${bad_atom}"
    done
}

test_validator_cli_and_errors() {
    local py_bin
    py_bin="$(find_yaml_python)"
    local missing_dir="${TMP_DIR}/does-not-exist"
    local regular_file="${TMP_DIR}/not-a-dir"
    printf 'plain file\n' > "${regular_file}"

    local help_out
    help_out="$(python3 "${MANIFEST_CHECK}" --help)"
    assert_contains "${help_out}" "usage: check-manifests.py" \
        "check-manifests.py --help prints usage"
    assert_contains "${help_out}" "root_dir" \
        "check-manifests.py --help documents root_dir"

    help_out="$(python3 "${MANIFEST_CHECK}" -h)"
    assert_contains "${help_out}" "usage: check-manifests.py" \
        "check-manifests.py -h prints usage"

    assert_manifest_check_fails "${missing_dir}" \
        "ERROR: Root directory does not exist:" \
        "check-manifests.py rejects non-existent root_dir"
    assert_manifest_check_fails "${regular_file}" \
        "ERROR: Root path is not a directory:" \
        "check-manifests.py rejects regular file root_dir"

    help_out="$("${py_bin}" -S "${WORKFLOW_CHECK}" --help)"
    assert_contains "${help_out}" "usage: check-workflow-yaml.py" \
        "check-workflow-yaml.py --help prints usage without PyYAML"
    assert_contains "${help_out}" "root_dir" \
        "check-workflow-yaml.py --help documents root_dir"

    help_out="$("${py_bin}" -S "${WORKFLOW_CHECK}" -h)"
    assert_contains "${help_out}" "usage: check-workflow-yaml.py" \
        "check-workflow-yaml.py -h prints usage without PyYAML"

    assert_workflow_check_fails "${py_bin}" "${missing_dir}" \
        "ERROR: Root directory does not exist:" \
        "check-workflow-yaml.py rejects non-existent root_dir"
    assert_workflow_check_fails "${py_bin}" "${regular_file}" \
        "ERROR: Root path is not a directory:" \
        "check-workflow-yaml.py rejects regular file root_dir"

    local no_yaml_root="${TMP_DIR}/wf-no-yaml"
    mkdir --parents "${no_yaml_root}/.github/workflows"
    local no_yaml_out=""
    local no_yaml_rc=0
    no_yaml_out="$(
        "${py_bin}" -S "${WORKFLOW_CHECK}" "${no_yaml_root}" 2>&1
    )" || no_yaml_rc="${?}"
    if (( no_yaml_rc == 0 )); then
        fail "check-workflow-yaml.py without PyYAML should fail"
    fi
    assert_contains "${no_yaml_out}" \
        "ERROR: PyYAML (python3-yaml) is required" \
        "check-workflow-yaml.py prints clean error without PyYAML"
    assert_not_contains "${no_yaml_out}" "Traceback" \
        "check-workflow-yaml.py omits traceback without PyYAML"
}

assert_lint_cli_help() {
    local flag="${1}"
    local stdout_file="${TMP_DIR}/lint-help.out"
    local stderr_file="${TMP_DIR}/lint-help.err"
    local out
    local rc=0

    "${LINT_SCRIPT}" "${flag}" \
        >"${stdout_file}" 2>"${stderr_file}" || rc="${?}"
    assert_eq "0" "${rc}" "lint.sh ${flag} exits 0"
    out="$(cat "${stdout_file}")"
    assert_contains "${out}" "Usage: lint.sh" \
        "lint.sh ${flag} prints usage to stdout"
    assert_contains "${out}" "Environment:" \
        "lint.sh ${flag} prints Environment section"
    assert_contains "${out}" "LINT_JOBS" \
        "lint.sh ${flag} documents LINT_JOBS"
    assert_eq "" "$(cat "${stderr_file}")" \
        "lint.sh ${flag} writes nothing to stderr"
}

assert_lint_cli_error() {
    local expected_err="${1}"
    local label="${2}"
    shift 2
    local stdout_file="${TMP_DIR}/lint-err.out"
    local stderr_file="${TMP_DIR}/lint-err.err"
    local rc=0

    "${LINT_SCRIPT}" "$@" \
        >"${stdout_file}" 2>"${stderr_file}" || rc="${?}"
    assert_eq "2" "${rc}" "${label} exits 2"
    assert_eq "" "$(cat "${stdout_file}")" "${label} writes nothing to stdout"
    local err_out
    err_out="$(cat "${stderr_file}")"
    assert_contains "${err_out}" "${expected_err}" "${label} prints error"
    assert_contains "${err_out}" "Usage: lint.sh" "${label} prints usage"
}

test_lint_cli_flags() {
    assert_lint_cli_help "-h"
    assert_lint_cli_help "--help"
    assert_lint_cli_error "ERROR: Unknown argument: --unknown" \
        "lint.sh --unknown" --unknown
    assert_lint_cli_error "ERROR: Unknown argument: extra" \
        "lint.sh extra" extra
    assert_lint_cli_error "ERROR: Unexpected argument: extra" \
        "lint.sh --help extra" --help extra
    assert_lint_cli_error "ERROR: Unexpected argument: --bad" \
        "lint.sh -h --bad" -h --bad
}

test_lint_missing_shellcheck() {
    local bin_dir="${TMP_DIR}/no-shellcheck-bin"
    local stdout_file="${TMP_DIR}/lint-no-sc.out"
    local stderr_file="${TMP_DIR}/lint-no-sc.err"
    local rc=0

    mkdir --parents "${bin_dir}"
    ln --symbolic "$(command -v bash)" "${bin_dir}/bash"
    ln --symbolic "$(command -v dirname)" "${bin_dir}/dirname"

    PATH="${bin_dir}" "${LINT_SCRIPT}" \
        >"${stdout_file}" 2>"${stderr_file}" || rc="${?}"
    assert_eq "1" "${rc}" "lint.sh without shellcheck exits 1"
    assert_eq "" "$(cat "${stdout_file}")" \
        "lint.sh without shellcheck writes nothing to stdout"
    local err_out
    err_out="$(cat "${stderr_file}")"
    assert_contains "${err_out}" "ERROR:" \
        "lint.sh without shellcheck prints ERROR message"
    assert_not_contains "${err_out}" "command not found" \
        "lint.sh without shellcheck omits raw command not found"
}

test_run_offline_tests_parallel_and_sorted() {
    local suite_dir="${TMP_DIR}/offline-parallel"
    local sync_dir="${TMP_DIR}/offline-parallel-sync"
    local stdout_file="${TMP_DIR}/offline-parallel.out"
    local stderr_file="${TMP_DIR}/offline-parallel.err"
    mkdir --parents "${suite_dir}" "${sync_dir}"

    cat > "${suite_dir}/test-a.sh" <<EOF
#!/usr/bin/env bash
set -euo pipefail
: > "${sync_dir}/a.started"
for (( i = 0; i < 100; i++ )); do
    if [[ -f "${sync_dir}/b.done" ]]; then
        break
    fi
    sleep 0.05
done
if [[ -f "${sync_dir}/b.started" ]]; then
    : > "${sync_dir}/a.saw_b"
fi
echo "a-out-1"
echo "a-out-2"
echo "a-err-1" >&2
EOF

    cat > "${suite_dir}/test-b.sh" <<EOF
#!/usr/bin/env bash
set -euo pipefail
# Padding comments so test-b.sh is larger than test-a.sh and is scheduled
# first by largest-first ordering while finishing before test-a.sh.
# ------------------------------------------------------------------------
# ------------------------------------------------------------------------
: > "${sync_dir}/b.started"
for (( i = 0; i < 100; i++ )); do
    if [[ -f "${sync_dir}/a.started" ]]; then
        : > "${sync_dir}/b.saw_a"
        break
    fi
    sleep 0.05
done
echo "b-out-1"
echo "b-out-2"
echo "b-err-1" >&2
: > "${sync_dir}/b.done"
EOF
    chmod +x "${suite_dir}/test-a.sh" "${suite_dir}/test-b.sh"

    local trap_before
    trap_before="$(trap -p EXIT)"

    LINT_JOBS=2 run_offline_tests "${suite_dir}" \
        >"${stdout_file}" 2>"${stderr_file}"

    local trap_after
    trap_after="$(trap -p EXIT)"
    assert_eq "${trap_before}" "${trap_after}" \
        "run_offline_tests preserves caller EXIT trap"

    if [[ ! -f "${sync_dir}/a.saw_b" || ! -f "${sync_dir}/b.saw_a" ]]; then
        fail "LINT_JOBS=2 did not run test suites concurrently"
    fi

    local expected_out
    expected_out="$(printf 'a-out-1\na-out-2\nb-out-1\nb-out-2')"
    assert_eq "${expected_out}" "$(cat "${stdout_file}")" \
        "run_offline_tests replays stdout in LC_ALL=C sorted order"

    local expected_err
    expected_err="$(printf 'a-err-1\nb-err-1')"
    assert_eq "${expected_err}" "$(cat "${stderr_file}")" \
        "run_offline_tests replays stderr in LC_ALL=C sorted order"
}

test_run_offline_tests_serial() {
    local suite_dir="${TMP_DIR}/offline-serial"
    local sync_dir="${TMP_DIR}/offline-serial-sync"
    local stdout_file="${TMP_DIR}/offline-serial.out"
    local stderr_file="${TMP_DIR}/offline-serial.err"
    mkdir --parents "${suite_dir}" "${sync_dir}"

    local name
    for name in a b; do
        cat > "${suite_dir}/test-${name}.sh" <<EOF
#!/usr/bin/env bash
set -euo pipefail
if [[ -f "${sync_dir}/active" ]]; then
    : > "${sync_dir}/overlap"
fi
: > "${sync_dir}/active"
sleep 0.15
rm --force "${sync_dir}/active"
echo "serial-${name}"
EOF
        chmod +x "${suite_dir}/test-${name}.sh"
    done

    LINT_JOBS=1 run_offline_tests "${suite_dir}" \
        >"${stdout_file}" 2>"${stderr_file}"

    if [[ -f "${sync_dir}/overlap" ]]; then
        fail "LINT_JOBS=1 ran test suites concurrently"
    fi
    assert_eq "$(printf 'serial-a\nserial-b')" "$(cat "${stdout_file}")" \
        "LINT_JOBS=1 replays sorted stdout"
    assert_eq "" "$(cat "${stderr_file}")" \
        "LINT_JOBS=1 writes nothing to stderr on success"
}

test_run_offline_tests_failure_and_errors() {
    local suite_dir="${TMP_DIR}/offline-fail"
    local stdout_file="${TMP_DIR}/offline-fail.out"
    local stderr_file="${TMP_DIR}/offline-fail.err"
    mkdir --parents "${suite_dir}"

    cat > "${suite_dir}/test-a.sh" <<'EOF'
#!/usr/bin/env bash
echo "a-passed"
EOF
    cat > "${suite_dir}/test-b.sh" <<'EOF'
#!/usr/bin/env bash
echo "b-failed" >&2
exit 1
EOF
    cat > "${suite_dir}/test-c.sh" <<'EOF'
#!/usr/bin/env bash
echo "c-passed"
EOF
    chmod +x "${suite_dir}/test-a.sh" "${suite_dir}/test-b.sh" \
        "${suite_dir}/test-c.sh"

    local rc=0
    LINT_JOBS=2 run_offline_tests "${suite_dir}" \
        >"${stdout_file}" 2>"${stderr_file}" || rc="${?}"
    assert_eq "1" "${rc}" "run_offline_tests propagates suite failure"
    assert_eq "$(printf 'a-passed\nc-passed')" "$(cat "${stdout_file}")" \
        "run_offline_tests replays passing stdout when another suite fails"
    assert_eq "b-failed" "$(cat "${stderr_file}")" \
        "run_offline_tests replays failing stderr"

    local bad_jobs
    for bad_jobs in "0" "-1" "abc" ""; do
        rc=0
        LINT_JOBS="${bad_jobs}" run_offline_tests "${suite_dir}" \
            >"${stdout_file}" 2>"${stderr_file}" || rc="${?}"
        assert_eq "1" "${rc}" \
            "run_offline_tests rejects LINT_JOBS=${bad_jobs}"
        assert_eq "" "$(cat "${stdout_file}")" \
            "invalid LINT_JOBS=${bad_jobs} writes nothing to stdout"
        assert_contains "$(cat "${stderr_file}")" "ERROR: LINT_JOBS" \
            "invalid LINT_JOBS=${bad_jobs} prints error to stderr"
    done

    local empty_dir="${TMP_DIR}/offline-empty"
    mkdir --parents "${empty_dir}"
    rc=0
    run_offline_tests "${empty_dir}" \
        >"${stdout_file}" 2>"${stderr_file}" || rc="${?}"
    assert_eq "1" "${rc}" "run_offline_tests fails when no suites exist"
    assert_eq "" "$(cat "${stdout_file}")" \
        "missing suites writes nothing to stdout"
    assert_contains "$(cat "${stderr_file}")" \
        "ERROR: No test scripts found in ${empty_dir}/" \
        "missing suites prints error to stderr"
}

test_check_script_source_guards() {
    local ok_dir="${TMP_DIR}/guards-ok"
    local bad_dir="${TMP_DIR}/guards-bad"
    local output=""
    local rc=0

    mkdir --parents "${ok_dir}" "${bad_dir}"

    cat > "${ok_dir}/guarded.sh" << 'EOF'
#!/usr/bin/env bash
main() { :; }
if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    main "${@}"
fi
EOF
    chmod +x "${ok_dir}/guarded.sh"

    cat > "${ok_dir}/lib-helper.sh" << 'EOF'
# shellcheck shell=bash
helper_fn() { :; }
EOF
    chmod -x "${ok_dir}/lib-helper.sh"

    output="$(check_script_source_guards "${ok_dir}" 2>&1)" || rc="${?}"
    assert_eq "0" "${rc}" \
        "check_script_source_guards passes guarded exec and non-exec lib"
    assert_eq "" "${output}" \
        "check_script_source_guards emits no output on success"

    cp "${ok_dir}/guarded.sh" "${bad_dir}/guarded.sh"
    cp "${ok_dir}/lib-helper.sh" "${bad_dir}/lib-helper.sh"
    cat > "${bad_dir}/unguarded.sh" << 'EOF'
#!/usr/bin/env bash
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
echo "${SCRIPT_DIR}"
EOF
    chmod +x "${bad_dir}/unguarded.sh"

    rc=0
    output="$(check_script_source_guards "${bad_dir}" 2>&1)" || rc="${?}"
    assert_eq "1" "${rc}" \
        "check_script_source_guards fails on unguarded executable script"
    assert_contains "${output}" \
        "ERROR: ${bad_dir}/unguarded.sh: executable script missing" \
        "check_script_source_guards reports offending script path"
    assert_contains "${output}" "BASH_SOURCE[0] source guard" \
        "check_script_source_guards reports missing BASH_SOURCE[0] guard"
    assert_not_contains "${output}" "lib-helper.sh" \
        "check_script_source_guards exempts non-executable library scripts"

    local bad_opts_dir="${TMP_DIR}/guards-bad-opts"
    local bad_var_dir="${TMP_DIR}/guards-bad-var"
    local bad_tmp_dir="${TMP_DIR}/guards-bad-tmp"
    mkdir --parents "${bad_opts_dir}" "${bad_var_dir}" "${bad_tmp_dir}"

    cat > "${bad_opts_dir}/mutates-opts.sh" << 'EOF'
#!/usr/bin/env bash
set -euo pipefail
main() { :; }
if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    main "${@}"
fi
EOF
    chmod +x "${bad_opts_dir}/mutates-opts.sh"

    rc=0
    output="$(check_script_source_guards "${bad_opts_dir}" 2>&1)" || rc="${?}"
    assert_eq "1" "${rc}" \
        "check_script_source_guards rejects top-level set -euo pipefail"
    assert_contains "${output}" \
        "ERROR: ${bad_opts_dir}/mutates-opts.sh: mutated shell flags" \
        "check_script_source_guards reports shell flag mutation"
    assert_contains "${output}" \
        "ERROR: ${bad_opts_dir}/mutates-opts.sh: mutated pipefail" \
        "check_script_source_guards reports pipefail mutation"

    cat > "${bad_var_dir}/clobbers-script-dir.sh" << 'EOF'
#!/usr/bin/env bash
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
main() { echo "${SCRIPT_DIR}"; }
if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    main "${@}"
fi
EOF
    chmod +x "${bad_var_dir}/clobbers-script-dir.sh"

    rc=0
    output="$(check_script_source_guards "${bad_var_dir}" 2>&1)" || rc="${?}"
    assert_eq "1" "${rc}" \
        "check_script_source_guards rejects unprefixed SCRIPT_DIR mutation"
    assert_contains "${output}" \
        "ERROR: ${bad_var_dir}/clobbers-script-dir.sh: mutated SCRIPT_DIR" \
        "check_script_source_guards reports SCRIPT_DIR clobber"

    cat > "${bad_tmp_dir}/leaks-tmp.sh" << 'EOF'
#!/usr/bin/env bash
mktemp "${TMPDIR}/leak.XXXXXX" >/dev/null
main() { :; }
if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    main "${@}"
fi
EOF
    chmod +x "${bad_tmp_dir}/leaks-tmp.sh"

    rc=0
    output="$(check_script_source_guards "${bad_tmp_dir}" 2>&1)" || rc="${?}"
    assert_eq "1" "${rc}" \
        "check_script_source_guards rejects top-level TMPDIR writes"
    assert_contains "${output}" \
        "ERROR: ${bad_tmp_dir}/leaks-tmp.sh: sourcing created files in TMPDIR" \
        "check_script_source_guards reports TMPDIR leak"

    rc=0
    output="$(
        check_script_source_guards "${REPO_ROOT}/.scripts" 2>&1
    )" || rc="${?}"
    assert_eq "0" "${rc}" \
        "check_script_source_guards passes on repository .scripts/"
}

test_check_functions_return_without_exiting() {
    local empty_dir="${TMP_DIR}/empty-repo"
    local bad_py_dir="${TMP_DIR}/bad-py-repo"
    local stdout_file="${TMP_DIR}/check-empty.out"
    local stderr_file="${TMP_DIR}/check-empty.err"
    local saved_pwd="${PWD}"
    local rc=0

    mkdir --parents "${empty_dir}" "${bad_py_dir}/.scripts"
    cd "${empty_dir}"

    rc=0
    check_shell_scripts >"${stdout_file}" 2>"${stderr_file}" || rc="${?}"
    assert_eq "1" "${rc}" \
        "check_shell_scripts returns 1 in empty directory"
    assert_contains "$(cat "${stderr_file}")" \
        "ERROR: No shell scripts found" \
        "check_shell_scripts reports missing shell scripts"

    rc=0
    check_python_scripts >"${stdout_file}" 2>"${stderr_file}" || rc="${?}"
    assert_eq "1" "${rc}" \
        "check_python_scripts returns 1 in empty directory"
    assert_contains "$(cat "${stderr_file}")" \
        "ERROR: No Python scripts found in .scripts/ or tests/" \
        "check_python_scripts reports missing Python scripts"

    rc=0
    check_ebuild_syntax >"${stdout_file}" 2>"${stderr_file}" || rc="${?}"
    assert_eq "1" "${rc}" \
        "check_ebuild_syntax returns 1 in empty directory"
    assert_contains "$(cat "${stderr_file}")" \
        "ERROR: No .ebuild files found" \
        "check_ebuild_syntax reports missing ebuild files"

    printf 'def broken(:\n' > "${bad_py_dir}/.scripts/bad.py"
    cd "${bad_py_dir}"

    rc=0
    check_python_scripts >"${stdout_file}" 2>"${stderr_file}" || rc="${?}"
    assert_eq "1" "${rc}" \
        "check_python_scripts returns 1 on syntax error without exiting"

    cd "${saved_pwd}"
}

test_check_workflow_yaml_unit_tests() {
    local py_bin
    py_bin="$(find_yaml_python)"
    PYTHONDONTWRITEBYTECODE=1 \
        "${py_bin}" -B -m unittest \
            "${TESTS_DIR}/test_check_workflow_yaml.py"
}

test_workflow_validator_valid_and_empty
test_workflow_validator_concurrency_rules
test_workflow_validator_timeout_and_apt_rules
test_check_workflow_yaml_unit_tests
test_manifest_validator
test_validator_cli_and_errors
test_find_yaml_python
test_check_profile_env_valid_and_ifs
test_check_profile_env_errors
test_lint_cli_flags
test_lint_missing_shellcheck
test_check_functions_return_without_exiting
test_check_script_source_guards
test_run_offline_tests_parallel_and_sorted
test_run_offline_tests_serial
test_run_offline_tests_failure_and_errors
echo "All lint tests passed."
