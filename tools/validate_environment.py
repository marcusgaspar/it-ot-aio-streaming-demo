"""Read-only pre-demo checks; run through validate-env.sh to load the deployed environment."""

from __future__ import annotations

import argparse
from collections import Counter
from collections.abc import Callable, Iterator, Mapping
from contextlib import contextmanager
from dataclasses import asdict, dataclass
from datetime import datetime, timezone
from http.client import HTTPConnection, HTTPException
import json
import os
from pathlib import Path
import re
import shutil
import socket
import ssl
import subprocess
import sys
import tempfile
import time
from typing import Literal
from urllib.parse import urlencode, urlsplit
import uuid

# No GoF pattern applies: independent probes operate on plain configuration and result data.
Status = Literal["PASS", "FAIL", "WARN"]
FABRIC_API = "https://api.fabric.microsoft.com/v1"
AIO_API_VERSION = "2025-10-01"
DEFAULT_TIMEOUT_SECONDS = 120
ASSETS = ("britador01", "transportador02")
HUBS = ("uns-raw", "uns-ctx", "uns-agg", "uns-evt", "uns-quarantine", "uns-canary")
MANUAL_CHECKS = (
    "Portal Fabric: conferir filtros, regras do Activator, entrega no Teams e blocos do dashboard.",
    "Lakehouse: conferir conteudo e atualizacao da tabela raw; a API abaixo so comprova sua existencia.",
    "Operations experience: conferir endpoint OPC UA saudavel e as duas cadencias dos datasets.",
    "Grafana/Log Analytics: conferir renderizacao dos paineis e logs recentes; extensao Succeeded nao comprova chegada de logs.",
    "Os testes de queda, replay, lacunas, carga e publicacao invalida pertencem aos cenarios; nao sao executados aqui.",
)


class CheckFailure(RuntimeError):
    """A check could not establish its required postcondition."""


@dataclass(frozen=True)
class Config:
    values: Mapping[str, str]
    timeout: int = DEFAULT_TIMEOUT_SECONDS
    max_age: int = 120
    aggregate_max_age: int = 300
    observe_seconds: int = 30
    max_disk_percent: int = 85


@dataclass(frozen=True)
class Result:
    name: str
    status: Status
    detail: str


def env(config: Config, name: str) -> str:
    value = config.values.get(name, "")
    if not value:
        raise CheckFailure(f"Variavel {name} ausente; execute pelo launcher tools/validate-env.sh.")
    return value


def obj(value: object) -> dict[str, object]:
    if not isinstance(value, dict) or not all(isinstance(key, str) for key in value):
        raise CheckFailure("Resposta JSON nao e um objeto com chaves de texto.")
    return dict(value)


def array(value: object) -> list[object]:
    if not isinstance(value, list):
        raise CheckFailure("Resposta JSON nao contem a lista esperada.")
    return list(value)


def items(value: object) -> list[dict[str, object]]:
    return [obj(item) for item in array(value)]


def text(value: object) -> str:
    if not isinstance(value, str) or not value:
        raise CheckFailure("Campo de texto obrigatorio vazio ou invalido.")
    return value


def number(value: object) -> int:
    if isinstance(value, bool) or not isinstance(value, int):
        raise CheckFailure(f"Contador inteiro esperado, recebido {value!r}.")
    return value


def require(condition: bool, message: str) -> None:
    if not condition:
        raise CheckFailure(message)


def redact(message: str) -> str:
    for name in ("APIM_SUBSCRIPTION_KEY", "APIM_BEARER_TOKEN"):
        secret = os.environ.get(name)
        if secret:
            message = message.replace(secret, "[REDACTED]")
    return re.sub(
        r"(?i)(Bearer\s+|SharedAccessKey=|Ocp-Apim-Subscription-Key[\"':=\s]+)([^\s;\"']+)",
        r"\1[REDACTED]", message,
    )


def record(results: list[Result], name: str, status: Status, detail: str) -> None:
    result = Result(name, status, redact(detail).replace("\r", " ").replace("\n", " ")[:1200])
    results.append(result)
    print(f"[{datetime.now():%Y-%m-%d %H:%M:%S}] {status:4} | {name} | {result.detail}", flush=True)


def check(results: list[Result], name: str, action: Callable[[], str], failure: Status = "FAIL") -> bool:
    print(f"[{datetime.now():%Y-%m-%d %H:%M:%S}]   -> Verificando {name}", flush=True)
    try:
        detail = action()
    except (CheckFailure, OSError, subprocess.SubprocessError, ValueError, HTTPException) as error:
        record(results, name, failure, str(error))
        return False
    record(results, name, "PASS", detail)
    return True


def run(config: Config, *args: str) -> str:
    executable = shutil.which(args[0])
    require(executable is not None, f"Ferramenta {args[0]} nao encontrada.")
    command = (text(executable), *args[1:])
    if os.name == "nt" and args[0] == "az" and Path(text(executable)).suffix.lower() in (".cmd", ".bat"):
        directory = Path(text(executable)).parent
        candidates = (directory.parent / "python.exe", directory / "python.exe")
        cli_python = next((path for path in candidates if path.is_file()), None)
        require(cli_python is not None, "Python do Azure CLI Windows nao encontrado; use o Azure CLI no Linux/WSL.")
        command = (str(cli_python), "-I", "-B", "-m", "azure.cli", *args[1:])
    process_env = dict(os.environ)
    process_env["AZURE_EXTENSION_USE_DYNAMIC_INSTALL"] = "no"
    try:
        completed = subprocess.run(
            command, capture_output=True, text=True, timeout=config.timeout, env=process_env, check=False,
        )
    except subprocess.TimeoutExpired as error:
        stderr = error.stderr or ""
        if isinstance(stderr, bytes):
            stderr = stderr.decode("utf-8", errors="replace")
        message = (f"{args[0]} excedeu o limite local de {config.timeout}s. Estado do recurso nao validado; "
                   "isso nao comprova indisponibilidade. Ajuste --timeout se necessario.")
        if stderr.strip():
            message += f" Saida de erro parcial: {redact(stderr.strip())[:700]}"
        raise CheckFailure(message) from None
    if completed.returncode:
        detail = completed.stderr.strip() or completed.stdout.strip()
        raise CheckFailure(f"{args[0]} rc={completed.returncode}: {redact(detail)[:900]}")
    return completed.stdout.strip()


