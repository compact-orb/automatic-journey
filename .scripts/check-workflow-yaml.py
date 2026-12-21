#!/usr/bin/env python3
"""Validate GitHub Actions workflow and composite action YAML files."""

import argparse
import shlex
import sys
from pathlib import Path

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


def check_apt_text(text: str, label: str) -> None:
    if "apt-get" not in text:
        return
    for token in APT_TOKENS:
        if token not in text:
            sys.exit(f"ERROR: {label} apt-get step missing {token}")


def check_run_steps(steps: object, label: str, root: Path) -> None:
    if not isinstance(steps, list):
        sys.exit(f"ERROR: {label} steps must be a YAML list")
    for step in steps:
        if not isinstance(step, dict):
            continue
        run_cmd = step.get("run")
        if not isinstance(run_cmd, str):
            continue
        stripped = run_cmd.strip()
        if len(stripped.splitlines()) > 1:
            sys.exit(
                f"ERROR: {label} contains multi-line inline run block; "
                "move shell logic into .scripts/"
            )
        check_apt_text(stripped, label)
        try:
            tokens = shlex.split(stripped)
        except ValueError:
            sys.exit(f"ERROR: {label} has invalid shell quoting in run step")
        if not tokens:
            continue
        cmd = tokens[0]
        if cmd.startswith("./.scripts/") or cmd.startswith(".scripts/"):
            rel = cmd[2:] if cmd.startswith("./") else cmd
            script_path = root / rel
            if script_path.is_file():
                script_text = script_path.read_text(encoding="utf-8")
                check_apt_text(script_text, f"{label} ({rel})")
            elif (root / ".scripts").is_dir():
                sys.exit(
                    f"ERROR: {label} references missing script: {rel}"
                )


def main(argv: list[str]) -> int:
    parser = argparse.ArgumentParser(
        prog="check-workflow-yaml.py",
        description=(
            "Validate GitHub Actions workflow and composite action YAML "
            "files."
        ),
    )
    parser.add_argument(
        "root_dir",
        nargs="?",
        default=".",
        help="Repository root directory to scan (default: .)",
    )
    args = parser.parse_args(argv[1:])

    root = Path(args.root_dir)
    if not root.exists():
        sys.exit(f"ERROR: Root directory does not exist: {root}")
    if not root.is_dir():
        sys.exit(f"ERROR: Root path is not a directory: {root}")

    try:
        import yaml
    except ModuleNotFoundError:
        sys.exit(
            "ERROR: PyYAML (python3-yaml) is required to validate "
            "workflow YAML files"
        )

    workflows_dir = root / ".github" / "workflows"
    paths = sorted(workflows_dir.glob("*.yml"))
    if not paths:
        sys.exit("ERROR: No workflow YAML files found")

    for path in paths:
        with path.open(encoding="utf-8") as handle:
            data = yaml.safe_load(handle)
        if not isinstance(data, dict):
            sys.exit(f"ERROR: {path} did not parse to a YAML mapping")

        # PyYAML follows YAML 1.1 and parses unquoted `on:` keys as True.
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
            actual_group = concurrency.get("group")
            if actual_group != CI_GROUP:
                sys.exit(
                    f"ERROR: {path} has unexpected concurrency group "
                    f"{actual_group!r} (expected {CI_GROUP!r})"
                )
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
            check_run_steps(job.get("steps", []), f"{path} job {job_id}", root)

    actions_dir = root / ".github" / "actions"
    action_paths = sorted(actions_dir.glob("*/action.yml"))
    if actions_dir.exists() and not action_paths:
        sys.exit("ERROR: No composite action YAML files found")

    for action_path in action_paths:
        with action_path.open(encoding="utf-8") as handle:
            data = yaml.safe_load(handle)
        if not isinstance(data, dict):
            sys.exit(f"ERROR: {action_path} did not parse to a YAML mapping")
        runs = data.get("runs")
        if not isinstance(runs, dict):
            sys.exit(f"ERROR: {action_path} runs must be a YAML mapping")
        if runs.get("using") == "composite":
            check_run_steps(runs.get("steps", []), str(action_path), root)

    if action_paths:
        print(
            f"Validated {len(paths)} workflow and "
            f"{len(action_paths)} action YAML files."
        )
    else:
        print(f"Validated {len(paths)} workflow YAML files.")
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv))
