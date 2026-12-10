#!/usr/bin/env bash
# =============================================================================
# F15 - Microsoft Fabric: workspace + Eventhouse/KQL DB + Lakehouse + Eventstream + Real-Time Dashboard
# e tabelas/funcoes KQL. Executado da estacao (API REST do Fabric com o seu az login).
# Idempotente: cada item e procurado pelo nome antes de ser criado; os comandos KQL usam
# .create-merge / .create-or-alter / ifnotexists.
#   ./fabric/40-fabric.sh
# =============================================================================
source "$(dirname "$0")/../infra/00-env.sh" || exit 1
init_script
D=$(cd "$(dirname "$0")" && pwd)
F=https://api.fabric.microsoft.com/v1
fab() { az rest --resource https://api.fabric.microsoft.com --only-show-errors "$@"; }
item_id() { # item_id <colecao> <nome>  (colecao: eventhouses, kqlDatabases, lakehouses, eventstreams, kqlDashboards)
  fab -u "$F/workspaces/$WS_ID/$1" --query "value[?displayName=='$2'].id | [0]" -o tsv 2>/dev/null || true
}
ensure_item() { # ensure_item <colecao> <nome> <corpo-json>
  local id; id=$(item_id "$1" "$2")
  if [ -n "$id" ]; then skip "$1/$2"; return 0; fi
  info "Criando $1/$2"
  fab --method post -u "$F/workspaces/$WS_ID/$1" --body "$3" -o none
  for ((w = 1; w <= 30; w++)); do id=$(item_id "$1" "$2"); [ -n "$id" ] && break; sleep 10; done
  [ -n "$id" ] || die "$1/$2 nao apareceu depois de 5 min"
  ok "$1/$2 criado"
}

step "Capacidade $FABRIC_CAPACITY ativa"
ST=$(az fabric capacity show -g "$RG_CLOUD" --capacity-name "$FABRIC_CAPACITY" --query state -o tsv)
if [ "$ST" = "Active" ]; then noop "capacidade ativa"
else info "Capacidade em '$ST': retomando"; az fabric capacity resume -g "$RG_CLOUD" --capacity-name "$FABRIC_CAPACITY" -o none; sleep 30; fi
CAP_ID=$(fab -u "$F/capacities" --query "value[?displayName=='$FABRIC_CAPACITY'].id | [0]" -o tsv)
[ -n "$CAP_ID" ] || die "Capacidade $FABRIC_CAPACITY nao visivel na API do Fabric (confira se voce e administrador dela)"

step "Workspace $FABRIC_WS na capacidade $FABRIC_CAPACITY"
WS_ID=$(fab -u "$F/workspaces" --query "value[?displayName=='$FABRIC_WS'].id | [0]" -o tsv)
if [ -n "$WS_ID" ]; then
  skip "workspace $FABRIC_WS ($WS_ID)"
  if [ "$(fab -u "$F/workspaces/$WS_ID" --query capacityId -o tsv)" != "$CAP_ID" ]; then
    info "Associando o workspace a capacidade $FABRIC_CAPACITY"
    fab --method post -u "$F/workspaces/$WS_ID/assignToCapacity" --body "{\"capacityId\":\"$CAP_ID\"}" -o none
  fi
else
  info "Criando o workspace $FABRIC_WS"
  WS_ID=$(fab --method post -u "$F/workspaces" --body "{\"displayName\":\"$FABRIC_WS\",\"capacityId\":\"$CAP_ID\"}" --query id -o tsv)
fi

step "Eventhouse $FABRIC_EVENTHOUSE e banco KQL $FABRIC_KQLDB"
ensure_item eventhouses "$FABRIC_EVENTHOUSE" "{\"displayName\":\"$FABRIC_EVENTHOUSE\"}"
EH_ID=$(item_id eventhouses "$FABRIC_EVENTHOUSE")
ensure_item kqlDatabases "$FABRIC_KQLDB" \
  "{\"displayName\":\"$FABRIC_KQLDB\",\"creationPayload\":{\"databaseType\":\"ReadWrite\",\"parentEventhouseItemId\":\"$EH_ID\"}}"

step "Lakehouse $FABRIC_LAKEHOUSE (sem schemas), Eventstream $FABRIC_EVENTSTREAM e Real-Time Dashboard $FABRIC_DASHBOARD"
ensure_item lakehouses "$FABRIC_LAKEHOUSE" "{\"displayName\":\"$FABRIC_LAKEHOUSE\"}"
ensure_item eventstreams "$FABRIC_EVENTSTREAM" "{\"displayName\":\"$FABRIC_EVENTSTREAM\"}"
if [ -n "$(item_id kqlDashboards "$FABRIC_DASHBOARD")" ]; then skip "kqlDashboards/$FABRIC_DASHBOARD"
elif fab --method post -u "$F/workspaces/$WS_ID/kqlDashboards" --body "{\"displayName\":\"$FABRIC_DASHBOARD\"}" -o none; then ok "kqlDashboards/$FABRIC_DASHBOARD criado"
else warn "nao foi possivel criar o Real-Time Dashboard pela API: crie-o pelo portal"; fi

step "Tabelas, mapeamentos, politicas e funcoes KQL (comandos idempotentes)"
QURI=$(fab -u "$F/workspaces/$WS_ID/eventhouses/$EH_ID" --query properties.queryServiceUri -o tsv)
info "Eventhouse query URI: $QURI"
python3 "$D/run_kql.py" "$QURI" "$FABRIC_KQLDB" "$D/01-eventhouse.kql"
python3 "$D/run_kql.py" "$QURI" "$FABRIC_KQLDB" "$D/02-functions-observability.kql"

step "Dados para conectar o Eventstream ao Event Hubs (passo no portal)"
KEY=$(az eventhubs namespace authorization-rule keys list -g "$RG_CLOUD" --namespace-name "$EH_NS" \
  --authorization-rule-name fabric-listen --query primaryKey -o tsv)
info "Fonte Azure Event Hubs: namespace $EH_NS, politica fabric-listen, consumer group fabric-es"
info "Chave (guarde com cuidado; nao versionar): ${KEY:0:6}..."
info "Pronto. Configure fontes e destinos do Eventstream, o Activator e o Real-Time Dashboard no portal (runbook, F15)."
