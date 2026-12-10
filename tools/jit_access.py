"""Build and verify JIT initiate payloads without creating or editing security policies."""

from __future__ import annotations

import argparse
from dataclasses import dataclass
from datetime import datetime, timedelta, timezone
import ipaddress
import json
import os
from pathlib import Path
import re
import sys

# No GoF pattern applies: this is validation and transformation of existing policy data.
@dataclass(frozen=True)
class JitConfig:
    subscription: str
    resource_group: str
    vm_names: tuple[str, str, str]
    source_ip: str
    hours: int = 3
    expose_edge_ports: bool = True
    ssh_only: bool = False


def require(condition: bool, message: str) -> None:
    if not condition:
        raise ValueError(message)


def object_data(value: object) -> dict[str, object]:
    if not isinstance(value, dict):
        raise ValueError("Objeto JSON esperado no contrato JIT.")
    return dict(value)


def object_list(value: object) -> list[dict[str, object]]:
    if not isinstance(value, list):
        raise ValueError("Lista JSON esperada no contrato JIT.")
    return [object_data(item) for item in value]


def source_network(value: object) -> ipaddress.IPv4Network:
    if not isinstance(value, str):
        raise ValueError("IP de origem ausente ou invalido.")
    network = ipaddress.ip_network(value, strict=True)
    if not isinstance(network, ipaddress.IPv4Network) or network.prefixlen != 32:
        raise ValueError("A origem deve ser um unico IPv4 ou /32; intervalos amplos nao sao permitidos.")
    require(not network.network_address.is_unspecified and not network.network_address.is_multicast
            and not network.network_address.is_loopback, "Endereco IPv4 de origem nao permitido.")
    return network


def duration_seconds(value: object) -> float:
    match = re.fullmatch(r"P(?:(\d+)D)?(?:T(?:(\d+)H)?(?:(\d+)M)?(?:(\d+(?:\.\d+)?)S)?)?", str(value))
    if match is None:
        raise ValueError(f"Duracao ISO 8601 nao suportada: {value!r}.")
    days, hours, minutes, seconds = (float(part or 0) for part in match.groups())
    return days * 86400 + hours * 3600 + minutes * 60 + seconds


def allowed_source(rule: dict[str, object], source: ipaddress.IPv4Network) -> bool:
    prefixes = rule.get("allowedSourceAddressPrefixes")
    require(prefixes is None or rule.get("allowedSourceAddressPrefix") is None,
            "Politica com os dois campos de origem preenchidos.")
    if prefixes is None:
        prefixes = [rule.get("allowedSourceAddressPrefix")]
    if not isinstance(prefixes, list) or not prefixes:
        raise ValueError("Politica sem origens permitidas validas.")
    for prefix in prefixes:
        if prefix == "*":
            return True
        if not isinstance(prefix, str):
            raise ValueError("Origem da politica nao e um IP/CIDR valido.")
        permitted = ipaddress.ip_network(prefix, strict=False)
        if permitted.version == 4 and source.network_address in permitted:
            return True
    return False


