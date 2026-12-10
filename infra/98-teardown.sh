#!/usr/bin/env bash
# =============================================================================
# Remove TODO o ambiente da empresa COMPANY (irreversivel): workspace Fabric, os 2 resource groups,
# e purga Key Vault e APIM do soft-delete (para que um novo deploy com o mesmo COMPANY funcione).
# Idempotente: o que ja nao existe e pulado. Ambientes de outras empresas nao sao tocados.
#   ./infra/98-teardown.sh                (pede para digitar o nome da empresa)
#   ./infra/98-teardown.sh --purge-local  (tambem apaga .state/<COMPANY>: sufixo, PKI, kubeconfig)
# =============================================================================
source "$(dirname "$0")/00-env.sh" || exit 1
init_script
echo "Ambiente a remover: empresa=$COMPANY | $RG_AIO, $RG_CLOUD | workspace Fabric $FABRIC_WS"
read -r -p "Digite o nome da empresa ($COMPANY) para confirmar: " x
[ "$x" = "$COMPANY" ] || die "confirmacao nao confere; nada foi removido"

step "Workspace Fabric $FABRIC_WS"
WS_ID=$(az rest --resource https://api.fabric.microsoft.com -u https://api.fabric.microsoft.com/v1/workspaces \
  --query "value[?displayName=='$FABRIC_WS'].id | [0]" -o tsv 2>/dev/null || true)
if [ -n "$WS_ID" ]; then info "Removendo o workspace $FABRIC_WS"
  az rest --resource https://api.fabric.microsoft.com --method delete -u "https://api.fabric.microsoft.com/v1/workspaces/$WS_ID" -o none || warn "remova o workspace pelo portal"
else noop "workspace $FABRIC_WS nao encontrado"; fi

step "Resource groups (em paralelo; APIM e Arc podem levar 20 a 40 min)"
for rg in "$RG_AIO" "$RG_CLOUD"; do
  if [ "$(az group exists -n "$rg")" = "true" ]; then info "Removendo $rg"; az group delete -n "$rg" --yes --no-wait
  else noop "resource group $rg ja removido"; fi
done
for rg in "$RG_AIO" "$RG_CLOUD"; do
  if [ "$(az group exists -n "$rg")" = "true" ]; then info "Aguardando a remocao de $rg"; az group wait --deleted -n "$rg" --timeout 5400 || warn "$rg ainda sendo removido"; fi
done

step "Purga do soft-delete (Key Vault $KV_NAME e APIM $APIM_NAME)"
if [ -n "$(azv az keyvault list-deleted --query "[?name=='$KV_NAME'].name | [0]")" ]; then info "Purgando o Key Vault $KV_NAME"; az keyvault purge -n "$KV_NAME" -o none
else noop "Key Vault $KV_NAME nao esta no soft-delete"; fi
if [ -n "$(azv az apim deletedservice show --service-name "$APIM_NAME" --location "$LOCATION" --query name)" ]; then
  info "Purgando o APIM $APIM_NAME"; az apim deletedservice purge --service-name "$APIM_NAME" --location "$LOCATION" -o none
else noop "APIM $APIM_NAME nao esta no soft-delete"; fi

step "Estado local"
if [ "${1:-}" = "--purge-local" ]; then info "Apagando $STATE_DIR"; rm -rf "$STATE_DIR"
else rm -f "$STATE_DIR/known_hosts" "$STATE_DIR/ips.env" "$STATE_DIR/kubeconfig"; info "Mantidos: sufixo e PKI em $STATE_DIR (use --purge-local para apagar)"; fi
