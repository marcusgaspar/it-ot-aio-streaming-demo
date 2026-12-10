#!/usr/bin/env bash
# =============================================================================
# F12 - Metricas -> Azure Monitor managed Prometheus + Managed Grafana; logs -> Log Analytics.
# Executado da estacao (k8s-extension pelo ARM; helm e kubectl pela API publica do cluster).
# Idempotente: extensoes verificadas; helm upgrade --install; kubectl apply; dashboard com overwrite.
#   ./aio/34-observability.sh
# =============================================================================
source "$(dirname "$0")/../infra/00-env.sh" || exit 1
init_script
need_kubeconfig
D=$(cd "$(dirname "$0")" && pwd)

step "Provedores de monitoracao"
for p in Microsoft.AlertsManagement Microsoft.Monitor Microsoft.Dashboard Microsoft.Insights Microsoft.OperationalInsights; do ensure_provider "$p"; done
AMW=$(az monitor account show -g "$RG_CLOUD" -n "$AMW_NAME" --query id -o tsv)
GRAF=$(az grafana show -g "$RG_CLOUD" -n "$GRAFANA_NAME" --query id -o tsv)
LAW=$(az monitor log-analytics workspace show -g "$RG_CLOUD" -n "$LAW_NAME" --query id -o tsv)

step "Extensao de metricas (managed Prometheus) no cluster $CLUSTER"
if exists az k8s-extension show --name azuremonitor-metrics --cluster-name "$CLUSTER" -g "$RG_AIO" --cluster-type connectedClusters; then
  skip "extensao azuremonitor-metrics"
else
  info "Criando a extensao azuremonitor-metrics"
  az k8s-extension create --name azuremonitor-metrics --cluster-name "$CLUSTER" -g "$RG_AIO" --cluster-type connectedClusters \
    --extension-type Microsoft.AzureMonitor.Containers.Metrics \
    --configuration-settings azure-monitor-workspace-resource-id="$AMW" grafana-resource-id="$GRAF" -o none
fi

step "Extensao de logs (Container Insights) no cluster $CLUSTER"
if exists az k8s-extension show --name azuremonitor-containers --cluster-name "$CLUSTER" -g "$RG_AIO" --cluster-type connectedClusters; then
  skip "extensao azuremonitor-containers"
else
  info "Criando a extensao azuremonitor-containers"
  az k8s-extension create --name azuremonitor-containers --cluster-name "$CLUSTER" -g "$RG_AIO" --cluster-type connectedClusters \
    --extension-type Microsoft.AzureMonitor.Containers --configuration-settings logAnalyticsWorkspaceResourceID="$LAW" -o none
fi

step "Coletor OpenTelemetry (Helm aio-observability)"
helm repo add open-telemetry https://open-telemetry.github.io/opentelemetry-helm-charts --force-update >/dev/null
helm repo update open-telemetry >/dev/null
helm upgrade --install aio-observability open-telemetry/opentelemetry-collector \
  --version 0.184.3 -f "$D/config/otel-collector-values.yaml" -n azure-iot-operations --wait --timeout 5m

step "Metricas do broker e dos data flows por OTLP gRPC para o coletor (configuracao da instancia)"
OTEL_ADDR="aio-otel-collector.azure-iot-operations.svc.cluster.local:4317"
CUR=$(azv az k8s-extension list -c "$CLUSTER" -g "$RG_AIO" -t connectedClusters \
  --query "[?extensionType=='microsoft.iotoperations'] | [0].configurationSettings.\"observability.metrics.openTelemetryCollectorAddress\"")
if [ "$CUR" = "$OTEL_ADDR" ]; then noop "coletor OTLP ja configurado na instancia"
else
  info "Atualizando a instancia $AIO_INST (coletor $OTEL_ADDR, intervalo 60 s)"
  az iot ops upgrade -g "$RG_AIO" --name "$AIO_INST" -y --ops-config \
    observability.metrics.openTelemetryCollectorAddress="$OTEL_ADDR" observability.metrics.exportIntervalSeconds=60
