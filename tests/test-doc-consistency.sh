#!/usr/bin/env bash
# Offline consistency checks and fixture tests for README.md.

set -euo pipefail

TESTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${TESTS_DIR}/.." && pwd)"

# shellcheck source=tests/lib/assert.sh
source "${TESTS_DIR}/lib/assert.sh"

check_readme_test_parity() {
    local readme_file="${1}"
    local tests_dir="${2}"

    if [[ ! -f "${readme_file}" ]]; then
        printf 'ERROR: README file not found: %s\n' "${readme_file}" >&2
        return 1
    fi
    if [[ ! -d "${tests_dir}" ]]; then
        printf 'ERROR: Tests directory not found: %s\n' "${tests_dir}" >&2
        return 1
    fi

    local had_nullglob=0
    shopt -q nullglob && had_nullglob=1
    shopt -s nullglob
    local -a discovered=(
        "${tests_dir}"/test-*.sh
        "${tests_dir}"/test_*.py
    )
    (( had_nullglob )) || shopt -u nullglob

    local -a disk_tests=()
    if (( ${#discovered[@]} > 0 )); then
        local path
        local -a rel_paths=()
        for path in "${discovered[@]}"; do
            rel_paths+=("tests/$(basename "${path}")")
        done
        mapfile -t disk_tests < <(
            printf '%s\n' "${rel_paths[@]}" | LC_ALL=C sort
        )
    fi

    local raw_readme=""
    local awk_rc=0
    raw_readme="$(
        awk '
            BEGIN {
                bullet = "^[[:space:]]*-[[:space:]]+`?"
                path = "tests/test-[A-Za-z0-9._-]+\\.sh"
                py_path = "tests/test_[A-Za-z0-9._-]+\\.py"
                end_bound = "(`|:|[[:space:]]|$)"
            }
            /^## Validation and Testing[[:space:]]*$/ {
                found = 1
                in_section = 1
                next
            }
            in_section && /^## / {
                in_section = 0
            }
            in_section && $0 ~ (bullet path end_bound) {
                if (match($0, path)) {
                    print substr($0, RSTART, RLENGTH)
                }
            }
            in_section {
                rest = $0
                prev = ""
                while (match(rest, py_path)) {
                    cand = substr(rest, RSTART, RLENGTH)
                    before = (RSTART > 1) ? substr(rest, RSTART - 1, 1) : prev
                    after = substr(rest, RSTART + RLENGTH)
                    if (before !~ /[A-Za-z0-9._\/-]/ &&
                        after !~ /^([A-Za-z0-9_\/-]|\.[A-Za-z0-9._\/-])/) {
                        print cand
                    }
                    prev = substr(cand, length(cand), 1)
                    rest = after
                }
            }
            END {
                if (!found) {
                    exit 2
                }
            }
        ' "${readme_file}"
    )" || awk_rc="${?}"

    if (( awk_rc == 2 )); then
        printf 'ERROR: %s is missing "## Validation and Testing" section\n' \
            "${readme_file}" >&2
        return 1
    elif (( awk_rc != 0 )); then
        printf 'ERROR: Failed to parse %s\n' "${readme_file}" >&2
        return 1
    fi

    local -a readme_tests=()
    if [[ -n "${raw_readme}" ]]; then
        mapfile -t readme_tests < <(
            printf '%s\n' "${raw_readme}" | LC_ALL=C sort --unique
        )
    fi

    local -A disk_set=()
    local -A readme_set=()
    local item
    for item in "${disk_tests[@]}"; do
        disk_set["${item}"]=1
    done
    for item in "${readme_tests[@]}"; do
        readme_set["${item}"]=1
    done

    local -a missing_from_readme=()
    for item in "${disk_tests[@]}"; do
        if [[ -z "${readme_set[${item}]+x}" ]]; then
            missing_from_readme+=("${item}")
        fi
    done

    local -a stale_in_readme=()
    for item in "${readme_tests[@]}"; do
        if [[ -z "${disk_set[${item}]+x}" ]]; then
            stale_in_readme+=("${item}")
        fi
    done

    local failed=0
    if (( ${#missing_from_readme[@]} > 0 )); then
        printf 'ERROR: Test scripts on disk missing from %s:\n' \
            "${readme_file}" >&2
        for item in "${missing_from_readme[@]}"; do
            printf '  - %s\n' "${item}" >&2
        done
        failed=1
    fi
    if (( ${#stale_in_readme[@]} > 0 )); then
        printf 'ERROR: Stale test scripts in %s not found on disk:\n' \
            "${readme_file}" >&2
        for item in "${stale_in_readme[@]}"; do
            printf '  - %s\n' "${item}" >&2
        done
        failed=1
    fi

    return "${failed}"
}

check_readme_no_pinned_package_versions() {
    local readme_file="${1}"

    if [[ ! -f "${readme_file}" ]]; then
        printf 'ERROR: README file not found: %s\n' "${readme_file}" >&2
        return 1
    fi

    local raw_matches=""
    local awk_rc=0
    raw_matches="$(
        awk '
            BEGIN {
                semver = "(^|[^0-9A-Za-z._-])v?[0-9]+\\.[0-9]+\\.[0-9]+" \
                    "([_-][0-9A-Za-z.-]+)?($|[^0-9A-Za-z._-])"
            }
            /^## Packages[[:space:]]*$/ {
                found = 1
                in_section = 1
                next
            }
            in_section && /^## / {
                in_section = 0
            }
            in_section && $0 ~ semver {
                printf "%d:%s\n", NR, $0
            }
            END {
                if (!found) {
                    exit 2
                }
            }
        ' "${readme_file}"
    )" || awk_rc="${?}"

    if (( awk_rc == 2 )); then
        printf 'ERROR: %s is missing "## Packages" section\n' \
            "${readme_file}" >&2
        return 1
    elif (( awk_rc != 0 )); then
        printf 'ERROR: Failed to parse %s\n' "${readme_file}" >&2
        return 1
    fi

    if [[ -n "${raw_matches}" ]]; then
        printf 'ERROR: Pinned package version(s) in %s "## Packages":\n' \
            "${readme_file}" >&2
        local line
        while IFS= read -r line; do
            printf '  %s\n' "${line}" >&2
        done <<< "${raw_matches}"
        return 1
    fi

    return 0
}

test_repo_readme_test_parity() {
    local output=""
    local rc=0
    output="$(
        check_readme_test_parity \
            "${REPO_ROOT}/README.md" "${REPO_ROOT}/tests" 2>&1
    )" || rc="${?}"
    assert_eq "0" "${rc}" \
        "repository README.md matches tests/test-*.sh and tests/test_*.py"
    assert_eq "" "${output}" "repository parity check produces no errors"
}

test_parity_pass_fixture() {
    local root="${TMP_DIR}/pass"
    mkdir --parents "${root}/tests"
    : > "${root}/tests/test-alpha.sh"
    : > "${root}/tests/test-beta.sh"
    : > "${root}/tests/helper.sh"

    cat > "${root}/README.md" <<'EOF'
# Demo

## Overview

- `tests/test-outside.sh`: Mentioned outside Validation and Testing.

## Validation and Testing

- Offline unit test suites (`tests/test-*.sh`):
  - `tests/test-alpha.sh`: Alpha tests.
  - `tests/test-beta.sh`: Beta tests.

## License

Public domain.
EOF

    local output=""
    local rc=0
    output="$(
        check_readme_test_parity "${root}/README.md" "${root}/tests" 2>&1
    )" || rc="${?}"
    assert_eq "0" "${rc}" "matching fixture passes parity check"
    assert_eq "" "${output}" "matching fixture produces no error output"
}

test_parity_missing_from_readme_fixture() {
    local root="${TMP_DIR}/missing"
    mkdir --parents "${root}/tests"
    : > "${root}/tests/test-alpha.sh"
    : > "${root}/tests/test-undocumented.sh"

    cat > "${root}/README.md" <<'EOF'
# Demo

## Validation and Testing

- Offline unit test suites (`tests/test-*.sh`):
  - `tests/test-alpha.sh`: Alpha tests.
EOF

    local output=""
    local rc=0
    output="$(
        check_readme_test_parity "${root}/README.md" "${root}/tests" 2>&1
    )" || rc="${?}"
    if (( rc == 0 )); then
        fail "omitted test script should fail parity check"
    fi
    assert_contains "${output}" "Test scripts on disk missing from" \
        "missing test prints actionable header"
    assert_contains "${output}" "tests/test-undocumented.sh" \
        "missing test prints undocumented path"
}

