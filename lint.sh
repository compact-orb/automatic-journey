#!/usr/bin/env bash
# Run offline lint, syntax, Manifest, and test suites for automatic-journey.

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# shellcheck source=tests/lib/assert.sh
source "${REPO_ROOT}/tests/lib/assert.sh"

check_line_length() {
    awk '
        length($0) > 80 {
            printf "ERROR: %s:%d exceeds 80 columns (%d)\n",
                FILENAME, FNR, length($0) > "/dev/stderr"
            failed = 1
        }
        END { exit failed }
    ' "$@"
}

_verify_source_probe_invariants() {
    local before_flags="${1}"
    local before_pf="${2}"
    local before_ng="${3}"
    local before_trap="${4}"
    local before_pwd="${5}"
    local ok_marker="${6}"
    local bad=0
    local after_flags="$-"
    local after_pf=""
    local after_ng=""
    local after_trap=""

    after_pf="$(shopt -qo pipefail && echo on || echo off)"
    after_ng="$(shopt -q nullglob && echo on || echo off)"
    after_trap="$(trap -p EXIT)"

    if [[ "${after_flags}" != "${before_flags}" ]]; then
        printf 'mutated shell flags ($-: %s -> %s)\n' \
            "${before_flags}" "${after_flags}" >&2
        bad=1
    fi
    if [[ "${after_pf}" != "${before_pf}" ]]; then
        printf 'mutated pipefail (%s -> %s)\n' \
            "${before_pf}" "${after_pf}" >&2
        bad=1
    fi
    if [[ "${after_ng}" != "${before_ng}" ]]; then
        printf 'mutated nullglob (%s -> %s)\n' \
            "${before_ng}" "${after_ng}" >&2
        bad=1
    fi
    if [[ "${after_trap}" != "${before_trap}" ]]; then
        printf 'mutated EXIT trap (%s -> %s)\n' \
            "${before_trap:-none}" "${after_trap:-none}" >&2
        bad=1
    fi
    if [[ "${SCRIPT_DIR+x}" != "x" ||
        "${SCRIPT_DIR}" != "/sentinel/script-dir" ]]; then
        printf 'mutated SCRIPT_DIR (%s)\n' \
            "${SCRIPT_DIR:-<unset>}" >&2
        bad=1
    fi
    if [[ "${REPO_ROOT+x}" != "x" ||
        "${REPO_ROOT}" != "/sentinel/repo-root" ]]; then
        printf 'mutated REPO_ROOT (%s)\n' \
            "${REPO_ROOT:-<unset>}" >&2
        bad=1
    fi
    if [[ "${PWD}" != "${before_pwd}" ]]; then
        printf 'mutated PWD (%s -> %s)\n' \
            "${before_pwd}" "${PWD}" >&2
        bad=1
    fi
    if (( bad == 0 )); then
        : > "${ok_marker}"
    fi
    return "${bad}"
}

_report_source_probe_result() {
    local script="${1}"
    local rc="${2}"
    local err_file="${3}"
    local ok_marker="${4}"
    local sub_tmp="${5}"
    local failed=0
    local line=""
    local tmp_leaks=""

    if (( rc != 0 )); then
        if [[ -s "${err_file}" ]]; then
            while IFS= read -r line; do
                [[ -n "${line}" ]] || continue
                printf 'ERROR: %s: %s\n' "${script}" "${line}" >&2
            done < "${err_file}"
        else
            printf 'ERROR: %s: sourcing exited with status %d\n' \
                "${script}" "${rc}" >&2
        fi
        failed=1
    elif [[ ! -f "${ok_marker}" ]]; then
        printf 'ERROR: %s: sourcing terminated caller shell early\n' \
            "${script}" >&2
        failed=1
    fi

    tmp_leaks="$(find "${sub_tmp}" -mindepth 1 -print -quit)"
    if [[ -n "${tmp_leaks}" ]]; then
        printf 'ERROR: %s: sourcing created files in TMPDIR (%s)\n' \
            "${script}" "${tmp_leaks}" >&2
        failed=1
    fi

    return "${failed}"
}