def build_plan(config: JitConfig, policies: object, virtual_machines: list[dict[str, object]],
               now: datetime | None = None) -> list[dict[str, object]]:
    require(1 <= config.hours <= 24, "A janela deve ser de 1 a 24 horas.")
    require(len(set(config.vm_names)) == 3, "Esperadas tres VMs distintas.")
    source = source_network(config.source_ip)
    root = f"/subscriptions/{config.subscription}/resourceGroups/{config.resource_group}"
    policy_pattern = (re.escape(root) + r"/providers/Microsoft\.Security/locations/[a-z0-9]+/"
                      r"jitNetworkAccessPolicies/[a-z0-9][a-z0-9_.()-]*")
    end = ((now or datetime.now(timezone.utc)) + timedelta(hours=config.hours)).replace(microsecond=0)
    require(end.tzinfo is not None, "O relogio deve informar fuso horario.")
    expires = end.astimezone(timezone.utc).isoformat().replace("+00:00", "Z")
    policy_rows = object_list(policies)
    plan: dict[str, dict[str, object]] = {}
    for index, name in enumerate(config.vm_names):
        vm_id = f"{root}/providers/Microsoft.Compute/virtualMachines/{name}"
        found_vms = [vm for vm in virtual_machines if str(vm.get("id", "")).casefold() == vm_id.casefold()]
        require(len(found_vms) == 1, f"VM {name} nao encontrada uma unica vez no resource group configurado.")
        candidates: list[tuple[dict[str, object], dict[str, object]]] = []
        for policy in policy_rows:
            # Azure CLI flattens ARM properties; REST-shaped fixtures keep the envelope.
            settings = object_data(policy["properties"]) if "properties" in policy else policy
            for vm in object_list(settings.get("virtualMachines")):
                if str(vm.get("id", "")).casefold() == vm_id.casefold():
                    candidates.append((policy, vm))
        require(len(candidates) == 1, f"{name}: esperada uma politica JIT existente; encontradas {len(candidates)}. Nenhuma sera criada.")
        policy, vm_rule = candidates[0]
        policy_id = str(policy.get("id", ""))
        require(re.fullmatch(policy_pattern, policy_id, re.IGNORECASE) is not None,
                f"{name}: ID da politica fora do resource group/assinatura esperados.")
        require(not vm_rule.get("publicIpAddress"), f"{name}: politica com Azure Firewall fora do escopo deste lab NSG.")
        required_ports = [22]
        if index == 1 and not config.ssh_only:
            required_ports += [6443]
            if config.expose_edge_ports:
                required_ports += [8883, 8080]
        requested_ports: list[dict[str, object]] = []
        rules = object_list(vm_rule.get("ports"))
        for port in required_ports:
            matches = [rule for rule in rules if rule.get("number") == port]
            require(len(matches) == 1, f"{name}: TCP/{port} ausente/ambiguo na politica JIT. Configure no portal ou use --ports ssh-only se apropriado.")
            rule = matches[0]
            require(str(rule.get("protocol", "")).upper() in ("TCP", "*"), f"{name}: porta {port} nao permite TCP.")
            require(config.hours * 3600 <= duration_seconds(rule.get("maxRequestAccessDuration")),
                    f"{name}: {config.hours}h excede o maximo JIT da porta {port}; use --hours menor.")
            require(allowed_source(rule, source), f"{name}: origem /32 nao permitida pela politica na porta {port}.")
            requested_ports.append({"number": port, "allowedSourceAddressPrefix": str(source), "endTimeUtc": expires})
        if policy_id not in plan:
            plan[policy_id] = {"virtualMachines": [], "justification": "Pre-demo environment validation"}
        request_vms = plan[policy_id]["virtualMachines"]
        if not isinstance(request_vms, list):
            raise ValueError("Plano JIT invalido.")
        request_vms.append({"id": str(found_vms[0]["id"]), "ports": requested_ports})
    return [{"policy_id": policy_id, "body": body} for policy_id, body in plan.items()]


def instant(value: object) -> datetime:
    normalized = re.sub(r"(\.\d{6})\d+", r"\1", str(value).replace("Z", "+00:00"))
    result = datetime.fromisoformat(normalized)
    require(result.tzinfo is not None, "Timestamp JIT sem fuso horario.")
    return result


