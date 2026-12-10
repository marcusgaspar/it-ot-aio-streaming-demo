#!/usr/bin/env bash
# =============================================================================
# F6 - Conecta o cluster de no unico ao Azure Arc (endpoints publicos, sem proxy), DA ESTACAO,
# usando o kubeconfig do F5. Depois grava o issuer OIDC no K3s (por SSH, drop-in em
# /etc/rancher/k3s/config.yaml.d) e habilita cluster-connect e custom-locations.
# Idempotente: cluster ja conectado e mantido; o K3s so reinicia se o issuer mudar.
#   ./cluster/11-arc-connect.sh
# =============================================================================
source "$(dirname "$0")/../infra/00-env.sh" || exit 1
init_script
need_kubeconfig

step "Extensoes do Azure CLI (connectedk8s, k8s-extension, azure-iot-ops)"
for e in connectedk8s k8s-extension azure-iot-ops; do ensure_extension "$e"; done

step "Provedores de recurso do Arc e do AIO"
for p in Microsoft.ExtendedLocation Microsoft.Kubernetes Microsoft.KubernetesConfiguration Microsoft.IoTOperations \
         Microsoft.DeviceRegistry Microsoft.SecretSyncController; do ensure_provider "$p"; done

step "Conectando o cluster $CLUSTER ao Azure Arc ($ARC_LOCATION)"
OID=$(az ad sp show --id bc313c14-388c-4e7d-a58e-70017303ee3b --query id -o tsv)   # Custom Locations RP
if exists az connectedk8s show -n "$CLUSTER" -g "$RG_AIO"; then
  skip "cluster $CLUSTER (conectividade: $(azv az connectedk8s show -n "$CLUSTER" -g "$RG_AIO" --query connectivityStatus))"
  kubectl get ns azure-arc >/dev/null 2>&1 || die "O recurso $CLUSTER existe no Azure, mas os agentes do Arc nao estao no cluster (VM recriada?). \
Remova o recurso com 'az connectedk8s delete -n $CLUSTER -g $RG_AIO --yes' e rode este script de novo."
else
  info "Executando az connectedk8s connect (5 a 10 min)"
  az connectedk8s connect --name "$CLUSTER" -g "$RG_AIO" -l "$ARC_LOCATION" --subscription "$SUBSCRIPTION_ID" \
    --custom-locations-oid "$OID" --enable-oidc-issuer --enable-workload-identity --disable-auto-upgrade --tags $TAGS
fi

step "Issuer OIDC do Arc no API server do K3s (drop-in config.yaml.d/20-oidc-issuer.yaml)"
ISSUER=$(az connectedk8s show -g "$RG_AIO" -n "$CLUSTER" --query oidcIssuerProfile.issuerUrl -o tsv)
[ -n "$ISSUER" ] || die "Issuer OIDC vazio: confira se o cluster foi conectado com --enable-oidc-issuer"
info "Issuer: $ISSUER"
ssh_vm aio "sudo ISSUER='$ISSUER' bash -s" <<'EOS'
set -euo pipefail
F=/etc/rancher/k3s/config.yaml.d/20-oidc-issuer.yaml
NEW="kube-apiserver-arg:
  - service-account-issuer=$ISSUER
  - service-account-max-token-expiration=24h"
mkdir -p /etc/rancher/k3s/config.yaml.d
if [ -f "$F" ] && [ "$(cat "$F")" = "$NEW" ]; then echo "    [no] issuer OIDC ja configurado (sem reinicio)"
else printf '%s\n' "$NEW" > "$F"; echo "    [no] issuer gravado em $F; reiniciando o K3s"; systemctl restart k3s; fi
EOS

step "Aguardando a API do cluster responder"
retry 18 10 kubectl get nodes

step "Habilitando cluster-connect e custom-locations (operacao idempotente)"
az connectedk8s enable-features -n "$CLUSTER" -g "$RG_AIO" --custom-locations-oid "$OID" --features cluster-connect custom-locations

step "Conferindo os agentes do Arc e da workload identity"
kubectl get pods -n azure-arc --no-headers | awk '{print "    " $1 " " $3}'
kubectl get ns | grep -E 'azure-arc|arc-workload-identity' || true
az connectedk8s show -n "$CLUSTER" -g "$RG_AIO" --query "{cluster:name, conectividade:connectivityStatus, versao:kubernetesVersion}" -o table