def az(config: Config, *args: str) -> object:
    output = run(config, "az", *args, "--subscription", env(config, "SUBSCRIPTION_ID"),
                 "--only-show-errors", "--output", "json")
    return json.loads(output)


def rest(config: Config, url: str, resource: str, body: dict[str, object] | None = None) -> object:
    args = ["rest", "--method", "get" if body is None else "post",
            "--url", url, "--resource", resource]
    if body is not None:
        args.extend(("--body", json.dumps(body)))
    return az(config, *args)


def fabric_list(config: Config, path: str) -> list[dict[str, object]]:
    url = f"{FABRIC_API}/{path}"
    output: list[dict[str, object]] = []
    seen: set[str] = set()
    while url:
        require(url not in seen and len(seen) < 100, "Paginacao do Fabric repetida ou excessiva.")
        require(urlsplit(url).netloc == "api.fabric.microsoft.com" and urlsplit(url).scheme == "https",
                "URI de continuacao do Fabric fora do endpoint esperado.")
        seen.add(url)
        page = obj(rest(config, url, "https://api.fabric.microsoft.com"))
        output.extend(items(page.get("value")))
        next_url = page.get("continuationUri")
        if next_url:
            url = text(next_url)
        else:
            require(not page.get("continuationToken"), "Fabric retornou token sem URI de continuacao; lista incompleta.")
            url = ""
    return output


def named(rows: list[dict[str, object]], name: str, key: str = "name") -> dict[str, object]:
    found = [row for row in rows if row.get(key) == name]
    require(len(found) == 1, f"Esperado um objeto {name}; encontrados {len(found)}.")
    return found[0]


def required_tools(*names: str) -> str:
    missing = [name for name in names if shutil.which(name) is None]
    require(not missing, f"Ferramentas ausentes: {', '.join(missing)}; nenhuma instalacao automatica foi feita.")
    return ", ".join(names)


def azure_session(config: Config) -> str:
    account = obj(az(config, "account", "show"))
    require(text(account.get("id")).lower() == env(config, "SUBSCRIPTION_ID").lower(),
            "Assinatura retornada difere da configuracao.")
    require(account.get("state") == "Enabled", "Assinatura nao esta Enabled.")
    return "Sessao autenticada na assinatura configurada; nenhuma troca de assinatura."


def successful(value: object, field: str = "provisioningState") -> str:
    state = obj(value).get(field)
    require(state == "Succeeded", f"{field}={state!r}; esperado Succeeded.")
    return f"{field}=Succeeded"