def verify_response(request: object, response: object) -> None:
    requested = object_list(object_data(request).get("virtualMachines"))
    returned = object_list(object_data(response).get("virtualMachines"))
    require(len(returned) == len(requested), "Resposta JIT incompleta: numero de VMs difere do pedido.")
    for vm in requested:
        matches = [entry for entry in returned if str(entry.get("id")).casefold() == str(vm.get("id")).casefold()]
        require(len(matches) == 1, "Resposta JIT sem a VM solicitada ou com VM duplicada.")
        actual_ports = object_list(matches[0].get("ports"))
        expected_ports = object_list(vm.get("ports"))
        require(len(actual_ports) == len(expected_ports), "Resposta JIT incompleta: portas diferem do pedido.")
        for port in expected_ports:
            matches_ports = [entry for entry in actual_ports if entry.get("number") == port.get("number")]
            require(len(matches_ports) == 1, "Porta solicitada ausente/duplicada na resposta JIT.")
            actual = matches_ports[0]
            require(actual.get("status") in ("Initiated", "Initiating"), f"Pedido JIT nao aceito: status={actual.get('status')!r}.")
            prefixes = actual.get("allowedSourceAddressPrefixes")
            actual_source = actual.get("allowedSourceAddressPrefix")
            if prefixes is not None:
                require(actual_source is None, "Resposta JIT com os dois campos de origem preenchidos.")
                if not isinstance(prefixes, list) or len(prefixes) != 1:
                    raise ValueError("Resposta JIT com origens extras.")
                actual_source = prefixes[0]
            require(source_network(actual_source) == source_network(port.get("allowedSourceAddressPrefix")),
                    "Origem concedida difere do /32 solicitado.")
            actual_end = instant(actual.get("endTimeUtc"))
            require(abs((actual_end - instant(port.get("endTimeUtc"))).total_seconds()) <= 5,
                    "Prazo retornado pelo JIT difere do pedido.")
            require(actual_end > datetime.now(timezone.utc), "Pedido JIT ja expirou.")


def read_json(path: Path) -> object:
    return json.loads(path.read_text(encoding="utf-8-sig"))


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest="command", required=True)
    plan_parser = commands.add_parser("plan")
    plan_parser.add_argument("--directory", type=Path, required=True)
    plan_parser.add_argument("--source-ip", required=True)
    plan_parser.add_argument("--hours", type=int, default=3)
    plan_parser.add_argument("--ports", choices=("validation", "ssh-only"), default="validation")
    verify_parser = commands.add_parser("verify")
    verify_parser.add_argument("--request", type=Path, required=True)
    verify_parser.add_argument("--response", type=Path, required=True)
    args = parser.parse_args(argv)
    try:
        if args.command == "verify":
            verify_response(read_json(args.request), read_json(args.response))
            print("OK: API JIT aceitou as VMs, portas, origem /32 e prazo solicitados; politicas preservadas.")
            return 0
        names = (os.environ["VM_SIM"], os.environ["VM_AIO"], os.environ["VM_CLIENT"])
        require(os.environ["EXPOSE_EDGE_PORTS"] in ("true", "false"), "EXPOSE_EDGE_PORTS deve ser true ou false.")
        config = JitConfig(os.environ["SUBSCRIPTION_ID"], os.environ["RG_AIO"], names,
                           args.source_ip, args.hours, os.environ["EXPOSE_EDGE_PORTS"] == "true", args.ports == "ssh-only")
        directory = args.directory
        vms = [object_data(read_json(directory / f"{role}.json")) for role in ("sim", "aio", "client")]
        plan = build_plan(config, read_json(directory / "policies.json"), vms)
        manifest: list[str] = []
        for index, entry in enumerate(plan):
            policy_id = str(entry["policy_id"])
            body = object_data(entry["body"])
            (directory / f"request-{index}.json").write_text(json.dumps(body), encoding="utf-8", newline="\n")
            manifest.append(f"{index}\t{policy_id}\n")
            for vm in object_list(body["virtualMachines"]):
                ports = object_list(vm["ports"])
                print(f"PLANO: {str(vm['id']).rsplit('/', 1)[-1]} | politica {policy_id.rsplit('/', 1)[-1]} | "
                      f"TCP {','.join(str(port['number']) for port in ports)} | origem {ports[0]['allowedSourceAddressPrefix']} | "
                      f"ate {ports[0]['endTimeUtc']}")
        (directory / "requests.tsv").write_text("".join(manifest), encoding="utf-8", newline="\n")
        return 0
    except (ValueError, OSError, KeyError) as error:
        print(f"ERRO: {error}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    raise SystemExit(main())
