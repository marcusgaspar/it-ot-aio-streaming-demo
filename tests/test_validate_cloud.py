"""Offline regressions for command isolation, pagination and the readiness exit contract."""

from contextlib import redirect_stdout
from io import StringIO
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

from tools import validate_environment as validation


class CloudValidationTests(unittest.TestCase):
    def test_cli_uses_explicit_subscription_without_dynamic_extension_install(self):
        config = validation.Config({"SUBSCRIPTION_ID": "test-subscription"})
        with patch.object(validation.shutil, "which", return_value="test-az"), \
                patch.object(validation.subprocess, "run", return_value=subprocess.CompletedProcess([], 0, '{"state":"Enabled"}')) as runner:
            result = validation.az(config, "account", "show")
        self.assertEqual(result, {"state": "Enabled"})
        args, kwargs = runner.call_args
        self.assertEqual(args[0][:3], ("test-az", "account", "show"))
        self.assertIn("test-subscription", args[0])
        self.assertNotIn("set", args[0])
        self.assertEqual(kwargs["env"]["AZURE_EXTENSION_USE_DYNAMIC_INSTALL"], "no")

    def test_default_timeout_allows_azure_command_taking_more_than_thirty_seconds(self):
        config = validation.Config({"SUBSCRIPTION_ID": "test-subscription"})

        def slow_command(command, **kwargs):
            if kwargs["timeout"] < 60:
                raise subprocess.TimeoutExpired(command, kwargs["timeout"])
            return subprocess.CompletedProcess(command, 0, '{"connectivityStatus":"Connected"}')

        with patch.object(validation.shutil, "which", return_value="test-az"), \
                patch.object(validation.subprocess, "run", side_effect=slow_command) as runner:
            result = validation.az(config, "connectedk8s", "show")
        self.assertEqual(result["connectivityStatus"], "Connected")
        runner.assert_called_once()

    def test_timeout_remains_failure_and_redacts_partial_stderr_without_retrying(self):
        config = validation.Config({"SUBSCRIPTION_ID": "test-subscription"}, timeout=7)
        results = []
        secret = "test-only-private-token"
        timeout = subprocess.TimeoutExpired("test-az", 7, stderr=f"Bearer {secret}".encode())
        with patch.dict(os.environ, {"APIM_BEARER_TOKEN": secret}), redirect_stdout(StringIO()), \
                patch.object(validation.shutil, "which", return_value="test-az"), \
                patch.object(validation.subprocess, "run", side_effect=timeout) as runner:
            passed = validation.check(results, "Arc", lambda: str(validation.az(config, "connectedk8s", "show")))
        self.assertFalse(passed)
        self.assertEqual(validation.exit_code(results), 1)
        self.assertIn("limite local de 7s", results[0].detail)
        self.assertIn("nao validado", results[0].detail)
        self.assertIn("[REDACTED]", results[0].detail)
        self.assertNotIn(secret, results[0].detail)
        self.assertEqual(runner.call_args.kwargs["timeout"], 7)
        runner.assert_called_once()

    def test_timeout_without_stderr_is_not_a_resource_health_verdict(self):
        with patch.object(validation.shutil, "which", return_value="test-az"), \
                patch.object(validation.subprocess, "run", side_effect=subprocess.TimeoutExpired("test-az", 8)):
            with self.assertRaisesRegex(validation.CheckFailure, "nao comprova indisponibilidade"):
                validation.run(validation.Config({}, timeout=8), "az", "version")

    def test_real_process_timeout_preserves_partial_stderr(self):
        script = ("import sys, time; "
                  "print('timeout-diagnostic', file=sys.stderr, flush=True); time.sleep(5)")
        with self.assertRaisesRegex(validation.CheckFailure, "timeout-diagnostic"):
            validation.run(validation.Config({}, timeout=1), sys.executable, "-c", script)

    def test_fabric_pagination_includes_workspace_on_second_page(self):
        config = validation.Config({})
        with patch.object(validation, "rest", side_effect=[
            {"value": [], "continuationUri": validation.FABRIC_API + "/workspaces?continuationToken=next"},
            {"value": [{"displayName": "ws-test", "id": "workspace"}]},
        ]):
            rows = validation.fabric_list(config, "workspaces")
        self.assertEqual(validation.named(rows, "ws-test", "displayName")["id"], "workspace")

    def test_partial_or_unsafe_pagination_is_not_treated_as_complete(self):
        for page in (
            {"value": [], "continuationToken": "not-returned-as-a-uri"},
            {"value": [], "continuationUri": "https://unrelated.invalid/workspaces"},
        ):
            with self.subTest(page=page), patch.object(validation, "rest", return_value=page):
                with self.assertRaises(validation.CheckFailure):
                    validation.fabric_list(validation.Config({}), "workspaces")

    def test_failure_is_persisted_and_secrets_are_redacted_before_json_encoding(self):
        results = []
        with redirect_stdout(StringIO()):
            validation.check(results, "VM", lambda: validation.expect_field({"state": "Stopped"}, "state", "Running"))
        self.assertEqual(validation.exit_code(results), 1)
        secret = 'secret"with-json-escaping'
        results.append(validation.Result("APIM", "WARN", secret))
        with tempfile.TemporaryDirectory() as directory, patch.dict(os.environ, {"APIM_SUBSCRIPTION_KEY": secret}):
            report, log = validation.save_report(Path(directory), "test", "cloud", results)
            payload = json.loads(report.read_text(encoding="utf-8"))
            self.assertEqual(payload["exit_code"], 1)
            self.assertEqual(payload["counts"], {"FAIL": 1, "WARN": 1})
            self.assertEqual(payload["checks"][-1]["detail"], "[REDACTED]")
            self.assertNotIn(secret, log.read_text(encoding="utf-8"))

    def test_warn_is_incomplete_not_green_and_empty_run_is_failure(self):
        self.assertEqual(validation.exit_code([validation.Result("APIM", "WARN", "key missing")]), 2)
        self.assertEqual(validation.exit_code([]), 1)

    def test_scoped_run_persists_report_without_calling_other_scopes(self):
        with tempfile.TemporaryDirectory() as directory:
            environment = {"LOG_DIR": directory, "COMPANY": "test", "SUBSCRIPTION_ID": "test", "PKG_ROOT": directory}
            with patch.dict(os.environ, environment, clear=True), redirect_stdout(StringIO()), \
                    patch.object(validation, "required_tools", return_value="az"), \
                    patch.object(validation, "azure_session", return_value="authenticated"), \
                    patch.object(validation, "cloud") as cloud, patch.object(validation, "fabric") as fabric, \
                    patch.object(validation, "edge", side_effect=lambda config, results: validation.record(
                        results, "APIM", "WARN", "key missing")) as edge:
                code = validation.main(["--scope", "edge", "--timeout", "180"])
            self.assertEqual(code, 2)
            edge.assert_called_once()
            self.assertEqual(edge.call_args.args[0].timeout, 180)
            cloud.assert_not_called()
            fabric.assert_not_called()
            report = json.loads(next(Path(directory).glob("*.json")).read_text(encoding="utf-8"))
            self.assertEqual(report["overall"], "INCOMPLETE")
            self.assertTrue(report["manual_checks"])

    def test_expired_azure_session_stops_before_reading_any_resources(self):
        with tempfile.TemporaryDirectory() as directory:
            environment = {"LOG_DIR": directory, "COMPANY": "test", "SUBSCRIPTION_ID": "test", "PKG_ROOT": directory}
            with patch.dict(os.environ, environment, clear=True), redirect_stdout(StringIO()), \
                    patch.object(validation, "required_tools", return_value="az"), \
                    patch.object(validation, "azure_session", side_effect=validation.CheckFailure("expired session")), \
                    patch.object(validation, "cloud") as cloud, patch.object(validation, "edge") as edge, \
                    patch.object(validation, "fabric") as fabric:
                code = validation.main([])
            self.assertEqual(code, 1)
            cloud.assert_not_called()
            edge.assert_not_called()
            fabric.assert_not_called()
            self.assertEqual(json.loads(next(Path(directory).glob("*.json")).read_text())["exit_code"], 1)


