#!/usr/bin/env bash
# =============================================================================
# F5 - K3s de no unico na VM_AIO (datastore SQLite, sem etcd e sem HA), executado DA ESTACAO:
# instala/valida o K3s por SSH, traz o kubeconfig para .state/<COMPANY>/kubeconfig apontando
# para a API publica (IP publico:6443, liberada so para o IP do operador) e testa o storage.
# Idempotente: K3s ja instalado na versao certa e mantido; so reinicia se a configuracao mudar.
#   ./cluster/10-k3s-node.sh
# =============================================================================
source "$(dirname "$0")/../infra/00-env.sh" || exit 1
init_script
[ -n "$AIO_PUBLIC_IP" ] || die "IP publico da $VM_AIO desconhecido. Rode antes ./infra/02-vms.sh"

step "Aguardando SSH e cloud-init na $VM_AIO ($AIO_PUBLIC_IP)"
wait_ssh aio

step "Instalando ou validando o K3s $K3S_VERSION na $VM_AIO"
ssh_vm aio "sudo K3S_VERSION='$K3S_VERSION' NODE_IP='$AIO_NODE_IP' PUBLIC_IP='$AIO_PUBLIC_IP' PUBLIC_FQDN='$AIO_PUBLIC_FQDN' ADMIN_USER='$VM_USER' bash -s" \
  < "$PKG_ROOT/cluster/node/k3s-install.sh"

step "Copiando o kubeconfig para a estacao ($KUBECONFIG_FILE), contexto $CLUSTER"
ssh_vm aio "sudo cat /etc/rancher/k3s/k3s.yaml" \
  | sed -E -e "s#https://127\.0\.0\.1:6443#https://${AIO_PUBLIC_IP}:6443#" \
           -e "s#^([[:space:]]*(-[[:space:]]+)?)(name|cluster|user|current-context): default\$#\1\3: ${CLUSTER}#" > "$KUBECONFIG_FILE.tmp"
mv "$KUBECONFIG_FILE.tmp" "$KUBECONFIG_FILE"; chmod 600 "$KUBECONFIG_FILE"
export KUBECONFIG="$KUBECONFIG_FILE"

step "Testando o acesso ao cluster pela API publica"
retry 12 10 kubectl get nodes -o wide

step "Teste de storage: local-path com ReadWriteOncePod (exigido pela persistencia do broker)"
bash "$PKG_ROOT/cluster/12-storage-check.sh"
info "Para usar kubectl no seu terminal: source infra/00-env.sh  (exporta KUBECONFIG=$KUBECONFIG_FILE)"
