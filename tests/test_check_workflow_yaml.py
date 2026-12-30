#!/usr/bin/env python3
"""Direct unit tests for .scripts/check-workflow-yaml.py."""

import contextlib
import importlib.util
import io
from pathlib import Path
import sys
import tempfile
from typing import Any
import unittest
from unittest import mock

sys.dont_write_bytecode = True

REPO_ROOT = Path(__file__).resolve().parent.parent
SCRIPT_PATH = REPO_ROOT / ".scripts" / "check-workflow-yaml.py"


def _load_validator_module() -> Any:
    spec = importlib.util.spec_from_file_location(
        "check_workflow_yaml", SCRIPT_PATH
    )
    if spec is None or spec.loader is None:
        raise RuntimeError(f"Unable to load module spec for {SCRIPT_PATH}")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


validator = _load_validator_module()
WorkflowValidationError = validator.WorkflowValidationError


class TestCliAndBootstrap(unittest.TestCase):
    def setUp(self) -> None:
        self._tmp = tempfile.TemporaryDirectory()
        self.tmp_dir = Path(self._tmp.name)

    def tearDown(self) -> None:
        self._tmp.cleanup()

    def test_parse_args_default_and_explicit(self) -> None:
        default_args = validator.parse_args(["check-workflow-yaml.py"])
        self.assertEqual(default_args.root_dir, ".")
        custom_args = validator.parse_args(
            ["check-workflow-yaml.py", "/tmp/example"]
        )
        self.assertEqual(custom_args.root_dir, "/tmp/example")

    def test_validate_root(self) -> None:
        self.assertEqual(
            validator.validate_root(str(self.tmp_dir)), self.tmp_dir
        )

        missing = self.tmp_dir / "missing"
        with self.assertRaises(WorkflowValidationError) as ctx:
            validator.validate_root(str(missing))
        self.assertIn(
            "ERROR: Root directory does not exist:", str(ctx.exception)
        )

        regular = self.tmp_dir / "file.txt"
        regular.write_text("hi\n", encoding="utf-8")
        with self.assertRaises(WorkflowValidationError) as ctx:
            validator.validate_root(str(regular))
        self.assertIn(
            "ERROR: Root path is not a directory:", str(ctx.exception)
        )

    def test_load_yaml_module_success_and_missing(self) -> None:
        yaml_mod = validator.load_yaml_module()
        self.assertTrue(hasattr(yaml_mod, "safe_load"))

        real_import = __import__

        def _fail_yaml(name: str, *args: Any, **kwargs: Any) -> Any:
            if name == "yaml":
                raise ModuleNotFoundError("No module named 'yaml'")
            return real_import(name, *args, **kwargs)

        with mock.patch("builtins.__import__", side_effect=_fail_yaml):
            with self.assertRaises(WorkflowValidationError) as ctx:
                validator.load_yaml_module()
        self.assertIn(
            "ERROR: PyYAML (python3-yaml) is required", str(ctx.exception)
        )


