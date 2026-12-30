#!/usr/bin/env bash
# Offline tests for GitHub Actions workflows and composite actions.

set -euo pipefail

TESTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${TESTS_DIR}/.." && pwd)"
SCRIPT_DIR="${REPO_ROOT}/.scripts"
REAL_GIT="$(command -v git)"

# shellcheck source=tests/lib/assert.sh
source "${TESTS_DIR}/lib/assert.sh"
# shellcheck source=tests/lib/mock-git.sh
source "${TESTS_DIR}/lib/mock-git.sh"

TMP_DIR="$(mktemp --directory)"
trap 'rm --force --recursive "${TMP_DIR}"' EXIT

test_update_chrome_workflow() {
    local workflow="${REPO_ROOT}/.github/workflows/update-chrome.yml"
    local py_bin

    if ! py_bin="$(find_yaml_python)"; then
        fail "python3 with PyYAML is required for workflow verification"
    fi

    "${py_bin}" - "${workflow}" << 'EOF'
from pathlib import Path
import sys
import yaml

path = Path(sys.argv[1])
text = path.read_text(encoding="utf-8")
assert "refresh_widevine" not in text
data = yaml.safe_load(text)
on_block = data.get("on", data.get(True))
assert "workflow_dispatch" in on_block
dispatch = on_block["workflow_dispatch"]
assert dispatch is None or "inputs" not in dispatch
assert on_block["schedule"] == [{"cron": "0 20 * * *"}]
assert data["concurrency"] == {
    "group": "auto-update/google-chrome",
    "cancel-in-progress": False,
}
assert data["permissions"] == {"contents": "read"}

jobs = data["jobs"]
assert list(jobs.keys()) == ["update-chrome"]
chrome_job = jobs["update-chrome"]
assert chrome_job["uses"] == "./.github/workflows/reusable-package-update.yml"
assert chrome_job["permissions"] == {
    "contents": "write",
    "pull-requests": "write",
}
assert chrome_job["with"] == {
    "commit-message": "www-client/google-chrome: update from gentoo-mirror",
    "script": "./.scripts/sync-chrome.sh",
    "target": "www-client/google-chrome",
}
EOF
}

test_update_chrome_workflow_clone_rm_guard() {
    local work="${TMP_DIR}/workflow-clone-rm-guard"
    local bin_dir="${work}/bin"
    local rm_count="${work}/rm-count"
    local git_log="${work}/git.log"
    local rc=0

    mkdir --parents "${bin_dir}"
    cat << EOF > "${bin_dir}/rm"
#!/usr/bin/env bash
set -euo pipefail
count=0
if [[ -f "${rm_count}" ]]; then
    count="\$(cat "${rm_count}")"
fi
count=\$(( count + 1 ))
printf '%s\n' "\${count}" > "${rm_count}"
exit 1
EOF
    chmod +x "${bin_dir}/rm"
    install_mock_git "${bin_dir}" "${REAL_GIT}"

    (
        # shellcheck source=.scripts/sync-chrome.sh
        source "${SCRIPT_DIR}/sync-chrome.sh"
        MOCK_GIT_LOG="${git_log}" \
        MOCK_GIT_NO_EXEC=1 \
        NET_GIT_RETRIES=2 \
        NET_RETRY_DELAY=0 \
        PATH="${bin_dir}:${PATH}" \
            net_retry clone_gentoo_mirror "${work}/mirror" >/dev/null 2>&1
    ) || rc="${?}"

    assert_eq "1" "${rc}" \
        "clone_gentoo_mirror exits non-zero when rm fails"
    assert_eq "2" "$(cat "${rm_count}")" \
        "clone_gentoo_mirror retries rm under net_retry"
    if [[ -f "${git_log}" ]]; then
        fail "clone_gentoo_mirror must not invoke net_git clone when rm fails"
    fi
}