def cloud(config: Config, results: list[Result]) -> None:
    rg_aio, rg_cloud = env(config, "RG_AIO"), env(config, "RG_CLOUD")
    for key in ("VM_SIM", "VM_AIO", "VM_CLIENT"):
        vm = env(config, key)

        def vm_running(vm: str = vm) -> str:
            view = obj(az(config, "vm", "get-instance-view", "-g", rg_aio, "-n", vm))
            statuses = items(obj(view.get("instanceView")).get("statuses"))
            require(any(item.get("code") == "PowerState/running" for item in statuses), "VM nao esta running.")
            return "PowerState/running"

        check(results, f"F2 VM {vm}", vm_running)

    check(results, "F6 Arc conectado", lambda: expect_field(
        az(config, "connectedk8s", "show", "-g", rg_aio, "-n", env(config, "CLUSTER")),
        "connectivityStatus", "Connected"))
    check(results, "F7 instancia AIO", lambda: successful(obj(az(
        config, "iot", "ops", "show", "-g", rg_aio, "-n", env(config, "AIO_INST"))).get("properties")))
    check(results, "F14 APIM provisionado", lambda: successful(az(
        config, "apim", "show", "-g", rg_cloud, "-n", env(config, "APIM_NAME"))))
    check(results, "F15 capacidade Fabric ativa", lambda: expect_field(
        az(config, "fabric", "capacity", "show", "-g", rg_cloud, "--capacity-name", env(config, "FABRIC_CAPACITY")),
        "state", "Active"))

    def base_resources() -> str:
        expected = (("ST_SR", "microsoft.storage/storageaccounts"),
                    ("ACR_NAME", "microsoft.containerregistry/registries"),
                    ("SR_NAME", "microsoft.deviceregistry/schemaregistries"),
                    ("LAW_NAME", "microsoft.operationalinsights/workspaces"),
                    ("AMW_NAME", "microsoft.monitor/accounts"),
                    ("GRAFANA_NAME", "microsoft.dashboard/grafana"))
        resources = items(az(config, "resource", "list", "-g", rg_cloud))
        for key, resource_type in expected:
            row = named(resources, env(config, key))
            require(text(row.get("type")).lower() == resource_type, f"Tipo incorreto de {key}.")
        successful(obj(az(config, "keyvault", "show", "-g", rg_aio, "-n", env(config, "KV_NAME"))).get("properties"))
        return "Storage, ACR, schema registry, Log Analytics, Monitor, Grafana presentes; Key Vault Succeeded."

    check(results, "F4 recursos-base", base_resources)

    def nsg_baseline() -> str:
        rules = items(az(config, "network", "nsg", "rule", "list", "-g", rg_aio, "--nsg-name", env(config, "NSG_AIO")))
        blocked = [text(row.get("name")) for row in rules
                   if text(row.get("name")).startswith("DEMO") and row.get("access") == "Deny"]
        require(not blocked, f"Bloqueios de cenario ainda ativos: {', '.join(blocked)}.")
        return "Nenhuma regra DEMO de bloqueio ativa."

    check(results, "F1 baseline de rede", nsg_baseline)

    def extensions() -> str:
        rows = items(az(config, "k8s-extension", "list", "-g", rg_aio,
                        "-c", env(config, "CLUSTER"), "-t", "connectedClusters"))
        for extension_type in ("microsoft.certmanagement", "microsoft.azure.secretstore", "microsoft.iotoperations",
                               "microsoft.azuremonitor.containers.metrics", "microsoft.azuremonitor.containers"):
            matches = [row for row in rows if str(row.get("extensionType")).lower() == extension_type]
            require(len(matches) == 1, f"Extensao {extension_type} ausente ou ambigua.")
            successful(matches[0])
        return "Bootstrap, AIO, Prometheus e Container Insights Succeeded."

    check(results, "F7/F12 extensoes do cluster", extensions)

    def event_hubs() -> str:
        namespace = obj(az(config, "eventhubs", "namespace", "show", "-g", rg_cloud, "-n", env(config, "EH_NS")))
        successful(namespace)
        rows = items(az(config, "eventhubs", "eventhub", "list", "-g", rg_cloud, "--namespace-name", env(config, "EH_NS")))
        for hub in HUBS:
            require(number(named(rows, hub).get("partitionCount")) == 4, f"{hub}: esperado 4 particoes.")
            groups = items(az(config, "eventhubs", "eventhub", "consumer-group", "list", "-g", rg_cloud,
                              "--namespace-name", env(config, "EH_NS"), "--eventhub-name", hub))
            for group in ("fabric-es", "py-consumer", "spark-nb"):
                named(groups, group)
        policy = obj(az(config, "eventhubs", "namespace", "authorization-rule", "show", "-g", rg_cloud,
                        "--namespace-name", env(config, "EH_NS"), "-n", "fabric-listen"))
        require(policy.get("rights") == ["Listen"], "fabric-listen deve ter somente Listen.")
        return "6 hubs, 4 particoes por hub, 18 consumer groups e politica somente Listen; nenhuma chave lida."

    check(results, "F4 Event Hubs", event_hubs)

    def pipelines() -> str:
        base = (f"https://management.azure.com/subscriptions/{env(config, 'SUBSCRIPTION_ID')}"
                f"/resourceGroups/{rg_aio}/providers/Microsoft.IoTOperations/instances/{env(config, 'AIO_INST')}")
        for profile, collection, names in (
            ("pf-stateless", "dataflowGraphs", ("dfg-q-britador01", "dfg-q-transportador02")),
            ("pf-stateful", "dataflowGraphs", ("dfg-agg-britador01", "dfg-throttle-loadgen")),
            ("pf-cloud", "dataflows", tuple(f"df-{kind}-to-eh" for kind in ("raw", "ctx", "agg", "evt", "quarantine", "canary"))),
        ):
            payload = obj(rest(config, f"{base}/dataflowProfiles/{profile}/{collection}?api-version={AIO_API_VERSION}",
                               "https://management.azure.com/"))
            for name in names:
                row = named(items(payload.get("value")), name)
                require(obj(row.get("properties")).get("mode") == "Enabled", f"{name} nao esta Enabled.")
        endpoint = obj(rest(config, f"{base}/dataflowEndpoints/ep-eventhubs?api-version={AIO_API_VERSION}", "https://management.azure.com/"))
        text(endpoint.get("id"))
        return "4 graphs e 6 data flows Enabled nos tres perfis; endpoint ep-eventhubs presente."

    check(results, "F11 pipeline configurado", pipelines)

    def contracts() -> str:
        for schema in ("britador-raw", "transportador-raw", "uns-ctx"):
            version = obj(az(config, "iot", "ops", "schema", "version", "show", "-n", "1",
                             "--schema", schema, "--registry", env(config, "SR_NAME"), "-g", rg_cloud))
            text(version.get("id"))
        return "Versao 1 dos tres contratos encontrada no schema registry."

    check(results, "F11 contratos versionados", contracts)

    def opc_asset() -> str:
        asset = obj(az(config, "iot", "ops", "ns", "asset", "show", "-n", "britador01",
                       "-g", rg_aio, "--instance", env(config, "AIO_INST")))
        properties = obj(asset.get("properties"))
        for dataset in ("critico", "lento"):
            named(items(properties.get("datasets")), dataset)
        named(items(properties.get("eventGroups")), "alarmes")
        return "Asset britador01 com datasets critico/lento e grupo alarmes; saude efetiva pelo dado no Fabric."

    check(results, "F10 asset OPC UA configurado", opc_asset)

    def prometheus() -> str:
        resource_id = (f"/subscriptions/{env(config, 'SUBSCRIPTION_ID')}/resourceGroups/{rg_cloud}"
                       f"/providers/Microsoft.Monitor/accounts/{env(config, 'AMW_NAME')}")
        account = obj(az(config, "resource", "show", "--ids", resource_id, "--api-version", "2023-04-03"))
        endpoint = text(obj(obj(account.get("properties")).get("metrics")).get("prometheusQueryEndpoint")).rstrip("/")
        require(urlsplit(endpoint).scheme == "https", "Endpoint Prometheus nao e HTTPS.")
        query_string = urlencode({"query": 'up{job="otel"}'})
        payload = obj(rest(config, f"{endpoint}/api/v1/query?{query_string}",
                           "https://prometheus.monitor.azure.com"))
        require(payload.get("status") == "success", "Consulta Prometheus nao retornou success.")
        series = items(obj(payload.get("data")).get("result"))
        healthy = 0
        for series_item in series:
            sample = array(series_item.get("value"))
            require(len(sample) == 2, "Amostra Prometheus invalida.")
            timestamp, value = float(str(sample[0])), float(str(sample[1]))
            if value == 1 and -5 <= time.time() - timestamp <= 180:
                healthy += 1
        require(healthy > 0, "Sem amostra recente up{job=\"otel\"}=1; confira scrape, OTLP e RBAC de leitura (F12).")
        return f"{healthy} series up{{job=\"otel\"}}=1 com amostra de ate 180s."

    check(results, "F12 scrape real do Prometheus", prometheus)