class TestAptAndRunSteps(unittest.TestCase):
    def setUp(self) -> None:
        self._tmp = tempfile.TemporaryDirectory()
        self.tmp_dir = Path(self._tmp.name)

    def tearDown(self) -> None:
        self._tmp.cleanup()

    def test_check_apt_text(self) -> None:
        validator.check_apt_text("echo hello", "demo")
        full_cmd = "apt-get " + " ".join(validator.APT_TOKENS)
        validator.check_apt_text(full_cmd, "demo")

        for token in validator.APT_TOKENS:
            partial = "apt-get " + " ".join(
                t for t in validator.APT_TOKENS if t != token
            )
            with self.assertRaises(WorkflowValidationError) as ctx:
                validator.check_apt_text(partial, "demo")
            self.assertEqual(
                str(ctx.exception),
                f"ERROR: demo apt-get step missing {token}",
            )

    def test_check_run_steps_validation(self) -> None:
        with self.assertRaises(WorkflowValidationError) as ctx:
            validator.check_run_steps("not-a-list", "wf job", self.tmp_dir)
        self.assertIn("steps must be a YAML list", str(ctx.exception))

        validator.check_run_steps(
            ["ignored", {"uses": "actions/checkout@v7"}, {"run": "   "}],
            "wf job",
            self.tmp_dir,
        )

        with self.assertRaises(WorkflowValidationError) as ctx:
            validator.check_run_steps(
                [{"run": "echo a\necho b"}], "wf job", self.tmp_dir
            )
        self.assertIn("move shell logic into .scripts/", str(ctx.exception))

        with self.assertRaises(WorkflowValidationError) as ctx:
            validator.check_run_steps(
                [{"run": "echo 'unterminated"}], "wf job", self.tmp_dir
            )
        self.assertIn("invalid shell quoting", str(ctx.exception))

        with self.assertRaises(WorkflowValidationError) as ctx:
            validator.check_run_steps(
                [{"run": "sudo apt-get update"}], "wf job", self.tmp_dir
            )
        self.assertIn("apt-get step missing", str(ctx.exception))

    def test_check_run_steps_script_references(self) -> None:
        scripts_dir = self.tmp_dir / ".scripts"
        scripts_dir.mkdir()
        good_script = scripts_dir / "ok.sh"
        good_script.write_text(
            "#!/usr/bin/env bash\n"
            + "apt-get "
            + " ".join(validator.APT_TOKENS)
            + "\n",
            encoding="utf-8",
        )
        validator.check_run_steps(
            [{"run": "./.scripts/ok.sh"}, {"run": ".scripts/ok.sh --flag"}],
            "wf job",
            self.tmp_dir,
        )

        bad_script = scripts_dir / "bad.sh"
        bad_script.write_text(
            "#!/usr/bin/env bash\napt-get update\n", encoding="utf-8"
        )
        with self.assertRaises(WorkflowValidationError) as ctx:
            validator.check_run_steps(
                [{"run": "./.scripts/bad.sh"}], "wf job", self.tmp_dir
            )
        self.assertIn("wf job (.scripts/bad.sh)", str(ctx.exception))

        with self.assertRaises(WorkflowValidationError) as ctx:
            validator.check_run_steps(
                [{"run": "./.scripts/missing.sh"}], "wf job", self.tmp_dir
            )
        self.assertIn(
            "references missing script: .scripts/missing.sh",
            str(ctx.exception),
        )

    def test_check_run_steps_lint_base_ref(self) -> None:
        for cmd in ("./lint.sh", "lint.sh", "bash ./lint.sh"):
            validator.check_run_steps(
                [{"run": cmd, "env": {"EBUILD_REVISION_BASE_REF": "HEAD"}}],
                "wf job",
                self.tmp_dir,
            )
            validator.check_run_steps(
                [{"run": cmd}],
                "wf job",
                self.tmp_dir,
                {"EBUILD_REVISION_BASE_REF": "origin/main"},
            )

            with self.assertRaises(WorkflowValidationError) as ctx:
                validator.check_run_steps(
                    [{"run": cmd}], "wf job", self.tmp_dir
                )
            self.assertIn("EBUILD_REVISION_BASE_REF", str(ctx.exception))

            for bad_val in ("", "   ", None):
                step = {
                    "run": cmd,
                    "env": {"EBUILD_REVISION_BASE_REF": bad_val},
                }
                with self.assertRaises(WorkflowValidationError) as ctx:
                    validator.check_run_steps(
                        [step],
                        "wf job",
                        self.tmp_dir,
                        {"EBUILD_REVISION_BASE_REF": "HEAD"},
                    )
                self.assertIn("EBUILD_REVISION_BASE_REF", str(ctx.exception))


