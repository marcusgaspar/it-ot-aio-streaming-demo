#!/usr/bin/env bash
# =============================================================================
# F0 - Pre-check e preparacao da estacao (nao cria recursos no Azure). Idempotente.
# Confere ferramentas, sessao do az, extensoes, nomes derivados de COMPANY (tamanho e
# disponibilidade global), regiao, provedores, tamanhos de VM, cota e o IP de origem.
#   ./infra/00-preflight.sh
# =============================================================================
source "$(dirname "$0")/00-env.sh" || exit 1
init_script
FAIL=0
fail() { echo "[$(_ts)]     PENDENCIA: $*"; FAIL=1; }

step "Ferramentas locais"
for t in az kubectl helm ssh ssh-keygen openssl python3 curl tar; do
  if command -v "$t" >/dev/null 2>&1; then ok "$t encontrado"; else fail "$t nao encontrado (instale antes do F1)"; fi
done
command -v jq >/dev/null 2>&1 && ok "jq encontrado (opcional)" || warn "jq nao encontrado (opcional, usado so em consultas manuais)"

step "Extensoes do Azure CLI"
for e in azure-iot-ops connectedk8s k8s-extension amg microsoft-fabric; do ensure_extension "$e"; done

step "Sessao do Azure CLI"
info "Assinatura: $SUBSCRIPTION_ID | Tenant: $TENANT_ID"
info "Usuario: $(azv az ad signed-in-user show --query userPrincipalName)"

step "Nomes derivados de COMPANY=$COMPANY (sufixo $SUFFIX)"
printf '    %-22s %s\n' "Resource groups" "$RG_AIO, $RG_CLOUD" "VNet" "$VNET" "VMs" "$VM_SIM, $VM_AIO, $VM_CLIENT" \
  "Cluster Arc" "$CLUSTER" "Instancia AIO" "$AIO_INST" "Namespace ADR" "$ADR_NS" "Schema registry" "$SR_NAME ($SR_NS)" \
  "Event Hubs" "$EH_NS" "Key Vault" "$KV_NAME" "ACR" "$ACR_NAME" "Storage" "$ST_SR" "Grafana" "$GRAFANA_NAME" \
  "APIM" "$APIM_NAME" "Fabric" "$FABRIC_CAPACITY / $FABRIC_WS" "UNS_ROOT" "$UNS_ROOT" "Grupo Sparkplug B" "$SPB_GROUP"
chk_len() { [ "${#2}" -le "$3" ] && ok "$1 '$2' (${#2}/$3)" || fail "$1 '$2' passa de $3 caracteres: use um COMPANY mais curto"; }
chk_len "Storage" "$ST_SR" 24; chk_len "Key Vault" "$KV_NAME" 24; chk_len "Grafana" "$GRAFANA_NAME" 23

step "Disponibilidade dos nomes globais (conflito com outro ambiente?)"
mine() { exists "$@"; }
glob() { # rotulo comando-show-do-proprio-ambiente | comando-check-name
  local label=$1 show=$2 check=$3 avail
  if mine $show; then ok "$label: ja pertence a este ambiente"; return 0; fi
  avail=$(azv $check)
  case "$avail" in
    true|True) ok "$label: nome disponivel";;
    false|False) fail "$label: nome em uso fora deste ambiente. Mude COMPANY ou apague $STATE_DIR/suffix";;
    *) warn "$label: nao foi possivel verificar a disponibilidade";;
  esac
}
glob "Storage $ST_SR"   "az storage account show -g $RG_CLOUD -n $ST_SR"   "az storage account check-name -n $ST_SR --query nameAvailable"
glob "ACR $ACR_NAME"    "az acr show -g $RG_CLOUD -n $ACR_NAME"            "az acr check-name -n $ACR_NAME --query nameAvailable"
glob "Event Hubs $EH_NS" "az eventhubs namespace show -g $RG_CLOUD -n $EH_NS" "az eventhubs namespace exists --name $EH_NS --query nameAvailable"
glob "APIM $APIM_NAME"  "az apim show -g $RG_CLOUD -n $APIM_NAME"          "az apim check-name -n $APIM_NAME --query nameAvailable"
if [ -n "$(azv az keyvault list-deleted --query "[?name=='$KV_NAME'].name | [0]")" ]; then
  warn "Key Vault $KV_NAME esta excluido (soft-delete): o F4 vai recupera-lo automaticamente"; fi
