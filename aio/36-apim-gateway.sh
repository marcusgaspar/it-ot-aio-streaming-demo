#!/usr/bin/env bash
# =============================================================================
# F14 - API Management: API "LKV" + gateway self-hosted no cluster (Helm). Executado da estacao.
# O gateway (1 replica) publica a porta 8080 no IP do no (ServiceLB do K3s): $AIO_NODE_IP:8080 na VNet e,
# com EXPOSE_EDGE_PORTS=true, <IP publico da VM_AIO>:8080 para o IP do operador.
# Idempotente: aguarda o APIM ficar pronto; gateway e associacao via PUT; API e operacao verificadas;
# token renovado a cada execucao (validade de 29 dias); helm upgrade --install.
#   ./aio/36-apim-gateway.sh
# =============================================================================
source "$(dirname "$0")/../infra/00-env.sh" || exit 1
init_script
need_kubeconfig
API=2024-05-01
APIM_ID=/subscriptions/$SUBSCRIPTION_ID/resourceGroups/$RG_CLOUD/providers/Microsoft.ApiManagement/service/$APIM_NAME
GW=$APIM_ID/gateways/$APIM_GW

step "Aguardando o APIM $APIM_NAME ficar pronto (criado no F4; ate 60 min)"
for ((i = 1; i <= 60; i++)); do
  ST=$(azv az apim show -g "$RG_CLOUD" -n "$APIM_NAME" --query provisioningState)
  [ "$ST" = "Succeeded" ] && break
  [ -n "$ST" ] || die "APIM $APIM_NAME nao encontrado. Rode antes ./cloud/20-cloud-base.sh"
  info "estado: $ST (verificacao $i de 60; nova consulta em 60 s)"; sleep 60
done
[ "$ST" = "Succeeded" ] || die "APIM ainda nao esta pronto (estado $ST). Rode este script de novo mais tarde."
ok "APIM pronto"

step "Gateway self-hosted $APIM_GW (PUT idempotente)"
az rest --method put -u "https://management.azure.com$GW?api-version=$API" \
  --body "{\"properties\":{\"locationData\":{\"name\":\"$COMPANY_DISPLAY $UNS_SITE (demo)\"},\"description\":\"Gateway self-hosted no cluster de borda $CLUSTER\"}}" -o none

step "API LKV (GET /assets/{asset}/lastvalue -> servico lkv-api no namespace $DEMO_NS)"
if exists az apim api show -g "$RG_CLOUD" --service-name "$APIM_NAME" --api-id lkv; then skip "API lkv"
else
  info "Criando a API lkv"
  az apim api create -g "$RG_CLOUD" --service-name "$APIM_NAME" --api-id lkv --display-name "$COMPANY_DISPLAY LKV API" --path lkv \
    --protocols https http --service-url "http://lkv-api.$DEMO_NS.svc.cluster.local" --subscription-required true -o none
fi
if exists az apim api operation show -g "$RG_CLOUD" --service-name "$APIM_NAME" --api-id lkv --operation-id get-lastvalue; then skip "operacao get-lastvalue"
else
  info "Criando a operacao get-lastvalue"
  az apim api operation create -g "$RG_CLOUD" --service-name "$APIM_NAME" --api-id lkv --operation-id get-lastvalue \
    --display-name "Ultimo valor do ativo" --method GET --url-template "/assets/{asset}/lastvalue" \
    --template-parameters name=asset type=string required=true -o none
fi
info "Associando a API lkv ao gateway $APIM_GW (PUT idempotente)"
az rest --method put -u "https://management.azure.com$GW/apis/lkv?api-version=$API" --body '{"properties":{}}' -o none

step "Politica opcional validate-jwt (Entra ID) gravada em $STATE_DIR/lkv-policy.xml"
cat > "$STATE_DIR/lkv-policy.xml" <<P
<policies><inbound><base />
  <validate-jwt header-name="Authorization" failed-validation-httpcode="401" require-scheme="Bearer">
    <openid-config url="https://login.microsoftonline.com/$TENANT_ID/v2.0/.well-known/openid-configuration" />
    <audiences><audience>$API_AUDIENCE</audience></audiences>
  </validate-jwt>
  <rate-limit calls="50" renewal-period="10" />
</inbound><backend><base /></backend><outbound><base /></outbound><on-error><base /></on-error></policies>
P
info "Aplique (portal ou REST) depois de registrar o app '$API_AUDIENCE' no Entra ID"

step "Token do gateway (29 dias) e gateway self-hosted via Helm (1 replica, porta 8080)"
TOKEN=$(az rest --method post -u "https://management.azure.com$GW/generateToken?api-version=$API" \
  --body "{\"keyType\":\"primary\",\"expiry\":\"$(date -u -d '+29 days' +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || date -u -v+29d +%Y-%m-%dT%H:%M:%SZ)\"}" \
  --query value -o tsv)
[[ "$TOKEN" == "$APIM_GW&"* ]] || die "Token do gateway vazio ou em formato inesperado; Helm nao sera executado."
TOKEN="GatewayKey $TOKEN"
helm repo add azure-apim-gateway https://azure.github.io/api-management-self-hosted-gateway/helm-charts/ --force-update >/dev/null
helm repo update azure-apim-gateway >/dev/null
helm upgrade --install apim-gw azure-apim-gateway/azure-api-management-gateway --version 1.17.2 -n "$DEMO_NS" --create-namespace \
  --set-string gateway.configuration.uri="https://$APIM_NAME.configuration.azure-api.net" \
  --set-string gateway.auth.key="$TOKEN" --set service.type=LoadBalancer --set service.ports.http=8080 --set replicaCount=1 \
  --wait --timeout 5m

step "Recarregando a URI e o token renovado no processo do gateway"
kubectl -n "$DEMO_NS" rollout restart deployment/apim-gw-azure-api-management-gateway
kubectl -n "$DEMO_NS" rollout status deployment/apim-gw-azure-api-management-gateway --timeout=5m

step "Servicos publicados"
kubectl -n "$DEMO_NS" get svc
KEY=$(azv az rest --method post -u "https://management.azure.com$APIM_ID/subscriptions/master/listSecrets?api-version=$API" --query primaryKey)
info "Teste na VNet:   curl -s -H 'Ocp-Apim-Subscription-Key: <chave>' http://$AIO_NODE_IP:8080/lkv/assets/britador01/lastvalue"
[ "$EXPOSE_EDGE_PORTS" != "true" ] || info "Teste na estacao: curl -s -H 'Ocp-Apim-Subscription-Key: <chave>' http://${AIO_PUBLIC_IP}:8080/lkv/assets/britador01/lastvalue"
[ -z "$KEY" ] || info "Chave (assinatura 'master'): ${KEY:0:6}... (portal do APIM > Subscriptions para copiar)"