test_reusable_package_update_workflow() {
    local workflow="${REPO_ROOT}/.github/workflows/reusable-package-update.yml"
    local py_bin

    if ! py_bin="$(find_yaml_python)"; then
        fail "python3 with PyYAML is required for workflow verification"
    fi

    "${py_bin}" - "${workflow}" << 'EOF'
from pathlib import Path
import sys
import yaml

path = Path(sys.argv[1])
lines = path.read_text(encoding="utf-8").splitlines()
for lineno, line in enumerate(lines, start=1):
    if len(line) > 80:
        sys.exit(f"{path}:{lineno} exceeds 80 columns ({len(line)})")

data = yaml.safe_load("\n".join(lines))
jobs = data.get("jobs", {})
assert list(jobs.keys()) == ["update", "open-pr"]

update_job = jobs["update"]
assert update_job.get("permissions") == {
    "contents": "read",
    "pull-requests": "read",
}
assert update_job.get("outputs", {}) == {
    "artifact-name": "${{ steps.target.outputs.artifact-name }}",
    "has-changes": "${{ steps.check-changes.outputs.has-changes }}",
    "has-release-assets": (
        "${{ steps.check-changes.outputs.has-release-assets }}"
    ),
    "path": "${{ steps.target.outputs.path }}",
}
u_steps = {s["name"]: s for s in update_job["steps"]}
assert u_steps["Setup Go"]["if"] == "inputs.go-version != ''"
assert u_steps["Setup Go"]["uses"] == "actions/setup-go@v7"
assert u_steps["Setup Go"]["with"].get("cache") is False
assert u_steps["Validate Target"]["run"].strip() == (
    "./.scripts/reusable-package-update.sh validate-target"
)
assert (
    u_steps["Checkout Repository"]["with"].get("persist-credentials") is False
)
assert u_steps["Run Update Script"]["env"].get("GH_TOKEN") == (
    "${{ secrets.GITHUB_TOKEN }}"
)
assert u_steps["Run Update Script"]["env"].get("GOTOOLCHAIN") == "local"
assert u_steps["Run Update Script"]["run"].strip() == (
    "./.scripts/reusable-package-update.sh run-update"
)
assert u_steps["Check for Changes"]["run"].strip() == (
    "./.scripts/reusable-package-update.sh check-changes"
)
install_step = u_steps["Install Validation Tools"]
assert (
    install_step["if"] == "steps.check-changes.outputs.has-changes == 'true'"
)
assert install_step["uses"] == "./.github/actions/install-validation-tools"
validate_env = u_steps["Validate Changes"].get("env") or {}
assert "GH_TOKEN" not in validate_env
assert validate_env.get("EBUILD_REVISION_BASE_REF") == "HEAD"
assert u_steps["Validate Changes"]["run"].strip() == "./lint.sh"
assert "apt-get" not in u_steps["Validate Changes"]["run"]
assert u_steps["Upload Updated Package"]["uses"] == (
    "actions/upload-artifact@v7"
)
assert u_steps["Upload Updated Package"]["with"].get("retention-days") == 1
assert "has-changes == 'true'" in u_steps["Upload Updated Package"]["if"]
assert u_steps["Upload Release Assets"]["if"] == (
    "steps.check-changes.outputs.has-release-assets == 'true'"
)
assert u_steps["Upload Release Assets"]["uses"] == (
    "actions/upload-artifact@v7"
)

pr_job = jobs["open-pr"]
assert pr_job.get("needs") == "update"
assert pr_job.get("if") == "needs.update.outputs.has-changes == 'true'"
assert pr_job.get("permissions") == {
    "contents": "write",
    "pull-requests": "write",
}
p_steps = {s["name"]: s for s in pr_job["steps"]}
assert "Validate Target" not in p_steps
assert (
    p_steps["Checkout Repository"]["with"].get("persist-credentials") is False
)
assert p_steps["Download Updated Package"]["uses"] == (
    "actions/download-artifact@v8"
)
assert p_steps["Download Updated Package"]["with"]["name"] == (
    "${{ needs.update.outputs.artifact-name }}"
)
assert p_steps["Download Updated Package"]["with"]["path"].startswith(
    "${{ runner.temp }}/"
)
assert p_steps["Restore Updated Package"]["env"]["TARGET"] == (
    "${{ needs.update.outputs.path }}"
)
assert p_steps["Restore Updated Package"]["run"].strip() == (
    "./.scripts/reusable-package-update.sh restore-artifact"
)
assert p_steps["Download Release Assets"]["if"] == (
    "needs.update.outputs.has-release-assets == 'true'"
)
assert p_steps["Download Release Assets"]["uses"] == (
    "actions/download-artifact@v8"
)
pub_step = p_steps["Publish Release Assets"]
assert pub_step["if"] == "needs.update.outputs.has-release-assets == 'true'"
assert pub_step["env"].get("GH_TOKEN") == "${{ secrets.GITHUB_TOKEN }}"
assert pub_step["run"].strip() == (
    "./.scripts/reusable-package-update.sh publish-release"
)
pr_step = p_steps["Open Pull Request"]
assert pr_step["env"].get("GH_TOKEN") == "${{ secrets.GITHUB_TOKEN }}"
assert pr_step["env"].get("TARGET") == "${{ needs.update.outputs.path }}"
assert pr_step["run"].strip() == (
    "./.scripts/reusable-package-update.sh open-pr"
)
EOF
}

