#!/usr/bin/env bash
# =============================================================================
# F4 - Servicos de nuvem (South Central US), todos com ENDPOINT PUBLICO e sem Private Endpoints:
# schema registry (+ storage HNS), Key Vault (RBAC), identidades, ACR, Event Hubs Standard,
# Log Analytics + Azure Monitor workspace + Managed Grafana, API Management Developer e Fabric.
# A seguranca vem de Entra ID/RBAC: o AIO publica no Event Hubs com identidade gerenciada (sem segredo)
# e o Eventstream do Fabric le com uma politica SAS somente Listen.
# Idempotente: cada recurso e verificado antes de ser criado.
#   ./cloud/20-cloud-base.sh
# =============================================================================
source "$(dirname "$0")/../infra/00-env.sh" || exit 1
init_script

step "Extensoes do Azure CLI e identidade do operador"
for e in azure-iot-ops amg microsoft-fabric; do ensure_extension "$e"; done
ME=$(az ad signed-in-user show --query id -o tsv)
UPN=${ADMIN_UPN:-$(az ad signed-in-user show --query userPrincipalName -o tsv)}
info "Operador: $UPN ($ME)"

# 1. Schema registry ----------------------------------------------------------------------------
step "Storage $ST_SR (namespace hierarquico, acesso publico, sem acesso anonimo) para o schema registry"
if exists az storage account show -g "$RG_CLOUD" -n "$ST_SR"; then skip "storage $ST_SR"
else
  info "Criando o storage $ST_SR"
  az storage account create -g "$RG_CLOUD" -n "$ST_SR" -l "$ARC_LOCATION" --sku Standard_LRS --kind StorageV2 \
    --enable-hierarchical-namespace true --allow-blob-public-access false --public-network-access Enabled \
    --min-tls-version TLS1_2 --tags $TAGS -o none
fi
ST_ID=$(az storage account show -g "$RG_CLOUD" -n "$ST_SR" --query id -o tsv)
step "Container 'schemas' (plano de controle, nao exige papel de dados)"
if [ "$(azv az storage container-rm exists --storage-account "$ST_SR" -g "$RG_CLOUD" -n schemas --query exists)" = "true" ]; then skip "container schemas"
else info "Criando o container schemas"; az storage container-rm create --storage-account "$ST_SR" -g "$RG_CLOUD" -n schemas -o none; fi

step "Schema registry $SR_NAME (namespace $SR_NS)"
if exists az iot ops schema registry show -n "$SR_NAME" -g "$RG_CLOUD"; then skip "schema registry $SR_NAME"
else
  info "Criando o schema registry $SR_NAME"
  az iot ops schema registry create -n "$SR_NAME" -g "$RG_CLOUD" --registry-namespace "$SR_NS" \
    --sa-resource-id "$ST_ID" --sa-container schemas -l "$ARC_LOCATION" -o none
fi

# 2. Key Vault e identidades ---------------------------------------------------------------------
step "Key Vault $KV_NAME (RBAC, acesso publico)"
if exists az keyvault show -g "$RG_AIO" -n "$KV_NAME"; then skip "Key Vault $KV_NAME"
elif [ -n "$(azv az keyvault list-deleted --query "[?name=='$KV_NAME'].name | [0]")" ]; then
  info "Key Vault $KV_NAME estava excluido (soft-delete): recuperando"; az keyvault recover -n "$KV_NAME" -o none
else
  info "Criando o Key Vault $KV_NAME"
  az keyvault create -g "$RG_AIO" -n "$KV_NAME" -l "$LOCATION" --enable-rbac-authorization true \
    --public-network-access Enabled --tags $TAGS -o none
fi
KV_ID=$(az keyvault show -n "$KV_NAME" --query id -o tsv)
ensure_role "$ME" User "Key Vault Secrets Officer" "$KV_ID"

step "Identidades gerenciadas $UAMI_SECRETS (secret sync) e $UAMI_CLOUD (data flows para a nuvem)"
for id in "$UAMI_SECRETS" "$UAMI_CLOUD"; do
  if exists az identity show -g "$RG_AIO" -n "$id"; then skip "identidade $id"
  else info "Criando a identidade $id"; az identity create -g "$RG_AIO" -n "$id" -l "$LOCATION" --tags $TAGS -o none; fi
done

# 3. ACR -----------------------------------------------------------------------------------------
step "Azure Container Registry $ACR_NAME (imagem das ferramentas da demo)"
if exists az acr show -g "$RG_CLOUD" -n "$ACR_NAME"; then skip "ACR $ACR_NAME"
else info "Criando o ACR $ACR_NAME"; az acr create -g "$RG_CLOUD" -n "$ACR_NAME" --sku Standard -l "$LOCATION" --public-network-enabled true --tags $TAGS -o none; fi

# 4. Event Hubs Standard -------------------------------------------------------------------------
step "Event Hubs Standard $EH_NS (1 TU, acesso publico, sem zonas: HA fora do escopo)"
if exists az eventhubs namespace show -g "$RG_CLOUD" -n "$EH_NS"; then skip "namespace $EH_NS"
else
  info "Criando o namespace $EH_NS"
  az eventhubs namespace create -g "$RG_CLOUD" -n "$EH_NS" -l "$LOCATION" --sku Standard --capacity 1 \
    --public-network-access Enabled --minimum-tls-version 1.2 --tags $TAGS -o none
fi
EH_ID=$(az eventhubs namespace show -g "$RG_CLOUD" -n "$EH_NS" --query id -o tsv)

