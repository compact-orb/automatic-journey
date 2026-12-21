# shellcheck shell=bash
# Shared assertion and checksum helpers for offline shell test suites.

fail() {
    printf 'FAIL: %s\n' "${1}" >&2
    exit 1
}

assert_eq() {
    local expected="${1}"
    local actual="${2}"
    local label="${3}"

    if [[ "${expected}" != "${actual}" ]]; then
        printf 'FAIL (%s): expected %q, got %q\n' \
            "${label}" "${expected}" "${actual}" >&2
        exit 1
    fi
}

assert_contains() {
    local haystack="${1}"
    local needle="${2}"
    local label="${3}"

    if ! grep --fixed-strings --quiet -- "${needle}" <<< "${haystack}"; then
        printf 'FAIL (%s): expected output to contain %q\n' \
            "${label}" "${needle}" >&2
        printf 'Output was:\n%s\n' "${haystack}" >&2
        exit 1
    fi
}

assert_not_contains() {
    local haystack="${1}"
    local needle="${2}"
    local label="${3}"

    if grep --fixed-strings --quiet -- "${needle}" <<< "${haystack}"; then
        printf 'FAIL (%s): unexpected %q in output\n' \
            "${label}" "${needle}" >&2
        printf 'Output was:\n%s\n' "${haystack}" >&2
        exit 1
    fi
}

expected_dist_line() {
    local file_path="${1}"
    local dist_name="${2}"
    local size
    local b2
    local sha512

    size="$(stat --format=%s "${file_path}")"
    b2="$(b2sum "${file_path}" | awk '{print $1}')"
    sha512="$(sha512sum "${file_path}" | awk '{print $1}')"
    printf 'DIST %s %s BLAKE2B %s SHA512 %s\n' \
        "${dist_name}" "${size}" "${b2}" "${sha512}"
}

find_yaml_python() {
    local -a candidates=()
    if (( $# > 0 )); then
        candidates=("$@")
    else
        candidates=(python3 /usr/bin/python3)
    fi

    local candidate
    for candidate in "${candidates[@]}"; do
        if command -v "${candidate}" >/dev/null 2>&1 &&
            "${candidate}" -c 'import yaml' 2>/dev/null; then
            printf '%s\n' "${candidate}"
            return 0
        fi
    done
    echo "ERROR: python3 with PyYAML (python3-yaml) is required" >&2
    return 1
}