def expect_field(value: object, field: str, expected: object) -> str:
    actual = obj(value).get(field)
    require(actual == expected, f"{field}={actual!r}; esperado {expected!r}.")
    return f"{field}={expected}"


def kube(config: Config, namespace: str, kind: str) -> list[dict[str, object]]:
    payload = run(config, "kubectl", "--kubeconfig", env(config, "KUBECONFIG_FILE"),
                  f"--request-timeout={config.timeout}s", "-n", namespace, "get", kind, "-o", "json")
    return items(obj(json.loads(payload)).get("items"))


def ready_pods(rows: list[dict[str, object]]) -> str:
    require(bool(rows), "Namespace sem pods; nao e um resultado saudavel.")
    unhealthy: list[str] = []
    for row in rows:
        status = obj(row.get("status"))
        if status.get("phase") == "Succeeded":
            continue
        conditions = items(status.get("conditions", []))
        if (obj(row.get("metadata")).get("deletionTimestamp") or status.get("phase") != "Running"
                or not any(item.get("type") == "Ready" and item.get("status") == "True" for item in conditions)):
            unhealthy.append(text(obj(row.get("metadata")).get("name")))
    require(not unhealthy, f"Pods nao Ready ou terminando: {', '.join(unhealthy)}.")
    return f"{len(rows)} pods verificados; Jobs concluidos sao aceitos."


def ready_workloads(rows: list[dict[str, object]], required: tuple[str, ...] = ()) -> str:
    require(bool(rows), "Nenhum workload encontrado.")
    for name in required:
        require(any(obj(row.get("metadata")).get("name") == name for row in rows), f"Deployment {name} ausente.")
    for row in rows:
        spec, status = obj(row.get("spec")), obj(row.get("status", {}))
        desired = number(spec.get("replicas", 1))
        actual = number(status.get("readyReplicas", 0))
        name = text(obj(row.get("metadata")).get("name"))
        require(actual == desired, f"{name}: ready={actual}, desejado={desired}.")
        require(number(status.get("observedGeneration", 0)) >= number(obj(row.get("metadata")).get("generation")),
                f"{name}: controlador ainda nao observou a geracao atual.")
        if name == "loadgen":
            require(desired == 0, "loadgen deve estar com 0 replicas antes da demo.")
    return f"{len(rows)} workloads reconciliados; replicas desejadas=0 sao aceitas."


def vm_ip(config: Config, role: str) -> str:
    cached = config.values.get(f"IP_{role.upper()}")
    if cached:
        return cached
    vm = env(config, f"VM_{role.upper()}")
    return text(obj(az(config, "network", "public-ip", "show", "-g", env(config, "RG_AIO"), "-n", f"pip-{vm}")).get("ipAddress"))


def ssh(config: Config, role: str, command: str) -> str:
    return run(config, "ssh", "-i", env(config, "SSH_PRIVATE_KEY"), "-o", "BatchMode=yes",
               "-o", "StrictHostKeyChecking=yes", "-o", f"UserKnownHostsFile={env(config, 'STATE_DIR')}/known_hosts",
               "-o", "ConnectTimeout=10", f"{env(config, 'VM_USER')}@{vm_ip(config, role)}", command)


@contextmanager
def forward(config: Config, namespace: str, service: str, port: int) -> Iterator[int]:
    with tempfile.TemporaryDirectory(prefix="aio-validate-") as directory:
        output = Path(directory) / "port-forward.log"
        with output.open("w", encoding="utf-8") as stream:
            process = subprocess.Popen(
                ["kubectl", "--kubeconfig", env(config, "KUBECONFIG_FILE"), "-n", namespace,
                 "port-forward", "--address", "127.0.0.1", f"service/{service}", f":{port}"],
                stdout=stream, stderr=subprocess.STDOUT,
            )
            try:
                deadline = time.monotonic() + config.timeout
                while True:
                    message = output.read_text(encoding="utf-8")
                    match = re.search(r"Forwarding from 127\.0\.0\.1:(\d+)", message)
                    if match:
                        yield int(match.group(1))
                        break
                    if process.poll() is not None or time.monotonic() >= deadline:
                        raise CheckFailure(f"Port-forward nao ficou pronto: {message[:500]}")
                    time.sleep(0.1)
            finally:
                if process.poll() is None:
                    process.terminate()
                try:
                    process.wait(timeout=5)
                except subprocess.TimeoutExpired:
                    process.kill()
                    process.wait(timeout=5)


def http(config: Config, url: str, headers: dict[str, str] | None = None) -> tuple[int, bytes]:
    parsed = urlsplit(url)
    require(parsed.scheme == "http" and parsed.hostname == "127.0.0.1",
            "Probes HTTP com credenciais so podem usar o port-forward em loopback.")
    connection = HTTPConnection("127.0.0.1", parsed.port, timeout=config.timeout)
    path = (parsed.path or "/") + (f"?{parsed.query}" if parsed.query else "")
    try:
        connection.request("GET", path, headers={} if headers is None else headers)
        with connection.getresponse() as response:
            body = response.read(1_048_577)
            require(len(body) <= 1_048_576, "Resposta HTTP excede 1 MiB.")
            return response.status, body
    finally:
        connection.close()


