#!/usr/bin/env python3
"""Validate GitHub Actions workflow and composite action YAML files."""

import argparse
import shlex
import sys
from pathlib import Path
from typing import Any

sys.dont_write_bytecode = True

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


class WorkflowValidationError(Exception):
    """Raised when a workflow or composite action fails validation."""


def parse_args(argv: list[str]) -> argparse.Namespace:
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
    return parser.parse_args(argv[1:])


def validate_root(root_dir: str) -> Path:
    root = Path(root_dir)
    if not root.exists():
        raise WorkflowValidationError(
            f"ERROR: Root directory does not exist: {root}"
        )
    if not root.is_dir():
        raise WorkflowValidationError(
            f"ERROR: Root path is not a directory: {root}"
        )
    return root


def load_yaml_module() -> Any:
    try:
        import yaml
    except ModuleNotFoundError as exc:
        raise WorkflowValidationError(
            "ERROR: PyYAML (python3-yaml) is required to validate "
            "workflow YAML files"
        ) from exc
    return yaml


def check_apt_text(text: str, label: str) -> None:
    if "apt-get" not in text:
        return
    for token in APT_TOKENS:
        if token not in text:
            raise WorkflowValidationError(
                f"ERROR: {label} apt-get step missing {token}"
            )


def check_run_steps(
    steps: object,
    label: str,
    root: Path,
    inherited_env: dict[Any, Any] | None = None,
) -> None:
    if not isinstance(steps, list):
        raise WorkflowValidationError(
            f"ERROR: {label} steps must be a YAML list"
        )
    for step in steps:
        if not isinstance(step, dict):
            continue
        run_cmd = step.get("run")
        if not isinstance(run_cmd, str):
            continue
        stripped = run_cmd.strip()
        if len(stripped.splitlines()) > 1:
            raise WorkflowValidationError(
                f"ERROR: {label} contains multi-line inline run block; "
                "move shell logic into .scripts/"
            )
        check_apt_text(stripped, label)
        try:
            tokens = shlex.split(stripped)
        except ValueError as exc:
            raise WorkflowValidationError(
                f"ERROR: {label} has invalid shell quoting in run step"
            ) from exc
        if not tokens:
            continue
        cmd = tokens[0]
        if cmd in ("./lint.sh", "lint.sh") or (
            cmd in ("bash", "sh")
            and len(tokens) > 1
            and tokens[1] in ("./lint.sh", "lint.sh")
        ):
            effective_env: dict[Any, Any] = {}
            if isinstance(inherited_env, dict):
                effective_env.update(inherited_env)
            step_env = step.get("env")
            if isinstance(step_env, dict):
                effective_env.update(step_env)
            base_ref = effective_env.get("EBUILD_REVISION_BASE_REF")
            if not isinstance(base_ref, str) or not base_ref.strip():
                raise WorkflowValidationError(
                    f"ERROR: {label} lint.sh step must set non-empty "
                    "EBUILD_REVISION_BASE_REF"
                )
        if cmd.startswith("./.scripts/") or cmd.startswith(".scripts/"):
            rel = cmd[2:] if cmd.startswith("./") else cmd
            script_path = root / rel
            if script_path.is_file():
                script_text = script_path.read_text(encoding="utf-8")
                check_apt_text(script_text, f"{label} ({rel})")
            elif (root / ".scripts").is_dir():
                raise WorkflowValidationError(
                    f"ERROR: {label} references missing script: {rel}"
                )