test_parity_stale_in_readme_fixture() {
    local root="${TMP_DIR}/stale"
    mkdir --parents "${root}/tests"
    : > "${root}/tests/test-alpha.sh"

    cat > "${root}/README.md" <<'EOF'
# Demo

## Validation and Testing

- Offline unit test suites (`tests/test-*.sh`):
  - `tests/test-alpha.sh`: Alpha tests.
  - `tests/test-deleted.sh`: Removed suite.
EOF

    local output=""
    local rc=0
    output="$(
        check_readme_test_parity "${root}/README.md" "${root}/tests" 2>&1
    )" || rc="${?}"
    if (( rc == 0 )); then
        fail "stale README entry should fail parity check"
    fi
    assert_contains "${output}" "Stale test scripts in" \
        "stale test prints actionable header"
    assert_contains "${output}" "tests/test-deleted.sh" \
        "stale test prints deleted path"
}

test_parity_both_directions_fixture() {
    local root="${TMP_DIR}/both"
    mkdir --parents "${root}/tests"
    : > "${root}/tests/test-alpha.sh"
    : > "${root}/tests/test-new.sh"

    cat > "${root}/README.md" <<'EOF'
# Demo

## Validation and Testing

- Offline unit test suites (`tests/test-*.sh`):
  - `tests/test-alpha.sh`: Alpha tests.
  - `tests/test-old.sh`: Removed suite.
EOF

    local output=""
    local rc=0
    output="$(
        check_readme_test_parity "${root}/README.md" "${root}/tests" 2>&1
    )" || rc="${?}"
    if (( rc == 0 )); then
        fail "bidirectional drift should fail parity check"
    fi
    assert_contains "${output}" "tests/test-new.sh" \
        "bidirectional drift reports missing test"
    assert_contains "${output}" "tests/test-old.sh" \
        "bidirectional drift reports stale test"
}

