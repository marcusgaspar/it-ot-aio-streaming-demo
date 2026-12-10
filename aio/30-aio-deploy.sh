#!/usr/bin/env bash
# =============================================================================
# F7 - Azure IoT Operations 2610 (SKU Standard) no cluster de no unico. Executado da estacao.
# SKU Standard e obrigatorio: o Essentials nao inclui o conector OPC UA e limita a 2 data flow graphs (a demo usa 4).
# A configuracao do broker (cardinalidade, memoria, persistencia) so pode ser definida AQUI, na criacao.
# Idempotente: namespace, init, instancia, secret sync, identidade e papeis sao verificados antes.
#   ./aio/30-aio-deploy.sh
# =============================================================================
source "$(dirname "$0")/../infra/00-env.sh" || exit 1
init_script
need_kubeconfig
D=$(cd "$(dirname "$0")" && pwd)
step "Extensoes do Azure CLI e verificacao local antes do provisionamento"
ensure_extension azure-iot-ops
ensure_extension k8s-extension
az iot ops create --help >/dev/null
az k8s-extension list --help >/dev/null
SR_ID=$(az iot ops schema registry show -n "$SR_NAME" -g "$RG_CLOUD" --query id -o tsv)

step "Namespace do Azure Device Registry $ADR_NS"
if exists az iot ops ns show -n "$ADR_NS" -g "$RG_AIO"; then skip "namespace $ADR_NS"
else info "Criando o namespace $ADR_NS"; az iot ops ns create -n "$ADR_NS" -g "$RG_AIO" -l "$ARC_LOCATION" -o none; fi
NS_ID=$(az iot ops ns show -n "$ADR_NS" -g "$RG_AIO" --query id -o tsv)

step "Bootstrap do cluster (az iot ops init: cert-manager, trust-manager e secret store)"
BOOTSTRAP_READY=$(az k8s-extension list -c "$CLUSTER" -g "$RG_AIO" -t connectedClusters \
  --query "contains([?provisioningState=='Succeeded'].extensionType, 'microsoft.certmanagement') && contains([?provisioningState=='Succeeded'].extensionType, 'microsoft.azure.secretstore')" -o json --only-show-errors)
if [ "$BOOTSTRAP_READY" = "true" ]; then skip "init (cert-manager e secret store Succeeded)"
else info "Executando az iot ops init (extensoes de bootstrap ausentes ou pendentes)"; az iot ops init --cluster "$CLUSTER" -g "$RG_AIO"; fi

step "Instancia $AIO_INST (Standard; broker de no unico definido em aio/config/broker.json)"
ST=$(azv az iot ops show -n "$AIO_INST" -g "$RG_AIO" --query properties.provisioningState)
if [ "$ST" = "Succeeded" ]; then skip "instancia $AIO_INST"
else
  info "Criando a instancia $AIO_INST (estado atual: ${ST:-ausente}; 10 a 20 min)"
  az iot ops create --cluster "$CLUSTER" -g "$RG_AIO" --name "$AIO_INST" --sku Standard \
    --sr-resource-id "$SR_ID" --ns-resource-id "$NS_ID" --location "$ARC_LOCATION" \
    --broker-config-file "$D/config/broker.json"
fi

step "Secret sync com o Key Vault $KV_NAME (identidade $UAMI_SECRETS)"
if [ "$(azv az identity federated-credential list --identity-name "$UAMI_SECRETS" -g "$RG_AIO" --query "length(@)")" -gt 0 ] 2>/dev/null; then
  skip "secret sync (credencial federada presente em $UAMI_SECRETS)"
else
  info "Habilitando o secret sync"
  az iot ops secretsync enable --instance "$AIO_INST" -g "$RG_AIO" \
    --mi-user-assigned "$(az identity show -g "$RG_AIO" -n "$UAMI_SECRETS" --query id -o tsv)" \
    --kv-resource-id "$(az keyvault show -n "$KV_NAME" --query id -o tsv)"
fi

step "Identidade de nuvem $UAMI_CLOUD na instancia"
if [ "$(azv az identity federated-credential list --identity-name "$UAMI_CLOUD" -g "$RG_AIO" --query "length(@)")" -gt 0 ] 2>/dev/null; then
  skip "identidade $UAMI_CLOUD ja atribuida"
else
  info "Atribuindo $UAMI_CLOUD a $AIO_INST"
  az iot ops identity assign --name "$AIO_INST" -g "$RG_AIO" --mi-user-assigned "$(az identity show -g "$RG_AIO" -n "$UAMI_CLOUD" --query id -o tsv)"
fi

step "Resource sync (assets editados na borda aparecem no Azure)"
create_tolerant az iot ops enable-rsync -n "$AIO_INST" -g "$RG_AIO"

step "Papeis da identidade da extensao AIO: Event Hubs Data Sender (data flows) e AcrPull"
EXT_PID=$(az k8s-extension list -c "$CLUSTER" -g "$RG_AIO" -t connectedClusters \
  --query "[?extensionType=='microsoft.iotoperations'].identity.principalId | [0]" -o tsv)
ensure_role "$EXT_PID" ServicePrincipal "Azure Event Hubs Data Sender" "$(az eventhubs namespace show -g "$RG_CLOUD" -n "$EH_NS" --query id -o tsv)"
ensure_role "$EXT_PID" ServicePrincipal "AcrPull" "$(az acr show -n "$ACR_NAME" --query id -o tsv)"

step "Verificacao (az iot ops check e pods do broker)"
az iot ops check --as-object >/dev/null 2>&1 && ok "az iot ops check sem erros" || warn "az iot ops check apontou itens: rode 'az iot ops check' para detalhes"
kubectl -n azure-iot-operations get pods --no-headers | grep -E 'aio-broker-(frontend|backend)' | awk '{print "    " $1 " " $3}' || true
az iot ops show -n "$AIO_INST" -g "$RG_AIO" --tree
