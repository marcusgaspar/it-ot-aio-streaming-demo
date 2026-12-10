#!/usr/bin/env bash
# =============================================================================
# F11 - Schemas, perfis, data flow graphs (qualidade, padronizacao, agregacao, throttle) e data flows
# para o Event Hubs (endpoint publico, identidade gerenciada). Executado da estacao.
# Os JSON em aio/dataflows usam marcadores (__UNS_ROOT__, __COMPANY__, __SR_NS__, __EH_NS__...)
# trocados pelos valores do ambiente antes de cada 'apply'.
# Idempotente: schemas e perfis sao verificados; graphs, endpoint e data flows usam ARM Incremental.
#   ./aio/33-dataflows.sh
# =============================================================================
source "$(dirname "$0")/../infra/00-env.sh" || exit 1
init_script
D=$(cd "$(dirname "$0")" && pwd); RG=$RG_AIO; INST=$AIO_INST; TMP=$(mktemp -d)
ensure_extension azure-iot-ops

step "Contratos versionados no schema registry $SR_NAME ($SR_NS)"
for s in britador-raw transportador-raw uns-ctx; do
  if exists az iot ops schema show -n "$s" -g "$RG_CLOUD" --registry "$SR_NAME"; then
    if exists az iot ops schema version show -n 1 --schema "$s" --registry "$SR_NAME" -g "$RG_CLOUD"; then skip "schema $s versao 1"
    else info "Adicionando a versao 1 ao schema $s"
      az iot ops schema version add -n 1 --schema "$s" --registry "$SR_NAME" -g "$RG_CLOUD" --content "$D/schemas/$s.json" -o none; fi
  else
    info "Criando o schema $s (versao 1)"
    az iot ops schema create -n "$s" -g "$RG_CLOUD" --registry "$SR_NAME" --format json --type message \
      --version-content "$D/schemas/$s.json" --ver 1 -o none
  fi
done

step "Perfis de data flow por classe de carga (1 instancia cada no no unico)"
for p in pf-stateless pf-stateful pf-cloud; do
  if exists az iot ops dataflow profile show -n "$p" --in "$INST" -g "$RG"; then skip "perfil $p"
  else info "Criando o perfil $p"; az iot ops dataflow profile create -n "$p" --in "$INST" -g "$RG" --profile-instances 1 -o none; fi
done

step "Gerando os JSON de data flows a partir dos templates (UNS_ROOT=$UNS_ROOT)"
for f in "$D"/dataflows/edge/*.json "$D"/dataflows/cloud/*.json; do render "$f" > "$TMP/$(basename "$f")"; done
info "$(ls "$TMP" | wc -l) arquivos gerados em $TMP"

step "Preparando os quatro graphs, o endpoint Kafka e os seis data flows para ARM"
EXT_LOC=$(az resource show --ids "/subscriptions/$SUBSCRIPTION_ID/resourceGroups/$RG/providers/Microsoft.IoTOperations/instances/$INST" \
  --api-version 2025-10-01 --query extendedLocation -o json)
python3 - "$TMP" "$INST" "$EXT_LOC" <<'PY'
import json
import sys
from pathlib import Path

directory = Path(sys.argv[1])
instance = sys.argv[2]
extended_location = json.loads(sys.argv[3])
if (
    not isinstance(extended_location, dict)
    or extended_location.get("type") != "CustomLocation"
    or not extended_location.get("name")
):
    raise SystemExit("ERRO: a instancia AIO nao retornou uma extendedLocation valida.")

resources = []


def add_resource(resource_type: str, *names: str) -> None:
    resource = {
        "type": resource_type,
        "apiVersion": "2025-10-01",
        "name": "/".join((instance, *names)),
        "extendedLocation": extended_location,
        "properties": json.loads((directory / f"{names[-1]}.json").read_text(encoding="utf-8")),
    }
    if resources:
        previous = resources[-1]
        arguments = ", ".join(f"'{value}'" for value in (previous["type"], *previous["name"].split("/")))
        resource["dependsOn"] = [f"[resourceId({arguments})]"]
    resources.append(resource)


for profile, graphs in (
    ("pf-stateless", ("dfg-q-britador01", "dfg-q-transportador02")),
    ("pf-stateful", ("dfg-agg-britador01", "dfg-throttle-loadgen")),
):
    for graph in graphs:
        add_resource("Microsoft.IoTOperations/instances/dataflowProfiles/dataflowGraphs", profile, graph)

add_resource("Microsoft.IoTOperations/instances/dataflowEndpoints", "ep-eventhubs")
for kind in ("raw", "ctx", "agg", "evt", "quarantine", "canary"):
    add_resource("Microsoft.IoTOperations/instances/dataflowProfiles/dataflows", "pf-cloud", f"df-{kind}-to-eh")

template = {
    "$schema": "https://schema.management.azure.com/schemas/2019-04-01/deploymentTemplate.json#",
    "contentVersion": "1.0.0.0",
    "resources": resources,
}
(directory / "dataflows.arm.json").write_text(json.dumps(template, indent=2) + "\n", encoding="utf-8")
PY

step "Validando graphs, endpoint e data flows no ARM"
az deployment group validate -g "$RG" --subscription "$SUBSCRIPTION_ID" --template-file "$TMP/dataflows.arm.json" -o none

step "Aplicando o pipeline sequencialmente pelo ARM (Incremental, sem remover outros recursos)"
az deployment group create -g "$RG" --subscription "$SUBSCRIPTION_ID" -n "${INST}-dataflows" \
  --mode Incremental --template-file "$TMP/dataflows.arm.json" -o none
rm -rf "$TMP"

step "Resumo"
az deployment operation group list -g "$RG" --subscription "$SUBSCRIPTION_ID" -n "${INST}-dataflows" \
  --query "[?properties.targetResource].{recurso:properties.targetResource.resourceName,estado:properties.provisioningState}" -o table