test_validation_tools_action_and_lint() {
    local py_bin
    local work="${TMP_DIR}/lint-action-check"
    local err_out

    if ! py_bin="$(find_yaml_python)"; then
        fail "python3 with PyYAML is required for action verification"
    fi

    "${py_bin}" - "${REPO_ROOT}" << 'EOF'
from pathlib import Path
import sys
import yaml

root = Path(sys.argv[1])
action_path = root / ".github/actions/install-validation-tools/action.yml"
lines = action_path.read_text(encoding="utf-8").splitlines()
for lineno, line in enumerate(lines, start=1):
    if len(line) > 80:
        sys.exit(f"{action_path}:{lineno} exceeds 80 columns ({len(line)})")

action = yaml.safe_load("\n".join(lines))
packages = (
    "flake8",
    "mypy",
    "python3-yaml",
    "shellcheck",
    "systemd",
)
description = action["description"]
for pkg in packages:
    assert pkg in description, f"missing {pkg} in action description"
assert action["runs"]["using"] == "composite"
steps = action["runs"]["steps"]
assert len(steps) == 1
assert steps[0]["shell"] == "bash"
assert steps[0]["run"].strip() == "./.scripts/install-validation-tools.sh"
script_text = (
    root / ".scripts/install-validation-tools.sh"
).read_text(encoding="utf-8")
for token in (
    "Acquire::Retries=5",
    "Acquire::http::Timeout=30",
    "Acquire::https::Timeout=30",
    "DPkg::Lock::Timeout=60",
    "DEBIAN_FRONTEND=noninteractive",
    *packages,
):
    assert token in script_text, f"missing {token}"

ci_path = root / ".github/workflows/ci.yml"
ci_lines = ci_path.read_text(encoding="utf-8").splitlines()
for lineno, line in enumerate(ci_lines, start=1):
    if len(line) > 80:
        sys.exit(f"{ci_path}:{lineno} exceeds 80 columns ({len(line)})")
ci = yaml.safe_load("\n".join(ci_lines))
ci_steps = {s["name"]: s for s in ci["jobs"]["ci"]["steps"]}
assert ci_steps["Checkout Repository"]["with"].get("fetch-depth") == 0
assert ci_steps["Install Validation Tools"]["uses"] == (
    "./.github/actions/install-validation-tools"
)
assert ci_steps["Run Lint & Offline Tests"]["env"].get(
    "EBUILD_REVISION_BASE_REF"
) == "${{ github.event.pull_request.base.sha || github.event.before }}"

for wf in sorted((root / ".github/workflows").glob("*.yml")):
    text = wf.read_text(encoding="utf-8")
    assert "apt-get" not in text, f"{wf} still contains apt-get"
EOF

    mkdir --parents "${work}/.github/actions/bad-action"
    cp --recursive "${REPO_ROOT}/.github/workflows" "${work}/.github/"
    cat << 'EOF' > "${work}/.github/actions/bad-action/action.yml"
name: Bad Action
runs:
  using: composite
  steps:
    - shell: bash
      run: sudo apt-get update
EOF
    if err_out="$(
        "${py_bin}" "${SCRIPT_DIR}/check-workflow-yaml.py" "${work}" 2>&1
    )"; then
        fail "check-workflow-yaml.py accepted action missing apt_tokens"
    fi
    assert_contains "${err_out}" "bad-action/action.yml apt-get step missing" \
        "check-workflow-yaml.py reports missing apt token in composite action"
}

test_update_chrome_workflow
test_update_chrome_workflow_clone_rm_guard
test_reusable_package_update_workflow
test_validation_tools_action_and_lint
echo "All workflow tests passed."