class LauncherTests(unittest.TestCase):
    def test_bash_inputs_use_lf_without_utf8_bom(self):
        root = Path(__file__).resolve().parents[1]
        for parts in (("tools", "validate-env.sh"), ("tools", "jit-access.sh"), ("infra", "00-env.sh"),
                      ("lib", "common.sh"), ("config", "demo.env")):
            relative = Path(*parts)
            with self.subTest(path=relative):
                data = (root / relative).read_bytes()
                self.assertEqual(data.count(b"\r"), 0, f"{relative}: Bash/Linux requires LF, not CRLF.")
                self.assertFalse(data.startswith(b"\xef\xbb\xbf"), f"{relative}: unexpected UTF-8 BOM.")

    def run_launcher(self, root: Path, local_company=None, terminal_company=None):
        source = Path(__file__).resolve().parents[1] / "tools" / "validate-env.sh"
        (root / "tools").mkdir()
        (root / "config").mkdir()
        (root / "infra").mkdir()
        shutil.copyfile(source, root / "tools" / "validate-env.sh")
        (root / "config" / "demo.env").write_text('COMPANY="${COMPANY:-test}"\n', encoding="utf-8")
        if local_company is not None:
            (root / "config" / "demo.local.env").write_text(
                f'COMPANY="${{COMPANY:-{local_company}}}"\n', encoding="utf-8")
        (root / "infra" / "00-env.sh").write_text(
            'export PKG_ROOT="$ROOT"\nexport STATE_DIR="$ROOT/.state/$COMPANY"\n'
            'export LOG_DIR="$ROOT/logs/$COMPANY"\nexport KUBECONFIG_FILE="$STATE_DIR/kubeconfig"\n'
            'export PKI_DIR="$STATE_DIR/pki"\nexport SSH_PRIVATE_KEY="$ROOT/test key"\n', encoding="utf-8")
        (root / "tools" / "validate_environment.py").write_text(
            "import json, os\nprint(json.dumps({key: os.environ[key] for key in "
            "('PKG_ROOT', 'STATE_DIR', 'KUBECONFIG_FILE', 'SSH_PRIVATE_KEY')}))\n", encoding="utf-8")
        launcher = root / "tools" / "validate-env.sh"
        environment = dict(os.environ, PYTHON="python" if os.name == "nt" else sys.executable)
        environment.pop("SUFFIX", None)
        environment.pop("COMPANY", None)
        if terminal_company is not None:
            environment["COMPANY"] = terminal_company
        if os.name == "nt":
            bash = Path(r"C:\Program Files\Git\bin\bash.exe")
            if not bash.is_file():
                self.skipTest("Git Bash nao disponivel para o teste do launcher Windows.")
            command = [str(bash), "--noprofile", "--norc", "-c", 'exec bash "$(cygpath -u "$1")"', "_", str(launcher)]
        else:
            bash_path = shutil.which("bash")
            if not bash_path:
                self.skipTest("Bash nao disponivel para o teste do launcher.")
            command = [bash_path, str(launcher)]
        return subprocess.run(command, env=environment, capture_output=True, text=True, timeout=15, check=False)

    def test_missing_suffix_never_creates_a_new_deployment_state(self):
        with tempfile.TemporaryDirectory(prefix="aio validation ") as directory:
            root = Path(directory)
            result = self.run_launcher(root)
            self.assertEqual(result.returncode, 2, result.stderr)
            self.assertIn("nao gera outro sufixo", result.stderr)
            self.assertFalse((root / ".state").exists())

    def test_existing_state_and_paths_with_spaces_reach_python_in_native_format(self):
        with tempfile.TemporaryDirectory(prefix="aio validation ") as directory:
            root = Path(directory)
            state = root / ".state" / "test"
            state.mkdir(parents=True)
            (state / "suffix").write_text("abc12", encoding="utf-8")
            result = self.run_launcher(root)
            self.assertEqual(result.returncode, 0, result.stderr)
            values = json.loads(result.stdout)
            self.assertEqual(Path(values["PKG_ROOT"]), root)
            self.assertEqual(Path(values["STATE_DIR"]), state)
            self.assertEqual(Path(values["KUBECONFIG_FILE"]), state / "kubeconfig")
            self.assertEqual(Path(values["SSH_PRIVATE_KEY"]), root / "test key")

    def test_local_configuration_selects_existing_state_before_public_defaults(self):
        with tempfile.TemporaryDirectory(prefix="aio validation ") as directory:
            root = Path(directory)
            state = root / ".state" / "localdemo"
            state.mkdir(parents=True)
            (state / "suffix").write_text("abc12", encoding="utf-8")
            result = self.run_launcher(root, local_company="localdemo")
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual(Path(json.loads(result.stdout)["STATE_DIR"]), state)

    def test_terminal_company_keeps_priority_over_local_and_public_defaults(self):
        with tempfile.TemporaryDirectory(prefix="aio validation ") as directory:
            root = Path(directory)
            state = root / ".state" / "terminaldemo"
            state.mkdir(parents=True)
            (state / "suffix").write_text("abc12", encoding="utf-8")
            result = self.run_launcher(root, local_company="localdemo", terminal_company="terminaldemo")
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual(Path(json.loads(result.stdout)["STATE_DIR"]), state)


if __name__ == "__main__":
    unittest.main()
