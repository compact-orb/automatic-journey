#!/usr/bin/env bash
# Offline unit tests for workflow YAML and Manifest validators.

set -euo pipefail

TESTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${TESTS_DIR}/.." && pwd)"
WORKFLOW_CHECK="${REPO_ROOT}/.scripts/check-workflow-yaml.py"
MANIFEST_CHECK="${REPO_ROOT}/.scripts/check-manifests.py"

# shellcheck source=tests/lib/assert.sh
source "${TESTS_DIR}/lib/assert.sh"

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
      - env:
          EBUILD_REVISION_BASE_REF: HEAD
        run: ./lint.sh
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
    local bad_cancel_out=""
    local bad_cancel_rc=0
    bad_cancel_out="$(
        "${py_bin}" "${WORKFLOW_CHECK}" "${root}" 2>&1
    )" || bad_cancel_rc="${?}"
    if (( bad_cancel_rc == 0 )); then
        fail "ci.yml with unconditional cancel-in-progress should fail"
    fi
    assert_contains "${bad_cancel_out}" "must cancel only pull_request runs" \
        "ci.yml bad cancel prints rule message"
    assert_contains "${bad_cancel_out}" "got True" \
        "ci.yml bad cancel prints actual value"
    assert_contains "${bad_cancel_out}" "github.event_name == 'pull_request'" \
        "ci.yml bad cancel prints expected CI_CANCEL expression"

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