def instant(value: object) -> datetime:
    # Kusto emits 100 ns fractions; Python 3.10 accepts millisecond/microsecond fractions.
    normalized = re.sub(r"\.(\d+)", lambda match: "." + match.group(1)[:6].ljust(6, "0"),
                        text(value).replace("Z", "+00:00"))
    timestamp = datetime.fromisoformat(normalized)
    require(timestamp.tzinfo is not None, "Timestamp sem fuso horario.")
    return timestamp


def fresh(value: object, maximum: int, now: datetime | None = None) -> str:
    age = ((now or datetime.now(timezone.utc)) - instant(value)).total_seconds()
    require(-5 <= age <= maximum, f"Timestamp fora da janela: idade={age:.1f}s; permitido -5..{maximum}s.")
    return f"idade={age:.1f}s"


def lkv_payload(config: Config, payload: object, asset: str) -> str:
    data = obj(payload)
    require(data.get("asset") == asset, f"LKV nao corresponde a {asset}.")
    require(bool(obj(data.get("measures"))), f"{asset}: measures vazio.")
    number(data.get("seq"))
    fresh(data.get("sourceTs"), config.max_age)
    return fresh(data.get("lkvUpdatedAt"), config.max_age)


def read_exact(stream: ssl.SSLSocket, length: int) -> bytes:
    output = bytearray()
    while len(output) < length:
        chunk = stream.recv(length - len(output))
        require(bool(chunk), "Broker encerrou a conexao antes do CONNACK.")
        output.extend(chunk)
    return bytes(output)


def load_balancer(config: Config, service: object, port: int) -> str:
    data = obj(service)
    spec = obj(data.get("spec"))
    require(spec.get("type") == "LoadBalancer", "Service nao e LoadBalancer.")
    require(any(item.get("port") == port for item in items(spec.get("ports"))), f"Service nao publica a porta {port}.")
    ingress = items(obj(obj(data.get("status")).get("loadBalancer")).get("ingress"))
    require(any(item.get("ip") == env(config, "AIO_NODE_IP") for item in ingress), "ServiceLB sem o IP privado do no AIO.")
    return text(obj(data.get("metadata")).get("name"))


def mqtt_connack(stream: ssl.SSLSocket) -> str:
    require(read_exact(stream, 1) == b"\x20", "Resposta nao e um MQTT CONNACK.")
    length = 0
    for index in range(4):
        digit = read_exact(stream, 1)[0]
        length += (digit & 127) * (128 ** index)
        if not digit & 128:
            break
    else:
        raise CheckFailure("Comprimento MQTT invalido.")
    require(3 <= length <= 65536, "Tamanho inesperado de CONNACK MQTT v5.")
    body = read_exact(stream, length)
    require(body[1] == 0, f"Broker recusou MQTT CONNECT: reason code 0x{body[1]:02x}.")
    return "TLS com validacao de CA/hostname, certificado cliente e MQTT v5 CONNACK=Success; nenhum publish."


def mqtt(config: Config, host: str, port: int) -> str:
    directory = Path(env(config, "PKI_DIR"))
    context = ssl.create_default_context(cafile=str(directory / "root-ca.crt"))
    context.load_cert_chain(str(directory / "corp-app-01-chain.crt"), str(directory / "corp-app-01.key"))
    client_id = f"validate-{uuid.uuid4().hex}".encode()
    body = b"\x00\x04MQTT\x05\x02\x00\x1e\x00" + len(client_id).to_bytes(2, "big") + client_id
    with socket.create_connection((host, port), timeout=config.timeout) as connection:
        with context.wrap_socket(connection, server_hostname=env(config, "MQTT_DNS")) as connection_tls:
            connection_tls.sendall(b"\x10" + bytes([len(body)]) + body)
            detail = mqtt_connack(connection_tls)
            connection_tls.sendall(b"\xe0\x00")
            return detail


