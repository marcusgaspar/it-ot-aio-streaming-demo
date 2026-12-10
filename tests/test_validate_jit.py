"""JIT payload and launcher regressions. All Azure CLI operations below are simulated."""

import copy
from dataclasses import replace
from datetime import datetime, timezone
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest

from tools import jit_access as jit


SUBSCRIPTION = "00000000-0000-0000-0000-000000000001"
GROUP = "rg-labdemo-aio"
ROOT_ID = f"/subscriptions/{SUBSCRIPTION}/resourceGroups/{GROUP}"
VM_NAMES = ("vm-labdemo-ot-sim", "vm-labdemo-aio-01", "vm-labdemo-client")
CONFIG = jit.JitConfig(SUBSCRIPTION, GROUP, VM_NAMES, "203.0.113.10")


def fixtures():
    vms = [{"id": f"{ROOT_ID}/providers/Microsoft.Compute/virtualMachines/{name}", "name": name} for name in VM_NAMES]

    def rule(vm, ports):
        return {"id": vm["id"], "ports": [
            {"number": port, "protocol": "TCP", "allowedSourceAddressPrefix": "*", "maxRequestAccessDuration": "PT3H"}
            for port in ports]}

    policies = [
        {"id": f"{ROOT_ID}/providers/Microsoft.Security/locations/centralus/jitNetworkAccessPolicies/shared",
         "virtualMachines": [rule(vms[0], [22]), rule(vms[1], [22, 6443, 8883, 8080]),
                             rule({"id": ROOT_ID + "/providers/Microsoft.Compute/virtualMachines/unrelated"}, [22])]},
        {"id": f"{ROOT_ID}/providers/Microsoft.Security/locations/eastus/jitNetworkAccessPolicies/client",
         "properties": {"virtualMachines": [rule(vms[2], [22])]}}
    ]
    return vms, policies