_probe_script_source_safety() {
    local script="${1}"
    local script_abs=""
    local probe_fn=""
    script_abs="$(cd "$(dirname "${script}")" && pwd)/$(basename "${script}")"
    probe_fn="$(declare -f _verify_source_probe_invariants)"

    (
        probe_tmp="$(mktemp --directory)"
        trap 'rm --force --recursive -- "${probe_tmp}"' EXIT
        sub_tmp="${probe_tmp}/tmp"
        caller_dir="${probe_tmp}/cwd"
        ok_marker="${probe_tmp}/ok"
        err_file="${probe_tmp}/stderr"
        mkdir --parents "${sub_tmp}" "${caller_dir}"

        rc=0
        TMPDIR="${sub_tmp}" bash --noprofile --norc -c \
            "${probe_fn}"$'\n''
            cd "${2}" || exit 1
            before_flags="$-"
            before_pf="$(shopt -qo pipefail && echo on || echo off)"
            before_ng="$(shopt -q nullglob && echo on || echo off)"
            before_trap="$(trap -p EXIT)"
            SCRIPT_DIR="/sentinel/script-dir"
            REPO_ROOT="/sentinel/repo-root"
            before_pwd="${PWD}"

            src_rc=0
            source "${1}" || src_rc="${?}"
            if (( src_rc != 0 )); then
                printf "sourcing exited with status %d\n" "${src_rc}" >&2
                exit 1
            fi

            _verify_source_probe_invariants \
                "${before_flags}" "${before_pf}" "${before_ng}" \
                "${before_trap}" "${before_pwd}" "${3}"
        ' _ "${script_abs}" "${caller_dir}" "${ok_marker}" \
            >/dev/null 2>"${err_file}" || rc="${?}"

        _report_source_probe_result \
            "${script}" "${rc}" "${err_file}" "${ok_marker}" "${sub_tmp}"
    )
}

