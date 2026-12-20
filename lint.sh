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
        tests/lib/*.sh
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
import os
import sys
import yaml

paths = sorted(glob.glob(".github/workflows/*.yml"))
if not paths:
    sys.exit("ERROR: No workflow YAML files found")

apt_tokens = (
    "Acquire::Retries=5",
    "Acquire::http::Timeout=30",
    "Acquire::https::Timeout=30",
    "DPkg::Lock::Timeout=60",
    "DEBIAN_FRONTEND=noninteractive",
)
ci_group = (
    "${{ github.workflow }}-"
    "${{ github.event.pull_request.number || github.ref }}"
)
ci_cancel = "${{ github.event_name == 'pull_request' }}"

for path in paths:
    with open(path, encoding="utf-8") as handle:
        data = yaml.safe_load(handle)
    if not isinstance(data, dict):
        sys.exit(f"ERROR: {path} did not parse to a YAML mapping")

    name = os.path.basename(path)
    triggers = data.get("on", data.get(True))
    is_reusable = isinstance(triggers, dict) and "workflow_call" in triggers
    concurrency = data.get("concurrency")

    if name == "ci.yml":
        if not isinstance(concurrency, dict):
            sys.exit(f"ERROR: {path} must declare top-level concurrency")
        if concurrency.get("group") != ci_group:
            sys.exit(f"ERROR: {path} has unexpected concurrency group")
        if concurrency.get("cancel-in-progress") != ci_cancel:
            sys.exit(
                f"ERROR: {path} must cancel only pull_request runs"
            )
    elif not is_reusable:
        if not isinstance(concurrency, dict):
            sys.exit(f"ERROR: {path} must declare top-level concurrency")
        if concurrency.get("cancel-in-progress") is not False:
            sys.exit(
                f"ERROR: {path} must set cancel-in-progress: false"
            )

    jobs = data.get("jobs", {})
    if not isinstance(jobs, dict):
        sys.exit(f"ERROR: {path} jobs must be a YAML mapping")
    for job_id, job in jobs.items():
        if not isinstance(job, dict) or "uses" in job:
            continue
        timeout = job.get("timeout-minutes")
        if isinstance(timeout, bool) or not isinstance(timeout, int) or (
            timeout <= 0
        ):
            sys.exit(
                f"ERROR: {path} job {job_id} must set timeout-minutes"
            )
        for step in job.get("steps", []):
            if not isinstance(step, dict):
                continue
            run_cmd = step.get("run")
            if not isinstance(run_cmd, str) or "apt-get" not in run_cmd:
                continue
            for token in apt_tokens:
                if token not in run_cmd:
                    sys.exit(
                        f"ERROR: {path} job {job_id} apt-get step "
                        f"missing {token}"
                    )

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

run_offline_tests() {
    shopt -s nullglob
    local -a discovered=(tests/test-*.sh)
    if (( ${#discovered[@]} == 0 )); then
        echo "ERROR: No test scripts found in tests/" >&2
        exit 1
    fi

    local -a test_scripts=()
    mapfile -t test_scripts < <(
        printf '%s\n' "${discovered[@]}" | LC_ALL=C sort
    )

    local test_script
    for test_script in "${test_scripts[@]}"; do
        "${test_script}"
    done
}

check_shell_scripts
check_workflow_yaml
check_ebuild_syntax
check_manifests
run_offline_tests
echo "All checks passed."