class JitPlanTests(unittest.TestCase):
    def test_only_three_target_vms_are_requested_and_shared_policy_is_preserved(self):
        vms, policies = fixtures()
        original = copy.deepcopy(policies)
        plan = jit.build_plan(CONFIG, policies, vms)
        self.assertEqual(policies, original)
        self.assertEqual(len(plan), 2)
        requested = [vm for entry in plan for vm in entry["body"]["virtualMachines"]]
        self.assertEqual({vm["id"] for vm in requested}, {vm["id"] for vm in vms})
        aio = next(vm for vm in requested if vm["id"] == vms[1]["id"])
        self.assertEqual([port["number"] for port in aio["ports"]], [22, 6443, 8883, 8080])
        self.assertTrue(all(port["allowedSourceAddressPrefix"] == "203.0.113.10/32"
                            for vm in requested for port in vm["ports"]))

    def test_disabled_edge_exposure_and_ssh_only_never_request_extra_ports(self):
        vms, policies = fixtures()
        for config, expected in ((replace(CONFIG, expose_edge_ports=False), {22, 6443}),
                                 (replace(CONFIG, ssh_only=True), {22})):
            with self.subTest(config=config):
                plan = jit.build_plan(config, policies, vms)
                self.assertEqual({port["number"] for entry in plan
                                  for vm in entry["body"]["virtualMachines"] for port in vm["ports"]}, expected)

    def test_missing_port_missing_policy_and_duplicate_policy_fail_preflight(self):
        vms, policies = fixtures()
        cases = []
        missing_port = copy.deepcopy(policies)
        missing_port[0]["virtualMachines"][1]["ports"].pop(1)
        cases.append(missing_port)
        cases.append(policies[:1])
        cases.append(policies + [copy.deepcopy(policies[0])])
        for case in cases:
            with self.subTest(case=case):
                with self.assertRaises(ValueError):
                    jit.build_plan(CONFIG, case, vms)

    def test_duration_source_and_protocol_restrictions_cannot_be_bypassed(self):
        vms, policies = fixtures()
        for field, value in (("maxRequestAccessDuration", "PT2H"), ("allowedSourceAddressPrefix", "198.51.100.0/24"),
                             ("protocol", "UDP")):
            with self.subTest(field=field):
                restricted = copy.deepcopy(policies)
                restricted[0]["virtualMachines"][0]["ports"][0][field] = value
                with self.assertRaises(ValueError):
                    jit.build_plan(CONFIG, restricted, vms)
        for source in ("*", "0.0.0.0/0", "203.0.113.0/24", "127.0.0.1", "::1"):
            with self.subTest(source=source):
                with self.assertRaises(ValueError):
                    jit.build_plan(replace(CONFIG, source_ip=source), policies, vms)
        self.assertEqual(jit.duration_seconds("P1D"), 86400)
        self.assertEqual(jit.duration_seconds("PT180M"), 10800)

    def test_policy_id_cannot_redirect_request_outside_the_target_resource_group(self):
        vms, policies = fixtures()
        policies[0]["id"] = policies[0]["id"].replace(GROUP, "rg-other")
        with self.assertRaisesRegex(ValueError, "fora do resource group"):
            jit.build_plan(CONFIG, policies, vms)

    def test_source_arrays_work_but_conflicting_or_extra_response_sources_are_rejected(self):
        vms, policies = fixtures()
        rule = policies[0]["virtualMachines"][0]["ports"][0]
        rule.pop("allowedSourceAddressPrefix")
        rule["allowedSourceAddressPrefixes"] = ["203.0.113.0/24"]
        body = jit.build_plan(CONFIG, policies, vms)[0]["body"]
        response = copy.deepcopy(body)
        for vm in response["virtualMachines"]:
            for port in vm["ports"]:
                port["status"] = "Initiated"
                port["allowedSourceAddressPrefixes"] = [port.pop("allowedSourceAddressPrefix")]
        jit.verify_response(body, response)
        response["virtualMachines"][0]["ports"][0]["allowedSourceAddressPrefixes"].append("198.51.100.1")
        with self.assertRaisesRegex(ValueError, "origens extras"):
            jit.verify_response(body, response)
        rule["allowedSourceAddressPrefix"] = "*"
        with self.assertRaisesRegex(ValueError, "dois campos"):
            jit.build_plan(CONFIG, policies, vms)

    def test_three_hour_expiry_is_utc_and_request_response_is_verified(self):
        vms, policies = fixtures()
        now = datetime.now(timezone.utc).replace(microsecond=0)
        body = jit.build_plan(CONFIG, policies, vms, now)[0]["body"]
        response = copy.deepcopy(body)
        for vm in response["virtualMachines"]:
            for port in vm["ports"]:
                self.assertEqual((jit.instant(port["endTimeUtc"]) - now).total_seconds(), 10800)
                port["status"] = "Initiated"
        jit.verify_response(body, response)
        response["virtualMachines"][0]["ports"][0]["status"] = "Revoked"
        with self.assertRaisesRegex(ValueError, "nao aceito"):
            jit.verify_response(body, response)
        response["virtualMachines"][0]["ports"][0]["status"] = "Initiating"
        response["virtualMachines"][0]["ports"][0]["allowedSourceAddressPrefix"] = "203.0.113.0/24"
        with self.assertRaises(ValueError):
            jit.verify_response(body, response)


FAKE_AZ = r'''
import json, os, sys
from pathlib import Path
root = Path(os.environ["JIT_FIXTURE"])
args = sys.argv[1:]
with (root / "calls.jsonl").open("a", encoding="utf-8") as log:
    log.write(json.dumps(args) + "\n")
def argument(name):
    return args[args.index(name) + 1]
if args[:2] == ["account", "show"]:
    print(os.environ["SUBSCRIPTION_ID"])
elif args[:2] == ["vm", "show"]:
    rows = json.loads((root / "vms.json").read_text())
    print(json.dumps(next(row for row in rows if row["name"] == argument("-n"))))
elif args[:3] == ["security", "jit-policy", "list"]:
    print((root / "policies.json").read_text())
elif args[0] == "rest" and argument("--method") == "post":
    if "/initiate?api-version=2020-01-01" not in argument("--url"):
        raise SystemExit("Unexpected endpoint")
    response = json.loads(argument("--body"))
    for vm in response["virtualMachines"]:
        for port in vm["ports"]:
            port["status"] = "Initiated"
    print(json.dumps(response))
else:
    raise SystemExit("Unexpected Azure command: " + repr(args))
'''


