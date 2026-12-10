#!/usr/bin/env bash
# Retoma o laboratorio: capacidade Fabric e as 3 VMs (idempotente: o que ja esta ligado e mantido).
source "$(dirname "$0")/../infra/00-env.sh" || exit 1
init_script
step "Capacidade Fabric $FABRIC_CAPACITY"
if [ "$(azv az fabric capacity show -g "$RG_CLOUD" --capacity-name "$FABRIC_CAPACITY" --query state)" = "Active" ]; then noop "capacidade ativa"
else info "Retomando a capacidade"; az fabric capacity resume -g "$RG_CLOUD" --capacity-name "$FABRIC_CAPACITY" -o none; fi
step "VMs $VM_AIO, $VM_SIM e $VM_CLIENT"
for v in "$VM_AIO" "$VM_SIM" "$VM_CLIENT"; do info "Ligando $v"; az vm start -g "$RG_AIO" -n "$v" --no-wait; done
step "Atualizando as regras de entrada para o IP atual da estacao"
bash "$PKG_ROOT/infra/01-network.sh"
info "Aguarde ~5 min e confira: kubectl get pods -A   e   az connectedk8s show -g $RG_AIO -n $CLUSTER --query connectivityStatus"