fi

step "Configuracao de scrape do managed Prometheus"
kubectl apply -f "$D/config/ama-metrics-prometheus-config.yaml"

step "Dashboard de exemplo do AIO no Grafana $GRAFANA_NAME"
PROM_URL=$(az resource show --ids "$AMW" --api-version 2023-04-03 --query properties.metrics.prometheusQueryEndpoint -o tsv)
DASH_SOURCES=$(az grafana data-source list -g "$RG_CLOUD" -n "$GRAFANA_NAME" --subscription "$SUBSCRIPTION_ID" \
  --query "[].{uid:uid,type:type,url:url}" -o json)
DASH=$(mktemp)
curl -fsSL -o "$DASH" https://raw.githubusercontent.com/Azure-Samples/explore-iot-operations/main/samples/observability/grafana-dashboard/aio-observability.json
python3 - "$DASH" "$SUBSCRIPTION_ID" "$PROM_URL" "$DASH_SOURCES" <<'PY'
import json
import sys
from pathlib import Path

path = Path(sys.argv[1])
dashboard = json.loads(path.read_text(encoding="utf-8"))
if not sys.argv[3].startswith("https://"):
    raise SystemExit("ERRO: o Azure Monitor workspace nao retornou um endpoint Prometheus HTTPS valido.")
sources = json.loads(sys.argv[4])
prometheus = [
    source for source in sources
    if source["type"] == "prometheus" and isinstance(source["url"], str)
    and source["url"].rstrip("/") == sys.argv[3].rstrip("/")
]
monitor = [source for source in sources if source["type"] == "grafana-azure-monitor-datasource"]
if len(prometheus) != 1 or len(monitor) != 1:
    raise SystemExit("ERRO: o dashboard exige um datasource Prometheus do workspace e um Azure Monitor unicos.")
bindings = {"DS_PROMETHEUS": prometheus[0]["uid"], "DS_AZURE_MONITOR": monitor[0]["uid"]}
if not all(isinstance(uid, str) and uid for uid in bindings.values()):
    raise SystemExit("ERRO: os datasources do dashboard devem ter UIDs validos.")
inputs = dashboard["__inputs"]
if len(inputs) != 2 or {item["name"]: item["pluginId"] for item in inputs} != {
    "DS_PROMETHEUS": "prometheus",
    "DS_AZURE_MONITOR": "grafana-azure-monitor-datasource",
}:
    raise SystemExit("ERRO: os inputs do dashboard diferem dos datasources esperados.")


def bind_sources(value):
    if isinstance(value, dict):
        return {key: bind_sources(item) for key, item in value.items()}
    if isinstance(value, list):
        return [bind_sources(item) for item in value]
    if isinstance(value, str):
        for name, uid in bindings.items():
            value = value.replace(f"${{{name}}}", uid).replace(f"${name}", uid)
    return value


dashboard = bind_sources(dashboard)
dashboard.pop("__inputs")
variables = [item for item in dashboard["templating"]["list"] if item["name"] == "subscriptionId"]
if len(variables) != 1 or variables[0]["type"] != "textbox":
    raise SystemExit("ERRO: o dashboard deve conter uma unica variavel subscriptionId do tipo textbox.")
variables[0]["query"] = sys.argv[2]
variables[0]["current"] = {"text": sys.argv[2], "value": sys.argv[2]}
path.write_text(json.dumps(dashboard), encoding="utf-8")
PY
az grafana dashboard import -g "$RG_CLOUD" -n "$GRAFANA_NAME" --subscription "$SUBSCRIPTION_ID" \
  --definition "$DASH" --overwrite true -o none
rm -f "$DASH"
ok "dashboard importado"
info "Grafana: $(azv az grafana show -g "$RG_CLOUD" -n "$GRAFANA_NAME" --query properties.endpoint)"