class JitLauncherTests(unittest.TestCase):
    def execute(self, directory: Path, policies, *arguments):
        root = Path(__file__).resolve().parents[1]
        for name in ("tools", "lib", "infra", "bin"):
            (directory / name).mkdir()
        for relative in (Path("tools") / "jit-access.sh", Path("tools") / "jit_access.py", Path("lib") / "common.sh"):
            shutil.copyfile(root / relative, directory / relative)
        environment_script = (
            'export PKG_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"\n'
            'source "$PKG_ROOT/lib/common.sh"\n'
            f'export SUBSCRIPTION_ID={SUBSCRIPTION} COMPANY=labdemo LOCATION=eastus RG_AIO={GROUP}\n'
            f'export VM_SIM={VM_NAMES[0]} VM_AIO={VM_NAMES[1]} VM_CLIENT={VM_NAMES[2]}\n'
            'export EXPOSE_EDGE_PORTS=true LOG_DIR="$PKG_ROOT/logs"\n'
        )
        (directory / "infra" / "00-env.sh").write_text(environment_script, encoding="utf-8", newline="\n")
        vms, _ = fixtures()
        (directory / "vms.json").write_text(json.dumps(vms), encoding="utf-8")
        (directory / "policies.json").write_text(json.dumps(policies), encoding="utf-8")
        (directory / "fake_az.py").write_text(FAKE_AZ, encoding="utf-8")
        stub = directory / "bin" / "az"
        stub.write_text('#!/usr/bin/env bash\nexec "$PYTHON" "$JIT_FAKE_AZ" "$@"\n', encoding="utf-8", newline="\n")
        stub.chmod(0o755)
        environment = dict(os.environ, PYTHON="python" if os.name == "nt" else sys.executable,
                           JIT_FIXTURE=str(directory), JIT_FAKE_AZ=str(directory / "fake_az.py"))
        environment.pop("_LOG_TEED", None)
        environment.pop("LOG_FILE", None)
        script = directory / "tools" / "jit-access.sh"
        if os.name == "nt":
            bash = Path(r"C:\Program Files\Git\bin\bash.exe")
            if not bash.is_file():
                self.skipTest("Git Bash indisponivel.")
            command = [str(bash), "--noprofile", "--norc", "-c",
                       'export PATH="$(cygpath -u "$1"):$PATH"; shift; script=$(cygpath -u "$1"); shift; exec bash "$script" "$@"',
                       "_", str(directory / "bin"), str(script)]
        else:
            bash = shutil.which("bash")
            if not bash:
                self.skipTest("Bash indisponivel.")
            environment["PATH"] = str(directory / "bin") + os.pathsep + environment.get("PATH", "")
            command = [bash, str(script)]
        result = subprocess.run([*command, "--source-ip", "203.0.113.10", *arguments],
                                env=environment, capture_output=True, text=True, timeout=30, check=False)
        calls_path = directory / "calls.jsonl"
        calls = [json.loads(line) for line in calls_path.read_text(encoding="utf-8").splitlines()] if calls_path.exists() else []
        return result, calls

    def test_launcher_requests_three_vms_without_writing_policy_or_touching_other_vms(self):
        _, policies = fixtures()
        with tempfile.TemporaryDirectory(prefix="jit validation ") as directory:
            result, calls = self.execute(Path(directory), policies)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        requests = [call for call in calls if call[0] == "rest"]
        self.assertEqual(len(requests), 2)
        bodies = [json.loads(call[call.index("--body") + 1]) for call in requests]
        self.assertEqual(sum(len(body["virtualMachines"]) for body in bodies), 3)
        self.assertTrue(all(call[call.index("--method") + 1] == "post" for call in requests))
        self.assertNotIn("put", [word for call in calls for word in call])
        self.assertIn("politicas preservadas", result.stdout)

    def test_dry_run_never_sends_an_initiate_request(self):
        _, policies = fixtures()
        with tempfile.TemporaryDirectory(prefix="jit validation ") as directory:
            result, calls = self.execute(Path(directory), policies, "--dry-run")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertFalse(any(call[0] == "rest" for call in calls))
        self.assertEqual(result.stdout.count("PLANO:"), 3)

    def test_missing_last_vm_policy_sends_no_partial_requests(self):
        _, policies = fixtures()
        with tempfile.TemporaryDirectory(prefix="jit validation ") as directory:
            result, calls = self.execute(Path(directory), policies[:1])
        self.assertNotEqual(result.returncode, 0)
        self.assertFalse(any(call[0] == "rest" for call in calls))
        self.assertIn("Nenhuma sera criada", result.stderr + result.stdout)


if __name__ == "__main__":
    unittest.main()
