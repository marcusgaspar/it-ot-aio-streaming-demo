#!/usr/bin/env bash
# =============================================================================
# F13 - Imagem das ferramentas no ACR (build na nuvem, sem Docker local) e apps de demo no cluster.
# Apps: spb-decoder, canary-edge, loadgen (0 replicas), bad-publisher (Job suspenso), lkv-svc + lkv-api.
# Executado da estacao. Idempotente: a imagem so e reconstruida se nao existir (FORCE_BUILD=1 forca);
# token de pull reaproveitado; manifestos aplicados com kubectl apply.
#   ./aio/35-apps.sh
# =============================================================================
source "$(dirname "$0")/../infra/00-env.sh" || exit 1
init_script
need_kubeconfig
REPO="${TOOLS_IMAGE%%:*}"; TAG="${TOOLS_IMAGE##*:}"

step "Imagem $ACR_NAME.azurecr.io/$TOOLS_IMAGE (build no ACR)"
if [ "${FORCE_BUILD:-0}" != "1" ] && [ -n "$(azv az acr repository show-tags -n "$ACR_NAME" --repository "$REPO" --query "[?@=='$TAG'] | [0]")" ]; then
  skip "imagem $TOOLS_IMAGE (use FORCE_BUILD=1 para reconstruir)"
else
  info "Executando az acr build (2 a 4 min)"
  az acr build -r "$ACR_NAME" -t "$TOOLS_IMAGE" "$PKG_ROOT/tools" -o none
fi

step "Namespace $DEMO_NS"
kubectl create ns "$DEMO_NS" --dry-run=client -o yaml | kapply

step "Token de pull do ACR e segredo acr-pull no namespace $DEMO_NS"
if exists az acr token show -r "$ACR_NAME" -n pull-aio && kubectl -n "$DEMO_NS" get secret acr-pull >/dev/null 2>&1; then
  skip "token pull-aio e segredo acr-pull"
else
  if exists az acr token show -r "$ACR_NAME" -n pull-aio; then
    info "Token pull-aio existe, mas o segredo nao: gerando nova senha"
    PWD_TOKEN=$(az acr token credential generate -r "$ACR_NAME" -n pull-aio --password1 --query "passwords[0].value" -o tsv)
  else
    info "Criando o token pull-aio (escopo somente pull)"
    PWD_TOKEN=$(az acr token create -r "$ACR_NAME" -n pull-aio --scope-map _repositories_pull --query "credentials.passwords[0].value" -o tsv)
  fi
  kubectl -n "$DEMO_NS" create secret docker-registry acr-pull --docker-server="$ACR_NAME.azurecr.io" \
    --docker-username=pull-aio --docker-password="$PWD_TOKEN" --dry-run=client -o yaml | kapply
fi

step "Bundle da CA interna do AIO (listener 18883) para as apps"
kubectl -n azure-iot-operations get cm azure-iot-operations-aio-ca-trust-bundle -o jsonpath='{.data.ca\.crt}' > "$STATE_DIR/aio-ca.crt"
kubectl -n "$DEMO_NS" create configmap aio-ca --from-file=ca.crt="$STATE_DIR/aio-ca.crt" --dry-run=client -o yaml | kapply

step "Apps de demo (tools/k8s/apps.yaml renderizado para $COMPANY)"
render "$PKG_ROOT/tools/k8s/apps.yaml" | kapply

step "Aguardando os deployments"
for d in spb-decoder canary-edge lkv-svc; do
  kubectl -n "$DEMO_NS" rollout status deploy/"$d" --timeout=180s || warn "$d ainda nao esta pronto (veja kubectl -n $DEMO_NS describe pod)"
done
kubectl -n "$DEMO_NS" get pods -o wide