step "Event hubs por classe do UNS (retencao por criticidade, EVT-005) e consumer groups"
declare -A EH_RET=( [uns-raw]=24 [uns-ctx]=168 [uns-agg]=168 [uns-evt]=168 [uns-quarantine]=168 [uns-canary]=24 )
for h in uns-raw uns-ctx uns-agg uns-evt uns-quarantine uns-canary; do
  if exists az eventhubs eventhub show -g "$RG_CLOUD" --namespace-name "$EH_NS" -n "$h"; then skip "event hub $h"
  else
    info "Criando o event hub $h (4 particoes, retencao ${EH_RET[$h]} h)"
    az eventhubs eventhub create -g "$RG_CLOUD" --namespace-name "$EH_NS" -n "$h" --partition-count 4 \
      --cleanup-policy Delete --retention-time-in-hours "${EH_RET[$h]}" -o none
  fi
  for cg in fabric-es py-consumer spark-nb; do
    if exists az eventhubs eventhub consumer-group show -g "$RG_CLOUD" --namespace-name "$EH_NS" --eventhub-name "$h" -n "$cg"; then
      skip "consumer group $h/$cg"
    else info "Criando o consumer group $h/$cg"
      az eventhubs eventhub consumer-group create -g "$RG_CLOUD" --namespace-name "$EH_NS" --eventhub-name "$h" -n "$cg" -o none; fi
  done
done

step "Politica SAS somente Listen para o Eventstream do Fabric (o AIO usa identidade, sem segredo)"
if exists az eventhubs namespace authorization-rule show -g "$RG_CLOUD" --namespace-name "$EH_NS" -n fabric-listen; then skip "politica fabric-listen"
else info "Criando a politica fabric-listen"; az eventhubs namespace authorization-rule create -g "$RG_CLOUD" --namespace-name "$EH_NS" -n fabric-listen --rights Listen -o none; fi
ensure_role "$ME" User "Azure Event Hubs Data Owner" "$EH_ID"

# 5. Observabilidade -----------------------------------------------------------------------------
step "Log Analytics $LAW_NAME e Azure Monitor workspace $AMW_NAME"
if exists az monitor log-analytics workspace show -g "$RG_CLOUD" -n "$LAW_NAME"; then skip "Log Analytics $LAW_NAME"
else info "Criando o Log Analytics $LAW_NAME"; az monitor log-analytics workspace create -g "$RG_CLOUD" -n "$LAW_NAME" -l "$LOCATION" --tags $TAGS -o none; fi
if exists az monitor account show -g "$RG_CLOUD" -n "$AMW_NAME"; then skip "Azure Monitor workspace $AMW_NAME"
else info "Criando o Azure Monitor workspace $AMW_NAME"; az monitor account create -g "$RG_CLOUD" -n "$AMW_NAME" -l "$LOCATION" --tags $TAGS -o none; fi

step "Managed Grafana $GRAFANA_NAME (Standard)"
if exists az grafana show -g "$RG_CLOUD" -n "$GRAFANA_NAME"; then skip "Grafana $GRAFANA_NAME"
else info "Criando o Grafana $GRAFANA_NAME (alguns minutos)"; az grafana create -g "$RG_CLOUD" -n "$GRAFANA_NAME" -l "$LOCATION" --sku-tier Standard --principal-ids "$ME" -o none; fi
GMI=$(az grafana show -g "$RG_CLOUD" -n "$GRAFANA_NAME" --query identity.principalId -o tsv)
AMW_ID=$(az monitor account show -g "$RG_CLOUD" -n "$AMW_NAME" --query id -o tsv)
ensure_role "$GMI" ServicePrincipal "Monitoring Data Reader" "$AMW_ID"
ensure_role "$GMI" ServicePrincipal "Monitoring Reader" "/subscriptions/$SUBSCRIPTION_ID/resourceGroups/$RG_CLOUD"

# 6. API Management ------------------------------------------------------------------------------
step "API Management Developer $APIM_NAME (gateway self-hosted no cluster; criacao de 30 a 45 min em segundo plano)"
if exists az apim show -g "$RG_CLOUD" -n "$APIM_NAME"; then
  skip "APIM $APIM_NAME (estado: $(azv az apim show -g "$RG_CLOUD" -n "$APIM_NAME" --query provisioningState))"
else
  if [ -n "$(azv az apim deletedservice show --service-name "$APIM_NAME" --location "$LOCATION" --query name)" ]; then
    info "APIM $APIM_NAME estava excluido (soft-delete): purgando antes de recriar"
    az apim deletedservice purge --service-name "$APIM_NAME" --location "$LOCATION" -o none
  fi
  info "Criando o APIM $APIM_NAME (--no-wait; o F14 aguarda o fim)"
  az apim create -g "$RG_CLOUD" -n "$APIM_NAME" -l "$LOCATION" --sku-name Developer --publisher-name "$COMPANY_DISPLAY Demo" \
    --publisher-email "$UPN" --tags $TAGS --no-wait -o none
fi

# 7. Fabric --------------------------------------------------------------------------------------
step "Capacidade Fabric $FABRIC_CAPACITY ($FABRIC_SKU; suspenda quando nao estiver usando)"
if exists az fabric capacity show -g "$RG_CLOUD" --capacity-name "$FABRIC_CAPACITY"; then
  skip "capacidade $FABRIC_CAPACITY (estado: $(azv az fabric capacity show -g "$RG_CLOUD" --capacity-name "$FABRIC_CAPACITY" --query state))"
else
  info "Criando a capacidade $FABRIC_CAPACITY (admin $UPN)"
  az fabric capacity create -g "$RG_CLOUD" --capacity-name "$FABRIC_CAPACITY" -l "$LOCATION" \
    --sku "{name:$FABRIC_SKU,tier:Fabric}" --administration "{members:[$UPN]}" -o none
fi

step "Resumo dos recursos de nuvem"
az resource list -g "$RG_CLOUD" --query "[].{nome:name, tipo:type}" -o table