def edge(config: Config, results: list[Result]) -> None:
    if not check(results, "Ferramentas da borda", lambda: required_tools("kubectl", "ssh", "openssl")):
        return
    nsk, demo = "azure-iot-operations", env(config, "DEMO_NS")

    def nodes() -> str:
        rows = kube(config, nsk, "nodes")
        require(len(rows) == 1, f"Esperado 1 no; encontrados {len(rows)}.")
        conditions = items(obj(rows[0].get("status")).get("conditions"))
        require(any(row.get("type") == "Ready" and row.get("status") == "True" for row in conditions), "No nao Ready.")
        for condition in ("DiskPressure", "MemoryPressure", "PIDPressure"):
            require(any(row.get("type") == condition and row.get("status") == "False" for row in conditions), f"No com {condition}.")
        return "1 no Ready, sem pressao de disco, memoria ou PIDs."

    check(results, "F5 no Kubernetes", nodes)
    for namespace in (nsk, demo, "azure-arc"):
        check(results, f"Pods {namespace}", lambda namespace=namespace: ready_pods(kube(config, namespace, "pods")))
    check(results, "F13/F14 deployments da demo", lambda: ready_workloads(
        kube(config, demo, "deployments"), ("spb-decoder", "canary-edge", "lkv-svc", "loadgen", "apim-gw-azure-api-management-gateway")))
    check(results, "F7 statefulsets do AIO", lambda: ready_workloads(kube(config, nsk, "statefulsets")))

    def pvcs() -> str:
        rows = kube(config, nsk, "pvc")
        require(bool(rows), "Nenhum PVC do broker encontrado.")
        require(all(obj(row.get("status")).get("phase") == "Bound" for row in rows), "Ha PVC nao Bound.")
        return f"{len(rows)} PVCs Bound; nenhum PVC de teste foi criado."

    check(results, "F7 persistencia do broker", pvcs)

    def suspended_job() -> str:
        rows = kube(config, demo, "jobs")
        row = next((row for row in rows if obj(row.get("metadata")).get("name") == "bad-publisher"), None)
        require(row is not None, "Job bad-publisher ausente.")
        require(obj(obj(row).get("spec")).get("suspend") is True, "bad-publisher nao esta suspenso; baseline da demo alterado.")
        return "bad-publisher suspenso, como esperado."

    check(results, "F13 publicador invalido inativo", suspended_job)

    def certificates() -> str:
        directory = Path(env(config, "PKI_DIR"))
        for leaf, intermediate in (("ot-spb-gw", "ot"), ("corp-app-01", "corp"),
                                   ("corp-app-02", "corp"), ("corp-app-03", "corp")):
            require((directory / f"{leaf}.key").is_file(), f"Chave local de {leaf} ausente.")
            run(config, "openssl", "verify", "-CAfile", str(directory / "root-ca.crt"),
                "-untrusted", str(directory / f"int-{intermediate}.crt"), str(directory / f"{leaf}.crt"))
        return "4 certificados cliente validos e encadeados a raiz; chaves nao impressas."

    check(results, "F3 certificados cliente", certificates)
    check(results, "F9 OPC PLC rodando", lambda: expect_output(
        ssh(config, "sim", "docker inspect --format '{{.State.Running}}' opcplc"), "true"))
    check(results, "F9 Sparkplug B ativo", lambda: expect_output(ssh(config, "sim", "systemctl is-active spb-gw"), "active"))
    for role in ("sim", "aio"):
        check(results, f"NTP {role}", lambda role=role: expect_output(
            ssh(config, role, "timedatectl show -p NTPSynchronized --value"), "yes"))

        def disk(role: str = role) -> str:
            lines = ssh(config, role, "df -Pk /").splitlines()
            require(len(lines) == 2, "Resposta de df inesperada.")
            used = int(lines[-1].split()[4].rstrip("%"))
            require(used < config.max_disk_percent, f"Disco {used}% ocupado; limite <{config.max_disk_percent}%.")
            return f"Disco raiz {used}% ocupado."

        check(results, f"Disco {role}", disk)
    if check(results, "F2 SSH da VM cliente", lambda: expect_output(ssh(config, "client", "printf ready"), "ready")):
        def client_config() -> str:
            output = ssh(config, "client", "if test -s \"$HOME/corp-app.env\"; then printf ready; else printf missing; fi")
            require(output == "ready", "corp-app.env ausente: conclua o F16 antes de usar os terminais da VM cliente nos cenarios.")
            return "corp-app.env presente; ferramentas interativas serao usadas nos cenarios."

        check(results, "F16 configuracao da VM cliente", client_config, failure="WARN")

    def backend() -> str:
        with forward(config, demo, "lkv-api", 80) as port:
            base = f"http://127.0.0.1:{port}"
            status, body = http(config, base + "/healthz")
            require(status == 200 and obj(json.loads(body)).get("ok") is True, f"Backend /healthz HTTP {status}.")
            for asset in ASSETS:
                status, body = http(config, base + f"/assets/{asset}/lastvalue")
                require(status == 200, f"Backend LKV {asset}: HTTP {status}; verifique ctx/state store (F11/F13).")
                lkv_payload(config, json.loads(body), asset)
        return "Healthz 200 e LKV dos dois ativos com seq, medidas e timestamps atuais."

    check(results, "F13 LKV/state store", backend)

    def broker() -> str:
        services = kube(config, nsk, "services")
        listener = next((row for row in services if obj(row.get("metadata")).get("name") == "lst-ext"), None)
        require(listener is not None, "Service lst-ext ausente.")
        load_balancer(config, listener, 8883)
        if env(config, "EXPOSE_EDGE_PORTS") == "true":
            return mqtt(config, vm_ip(config, "aio"), 8883)
        with forward(config, nsk, "lst-ext", 8883) as port:
            return mqtt(config, "127.0.0.1", port)

    check(results, "F8 conexao MQTT externa com mTLS", broker)

    def gateway() -> str:
        services = kube(config, demo, "services")
        matches = [row for row in services
                   if any(port.get("port") == 8080 for port in items(obj(row.get("spec")).get("ports")))]
        require(len(matches) == 1, f"Esperado um service na porta 8080; encontrados {len(matches)}.")
        service = load_balancer(config, matches[0], 8080)
        with forward(config, demo, service, 8080) as port:
            base = f"http://127.0.0.1:{port}/lkv/assets"
            status, _ = http(config, base + "/britador01/lastvalue")
            require(status == 401, f"APIM sem assinatura: HTTP {status}, esperado 401.")
            key = config.values.get("APIM_SUBSCRIPTION_KEY")
            if not key:
                record(results, "F14 APIM autenticado", "WARN",
                       "Defina APIM_SUBSCRIPTION_KEY para provar gateway -> backend. Nenhuma chave foi buscada automaticamente.")
                return "APIM sem credenciais retorna 401; teste autenticado pendente."
            headers = {"Ocp-Apim-Subscription-Key": key}
            if token := config.values.get("APIM_BEARER_TOKEN"):
                headers["Authorization"] = f"Bearer {token}"
            for asset in ASSETS:
                status, body = http(config, base + f"/{asset}/lastvalue", headers)
                require(status == 200, f"APIM autenticado {asset}: HTTP {status}; se JWT estiver aplicado, informe APIM_BEARER_TOKEN.")
                lkv_payload(config, json.loads(body), asset)
        return "401 sem assinatura; 200 e LKV atual dos dois ativos com credenciais, via port-forward TLS."

    check(results, "F14 APIM: conectividade e exigencia de assinatura", gateway)


