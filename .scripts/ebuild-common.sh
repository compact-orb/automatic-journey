# shellcheck shell=bash
# Shared ebuild update helpers for overlay updater scripts.

if ! declare -F net_curl >/dev/null 2>&1 ||
    ! declare -F net_git_ls_remote >/dev/null 2>&1; then
    # shellcheck source=.scripts/lib-net.sh
    source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib-net.sh"
fi

ebuild_is_up_to_date() {
    local overlay_dir="${1}"
    local pkg_name="${2}"
    local target_ver="${3}"
    local target_prefix="${overlay_dir}/${pkg_name}-${target_ver}"
    local ebuild

    for ebuild in "${target_prefix}.ebuild" "${target_prefix}"-r[0-9]*.ebuild
    do
        if [[ -f "${ebuild}" ]]; then
            return 0
        fi
    done

    return 1
}

resolve_tag_commit() {
    local upstream_repo="${1}"
    local tag="${2}"
    local sha

    sha="$(net_git_ls_remote --tags "${upstream_repo}.git" \
        "refs/tags/${tag}" "refs/tags/${tag}^{}" |
        awk -v ref="refs/tags/${tag}" '
            $2 == ref "^{}" { peeled = $1 }
            $2 == ref { direct = $1 }
            END { print (peeled != "" ? peeled : direct) }
        ')"

    if [[ ! "${sha}" =~ ^[0-9a-f]{40}$ ]]; then
        echo "Error: Could not resolve ${tag} to a commit SHA." >&2
        return 1
    fi

    printf '%s\n' "${sha}"
}

pin_egit_commit() {
    local ebuild_path="${1}"
    local commit_sha="${2}"

    sed --expression="s/^EGIT_COMMIT=\".*\"/EGIT_COMMIT=\"${commit_sha}\"/" \
        --in-place "${ebuild_path}"
    if ! grep --fixed-strings --quiet "EGIT_COMMIT=\"${commit_sha}\"" \
        "${ebuild_path}"; then
        echo "Error: Failed to pin EGIT_COMMIT in ${ebuild_path}." >&2
        rm --force "${ebuild_path}"
        return 1
    fi
}

dist_manifest_entry() {
    local url="${1}"
    local output_path="${2}"
    local dist_name="${3:-$(basename "${output_path}")}"
    local size
    local b2
    local sha512

    net_curl \
        --location \
        --output "${output_path}" \
        "${url}" || return

    size="$(stat --format=%s "${output_path}")" || return
    b2="$(b2sum "${output_path}" | awk '{print $1}')" || return
    sha512="$(sha512sum "${output_path}" | awk '{print $1}')" || return

    printf 'DIST %s %s BLAKE2B %s SHA512 %s\n' \
        "${dist_name}" "${size}" "${b2}" "${sha512}"
}

extract_version() {
    local target="${1%/}"
    local ebuild_path="${2}"
    local pkg="${target##*/}"
    local ebuild_name
    local version

    ebuild_name="$(basename "${ebuild_path}")"
    version="${ebuild_name#"${pkg}-"}"
    version="${version%.ebuild}"
    printf '%s\n' "${version}"
}

select_latest_ebuild() {
    local target_dir="${1%/}"
    local pkg_name="${2}"

    if [[ -z "${target_dir}" || -z "${pkg_name}" || ! -d "${target_dir}" ]]
    then
        return 1
    fi

    python3 - "${target_dir}" "${pkg_name}" << 'EOF'
from functools import cmp_to_key
import os
import re
import sys

target_dir = sys.argv[1]
pkg_name = sys.argv[2]
prefix = f"{pkg_name}-"
suffix = ".ebuild"

ver_re = re.compile(
    r"^([0-9]+(?:\.[0-9]+)*)([a-z]?)"
    r"((?:_(?:alpha|beta|pre|rc|p)[0-9]*)*)"
    r"(?:-r([0-9]+))?$"
)
suf_re = re.compile(r"_(alpha|beta|pre|rc|p)([0-9]*)")
suf_rank = {"alpha": 0, "beta": 1, "pre": 2, "rc": 3, "p": 4}


def parse_ver(ver):
    match = ver_re.match(ver)
    if not match:
        return None
    nums = match.group(1).split(".")
    letter = match.group(2)
    sufs = [
        (suf_rank[kind], int(num) if num else 0)
        for kind, num in suf_re.findall(match.group(3))
    ]
    rev = int(match.group(4)) if match.group(4) else 0
    return (nums, letter, sufs, rev)


def cmp_val(a, b):
    return (a > b) - (a < b)


def cmp_pms(a, b):
    a_nums, a_let, a_sufs, a_rev = a
    b_nums, b_let, b_sufs, b_rev = b

    res = cmp_val(int(a_nums[0]), int(b_nums[0]))
    if res:
        return res
    for na, nb in zip(a_nums[1:], b_nums[1:]):
        if na.startswith("0") or nb.startswith("0"):
            res = cmp_val(na.rstrip("0"), nb.rstrip("0"))
        else:
            res = cmp_val(int(na), int(nb))
        if res:
            return res
    res = cmp_val(len(a_nums), len(b_nums))
    if res:
        return res

    res = cmp_val(a_let, b_let)
    if res:
        return res

    for (ka, va), (kb, vb) in zip(a_sufs, b_sufs):
        res = cmp_val(ka, kb)
        if res:
            return res
        res = cmp_val(va, vb)
        if res:
            return res
    if len(a_sufs) != len(b_sufs):
        if len(a_sufs) > len(b_sufs):
            return 1 if a_sufs[len(b_sufs)][0] == 4 else -1
        return -1 if b_sufs[len(a_sufs)][0] == 4 else 1

    return cmp_val(a_rev, b_rev)


def cmp_entry(a, b):
    res = cmp_pms(a[0], b[0])
    return res if res else cmp_val(a[1], b[1])


candidates = []
for name in os.listdir(target_dir):
    if not (name.startswith(prefix) and name.endswith(suffix)):
        continue
    path = os.path.join(target_dir, name)
    if not os.path.isfile(path):
        continue
    ver = name[len(prefix):-len(suffix)]
    parsed = parse_ver(ver)
    if parsed is not None:
        candidates.append((parsed, path))

if not candidates:
    sys.exit(1)

non_live = [c for c in candidates if c[0][0][-1] != "9999"]
pool = non_live if non_live else candidates
best = max(pool, key=cmp_to_key(cmp_entry))
print(best[1])
EOF
}
