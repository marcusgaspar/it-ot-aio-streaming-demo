#!/usr/bin/env bash
# Pausa o laboratorio: VMs desalocadas e capacidade Fabric suspensa (idempotente).
# Continuam cobrando: Event Hubs Standard, APIM Developer, os 3 IPs publicos Standard e os discos.
source "$(dirname "$0")/../infra/00-env.sh" || exit 1
init_script
step "VMs $VM_CLIENT, $VM_SIM e $VM_AIO"
for v in "$VM_CLIENT" "$VM_SIM" "$VM_AIO"; do info "Desalocando $v"; az vm deallocate -g "$RG_AIO" -n "$v" --no-wait; done
step "Capacidade Fabric $FABRIC_CAPACITY"
if [ "$(azv az fabric capacity show -g "$RG_CLOUD" --capacity-name "$FABRIC_CAPACITY" --query state)" = "Paused" ]; then noop "capacidade ja suspensa"
else info "Suspendendo a capacidade"; az fabric capacity suspend -g "$RG_CLOUD" --capacity-name "$FABRIC_CAPACITY" -o none; fi
