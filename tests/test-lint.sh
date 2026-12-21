#!/usr/bin/env bash
# Offline unit tests for lint validators and find_yaml_python.

set -euo pipefail

TESTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${TESTS_DIR}/.." && pwd)"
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
      - run: |
          DEBIAN_FRONTEND=noninteractive apt-get \
            --option=Acquire::Retries=5 \
            --option=Acquire::http::Timeout=30 \
            --option=Acquire::https::Timeout=30 \
            --option=DPkg::Lock::Timeout=60 \
            install --yes shellcheck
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
          DEBIAN_FRONTEND=noninteractive apt-get \
            --option=Acquire::Retries=5 \
            --option=Acquire::http::Timeout=30 \
            --option=Acquire::https::Timeout=30 \
            install --yes shellcheck
EOF
    assert_workflow_check_fails "${py_bin}" "${root}" \
        "missing DPkg::Lock::Timeout=60" \
        "apt-get step missing lock timeout fails"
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

test_workflow_validator_valid_and_empty
test_workflow_validator_concurrency_rules
test_workflow_validator_timeout_and_apt_rules
test_manifest_validator
test_find_yaml_python
test_check_profile_env_valid_and_ifs
test_check_profile_env_errors
echo "All lint tests passed."
