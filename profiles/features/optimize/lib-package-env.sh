# shellcheck shell=bash
# Shared pure-bash parser and validator for optimize profile package.env files.

# Discover package.env file(s) from a file or directory target into the named
# array variable, preserving the caller's nullglob setting.
_opt_pkg_env_discover() {
    local target="${1}"
    local -n _opt_discover_out="${2}"
    _opt_discover_out=()

    if [[ -d "${target}" ]]; then
        local had_nullglob=0
        shopt -q nullglob && had_nullglob=1
        shopt -s nullglob
        local entry
        for entry in "${target}"/*; do
            [[ -f "${entry}" ]] && _opt_discover_out+=("${entry}")
        done
        (( had_nullglob )) || shopt -u nullglob
    elif [[ -f "${target}" ]]; then
        _opt_discover_out+=("${target}")
    fi
}

# Validate an atom against the grammar supported by _source_profile_package_env:
#   cp      (category/name)
#   cp:slot (category/name:slot)
#   =cpv    (=category/name-version)
#   =cpf    (=category/name-version-rN)
# Rejects unsupported Portage operators (>=, <=, ~, <, >) and malformed atoms.
_opt_pkg_env_validate_atom() {
    local atom="${1}"
    local cat='[A-Za-z0-9_][A-Za-z0-9+_.-]*'
    local pn='[A-Za-z0-9_][A-Za-z0-9+_-]*'
    local slot='[A-Za-z0-9_][A-Za-z0-9+_.-]*'
    local ver='[0-9]+(\.[0-9]+)*[a-z]?'
    ver+='(_(alpha|beta|pre|rc|p)[0-9]*)*(-r[0-9]+)?'

    if [[ "${atom}" == =* ]]; then
        [[ "${atom}" =~ ^=${cat}/${pn}-${ver}$ ]]
        return
    fi

    if [[ ! "${atom}" =~ ^${cat}/${pn}(:${slot})?$ ]]; then
        return 1
    fi

    local base="${atom%%:*}"
    local name="${base#*/}"
    if [[ "${name}" =~ -${ver}$ ]]; then
        return 1
    fi
    return 0
}

# Parse a single package.env file, stripping '#' comments, trimming whitespace,
# splitting fields with pinned IFS, validating atom syntax and env targets, and
# invoking callbacks:
#   entry_cb <file> <lineno> <atom> <env_name>...
#   error_cb <file> <lineno> <message>
# Returning non-zero from either callback stops parsing immediately.
_opt_pkg_env_parse_file() {
    local penv_file="${1}"
    local entry_cb="${2}"
    local error_cb="${3}"
    local line=""
    local lineno=0
    local -a fields=()
    local atom=""

    while IFS= read -r line || [[ -n "${line}" ]]; do
        lineno=$(( lineno + 1 ))
        line="${line%%#*}"
        line="${line#"${line%%[![:space:]]*}"}"
        line="${line%"${line##*[![:space:]]}"}"
        [[ -z "${line}" ]] && continue

        fields=()
        IFS=$' \t\n' read -r -a fields <<< "${line}"
        atom="${fields[0]}"

        if ! _opt_pkg_env_validate_atom "${atom}"; then
            local msg="unsupported atom '${atom}'"
            msg+=" (supported: cp, cp:slot, =cpv, =cpf)"
            "${error_cb}" "${penv_file}" "${lineno}" "${msg}" || return 1
            continue
        fi

        if (( ${#fields[@]} < 2 )); then
            "${error_cb}" "${penv_file}" "${lineno}" \
                "missing env target for ${atom}" || return 1
            continue
        fi

        "${entry_cb}" "${penv_file}" "${lineno}" "${atom}" "${fields[@]:1}" \
            || return 1
    done < "${penv_file}"
}
