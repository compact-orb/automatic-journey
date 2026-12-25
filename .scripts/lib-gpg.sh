# shellcheck shell=bash
# Shared helpers for isolated GnuPG commit signature verification.

if [[ -n "${_LIB_GPG_LOADED:-}" ]]; then
    return 0
fi
_LIB_GPG_LOADED=1

gpg_cleanup_homedir() {
    local gpg_dir="${1:-}"

    if [[ -z "${gpg_dir}" ]]; then
        return 0
    fi

    # Stop gpg-agent and keyboxd so sockets/locks do not linger during rm.
    gpgconf --homedir "${gpg_dir}" --kill all 2>/dev/null || true
    rm --force --recursive -- "${gpg_dir}"
}

# Extract only primary ("pub") fingerprints and skip "sub" records so
# verification survives upstream subkey rotations.
gpg_extract_primary_fingerprints() {
    local gpg_dir="${1}"
    local key_file="${2}"

    gpg --batch --homedir "${gpg_dir}" --show-keys --with-colons \
        -- "${key_file}" |
        awk -F: '
            $1 == "pub" { want_fpr = 1; next }
            $1 == "sub" { want_fpr = 0; next }
            want_fpr && $1 == "fpr" { print $10; want_fpr = 0 }
        '
}

gpg_check_validsig_fingerprint() {
    local raw_status="${1}"
    local expected_fprs="${2}"

    if [[ -z "${expected_fprs}" ]]; then
        return 1
    fi

    awk -v expected="${expected_fprs}" '
        BEGIN {
            n = split(expected, arr, "\n")
            for (i = 1; i <= n; i++) {
                if (arr[i] != "") {
                    allowed[arr[i]] = 1
                }
            }
            matched = 0
        }
        # VALIDSIG field $12 is the primary key fingerprint (present for
        # subkey signatures); fall back to $3 (signing key) when $12 is empty.
        $1 == "[GNUPG:]" && $2 == "VALIDSIG" {
            fpr = ($12 != "" ? $12 : $3)
            if (fpr in allowed) {
                matched = 1
                exit 0
            }
        }
        END {
            exit (matched ? 0 : 1)
        }
    ' <<< "${raw_status}"
}

gpg_verify_pinned_commit() {
    local repo_dir="${1:-}"
    local commit="${2:-HEAD}"
    local key_file="${3:-}"
    local _gpg_track_name="${4:-}"

    if [[ -z "${repo_dir}" || -z "${key_file}" ]]; then
        printf 'Error: gpg_verify_pinned_commit requires ' >&2
        printf '<repo_dir> <commit> <key_file>.\n' >&2
        return 1
    fi

    if [[ ! -f "${key_file}" ]]; then
        printf 'Error: pinned PGP key file not found: %s\n' \
            "${key_file}" >&2
        return 1
    fi

    local gpg_dir=""
    gpg_dir="$(mktemp --directory)" || return 1
    chmod 0700 "${gpg_dir}"

    if [[ -n "${_gpg_track_name}" ]]; then
        printf -v "${_gpg_track_name}" '%s' "${gpg_dir}"
    fi

    if ! gpg --batch --homedir "${gpg_dir}" --import --quiet \
        -- "${key_file}"; then
        gpg_cleanup_homedir "${gpg_dir}"
        if [[ -n "${_gpg_track_name}" ]]; then
            printf -v "${_gpg_track_name}" '%s' ""
        fi
        printf 'Error: failed to import PGP key file %s.\n' \
            "${key_file}" >&2
        return 1
    fi

    local expected_fprs=""
    expected_fprs="$(
        gpg_extract_primary_fingerprints "${gpg_dir}" "${key_file}"
    )" || true
    if [[ -z "${expected_fprs}" ]]; then
        gpg_cleanup_homedir "${gpg_dir}"
        if [[ -n "${_gpg_track_name}" ]]; then
            printf -v "${_gpg_track_name}" '%s' ""
        fi
        printf 'Error: no primary PGP fingerprints found in %s.\n' \
            "${key_file}" >&2
        return 1
    fi

    local raw_status=""
    local git_rc=0
    raw_status="$(
        GNUPGHOME="${gpg_dir}" \
            git -C "${repo_dir}" verify-commit --raw "${commit}" 2>&1
    )" || git_rc="${?}"

    gpg_cleanup_homedir "${gpg_dir}"
    if [[ -n "${_gpg_track_name}" ]]; then
        printf -v "${_gpg_track_name}" '%s' ""
    fi

    if (( git_rc != 0 )); then
        printf 'Error: git commit verification failed for %s (%s).\n' \
            "${repo_dir}" "${commit}" >&2
        if [[ -n "${raw_status}" ]]; then
            printf '%s\n' "${raw_status}" >&2
        fi
        return 1
    fi

    if ! gpg_check_validsig_fingerprint "${raw_status}" "${expected_fprs}"; then
        printf 'Error: commit %s in %s signing fingerprint is not in %s.\n' \
            "${commit}" "${repo_dir}" "${key_file}" >&2
        printf 'Verify the upstream signing key or update %s.\n' \
            "${key_file}" >&2
        if [[ -n "${raw_status}" ]]; then
            printf '%s\n' "${raw_status}" >&2
        fi
        return 1
    fi
}