def expect_output(actual: str, expected: str) -> str:
    require(actual == expected, f"Retorno {actual!r}; esperado {expected!r}.")
    return expected


def query_rows(value: object) -> list[dict[str, object]]:
    payload = obj(value)
    require(not payload.get("error") and not payload.get("Errors") and not payload.get("Exceptions")
            and not payload.get("HasErrors"),
            "Consulta KQL retornou erro ou resultado parcial.")
    tables = items(payload.get("Tables"))
    for table in tables:
        if table.get("TableName") == "QueryStatus" and table.get("Rows"):
            raise CheckFailure("Consulta KQL retornou QueryStatus; resultados parciais nao sao aprovados.")
    found: list[list[dict[str, object]]] = []
    for table in tables:
        columns = [text(column.get("ColumnName")) for column in items(table.get("Columns"))]
        if not {"Layer", "Asset", "Count", "Last", "Invalid", "Seq"}.issubset(columns):
            continue
        raw_rows = array(table.get("Rows"))
        output: list[dict[str, object]] = []
        for raw_row in raw_rows:
            row = array(raw_row)
            require(len(row) == len(columns), "Linha KQL truncada ou invalida.")
            output.append(dict(zip(columns, row)))
        found.append(output)
    require(len(found) == 1, "Consulta nao retornou uma unica tabela com as colunas de validacao.")
    return found[0]


def ingestion(config: Config, rows: list[dict[str, object]], results: list[Result]) -> None:
    for row in rows:
        check(results, f"F15 roteamento {row.get('Layer')}/{row.get('Asset')}", lambda row=row: routing_row(row))
    expected = (("raw", ASSETS[0]), ("raw", ASSETS[1]), ("ctx", ASSETS[0]), ("ctx", ASSETS[1]),
                ("agg", ASSETS[0]), ("canary", "edge"))
    for layer, asset in expected:
        def current(layer: str = layer, asset: str = asset) -> str:
            found = [row for row in rows if row.get("Layer") == layer and row.get("Asset") == asset]
            require(len(found) == 1, "Sem dados na janela de 15 min; verifique EH, publicacao, filtros e mapeamentos do F15.")
            require(number(found[0].get("Count")) > 0, "Tabela sem mensagens.")
            return fresh(found[0].get("Last"), config.aggregate_max_age if layer == "agg" else config.max_age)
        check(results, f"F15 dados atuais {layer}/{asset}", current)
    for layer in ("evt", "quarantine"):
        if not any(row.get("Layer") == layer for row in rows):
            record(results, f"F15 {layer}", "PASS", "Sem trafego recente; permitido antes dos cenarios. Rota nao exercitada.")


def routing_row(row: dict[str, object]) -> str:
    require(number(row.get("Invalid")) == 0, "Mensagens na tabela errada ou com contrato de topico invalido.")
    require(number(row.get("Count")) > 0, "Grupo de ingestao vazio.")
    return f"{row.get('Count')} mensagens na janela de 15 min; nenhuma viola o topico da tabela."


def canary_sample(rows: list[dict[str, object]]) -> dict[str, object]:
    return named([row for row in rows if row.get("Layer") == "canary"], "edge", "Asset")


def canary_advanced(first: dict[str, object], current: dict[str, object]) -> bool:
    return (number(current.get("Seq")) > number(first.get("Seq"))
            and instant(current.get("Last")) > instant(first.get("Last")))


def fabric(config: Config, results: list[Result]) -> None:
    try:
        workspace = named(fabric_list(config, "workspaces"), env(config, "FABRIC_WS"), "displayName")
        workspace_id = text(workspace.get("id"))
        rows = fabric_list(config, f"workspaces/{workspace_id}/items")
    except (CheckFailure, OSError, subprocess.SubprocessError, ValueError, HTTPException) as error:
        record(results, "F15 acesso ao workspace Fabric", "FAIL", str(error))
        return
    record(results, "F15 acesso ao workspace Fabric", "PASS", "Workspace e lista completa de itens acessiveis.")
    for key, kind in (("FABRIC_EVENTHOUSE", "Eventhouse"), ("FABRIC_LAKEHOUSE", "Lakehouse"),
                      ("FABRIC_EVENTSTREAM", "Eventstream"), ("FABRIC_DASHBOARD", "KQLDashboard")):
        check(results, f"F15 item {kind}", lambda key=key, kind=kind: expect_field(
            named(rows, env(config, key), "displayName"), "type", kind))
    check(results, "F15 Activator presente", lambda: text(named(
        rows, f"act-{env(config, 'COMPANY')}-ot", "displayName").get("id")) and
        "Item presente; regras e entrega no Teams exigem verificacao no portal.")

    def lakehouse_tables() -> str:
        lakehouse = named(rows, env(config, "FABRIC_LAKEHOUSE"), "displayName")
        tables = obj(rest(config, f"{FABRIC_API}/workspaces/{workspace_id}/lakehouses/{text(lakehouse.get('id'))}/tables",
                          "https://api.fabric.microsoft.com"))
        require(bool(items(tables.get("data"))), "Lakehouse sem tabelas; confira o segundo destino de s-raw.")
        return "Lakehouse tem tabela(s); frescor e conteudo sao checagens manuais."

    check(results, "F15 tabela no Lakehouse", lakehouse_tables)
    try:
        eventhouse = named(rows, env(config, "FABRIC_EVENTHOUSE"), "displayName")
        detail = obj(rest(config, f"{FABRIC_API}/workspaces/{workspace_id}/eventhouses/{text(eventhouse.get('id'))}",
                          "https://api.fabric.microsoft.com"))
        uri = text(obj(detail.get("properties")).get("queryServiceUri")).rstrip("/")
        require(urlsplit(uri).scheme == "https" and
                text(urlsplit(uri).hostname).endswith(".kusto.fabric.microsoft.com"), "URI KQL inesperado; consulta cancelada.")
        query = (Path(env(config, "PKG_ROOT")) / "fabric" / "04-validate.kql").read_text(encoding="utf-8")

        def execute() -> list[dict[str, object]]:
            return query_rows(rest(config, f"{uri}/v1/rest/query", uri,
                                   {"db": env(config, "FABRIC_KQLDB"), "csl": query}))

        first = execute()
    except (CheckFailure, OSError, subprocess.SubprocessError, ValueError) as error:
        record(results, "F15 consulta de ingestao", "FAIL", str(error))
        return
    record(results, "F15 consulta de ingestao", "PASS", "Consulta das seis tabelas executada sem resultado parcial.")
    ingestion(config, first, results)

    def canary_advances() -> str:
        initial = canary_sample(first)
        deadline = time.monotonic() + config.observe_seconds
        while time.monotonic() < deadline:
            time.sleep(min(5, max(0, deadline - time.monotonic())))
            current = canary_sample(execute())
            if canary_advanced(initial, current):
                fresh(current.get("Last"), config.max_age)
                return "Seq e sourceTs avancaram entre consultas; caminho borda -> EH -> Fabric ativo."
        raise CheckFailure(f"Canario nao avancou em {config.observe_seconds}s; aumente --observe-seconds se o batching exigir.")

    check(results, "F15 canario em movimento", canary_advances)