if [ -n "$(azv az apim deletedservice list --query "[?name=='$APIM_NAME'].name | [0]")" ]; then
  warn "APIM $APIM_NAME esta excluido (soft-delete): o F4 vai purga-lo antes de recriar"; fi

step "Tipos de recurso disponiveis em $LOCATION"
norm() { tr '[:upper:]' '[:lower:]' | tr -d ' '; }
chk() { # provedor tipo regiao
  if az provider show -n "$1" --query "resourceTypes[?resourceType=='$2'].locations[]" -o tsv 2>/dev/null | norm | grep -qx "$3"; then
    ok "$1/$2 em $3"; else warn "VERIFICAR: $1/$2 nao lista $3 (para Arc/AIO, exporte ARC_LOCATION=<regiao suportada>)"; fi
}
chk Microsoft.Kubernetes        connectedClusters "$ARC_LOCATION"
chk Microsoft.ExtendedLocation  customLocations   "$ARC_LOCATION"
chk Microsoft.IoTOperations     instances         "$ARC_LOCATION"
chk Microsoft.DeviceRegistry    namespaces        "$ARC_LOCATION"
chk Microsoft.DeviceRegistry    schemaRegistries  "$ARC_LOCATION"
chk Microsoft.EventHub          namespaces        "$LOCATION"
chk Microsoft.Fabric            capacities        "$LOCATION"
chk Microsoft.Dashboard         grafana           "$LOCATION"
chk Microsoft.Monitor           accounts          "$LOCATION"
chk Microsoft.ApiManagement     service           "$LOCATION"
chk Microsoft.ContainerRegistry registries        "$LOCATION"
chk Microsoft.KeyVault          vaults            "$LOCATION"

step "Provedores de recurso (registra os que faltarem; o registro termina em segundo plano)"
for p in Microsoft.Kubernetes Microsoft.KubernetesConfiguration Microsoft.ExtendedLocation Microsoft.IoTOperations \
         Microsoft.DeviceRegistry Microsoft.SecretSyncController Microsoft.EventHub Microsoft.Fabric Microsoft.Dashboard \
         Microsoft.Monitor Microsoft.AlertsManagement Microsoft.Insights Microsoft.OperationalInsights \
         Microsoft.ApiManagement Microsoft.ContainerRegistry Microsoft.KeyVault Microsoft.Storage Microsoft.Network Microsoft.Compute; do
  ensure_provider "$p"
done

step "Tamanhos de VM (restricoes vazias = disponivel para a assinatura)"
for s in "$SIZE_K8S" "$SIZE_SMALL"; do
  sku=$(azv az vm list-skus -l "$LOCATION" --size "$s" --resource-type virtualMachines \
        --query "[?name=='$s'] | [0].{n:name, r:join(',', restrictions[?type=='Location'].reasonCode)} | [n, r] | join('|', @)")
  if [ -z "$sku" ]; then fail "$s nao e oferecido em $LOCATION para esta assinatura"
  elif [ "${sku#*|}" = "" ]; then ok "$s disponivel em $LOCATION"
  else fail "$s com restricao em $LOCATION: ${sku#*|}"; fi
done

step "Cota (necessario: 12 vCPU da familia DSv5 e 12 vCPU regionais)"
az vm list-usage -l "$LOCATION" --query "[?name.value=='standardDSv5Family' || name.value=='cores'].{cota:name.localValue, uso:currentValue, limite:limit}" -o table

step "IP de origem liberado nas regras de entrada (SSH, API do K8s, MQTTS e APIM)"
info "$(allowed_source_ip) (EXPOSE_EDGE_PORTS=$EXPOSE_EDGE_PORTS)"

step "Resultado"
if [ "$FAIL" -eq 0 ]; then ok "nenhuma pendencia: siga para o F1 (./infra/01-network.sh) ou ./deploy.sh all"
else die "ha PENDENCIAS acima: corrija e rode o pre-check de novo"; fi
