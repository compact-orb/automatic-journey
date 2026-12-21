# shellcheck shell=bash
# Word-level flag rewriting helpers for Portage compiler/linker variables.
_opt_translate_flag() {
    local var="$1" from="$2" to="${3-}" new_val="" word
    local -a words=()
    IFS=$' \t\n' read -r -d '' -a words <<< "${!var-}" || true
    for word in "${words[@]}"; do
        # shellcheck disable=SC2254
        case "$word" in
            $from) new_val="${new_val:+$new_val${to:+ }}$to" ;;
            *) new_val="${new_val:+$new_val }$word" ;;
        esac
    done
    printf -v "$var" "%s" "$new_val"
}

_opt_strip_flag() {
    _opt_translate_flag "$1" "$2" ""
}

# Remove paired -Xclang=-mllvm/-Xclang=-polly*, paired -mllvm/-polly*, and
# standalone Polly flags without dropping unrelated -mllvm arguments.
_opt_strip_polly_flags() {
    local var="$1" new_val="" i=0
    local -a words=()
    IFS=$' \t\n' read -r -d '' -a words <<< "${!var-}" || true
    while (( i < ${#words[@]} )); do
        local word="${words[i]}"
        local next="${words[i + 1]-}"
        if [[ "${word}" == "-Xclang=-mllvm" && \
              "${next}" == -Xclang=-polly* ]]; then
            i=$(( i + 2 ))
            continue
        fi
        if [[ "${word}" == "-mllvm" && "${next}" == -polly* ]]; then
            i=$(( i + 2 ))
            continue
        fi
        case "${word}" in
            -Xclang=-polly*|-polly*)
                i=$(( i + 1 ))
                continue
                ;;
        esac
        new_val="${new_val:+${new_val} }${word}"
        i=$(( i + 1 ))
    done
    printf -v "${var}" "%s" "${new_val}"
}

# Detect GCC/G++ (via tc-is-gcc or CC/CXX basename) because make.defaults sets
# Clang/LLD-only flags that GCC rejects.
_opt_is_gcc() {
    if declare -f tc-is-gcc >/dev/null && tc-is-gcc; then
        return 0
    fi
    local cc="${CC:-$(tc-getCC 2>/dev/null)}"
    local cxx="${CXX:-$(tc-getCXX 2>/dev/null)}"
    local cc_bin="${cc##*/}"; cc_bin="${cc_bin%% *}"
    local cxx_bin="${cxx##*/}"; cxx_bin="${cxx_bin%% *}"

    [[ "${cc_bin}" =~ (^|-)gcc(-[0-9.]+)?$ ||
       "${cxx_bin}" =~ (^|-)g\+\+(-[0-9.]+)?$ ]]
}

# Strip Clang/Polly/LLD-only flags and map ThinLTO/LLD to GCC equivalents
# (-flto=auto, -fuse-ld=bfd) whenever a package builds with GCC.
sanitize_flags() {
    if _opt_is_gcc; then
        local v
        for v in CFLAGS CXXFLAGS FFLAGS FCFLAGS \
            CGO_CFLAGS CGO_CXXFLAGS CGO_FFLAGS; do
            [[ -n "${!v-}" ]] || continue
            _opt_strip_polly_flags "$v"
            _opt_translate_flag "$v" "-flto=thin" "-flto=auto"
        done

        for v in LDFLAGS CGO_LDFLAGS; do
            [[ -n "${!v-}" ]] || continue
            _opt_strip_flag "$v" "-Wl,--lto-O3"
            _opt_strip_flag "$v" "-Wl,--undefined-version"
            _opt_translate_flag "$v" "-fuse-ld=lld" "-fuse-ld=bfd"
            _opt_translate_flag "$v" "-flto=thin" "-flto=auto"
        done
    fi
}

# Apply profile-scoped patches from patches/<CATEGORY>/{PN,P,PF} (and optional
# PROFILE_PATCH_NAMESPACE) because /etc/portage/patches cannot live in profiles.
_apply_profile_patches() {
    local profile_dir
    profile_dir="$(dirname "${BASH_SOURCE[0]}")"
    local patch_base="${profile_dir}/patches/${CATEGORY}"
    local -a patch_dirs=( "${patch_base}/${PN}" )
    [[ "${P}" != "${PN}" ]] && patch_dirs+=( "${patch_base}/${P}" )
    [[ "${PF}" != "${P}" ]] && patch_dirs+=( "${patch_base}/${PF}" )

    # Namespaced patches (e.g. patches/ps4/) when PROFILE_PATCH_NAMESPACE set.
    if [[ -n "${PROFILE_PATCH_NAMESPACE:-}" ]]; then
        local ns_base="${profile_dir}/patches/${PROFILE_PATCH_NAMESPACE}"
        ns_base="${ns_base}/${CATEGORY}"
        patch_dirs+=( "${ns_base}/${PN}" )
        [[ "${P}" != "${PN}" ]] && patch_dirs+=( "${ns_base}/${P}" )
        [[ "${PF}" != "${P}" ]] && patch_dirs+=( "${ns_base}/${PF}" )
    fi

    local dir
    for dir in "${patch_dirs[@]}"; do
        if [[ -d "${dir}" ]]; then
            local shopt_save
            shopt_save="$(shopt -p nullglob)"
            shopt -s nullglob
            local patches=( "${dir}"/*.patch "${dir}"/*.diff )
            eval "${shopt_save}"

            if [[ ${#patches[@]} -gt 0 ]]; then
                einfo "Applying profile patches from ${dir}:"
                local p
                for p in "${patches[@]}"; do
                    eapply "${p}" || die "Failed to apply profile patch ${p}"
                done
            fi
        fi
    done
}

# Report a profile package.env error via Portage's die when available, or log
# to stderr and return non-zero otherwise.
_opt_profile_env_error() {
    local msg="${1}"
    if declare -F die >/dev/null; then
        die "${msg}"
        return 1
    fi
    printf 'ERROR: %s\n' "${msg}" >&2
    return 1
}

# Custom package.env loader: Portage does not support per-package env/ files
# inside repo profiles. Matches cp, cp:slot, cpv, and cpf atoms and sources
# matching files from env/.
_source_profile_package_env() {
    local profile_dir
    profile_dir="$(dirname "${BASH_SOURCE[0]}")"
    local penv_target="${profile_dir}/package.env"
    local env_dir="${profile_dir}/env"

    [[ -e "${penv_target}" && -d "${env_dir}" ]] || return 0

    local -a penv_files=()
    if [[ -d "${penv_target}" ]]; then
        local f
        for f in "${penv_target}"/*; do
            [[ -f "${f}" ]] && penv_files+=("${f}")
        done
    elif [[ -f "${penv_target}" ]]; then
        penv_files+=("${penv_target}")
    fi

    local cp="${CATEGORY}/${PN}"
    local cps="${CATEGORY}/${PN}:${SLOT%/*}"
    local cpv="${CATEGORY}/${P}"
    local cpf="${CATEGORY}/${PF}"

    local penv_file line
    for penv_file in "${penv_files[@]}"; do
        while IFS= read -r line || [[ -n "${line}" ]]; do
            line="${line%%#*}"
            line="${line#"${line%%[![:space:]]*}"}"
            line="${line%"${line##*[![:space:]]}"}"
            [[ -z "${line}" ]] && continue

            local atom env_names
            read -r atom env_names <<< "${line}"
            [[ -z "${atom}" || -z "${env_names}" ]] && continue

            local atom_stripped="${atom#=}"
            # shellcheck disable=SC2053
            if [[ "${cp}" == ${atom} || \
                  "${cps}" == ${atom} || \
                  "${cpv}" == ${atom_stripped} || \
                  "${cpf}" == ${atom_stripped} ]]; then
                local -a env_list=()
                IFS=$' \t\n' read -r -a env_list <<< "${env_names}"
                local env_name
                for env_name in "${env_list[@]}"; do
                    local env_path="${env_dir}/${env_name}"
                    if [[ ! -f "${env_path}" ]]; then
                        _opt_profile_env_error \
                            "Missing profile env file: ${env_path}" || return 1
                    fi
                    # shellcheck disable=SC1090
                    if ! source "${env_path}"; then
                        _opt_profile_env_error \
                            "Failed to source profile env file: ${env_path}" \
                            || return 1
                    fi
                done
            fi
        done < "${penv_file}"
    done
}

# Source profile package.env overrides and sanitize flags immediately, then
# re-sanitize before prepare/configure/compile in case an ebuild switches CC.
_source_profile_package_env || return 1
sanitize_flags
pre_src_prepare() { sanitize_flags; }
pre_src_configure() { sanitize_flags; }
pre_src_compile() { sanitize_flags; }

post_src_prepare() {
    _apply_profile_patches

    # Merge profile kernel-config.d/*.config fragments into .config for
    # gentoo-kernel using upstream merge_config.sh (-m: merge only, skip
    # make; -r: warn on redundant entries).
    if [[ "${CATEGORY}/${PN}" == "sys-kernel/gentoo-kernel" ]]; then
        local profile_dir
        profile_dir="$(dirname "${BASH_SOURCE[0]}")"
        local config_dir="${profile_dir}/kernel-config.d"

        if [[ -d "${config_dir}" ]]; then
            local shopt_save
            shopt_save="$(shopt -p nullglob)"
            shopt -s nullglob
            local snippets=( "${config_dir}"/*.config )
            eval "${shopt_save}"

            if [[ ${#snippets[@]} -gt 0 ]]; then
                einfo "Applying profile kernel config snippets:"
                local snippet
                for snippet in "${snippets[@]}"; do
                    einfo "  - ${snippet}"
                done
                ./scripts/kconfig/merge_config.sh -m -r \
                    .config "${snippets[@]}" ||
                    die "Failed to merge profile kernel configs"
            fi
        fi
    fi
}
