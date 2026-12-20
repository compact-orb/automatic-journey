#!/usr/bin/env python3
"""Validate GitHub Actions workflow YAML files."""

import os
import sys
from pathlib import Path

import yaml

APT_TOKENS = (
    "Acquire::Retries=5",
    "Acquire::http::Timeout=30",
    "Acquire::https::Timeout=30",
    "DPkg::Lock::Timeout=60",
    "DEBIAN_FRONTEND=noninteractive",
)
CI_GROUP = (
    "${{ github.workflow }}-"
    "${{ github.event.pull_request.number || github.ref }}"
)
CI_CANCEL = "${{ github.event_name == 'pull_request' }}"


def validate_lint_installer(root: Path) -> None:
    installer = root / ".scripts" / "install-lint-tools.sh"
    if not installer.is_file() or not os.access(installer, os.X_OK):
        sys.exit(f"ERROR: {installer} must exist and be executable")
    installer_text = installer.read_text(encoding="utf-8")
    if "apt-get" not in installer_text:
        sys.exit(f"ERROR: {installer} must invoke apt-get")
    for token in APT_TOKENS:
        if token not in installer_text:
            sys.exit(f"ERROR: {installer} missing {token}")


def main(argv: list[str]) -> int:
    if len(argv) > 2:
        sys.exit("ERROR: Usage: check-workflow-yaml.py [root_dir]")

    root = Path(argv[1]) if len(argv) == 2 else Path(".")
    workflows_dir = root / ".github" / "workflows"
    paths = sorted(workflows_dir.glob("*.yml"))
    if not paths:
        sys.exit("ERROR: No workflow YAML files found")

    uses_installer = False
    for path in paths:
        with path.open(encoding="utf-8") as handle:
            data = yaml.safe_load(handle)
        if not isinstance(data, dict):
            sys.exit(f"ERROR: {path} did not parse to a YAML mapping")

        triggers = data.get("on", data.get(True))
        is_reusable = (
            isinstance(triggers, dict) and "workflow_call" in triggers
        )
        concurrency = data.get("concurrency")

        if path.name == "ci.yml":
            if not isinstance(concurrency, dict):
                sys.exit(
                    f"ERROR: {path} must declare top-level concurrency"
                )
            if concurrency.get("group") != CI_GROUP:
                sys.exit(f"ERROR: {path} has unexpected concurrency group")
            if concurrency.get("cancel-in-progress") != CI_CANCEL:
                sys.exit(
                    f"ERROR: {path} must cancel only pull_request runs"
                )
        elif not is_reusable:
            if not isinstance(concurrency, dict):
                sys.exit(
                    f"ERROR: {path} must declare top-level concurrency"
                )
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
                if not isinstance(run_cmd, str):
                    continue
                if "install-lint-tools.sh" in run_cmd:
                    uses_installer = True
                if "apt-get" not in run_cmd:
                    continue
                for token in APT_TOKENS:
                    if token not in run_cmd:
                        sys.exit(
                            f"ERROR: {path} job {job_id} apt-get step "
                            f"missing {token}"
                        )

    installer = root / ".scripts" / "install-lint-tools.sh"
    if uses_installer or installer.exists():
        validate_lint_installer(root)

    print(f"Validated {len(paths)} workflow YAML files.")
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv))