test_parity_python_pass_fixture() {
    local root="${TMP_DIR}/py-pass"
    mkdir --parents "${root}/tests"
    : > "${root}/tests/test-alpha.sh"
    : > "${root}/tests/test_inline.py"
    : > "${root}/tests/test_bullet.py"
    : > "${root}/tests/test_multi_a.py"
    : > "${root}/tests/test_multi_b.py"
    : > "${root}/tests/helper.py"

    cat > "${root}/README.md" <<'EOF'
# Demo

## Overview

- `tests/test_outside.py`: Mentioned outside Validation and Testing.

## Validation and Testing

- Python syntax across `tests/*.py` and `tests/test_*.py`.
- Ignore partial paths: `foo/tests/test_prefix.py`, `tests/test_suffix.pyc`,
  `tests/test_suffix.py.bak`, and `tests/test_a.pytests/test_b.py`.
- Ignore non-test helpers: `tests/helper.py` and `.scripts/helper.py`.
- Offline unit test suites (`tests/test-*.sh`):
  - `tests/test-alpha.sh`: Alpha tests and `tests/test_inline.py` (duplicate
    mention of `tests/test_inline.py`).
  - `tests/test_bullet.py`: Standalone Python test bullet.
  - Covers `tests/test_multi_a.py` and tests/test_multi_b.py.

## License

Mentions `tests/test_after.py` outside Validation and Testing.
EOF

    local output=""
    local rc=0
    output="$(
        check_readme_test_parity "${root}/README.md" "${root}/tests" 2>&1
    )" || rc="${?}"
    assert_eq "0" "${rc}" "matching Python parity fixture passes"
    assert_eq "" "${output}" "matching Python parity fixture has no errors"
}

test_parity_python_only_pass_fixture() {
    local root="${TMP_DIR}/py-only"
    mkdir --parents "${root}/tests"
    : > "${root}/tests/test_only.py"

    cat > "${root}/README.md" <<'EOF'
# Demo

## Validation and Testing

- `tests/test_only.py`: Only Python test module on disk.
EOF

    local output=""
    local rc=0
    output="$(
        check_readme_test_parity "${root}/README.md" "${root}/tests" 2>&1
    )" || rc="${?}"
    assert_eq "0" "${rc}" "Python-only parity fixture passes under nullglob"
    assert_eq "" "${output}" "Python-only parity fixture has no errors"
}

test_parity_python_missing_fixture() {
    local root="${TMP_DIR}/py-missing"
    mkdir --parents "${root}/tests"
    : > "${root}/tests/test-alpha.sh"
    : > "${root}/tests/test_documented.py"
    : > "${root}/tests/test_undocumented.py"

    cat > "${root}/README.md" <<'EOF'
# Demo

## Validation and Testing

- Offline unit test suites (`tests/test-*.sh`):
  - `tests/test-alpha.sh`: Alpha tests and `tests/test_documented.py`.
EOF

    local output=""
    local rc=0
    output="$(
        check_readme_test_parity "${root}/README.md" "${root}/tests" 2>&1
    )" || rc="${?}"
    if (( rc == 0 )); then
        fail "undocumented Python test module should fail parity check"
    fi
    assert_contains "${output}" "Test scripts on disk missing from" \
        "missing Python test prints actionable header"
    assert_contains "${output}" "tests/test_undocumented.py" \
        "missing Python test prints undocumented path"
}