test_manifest_validator_basic_and_errors() {
    local empty_root="${TMP_DIR}/mf-none"
    mkdir --parents "${empty_root}"
    assert_manifest_check_fails "${empty_root}" \
        "ERROR: No Manifest files found" \
        "root without Manifest files fails"

    local valid_root="${TMP_DIR}/mf-valid"
    mkdir --parents "${valid_root}/app-misc/demo" "${valid_root}/.git"
    cat > "${valid_root}/app-misc/demo/demo-1.0.ebuild" <<'EOF'
EAPI=8
SRC_URI="https://example.invalid/${P}.tar.gz"
EOF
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

test_manifest_validator_git_crates() {
    local sha_a="1111111111111111111111111111111111111111"
    local gh="https://github.com"
    local output

    local gc_ok="${TMP_DIR}/mf-git-crates-ok"
    mkdir --parents "${gc_ok}/app-misc/demo"
    cat > "${gc_ok}/app-misc/demo/demo-1.0.ebuild" << EOF
EAPI=8
SRC_URI="https://example.invalid/\${P}.tar.gz"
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
}

test_manifest_validator_cargo_crates() {
    local output
    local cc_ok="${TMP_DIR}/mf-cargo-crates-ok"
    mkdir --parents "${cc_ok}/app-misc/demo"
    cat > "${cc_ok}/app-misc/demo/demo-1.0.ebuild" <<'EOF'
EAPI=8
SRC_URI="https://example.invalid/${P}.tar.gz"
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

test_manifest_validator_src_uri_and_orphans() {
    local output
    local ok_root="${TMP_DIR}/mf-src-uri-orphans-ok"
    mkdir --parents "${ok_root}/net-misc/demo" "${ok_root}/acct-user/no-src"
    cat > "${ok_root}/acct-user/no-src/no-src-0.ebuild" <<'EOF'
EAPI=8
inherit acct-user
EOF
    cat > "${ok_root}/net-misc/demo/demo-1.2_p3-r1.ebuild" <<'EOF'
EAPI=8
if [[ ${PN} == demo ]]; then
	MY_PN="${PN}-upstream"
else
	MY_PN="${PN}"
fi
MY_P="${MY_PN}-${PV/_p/-}"
SRC_URI="
	https://example.invalid/${CATEGORY}/${MY_P}.tar.gz -> ${PF}.tar.gz
	amd64? ( https://example.invalid/${P}_amd64.deb )
	${CARGO_CRATE_URIS}
"
EOF
    cat > "${ok_root}/net-misc/demo/Manifest" <<'EOF'
DIST demo-1.2_p3-r1.tar.gz 100 BLAKE2B 0123abcd SHA512 4567ef89
DIST demo-1.2_p3_amd64.deb 200 BLAKE2B deadbeef SHA512 cafebabe
EOF
    output="$(python3 "${MANIFEST_CHECK}" "${ok_root}")"
    assert_contains "${output}" "Validated 1 Manifest files." \
        "Manifest matching SRC_URI vars, rename, and USE group passes"

    local miss_dist="${TMP_DIR}/mf-src-uri-missing-dist"
    mkdir --parents "${miss_dist}/net-misc/demo"
    cp "${ok_root}/net-misc/demo/demo-1.2_p3-r1.ebuild" \
        "${miss_dist}/net-misc/demo/demo-1.2_p3-r1.ebuild"
    printf 'DIST demo-1.2_p3-r1.tar.gz 100 BLAKE2B 0123abcd SHA512 4567ef89\n' \
        > "${miss_dist}/net-misc/demo/Manifest"
    assert_manifest_check_fails "${miss_dist}" \
        "missing DIST entry demo-1.2_p3_amd64.deb required by" \
        "missing SRC_URI DIST entry fails"

    local orphan_root="${TMP_DIR}/mf-src-uri-orphan"
    mkdir --parents "${orphan_root}/net-misc/demo"
    cp "${ok_root}/net-misc/demo/demo-1.2_p3-r1.ebuild" \
        "${orphan_root}/net-misc/demo/demo-1.2_p3-r1.ebuild"
    cat > "${orphan_root}/net-misc/demo/Manifest" <<'EOF'
DIST demo-1.2_p3-r1.tar.gz 100 BLAKE2B 0123abcd SHA512 4567ef89
DIST demo-1.2_p3_amd64.deb 200 BLAKE2B deadbeef SHA512 cafebabe
DIST stale-0.9.tar.gz 300 BLAKE2B 11223344 SHA512 55667788
EOF
    assert_manifest_check_fails "${orphan_root}" \
        "orphaned DIST entry stale-0.9.tar.gz" \
        "orphaned DIST entry fails"

    local no_mf="${TMP_DIR}/mf-src-uri-no-manifest"
    mkdir --parents "${no_mf}/net-misc/demo"
    cp "${ok_root}/net-misc/demo/demo-1.2_p3-r1.ebuild" \
        "${no_mf}/net-misc/demo/demo-1.2_p3-r1.ebuild"
    assert_manifest_check_fails "${no_mf}" \
        "missing Manifest file required by demo-1.2_p3-r1.ebuild" \
        "SRC_URI without Manifest fails"
}

test_manifest_validator_src_uri() {
    local output
    local su_ok="${TMP_DIR}/mf-src-uri-ok"
    mkdir --parents "${su_ok}/app-misc/demo"
    cat > "${su_ok}/app-misc/demo/demo-1.0_p1.ebuild" <<'EOF'
EAPI=8
MY_PN="upstream-demo"
MY_P="${MY_PN}-${PV/_p/-}"
SRC_URI="
	https://example.invalid/${MY_PN}/archive/v${PV/_p/-}.tar.gz -> ${P}.tar.gz
	amd64? ( https://example.invalid/${MY_P}_amd64.deb )
	arm64? (
		https://example.invalid/raw.bin
			-> ${PN}-arm64-${PV}.bin
	)
	${CARGO_CRATE_URIS}
"
EOF
    cat > "${su_ok}/app-misc/demo/Manifest" <<'EOF'
DIST demo-1.0_p1.tar.gz 100 BLAKE2B 0123abcd SHA512 4567ef89
DIST demo-arm64-1.0_p1.bin 300 BLAKE2B 11223344 SHA512 55667788
DIST upstream-demo-1.0-1_amd64.deb 200 BLAKE2B deadbeef SHA512 cafebabe
EOF
    output="$(python3 "${MANIFEST_CHECK}" "${su_ok}")"
    assert_contains "${output}" "Validated 1 Manifest files." \
        "Manifest covering SRC_URI renames, USE conditionals, and vars passes"

    local su_missing="${TMP_DIR}/mf-src-uri-missing"
    mkdir --parents "${su_missing}/app-misc/demo"
    cp "${su_ok}/app-misc/demo/demo-1.0_p1.ebuild" \
        "${su_missing}/app-misc/demo/demo-1.0_p1.ebuild"
    cat > "${su_missing}/app-misc/demo/Manifest" <<'EOF'
DIST demo-1.0_p1.tar.gz 100 BLAKE2B 0123abcd SHA512 4567ef89
DIST upstream-demo-1.0-1_amd64.deb 200 BLAKE2B deadbeef SHA512 cafebabe
EOF
    local expected_err="missing DIST entry demo-arm64-1.0_p1.bin"
    expected_err+=" required by demo-1.0_p1.ebuild SRC_URI"
    assert_manifest_check_fails "${su_missing}" \
        "${expected_err}" \
        "missing SRC_URI renamed distfile fails"
}

test_workflow_validator_valid_and_empty
test_workflow_validator_concurrency_rules
test_workflow_validator_timeout_and_apt_rules
test_manifest_validator_basic_and_errors
test_manifest_validator_src_uri
test_manifest_validator_git_crates
test_manifest_validator_cargo_crates
test_manifest_validator_src_uri_and_orphans
test_validator_cli_and_errors
echo "All lint validator tests passed."
