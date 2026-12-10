#!/usr/bin/env bash
# =============================================================================
# Executado NO no do K3s (via SSH, como root) por cluster/10-k3s-node.sh. Idempotente.
# Variaveis recebidas: K3S_VERSION, NODE_IP, PUBLIC_IP, PUBLIC_FQDN, ADMIN_USER
# =============================================================================
set -euo pipefail
log() { echo "[$(date '+%Y-%m-%d %H:%M:%S')]     [no] $*"; }
: "${K3S_VERSION:?}" "${NODE_IP:?}"
CFG=/etc/rancher/k3s/config.yaml

log "Montando a configuracao do K3s (servidor unico, SQLite, node-ip $NODE_IP, Traefik desabilitado)"
SANS="\"$NODE_IP\""
[ -z "${PUBLIC_IP:-}" ]   || SANS="$SANS, \"$PUBLIC_IP\""
[ -z "${PUBLIC_FQDN:-}" ] || SANS="$SANS, \"$PUBLIC_FQDN\""
NEW=$(cat <<C
write-kubeconfig-mode: "0644"
node-ip: "$NODE_IP"
tls-san: [$SANS]
disable: ["traefik"]
C
)
mkdir -p /etc/rancher/k3s/config.yaml.d
CHANGED=0
if [ -f "$CFG" ] && [ "$(cat "$CFG")" = "$NEW" ]; then log "Configuracao ja esta atualizada"
else printf '%s\n' "$NEW" > "$CFG"; CHANGED=1; log "Configuracao gravada em $CFG (tls-san: $SANS)"; fi

CUR=""
if systemctl is-active --quiet k3s; then
  CUR=$(k3s kubectl get nodes -o jsonpath='{.items[0].status.nodeInfo.kubeletVersion}' 2>/dev/null || true)
fi
if [ "$CUR" = "$K3S_VERSION" ]; then
  log "K3s $K3S_VERSION ja instalado e ativo"
  if [ "$CHANGED" = 1 ]; then log "Reiniciando o K3s para aplicar a nova configuracao"; systemctl restart k3s; fi
else
  log "Instalando o K3s $K3S_VERSION (versao atual: ${CUR:-nenhuma})"
  curl -sfL https://get.k3s.io | INSTALL_K3S_VERSION="$K3S_VERSION" sh -s - server
fi

log "Aguardando o no ficar Ready"
for ((w = 1; w <= 60; w++)); do k3s kubectl get nodes 2>/dev/null | grep -q " Ready" && break; sleep 5; done
k3s kubectl get nodes -o wide

U="${ADMIN_USER:-azureuser}"; H=$(getent passwd "$U" | cut -d: -f6)
log "kubeconfig local para $U (uso opcional no proprio no)"
mkdir -p "$H/.kube" && cp /etc/rancher/k3s/k3s.yaml "$H/.kube/config" && chown -R "$U": "$H/.kube" && chmod 600 "$H/.kube/config"
grep -q KUBECONFIG "$H/.bashrc" || echo "export KUBECONFIG=$H/.kube/config" >> "$H/.bashrc"