# shellcheck disable=SC2120
check_script_source_guards() {
    local scripts_dir="${1:-.scripts}"
    local had_nullglob=0
    shopt -q nullglob && had_nullglob=1
    shopt -s nullglob
    local -a scripts=("${scripts_dir}"/*.sh)
    (( had_nullglob )) || shopt -u nullglob

    local failed=0
    local script
    local guard_re='^[[:space:]]*if[[:space:]]+\[\[.*BASH_SOURCE\[0\]'
    guard_re+='.*==.*(\$\{0\}|\$0).*\]\]'
    for script in "${scripts[@]}"; do
        if [[ ! -x "${script}" ]]; then
            continue
        fi
        if ! grep --quiet --extended-regexp "${guard_re}" "${script}"; then
            printf 'ERROR: %s: executable script missing BASH_SOURCE[0] ' \
                "${script}" >&2
            printf 'source guard\n' >&2
            failed=1
            continue
        fi
        if ! _probe_script_source_safety "${script}"; then
            failed=1
        fi
    done

    if (( failed != 0 )); then
        return 1
    fi
}

_run_shellcheck_parallel() {
    local -a scripts=("$@")
    local total="${#scripts[@]}"
    if (( total == 0 )); then
        return 0
    fi

    local jobs=""
    jobs="$(_resolve_lint_jobs)" || return 1

    if (( jobs == 1 || total == 1 )); then
        shellcheck --external-sources --severity=warning "${scripts[@]}"
        return "${?}"
    fi

    if (( jobs > total )); then
        jobs="${total}"
    fi

    local -a schedule_indices=()
    local idx
    local size
    while IFS=' ' read -r _ idx; do
        schedule_indices+=("${idx}")
    done < <(
        for idx in "${!scripts[@]}"; do
            size="$(stat --format=%s "${scripts[${idx}]}")"
            printf '%s %d\n' "${size}" "${idx}"
        done | LC_ALL=C sort --key=1,1nr --key=2,2n
    )

    (
        log_dir="$(mktemp --directory)"
        trap 'rm --force --recursive "${log_dir}"' EXIT
        active=0
        for idx in "${schedule_indices[@]}"; do
            (
                rc=0
                shellcheck --external-sources --severity=warning \
                    "${scripts[${idx}]}" \
                    >"${log_dir}/${idx}.out" \
                    2>"${log_dir}/${idx}.err" || rc="${?}"
                printf '%d\n' "${rc}" >"${log_dir}/${idx}.rc"
            ) &
            active=$(( active + 1 ))
            if (( active >= jobs )); then
                wait -n || true
                active=$(( active - 1 ))
            fi
        done
        wait || true

        failed=0
        for (( idx = 0; idx < total; idx++ )); do
            if [[ -s "${log_dir}/${idx}.out" ]]; then
                cat "${log_dir}/${idx}.out"
            fi
            if [[ -s "${log_dir}/${idx}.err" ]]; then
                cat "${log_dir}/${idx}.err" >&2
            fi
            script_rc=1
            if [[ -f "${log_dir}/${idx}.rc" ]]; then
                script_rc="$(cat "${log_dir}/${idx}.rc")"
            fi
            if (( script_rc != 0 )); then
                failed=1
            fi
        done
        exit "${failed}"
    )
}

check_shell_scripts() {
    local had_nullglob=0
    shopt -q nullglob && had_nullglob=1
    shopt -s nullglob
    local -a candidates=(
        lint.sh
        .scripts/*.sh
        profiles/features/optimize/env/*.conf
        profiles/features/optimize/lib-package-env.sh
        profiles/features/optimize/profile.bashrc
        tests/*.sh
        tests/lib/*.sh
    )
    (( had_nullglob )) || shopt -u nullglob
    local -a scripts=()
    local script
    for script in "${candidates[@]}"; do
        if [[ -f "${script}" ]]; then
            scripts+=("${script}")
        fi
    done
    if (( ${#scripts[@]} == 0 )); then
        echo "ERROR: No shell scripts found" >&2
        return 1
    fi

    for script in "${scripts[@]}"; do
        bash -n "${script}" || return 1
    done
    if ! command -v shellcheck >/dev/null 2>&1; then
        echo "ERROR: shellcheck is required" >&2
        return 1
    fi
    _run_shellcheck_parallel "${scripts[@]}" || return 1
    check_line_length "${scripts[@]}" || return 1
    check_script_source_guards || return 1
    echo "Checked ${#scripts[@]} shell scripts."
}

check_python_scripts() {
    local had_nullglob=0
    shopt -q nullglob && had_nullglob=1
    shopt -s nullglob
    local -a py_scripts=(
        .scripts/*.py
        tests/*.py
        www-client/google-chrome/files/*.py
    )
    (( had_nullglob )) || shopt -u nullglob
    if (( ${#py_scripts[@]} == 0 )); then
        echo "ERROR: No Python scripts found in .scripts/, tests/," \
            "or www-client/google-chrome/files/" >&2
        return 1
    fi

    (
        pycache_dir="$(mktemp --directory)"
        trap 'rm --force --recursive "${pycache_dir}"' EXIT
        PYTHONPYCACHEPREFIX="${pycache_dir}" \
            python3 -m py_compile "${py_scripts[@]}"
    ) || return 1
    check_line_length "${py_scripts[@]}" || return 1
    if ! command -v flake8 >/dev/null 2>&1; then
        echo "ERROR: flake8 is required" >&2
        return 1
    fi
    if ! command -v mypy >/dev/null 2>&1; then
        echo "ERROR: mypy is required" >&2
        return 1
    fi
    PYTHONDONTWRITEBYTECODE=1 \
        flake8 --max-line-length=80 "${py_scripts[@]}" || return 1
    PYTHONDONTWRITEBYTECODE=1 \
        mypy \
            --strict \
            --ignore-missing-imports \
            --explicit-package-bases \
            --disable-error-code=import-untyped \
            --cache-dir=/dev/null \
            "${py_scripts[@]}" || return 1
    echo "Checked ${#py_scripts[@]} Python scripts."
}

_lint_pkg_env_error() {
    local penv_file="${1}"
    local lineno="${2}"
    local msg="${3}"

    printf 'ERROR: %s:%d: %s\n' "${penv_file}" "${lineno}" "${msg}" >&2
    _lint_penv_failed=1
    return 0
}

_lint_pkg_env_entry() {
    local penv_file="${1}"
    local lineno="${2}"
    shift 3

    local env_name
    for env_name in "$@"; do
        _lint_penv_target_count=$(( _lint_penv_target_count + 1 ))
        if [[ ! -f "${_lint_penv_env_dir}/${env_name}" ]]; then
            printf 'ERROR: %s:%d: missing profile env file %s/%s\n' \
                "${penv_file}" "${lineno}" \
                "${_lint_penv_env_dir}" "${env_name}" >&2
            _lint_penv_failed=1
        fi
    done
}

# shellcheck disable=SC2120
check_profile_env() {
    local profile_dir="${1:-profiles/features/optimize}"
    local _lint_penv_env_dir="${profile_dir}/env"
    local penv_target="${profile_dir}/package.env"

    # shellcheck source=profiles/features/optimize/lib-package-env.sh
    source "${REPO_ROOT}/profiles/features/optimize/lib-package-env.sh"

    local had_nullglob=0
    shopt -q nullglob && had_nullglob=1
    shopt -s nullglob
    local -a env_files=("${_lint_penv_env_dir}"/*.conf)
    (( had_nullglob )) || shopt -u nullglob

    if (( ${#env_files[@]} == 0 )); then
        echo "ERROR: No profile env files found in ${_lint_penv_env_dir}" >&2
        return 1
    fi

    local -a penv_files=()
    _opt_pkg_env_discover "${penv_target}" penv_files

    if (( ${#penv_files[@]} == 0 )); then
        echo "ERROR: No package.env files found at ${penv_target}" >&2
        return 1
    fi

    local _lint_penv_failed=0
    local _lint_penv_target_count=0
    local penv_file
    for penv_file in "${penv_files[@]}"; do
        _opt_pkg_env_parse_file "${penv_file}" \
            _lint_pkg_env_entry \
            _lint_pkg_env_error
    done

    if (( _lint_penv_failed != 0 )); then
        return 1
    fi
    echo "Checked ${#env_files[@]} profile env files and" \
        "${_lint_penv_target_count} package.env targets."
}

check_workflow_yaml() {
    local py_bin
    py_bin="$(find_yaml_python)"
    "${py_bin}" .scripts/check-workflow-yaml.py
}

check_ebuild_syntax() {
    local count=0
    local ebuild
    while IFS= read -r -d '' ebuild; do
        bash -n "${ebuild}" || return 1
        count=$(( count + 1 ))
    done < <(find . -name '*.ebuild' -not -path './.git/*' -print0)
    if (( count == 0 )); then
        echo "ERROR: No .ebuild files found" >&2
        return 1
    fi
    echo "Checked ${count} ebuild files."
}

check_metadata_xml() {
    local -a files=()
    local file
    while IFS= read -r -d '' file; do
        files+=("${file}")
    done < <(
        find . -name 'metadata.xml' -not -path './.git/*' -print0 |
            LC_ALL=C sort --zero-terminated
    )
    if (( ${#files[@]} == 0 )); then
        echo "ERROR: No metadata.xml files found" >&2
        return 1
    fi
    python3 - "${files[@]}" <<'EOF' || return 1
import sys
import xml.etree.ElementTree as ET

for path in sys.argv[1:]:
    try:
        ET.parse(path)
    except ET.ParseError as exc:
        sys.exit(f"ERROR: {path}: invalid XML: {exc}")
EOF
    echo "Checked ${#files[@]} metadata.xml files."
}

# shellcheck disable=SC2120
check_profile_accept_keywords() {
    local profile_dir="${1:-profiles/features/optimize}"
    local repo_dir="${2:-.}"
    local kw_file="${profile_dir}/package.accept_keywords"

    if [[ ! -f "${kw_file}" ]]; then
        echo "ERROR: Missing package.accept_keywords at ${kw_file}" >&2
        return 1
    fi

    local -A accepted=()
    local line atom kws
    while IFS= read -r line || [[ -n "${line}" ]]; do
        line="${line%%#*}"
        atom=""
        kws=""
        read -r atom kws <<< "${line}" || true
        [[ -z "${atom}" ]] && continue
        accepted["${atom}"]="${accepted[${atom}]:+${accepted[${atom}]} }${kws}"
    done < "${kw_file}"

    local ebuild rel_path cat_pkg kw_line kw entry
    local -a kws_arr=()
    local -a testing_kws=()
    local count=0
    local failed=0
    while IFS= read -r -d '' ebuild; do
        kw_line="$(
            sed --quiet \
                's/^[[:space:]]*KEYWORDS=["'\'']\([^"'\'']*\)["'\''].*/\1/p' \
                "${ebuild}" | head --lines=1
        )"
        [[ -n "${kw_line}" ]] || continue
        kws_arr=()
        testing_kws=()
        read -r -a kws_arr <<< "${kw_line}"
        for kw in "${kws_arr[@]}"; do
            if [[ "${kw}" == ~* ]]; then
                testing_kws+=("${kw}")
            fi
        done
        (( ${#testing_kws[@]} > 0 )) || continue

        count=$(( count + 1 ))
        rel_path="${ebuild#"${repo_dir%/}/"}"
        cat_pkg="$(dirname "${rel_path}")"
        entry=" ${accepted[${cat_pkg}]:-} "
        for kw in "${testing_kws[@]}"; do
            if [[ "${entry}" != *" ${kw} "* &&
                "${entry}" != *" ** "* ]]; then
                printf 'ERROR: %s: %s missing keyword %s in %s\n' \
                    "${rel_path}" "${cat_pkg}" "${kw}" "${kw_file}" >&2
                failed=1
            fi
        done
    done < <(
        find "${repo_dir}" -name '*.ebuild' -not -path '*/.git/*' -print0 |
            LC_ALL=C sort --zero-terminated
    )

    if (( failed != 0 )); then
        return 1
    fi
    echo "Checked ${count} testing-keyworded ebuilds against" \
        "package.accept_keywords."
}

# shellcheck disable=SC2120
check_systemd_units() {
    local search_dir="${1:-.}"
    if ! command -v systemd-analyze >/dev/null 2>&1; then
        echo "ERROR: systemd-analyze is required" >&2
        return 1
    fi

    local -a units=()
    local candidate
    while IFS= read -r -d '' candidate; do
        units+=("${candidate}")
    done < <(
        find "${search_dir}" -type f -not -path '*/.git/*' \( \
            -name '*.service' -o \
            -name '*.timer' -o \
            -name '*.path' -o \
            -name '*.socket' \
        \) -print0 | LC_ALL=C sort --zero-terminated
    )
    if (( ${#units[@]} == 0 )); then
        echo "ERROR: No systemd unit files found under ${search_dir}" >&2
        return 1
    fi

    (
        stage_dir="$(mktemp --directory)"
        trap 'rm --force --recursive "${stage_dir}"' EXIT
        staged_units=()
        for candidate in "${units[@]}"; do
            base="$(basename "${candidate}")"
            staged_name="$(
                sed -E \
                    's/-[0-9]+(\.[0-9]+)*(\.(service|timer|path|socket))$/\2/' \
                    <<< "${base}"
            )"
            cp "${candidate}" "${stage_dir}/${staged_name}"
            staged_units+=("${stage_dir}/${staged_name}")
        done

        output=""
        rc=0
        output="$(
            systemd-analyze verify \
                --man=no \
                --recursive-errors=no \
                "${staged_units[@]}" 2>&1
        )" || rc="${?}"

        allowed_re='^[^:]+: Command ('
        allowed_re+='/usr/bin/laughing-octo-spork|'
        allowed_re+='/usr/bin/mail-mcp|'
        allowed_re+='/usr/bin/mcp-auth-proxy|'
        allowed_re+='/usr/bin/vaultwarden'
        allowed_re+=') is not executable: No such file or directory$'

        shopt -u patsub_replacement 2>/dev/null || true
        unexpected=""
        matched_expected=0
        while IFS= read -r line; do
            [[ -z "${line}" ]] && continue
            if [[ "${line}" =~ ${allowed_re} ]]; then
                matched_expected=1
                continue
            fi
            for idx in "${!staged_units[@]}"; do
                line="${line//"${staged_units[${idx}]}"/"${units[${idx}]}"}"
            done
            unexpected+="${line}"$'\n'
        done <<< "${output}"

        if [[ -n "${unexpected}" ]]; then
            printf '%s' "${unexpected}" >&2
            exit 1
        fi
        if (( rc != 0 && (rc != 1 || matched_expected == 0) )); then
            echo "ERROR: systemd-analyze verify failed (exit ${rc})" >&2
            exit 1
        fi
    ) || return 1
    echo "Verified ${#units[@]} systemd unit files."
}

check_manifests() {
    python3 .scripts/check-manifests.py
}

# shellcheck disable=SC2120
check_ebuild_revisions() {
    local base_ref="${1:-${EBUILD_REVISION_BASE_REF:-}}"
    local repo_dir="${2:-.}"
    local zero_sha="0000000000000000000000000000000000000000"
    local sha_re='^[0-9a-fA-F]{40}$'
    local resolved_ref=""
    if [[ -z "${base_ref}" ]]; then
        if [[ "${CI:-}" == "true" ]]; then
            echo "ERROR: EBUILD_REVISION_BASE_REF is required in CI." >&2
            return 1
        fi
        echo "Skipped ebuild revision check (no base ref configured)."
        return 0
    fi
    if [[ "${base_ref}" == "${zero_sha}" ]]; then
        if base_ref="$(
            git -C "${repo_dir}" rev-parse --quiet --verify \
                'HEAD^^{commit}' 2>/dev/null
        )"; then
            echo "Resolved all-zero base ref to parent commit ${base_ref}."
        else
            echo "Skipped ebuild revision check (all-zero base ref has no" \
                "parent commit)."
            return 0
        fi
    elif [[ "${CI:-}" == "true" && "${GITHUB_EVENT_NAME:-}" == "push" &&
        "${base_ref}" =~ ${sha_re} ]] &&
        ! git -C "${repo_dir}" rev-parse --quiet --verify \
            "${base_ref}^{commit}" >/dev/null 2>&1; then
        if resolved_ref="$(
            git -C "${repo_dir}" rev-parse --quiet --verify \
                'HEAD^^{commit}' 2>/dev/null
        )"; then
            echo "Resolved unreachable push base ref ${base_ref} to parent" \
                "commit ${resolved_ref}."
            base_ref="${resolved_ref}"
        else
            echo "Skipped ebuild revision check (unreachable push base ref" \
                "${base_ref} has no parent commit)."
            return 0
        fi
    fi
    python3 "${REPO_ROOT}/.scripts/check-ebuild-revisions.py" \
        --base-ref "${base_ref}" "${repo_dir}"
}

_resolve_lint_jobs() {
    local jobs=""
    if [[ -n "${LINT_JOBS+x}" ]]; then
        jobs="${LINT_JOBS}"
        if [[ ! "${jobs}" =~ ^[1-9][0-9]*$ ]]; then
            printf 'ERROR: LINT_JOBS must be a positive integer (got %q)\n' \
                "${jobs}" >&2
            return 1
        fi
    else
        if command -v nproc >/dev/null 2>&1; then
            jobs="$(nproc 2>/dev/null || true)"
        fi
        if [[ ! "${jobs}" =~ ^[1-9][0-9]*$ ]]; then
            jobs=1
        fi
    fi
    printf '%s\n' "${jobs}"
}

_schedule_offline_tests() {
    local tests_dir="${1}"
    local -n _out_scripts="${2}"
    local -n _out_schedule="${3}"

    local had_nullglob=0
    shopt -q nullglob && had_nullglob=1
    shopt -s nullglob
    local -a discovered=(
        "${tests_dir}"/test-*.sh
        "${tests_dir}"/test_*.py
    )
    (( had_nullglob )) || shopt -u nullglob

    if (( ${#discovered[@]} == 0 )); then
        echo "ERROR: No test scripts found in ${tests_dir}/" >&2
        return 1
    fi

    _out_scripts=()
    mapfile -t _out_scripts < <(
        printf '%s\n' "${discovered[@]}" | LC_ALL=C sort
    )

    # Schedule largest test scripts first using file size as a runtime proxy
    # to cut tail latency; logs are replayed below in LC_ALL=C order.
    _out_schedule=()
    local idx
    local size
    while IFS=' ' read -r _ idx; do
        _out_schedule+=("${idx}")
    done < <(
        for idx in "${!_out_scripts[@]}"; do
            size="$(stat --format=%s "${_out_scripts[${idx}]}")"
            printf '%s %d\n' "${size}" "${idx}"
        done | LC_ALL=C sort --key=1,1nr --key=2,2n
    )
}

_execute_offline_tests() {
    local log_dir="${1}"
    local jobs="${2}"
    local -n _exec_scripts="${3}"
    shift 3

    local py_bin=""
    local script
    for script in "${_exec_scripts[@]}"; do
        if [[ "${script}" == *.py ]]; then
            py_bin="$(find_yaml_python)" || return 1
            break
        fi
    done

    local active=0
    local i
    for i in "$@"; do
        script="${_exec_scripts[${i}]}"
        (
            rc=0
            if [[ "${script}" == *.py ]]; then
                (
                    cd "$(dirname "${script}")" &&
                        PYTHONDONTWRITEBYTECODE=1 \
                            "${py_bin}" -B -m unittest \
                            "$(basename "${script}")"
                ) \
                    >"${log_dir}/${i}.out" \
                    2>"${log_dir}/${i}.err" || rc="${?}"
            else
                PYTHONDONTWRITEBYTECODE=1 "${script}" \
                    >"${log_dir}/${i}.out" \
                    2>"${log_dir}/${i}.err" || rc="${?}"
            fi
            printf '%d\n' "${rc}" >"${log_dir}/${i}.rc"
        ) &
        active=$(( active + 1 ))
        if (( active >= jobs )); then
            wait -n || true
            active=$(( active - 1 ))
        fi
    done

    wait || true
}

_replay_offline_test_logs() {
    local log_dir="${1}"
    local total="${2}"
    local failed=0
    local i
    local suite_rc

    for (( i = 0; i < total; i++ )); do
        if [[ -s "${log_dir}/${i}.out" ]]; then
            cat "${log_dir}/${i}.out"
        fi
        if [[ -s "${log_dir}/${i}.err" ]]; then
            cat "${log_dir}/${i}.err" >&2
        fi
        suite_rc=1
        if [[ -f "${log_dir}/${i}.rc" ]]; then
            suite_rc="$(cat "${log_dir}/${i}.rc")"
        fi
        if (( suite_rc != 0 )); then
            failed=1
        fi
    done

    return "${failed}"
}

# shellcheck disable=SC2120
run_offline_tests() {
    local tests_dir="${1:-tests}"
    local jobs=""
    jobs="$(_resolve_lint_jobs)" || return 1

    local -a test_scripts=()
    local -a schedule_indices=()
    _schedule_offline_tests \
        "${tests_dir}" test_scripts schedule_indices || return 1

    local total="${#test_scripts[@]}"
    if (( jobs > total )); then
        jobs="${total}"
    fi

    (
        log_dir="$(mktemp --directory)"
        trap 'rm --force --recursive "${log_dir}"' EXIT
        _execute_offline_tests \
            "${log_dir}" "${jobs}" test_scripts "${schedule_indices[@]}" \
            || exit 1
        _replay_offline_test_logs "${log_dir}" "${total}"
    )
}

usage() {
    cat << 'EOF'
Usage: lint.sh [options]

Run offline lint, syntax, Manifest, and test suites for automatic-journey.

Options:
  --help, -h  Show this help message and exit

Environment:
  EBUILD_REVISION_BASE_REF
             Optional git ref to check ebuild revision bumps against when
             files/ assets change (required in CI; skipped locally when unset)
  LINT_JOBS  Positive integer worker limit for shellcheck and offline test
             suites (default: nproc or 1)

Exit codes:
  0  All checks passed
  1  One or more checks failed or required tools are missing
  2  Invalid command-line arguments
EOF
}

parse_args() {
    if (( $# == 0 )); then
        return 0
    fi
    case "${1}" in
        -h|--help)
            shift
            if (( $# > 0 )); then
                printf 'ERROR: Unexpected argument: %s\n' "${1}" >&2
                usage >&2
                exit 2
            fi
            usage
            exit 0
            ;;
        *)
            printf 'ERROR: Unknown argument: %s\n' "${1}" >&2
            usage >&2
            exit 2
            ;;
    esac
}

main() {
    parse_args "$@"
    cd "${REPO_ROOT}"
    check_shell_scripts
    check_python_scripts
    check_profile_env
    check_profile_accept_keywords
    check_workflow_yaml
    check_ebuild_syntax
    check_metadata_xml
    check_manifests
    check_ebuild_revisions
    check_systemd_units
    run_offline_tests
    echo "All checks passed."
}

if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    main "$@"
fi
