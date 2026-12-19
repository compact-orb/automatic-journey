#!/usr/bin/env bash
# Run offline lint, syntax, Manifest, and helper tests for automatic-journey.

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "${REPO_ROOT}"

find_yaml_python() {
    local candidate
    for candidate in python3 /usr/bin/python3; do
        if command -v "${candidate}" >/dev/null 2>&1 &&
            "${candidate}" -c 'import yaml' 2>/dev/null; then
            printf '%s\n' "${candidate}"
            return 0
        fi
    done
    echo "ERROR: python3 with PyYAML (python3-yaml) is required" >&2
    return 1
}

check_shell_scripts() {
    shopt -s nullglob
    local -a scripts=(
        lint.sh
        .scripts/*.sh
        profiles/features/optimize/profile.bashrc
        tests/*.sh
    )
    if (( ${#scripts[@]} == 0 )); then
        echo "ERROR: No shell scripts found" >&2
        exit 1
    fi

    local script
    for script in "${scripts[@]}"; do
        bash -n "${script}"
    done
    shellcheck --severity=warning "${scripts[@]}"
    awk '
        length($0) > 80 {
            printf "ERROR: %s:%d exceeds 80 columns (%d)\n",
                FILENAME, FNR, length($0) > "/dev/stderr"
            failed = 1
        }
        END { exit failed }
    ' "${scripts[@]}"
    echo "Checked ${#scripts[@]} shell scripts."
}

check_workflow_yaml() {
    local py_bin
    py_bin="$(find_yaml_python)"
    "${py_bin}" - <<'EOF'
import glob
import sys
import yaml

paths = sorted(glob.glob(".github/workflows/*.yml"))
if not paths:
    sys.exit("ERROR: No workflow YAML files found")
for path in paths:
    with open(path, encoding="utf-8") as handle:
        data = yaml.safe_load(handle)
    if not isinstance(data, dict):
        sys.exit(f"ERROR: {path} did not parse to a YAML mapping")
print(f"Validated {len(paths)} workflow YAML files.")
EOF
}

check_ebuild_syntax() {
    local count=0
    local ebuild
    while IFS= read -r -d '' ebuild; do
        bash -n "${ebuild}"
        count=$(( count + 1 ))
    done < <(find . -name '*.ebuild' -not -path './.git/*' -print0)
    if (( count == 0 )); then
        echo "ERROR: No .ebuild files found" >&2
        exit 1
    fi
    echo "Checked ${count} ebuild files."
}

check_manifests() {
    python3 - <<'EOF'
from pathlib import Path
import re
import sys

line_re = re.compile(
    r"^(AUX|DIST|EBUILD|MISC)\s+(\S+)\s+\d+"
    r"(?:\s+[A-Z0-9]+\s+[0-9a-f]+)+$"
)
manifests = sorted(
    p for p in Path(".").rglob("Manifest")
    if ".git" not in p.parts
)
if not manifests:
    sys.exit("ERROR: No Manifest files found")

for manifest in manifests:
    lines = manifest.read_text(encoding="utf-8").splitlines()
    if not lines:
        sys.exit(f"ERROR: {manifest} is empty")
    seen = set()
    for lineno, line in enumerate(lines, start=1):
        match = line_re.match(line)
        if not match:
            sys.exit(
                f"ERROR: {manifest}:{lineno}: "
                f"invalid Manifest entry: {line!r}"
            )
        key = (match.group(1), match.group(2))
        if key in seen:
            sys.exit(
                f"ERROR: {manifest}:{lineno}: "
                f"duplicate Manifest entry: {key[0]} {key[1]}"
            )
        seen.add(key)
print(f"Validated {len(manifests)} Manifest files.")
EOF
}

check_shell_scripts
check_workflow_yaml
check_ebuild_syntax
check_manifests
./.scripts/test-ebuild-common.sh
bash .scripts/test-scripts.sh
./tests/test_scripts.sh
echo "All checks passed."