def validate_workflow_concurrency(path: Path, data: dict[Any, Any]) -> None:
    # PyYAML follows YAML 1.1 and parses unquoted `on:` keys as True.
    triggers = data.get("on", data.get(True))
    is_reusable = isinstance(triggers, dict) and "workflow_call" in triggers
    concurrency = data.get("concurrency")

    if path.name == "ci.yml":
        if not isinstance(concurrency, dict):
            raise WorkflowValidationError(
                f"ERROR: {path} must declare top-level concurrency"
            )
        actual_group = concurrency.get("group")
        if actual_group != CI_GROUP:
            raise WorkflowValidationError(
                f"ERROR: {path} has unexpected concurrency group "
                f"{actual_group!r} (expected {CI_GROUP!r})"
            )
        actual_cancel = concurrency.get("cancel-in-progress")
        if actual_cancel != CI_CANCEL:
            raise WorkflowValidationError(
                f"ERROR: {path} must cancel only pull_request runs "
                f"(got {actual_cancel!r}, expected {CI_CANCEL!r})"
            )
    elif not is_reusable:
        if not isinstance(concurrency, dict):
            raise WorkflowValidationError(
                f"ERROR: {path} must declare top-level concurrency"
            )
        if concurrency.get("cancel-in-progress") is not False:
            raise WorkflowValidationError(
                f"ERROR: {path} must set cancel-in-progress: false"
            )


def validate_workflow_jobs(
    path: Path, data: dict[Any, Any], root: Path
) -> None:
    jobs = data.get("jobs", {})
    if not isinstance(jobs, dict):
        raise WorkflowValidationError(
            f"ERROR: {path} jobs must be a YAML mapping"
        )
    workflow_env = data.get("env")
    for job_id, job in jobs.items():
        if not isinstance(job, dict) or "uses" in job:
            continue
        timeout = job.get("timeout-minutes")
        if isinstance(timeout, bool) or not isinstance(timeout, int) or (
            timeout <= 0
        ):
            raise WorkflowValidationError(
                f"ERROR: {path} job {job_id} must set timeout-minutes "
                "to a positive integer"
            )
        inherited_env: dict[Any, Any] = {}
        if isinstance(workflow_env, dict):
            inherited_env.update(workflow_env)
        job_env = job.get("env")
        if isinstance(job_env, dict):
            inherited_env.update(job_env)
        check_run_steps(
            job.get("steps", []),
            f"{path} job {job_id}",
            root,
            inherited_env,
        )


def validate_workflow_file(path: Path, yaml_mod: Any, root: Path) -> None:
    with path.open(encoding="utf-8") as handle:
        data = yaml_mod.safe_load(handle)
    if not isinstance(data, dict):
        raise WorkflowValidationError(
            f"ERROR: {path} did not parse to a YAML mapping"
        )
    validate_workflow_concurrency(path, data)
    validate_workflow_jobs(path, data, root)


def validate_workflows(root: Path, yaml_mod: Any) -> list[Path]:
    workflows_dir = root / ".github" / "workflows"
    paths = sorted(workflows_dir.glob("*.yml"))
    if not paths:
        raise WorkflowValidationError("ERROR: No workflow YAML files found")
    for path in paths:
        validate_workflow_file(path, yaml_mod, root)
    return paths


def validate_action_file(action_path: Path, yaml_mod: Any, root: Path) -> None:
    with action_path.open(encoding="utf-8") as handle:
        data = yaml_mod.safe_load(handle)
    if not isinstance(data, dict):
        raise WorkflowValidationError(
            f"ERROR: {action_path} did not parse to a YAML mapping"
        )
    runs = data.get("runs")
    if not isinstance(runs, dict):
        raise WorkflowValidationError(
            f"ERROR: {action_path} runs must be a YAML mapping"
        )
    if runs.get("using") == "composite":
        check_run_steps(runs.get("steps", []), str(action_path), root)


def validate_actions(root: Path, yaml_mod: Any) -> list[Path]:
    actions_dir = root / ".github" / "actions"
    action_paths = sorted(actions_dir.glob("*/action.yml"))
    if actions_dir.exists() and not action_paths:
        raise WorkflowValidationError(
            "ERROR: No composite action YAML files found"
        )
    for action_path in action_paths:
        validate_action_file(action_path, yaml_mod, root)
    return action_paths


def main(argv: list[str]) -> int:
    args = parse_args(argv)
    try:
        root = validate_root(args.root_dir)
        yaml_mod = load_yaml_module()
        paths = validate_workflows(root, yaml_mod)
        action_paths = validate_actions(root, yaml_mod)
    except WorkflowValidationError as exc:
        sys.exit(str(exc))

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