test_parity_python_stale_fixture() {
    local root="${TMP_DIR}/py-stale"
    mkdir --parents "${root}/tests"
    : > "${root}/tests/test-alpha.sh"

    cat > "${root}/README.md" <<'EOF'
# Demo

## Validation and Testing

- Offline unit test suites (`tests/test-*.sh`):
  - `tests/test-alpha.sh`: Alpha tests and `tests/test_deleted.py`.
EOF

    local output=""
    local rc=0
    output="$(
        check_readme_test_parity "${root}/README.md" "${root}/tests" 2>&1
    )" || rc="${?}"
    if (( rc == 0 )); then
        fail "stale Python test entry should fail parity check"
    fi
    assert_contains "${output}" "Stale test scripts in" \
        "stale Python test prints actionable header"
    assert_contains "${output}" "tests/test_deleted.py" \
        "stale Python test prints deleted path"
}

test_repo_readme_no_pinned_package_versions() {
    local output=""
    local rc=0
    output="$(
        check_readme_no_pinned_package_versions \
            "${REPO_ROOT}/README.md" 2>&1
    )" || rc="${?}"
    assert_eq "0" "${rc}" "repository README.md pins no package versions"
    assert_eq "" "${output}" "repository package version check has no errors"
}

test_package_versions_pass_fixture() {
    local root="${TMP_DIR}/pkg-pass"
    mkdir --parents "${root}"

    cat > "${root}/README.md" <<'EOF'
# Demo

## Overview

Mentions version 1.2.3 outside Packages.

## Packages

- **`net-mail`**:
  - `net-mail/mail-mcp`: IMAP/SMTP/EWS/Graph API MCP server in Rust (with
    `mail-mcp.service` loading `/etc/mail-mcp/config.toml`).
- **`net-proxy`**:
  - `net-proxy/mcp-auth-proxy`: OAuth/auth reverse proxy for MCP servers
    (pre-vendored Go module deps release tarball).
- **`games-util`**:
  - `games-util/nightcap`: Android x86-64 Roblox compatibility runtime.

## Validation and Testing

Mentions v2.3.4 outside Packages.
EOF

    local output=""
    local rc=0
    output="$(
        check_readme_no_pinned_package_versions "${root}/README.md" 2>&1
    )" || rc="${?}"
    assert_eq "0" "${rc}" "version-free Packages fixture passes"
    assert_eq "" "${output}" "version-free Packages fixture has no errors"
}

test_package_versions_pinned_fixture() {
    local root="${TMP_DIR}/pkg-pinned"
    mkdir --parents "${root}"

    cat > "${root}/README.md" <<'EOF'
# Demo

## Packages

- **`net-mail`**:
  - `net-mail/mail-mcp`: MCP server in Rust (`0.7.5`, with systemd unit).
- **`net-proxy`**:
  - `net-proxy/mcp-auth-proxy`: OAuth reverse proxy
    (`2.11.5`, pre-vendored Go module deps release tarball).
EOF

    local output=""
    local rc=0
    output="$(
        check_readme_no_pinned_package_versions "${root}/README.md" 2>&1
    )" || rc="${?}"
    if (( rc == 0 )); then
        fail "pinned package versions should fail check"
    fi
    assert_contains "${output}" "Pinned package version(s)" \
        "pinned check prints actionable header"
    assert_contains "${output}" "0.7.5" \
        "pinned check reports version on bullet line"
    assert_contains "${output}" "2.11.5" \
        "pinned check reports version on continuation line"
}

test_package_versions_missing_section_fixture() {
    local root="${TMP_DIR}/pkg-missing"
    mkdir --parents "${root}"

    cat > "${root}/README.md" <<'EOF'
# Demo

## Overview

No Packages section here.
EOF

    local output=""
    local rc=0
    output="$(
        check_readme_no_pinned_package_versions "${root}/README.md" 2>&1
    )" || rc="${?}"
    if (( rc == 0 )); then
        fail "missing Packages section should fail check"
    fi
    assert_contains "${output}" 'missing "## Packages" section' \
        "missing Packages section prints actionable error"
}

if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    TMP_DIR="$(mktemp --directory)"
    trap 'rm --force --recursive "${TMP_DIR}"' EXIT

    test_repo_readme_test_parity
    test_parity_pass_fixture
    test_parity_missing_from_readme_fixture
    test_parity_stale_in_readme_fixture
    test_parity_both_directions_fixture
    test_parity_python_pass_fixture
    test_parity_python_only_pass_fixture
    test_parity_python_missing_fixture
    test_parity_python_stale_fixture
    test_repo_readme_no_pinned_package_versions
    test_package_versions_pass_fixture
    test_package_versions_pinned_fixture
    test_package_versions_missing_section_fixture
    echo "All doc consistency tests passed."
fi