def exit_code(results: list[Result]) -> int:
    if not results or any(result.status == "FAIL" for result in results):
        return 1
    return 2 if any(result.status == "WARN" for result in results) else 0


def save_report(directory: Path, company: str, scope: str, results: list[Result]) -> tuple[Path, Path]:
    directory.mkdir(parents=True, exist_ok=True)
    stem = f"{datetime.now(timezone.utc):%Y%m%d-%H%M%S}-{os.getpid()}-validate-{scope}"
    json_path, log_path = directory / f"{stem}.json", directory / f"{stem}.log"
    code = exit_code(results)
    payload = {
        "generated_at": datetime.now(timezone.utc).isoformat(), "company": company, "scope": scope,
        "exit_code": code, "overall": ("PASS" if code == 0 else "FAIL" if code == 1 else "INCOMPLETE"),
        "counts": dict(Counter(result.status for result in results)),
        "checks": [asdict(Result(redact(result.name), result.status, redact(result.detail))) for result in results],
        "manual_checks": list(MANUAL_CHECKS),
    }
    json_path.write_text(json.dumps(payload, indent=2, ensure_ascii=True) + "\n", encoding="utf-8")
    log_path.write_text(redact("\n".join(f"{r.status} | {r.name} | {r.detail}" for r in results))
                        + f"\nEXIT_CODE={code}\n", encoding="utf-8")
    return json_path, log_path


def positive(value: str) -> int:
    result = int(value)
    if result <= 0:
        raise argparse.ArgumentTypeError("Use um inteiro positivo.")
    return result


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Checagens pre-demo F1-F15, somente leitura. Use o launcher Bash.")
    parser.add_argument("--scope", choices=("all", "cloud", "edge", "fabric"), default="all")
    parser.add_argument("--timeout", type=positive, default=DEFAULT_TIMEOUT_SECONDS,
                        help=f"Timeout por comando/requisicao em segundos (padrao: {DEFAULT_TIMEOUT_SECONDS}).")
    parser.add_argument("--max-age-seconds", type=positive, default=120, help="Frescor de raw/ctx/canario/LKV (s).")
    parser.add_argument("--aggregate-max-age-seconds", type=positive, default=300, help="Frescor de agg (s).")
    parser.add_argument("--observe-seconds", type=positive, default=30, help="Janela para observar avanco do canario (s).")
    parser.add_argument("--max-disk-percent", type=positive, default=85, help="Ocupacao do disco deve ser menor que este percentual.")
    args = parser.parse_args(argv)
    if max(args.max_age_seconds, args.aggregate_max_age_seconds) > 900 or args.max_disk_percent > 100:
        parser.error("Frescor deve ser <=900s (janela KQL de 15 min); disco deve ser <=100%.")
    config = Config(dict(os.environ), args.timeout, args.max_age_seconds, args.aggregate_max_age_seconds,
                    args.observe_seconds, args.max_disk_percent)
    results: list[Result] = []
    os.umask(0o077)
    if not all(config.values.get(key) for key in ("LOG_DIR", "COMPANY", "SUBSCRIPTION_ID", "PKG_ROOT")):
        print("ERRO: carregue o ambiente com bash tools/validate-env.sh.", file=sys.stderr)
        return 2
    if check(results, "Ferramentas da estacao", lambda: required_tools("az")) and check(
            results, "Sessao Azure", lambda: azure_session(config)):
        for scope, action in (("cloud", cloud), ("edge", edge), ("fabric", fabric)):
            if args.scope in ("all", scope):
                try:
                    action(config, results)
                except (CheckFailure, OSError, subprocess.SubprocessError, ValueError) as error:
                    record(results, f"Escopo {scope} interrompido", "FAIL", str(error))
    json_path, log_path = save_report(Path(env(config, "LOG_DIR")), env(config, "COMPANY"), args.scope, results)
    code = exit_code(results)
    print(f"\nResumo: {dict(Counter(result.status for result in results))}; exit_code={code}")
    print(f"JSON: {json_path}\nLog: {log_path}")
    print("0=checagens automatizadas aprovadas; 1=falha; 2=pendencia. Confira tambem manual_checks no JSON.")
    return code


if __name__ == "__main__":
    raise SystemExit(main())