class TestWorkflowAndActionValidators(unittest.TestCase):
    def setUp(self) -> None:
        self._tmp = tempfile.TemporaryDirectory()
        self.tmp_dir = Path(self._tmp.name)
        self.yaml_mod = validator.load_yaml_module()

    def tearDown(self) -> None:
        self._tmp.cleanup()

    def test_workflow_concurrency_ci_rules(self) -> None:
        ci_path = Path(".github/workflows/ci.yml")
        validator.validate_workflow_concurrency(
            ci_path,
            {
                "on": {"pull_request": None},
                "concurrency": {
                    "group": validator.CI_GROUP,
                    "cancel-in-progress": validator.CI_CANCEL,
                },
            },
        )

        with self.assertRaises(WorkflowValidationError) as ctx:
            validator.validate_workflow_concurrency(ci_path, {})
        self.assertIn("must declare top-level concurrency", str(ctx.exception))

        with self.assertRaises(WorkflowValidationError) as ctx:
            validator.validate_workflow_concurrency(
                ci_path,
                {
                    "concurrency": {
                        "group": "wrong",
                        "cancel-in-progress": validator.CI_CANCEL,
                    }
                },
            )
        self.assertIn(
            "unexpected concurrency group 'wrong'", str(ctx.exception)
        )

        with self.assertRaises(WorkflowValidationError) as ctx:
            validator.validate_workflow_concurrency(
                ci_path,
                {
                    "concurrency": {
                        "group": validator.CI_GROUP,
                        "cancel-in-progress": True,
                    }
                },
            )
        self.assertIn("must cancel only pull_request runs", str(ctx.exception))
        self.assertIn("got True", str(ctx.exception))
        self.assertIn(repr(validator.CI_CANCEL), str(ctx.exception))

    def test_workflow_concurrency_non_reusable_and_reusable(self) -> None:
        sched_path = Path(".github/workflows/update.yml")
        validator.validate_workflow_concurrency(
            sched_path,
            {
                True: {"schedule": [{"cron": "0 0 * * *"}]},
                "concurrency": {
                    "group": "update",
                    "cancel-in-progress": False,
                },
            },
        )

        with self.assertRaises(WorkflowValidationError) as ctx:
            validator.validate_workflow_concurrency(
                sched_path, {True: {"schedule": []}}
            )
        self.assertIn("must declare top-level concurrency", str(ctx.exception))

        with self.assertRaises(WorkflowValidationError) as ctx:
            validator.validate_workflow_concurrency(
                sched_path,
                {
                    True: {"schedule": []},
                    "concurrency": {
                        "group": "update",
                        "cancel-in-progress": True,
                    },
                },
            )
        self.assertIn("must set cancel-in-progress: false", str(ctx.exception))

        # Reusable workflows (both string "on" and YAML 1.1 boolean True key)
        # do not require top-level concurrency.
        validator.validate_workflow_concurrency(
            Path(".github/workflows/reusable.yml"),
            {True: {"workflow_call": None}},
        )
        validator.validate_workflow_concurrency(
            Path(".github/workflows/reusable.yml"),
            {"on": {"workflow_call": None}},
        )

    def test_workflow_jobs_timeout_and_steps(self) -> None:
        wf_path = Path(".github/workflows/reusable.yml")
        validator.validate_workflow_jobs(
            wf_path,
            {
                "jobs": {
                    "call": {"uses": "./.github/workflows/other.yml"},
                    "build": {
                        "timeout-minutes": 15,
                        "steps": [{"run": "echo ok"}],
                    },
                }
            },
            self.tmp_dir,
        )

        with self.assertRaises(WorkflowValidationError) as ctx:
            validator.validate_workflow_jobs(
                wf_path, {"jobs": ["bad"]}, self.tmp_dir
            )
        self.assertIn("jobs must be a YAML mapping", str(ctx.exception))

        for bad_timeout in (None, True, False, 0, -5, "15"):
            with self.assertRaises(WorkflowValidationError) as ctx:
                validator.validate_workflow_jobs(
                    wf_path,
                    {
                        "jobs": {
                            "build": {
                                "timeout-minutes": bad_timeout,
                                "steps": [{"run": "echo ok"}],
                            }
                        }
                    },
                    self.tmp_dir,
                )
            self.assertIn(
                "must set timeout-minutes to a positive integer",
                str(ctx.exception),
            )

        # Workflow-level and job-level env satisfy lint.sh base ref check.
        validator.validate_workflow_jobs(
            wf_path,
            {
                "env": {"EBUILD_REVISION_BASE_REF": "HEAD"},
                "jobs": {
                    "build": {
                        "timeout-minutes": 15,
                        "steps": [{"run": "./lint.sh"}],
                    }
                },
            },
            self.tmp_dir,
        )
        validator.validate_workflow_jobs(
            wf_path,
            {
                "jobs": {
                    "build": {
                        "timeout-minutes": 15,
                        "env": {"EBUILD_REVISION_BASE_REF": "origin/main"},
                        "steps": [{"run": "./lint.sh"}],
                    }
                }
            },
            self.tmp_dir,
        )
        with self.assertRaises(WorkflowValidationError) as ctx:
            validator.validate_workflow_jobs(
                wf_path,
                {
                    "jobs": {
                        "build": {
                            "timeout-minutes": 15,
                            "steps": [{"run": "./lint.sh"}],
                        }
                    }
                },
                self.tmp_dir,
            )
        self.assertIn("EBUILD_REVISION_BASE_REF", str(ctx.exception))

    def test_validate_workflows_and_actions_files(self) -> None:
        wf_dir = self.tmp_dir / ".github" / "workflows"
        wf_dir.mkdir(parents=True)
        with self.assertRaises(WorkflowValidationError) as ctx:
            validator.validate_workflows(self.tmp_dir, self.yaml_mod)
        self.assertEqual(
            str(ctx.exception), "ERROR: No workflow YAML files found"
        )

        bad_wf = wf_dir / "bad.yml"
        bad_wf.write_text("- not-a-mapping\n", encoding="utf-8")
        with self.assertRaises(WorkflowValidationError) as ctx:
            validator.validate_workflows(self.tmp_dir, self.yaml_mod)
        self.assertIn("did not parse to a YAML mapping", str(ctx.exception))

        bad_wf.unlink()
        good_wf = wf_dir / "reusable.yml"
        good_wf.write_text(
            "name: Reusable\n"
            "on:\n"
            "  workflow_call:\n"
            "jobs:\n"
            "  run:\n"
            "    runs-on: ubuntu-26.04\n"
            "    timeout-minutes: 10\n"
            "    steps:\n"
            "      - run: echo ok\n",
            encoding="utf-8",
        )
        self.assertEqual(
            validator.validate_workflows(self.tmp_dir, self.yaml_mod),
            [good_wf],
        )

        # Missing actions dir returns empty list.
        self.assertEqual(
            validator.validate_actions(self.tmp_dir, self.yaml_mod), []
        )

        actions_dir = self.tmp_dir / ".github" / "actions"
        actions_dir.mkdir()
        with self.assertRaises(WorkflowValidationError) as ctx:
            validator.validate_actions(self.tmp_dir, self.yaml_mod)
        self.assertEqual(
            str(ctx.exception), "ERROR: No composite action YAML files found"
        )

        act_dir = actions_dir / "demo"
        act_dir.mkdir()
        act_file = act_dir / "action.yml"
        act_file.write_text("- bad\n", encoding="utf-8")
        with self.assertRaises(WorkflowValidationError) as ctx:
            validator.validate_actions(self.tmp_dir, self.yaml_mod)
        self.assertIn("did not parse to a YAML mapping", str(ctx.exception))

        act_file.write_text("name: Demo\nruns: bad\n", encoding="utf-8")
        with self.assertRaises(WorkflowValidationError) as ctx:
            validator.validate_actions(self.tmp_dir, self.yaml_mod)
        self.assertIn("runs must be a YAML mapping", str(ctx.exception))

        act_file.write_text(
            "name: Demo\n"
            "runs:\n"
            "  using: composite\n"
            "  steps:\n"
            "    - shell: bash\n"
            "      run: echo ok\n",
            encoding="utf-8",
        )
        self.assertEqual(
            validator.validate_actions(self.tmp_dir, self.yaml_mod),
            [act_file],
        )

    def test_main_success_and_error_exit(self) -> None:
        wf_dir = self.tmp_dir / ".github" / "workflows"
        wf_dir.mkdir(parents=True)
        (wf_dir / "reusable.yml").write_text(
            "name: Reusable\n"
            "on:\n"
            "  workflow_call:\n"
            "jobs:\n"
            "  run:\n"
            "    runs-on: ubuntu-26.04\n"
            "    timeout-minutes: 10\n"
            "    steps:\n"
            "      - run: echo ok\n",
            encoding="utf-8",
        )
        stdout = io.StringIO()
        with contextlib.redirect_stdout(stdout):
            rc = validator.main(
                ["check-workflow-yaml.py", str(self.tmp_dir)]
            )
        self.assertEqual(rc, 0)
        self.assertEqual(
            stdout.getvalue().strip(), "Validated 1 workflow YAML files."
        )

        act_dir = self.tmp_dir / ".github" / "actions" / "demo"
        act_dir.mkdir(parents=True)
        (act_dir / "action.yml").write_text(
            "name: Demo\n"
            "runs:\n"
            "  using: composite\n"
            "  steps:\n"
            "    - shell: bash\n"
            "      run: echo ok\n",
            encoding="utf-8",
        )
        stdout = io.StringIO()
        with contextlib.redirect_stdout(stdout):
            rc = validator.main(
                ["check-workflow-yaml.py", str(self.tmp_dir)]
            )
        self.assertEqual(rc, 0)
        self.assertEqual(
            stdout.getvalue().strip(),
            "Validated 1 workflow and 1 action YAML files.",
        )

        with self.assertRaises(SystemExit) as ctx:
            validator.main(
                ["check-workflow-yaml.py", str(self.tmp_dir / "nope")]
            )
        self.assertIn(
            "ERROR: Root directory does not exist:", str(ctx.exception)
        )


if __name__ == "__main__":
    unittest.main()
