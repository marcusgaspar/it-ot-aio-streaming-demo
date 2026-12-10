#!/usr/bin/env bash
# =============================================================================
# F2 - VMs (3), cada uma com IP publico Standard estatico (rotulo DNS <empresa>-<sufixo>-<papel>):
#   VM_SIM    (10.50.0.4)  simulador OT: OPC PLC + gateway Sparkplug B
#   VM_AIO    (10.50.1.4)  no unico do K3s + Arc + AIO (broker 8883 e APIM 8080 no IP do no)
#   VM_CLIENT (10.50.2.4)  cliente de TI: consumidores, replay e testes
# Idempotente: VMs e IPs existentes sao mantidos. No final, aguarda o cloud-init das 3 VMs.
#   ./infra/02-vms.sh
# =============================================================================
source "$(dirname "$0")/00-env.sh" || exit 1
init_script
D=$(cd "$(dirname "$0")" && pwd)

step "Chave SSH ($SSH_PRIVATE_KEY)"
if [ -f "$SSH_PUB_KEY" ] && [ -f "$SSH_PRIVATE_KEY" ]; then skip "par de chaves SSH"
else
  info "Gerando um par de chaves RSA 4096 em $SSH_PRIVATE_KEY"
  mkdir -p "$(dirname "$SSH_PRIVATE_KEY")"; ssh-keygen -t rsa -b 4096 -N "" -f "$SSH_PRIVATE_KEY" -C "aio-demo-${COMPANY}" >/dev/null
  [ "$SSH_PUB_KEY" = "${SSH_PRIVATE_KEY}.pub" ] || cp "${SSH_PRIVATE_KEY}.pub" "$SSH_PUB_KEY"
fi

ensure_vm() { # papel nome subnet ip-privado tamanho cloud-init disco-GB
  local role=$1 name=$2 snet=$3 ip=$4 size=$5 ci=$6 disk=$7 pip="pip-$2" label="${DNS_PREFIX}-$1"
  step "VM $name ($role, $ip, $size)"
  if exists az network public-ip show -g "$RG_AIO" -n "$pip"; then skip "IP publico $pip"
  else
    info "Criando o IP publico Standard $pip (DNS: $label.$LOCATION.cloudapp.azure.com)"
    az network public-ip create -g "$RG_AIO" -n "$pip" -l "$LOCATION" --sku Standard --allocation-method Static \
      --dns-name "$label" --tags $TAGS -o none
  fi
  if exists az vm show -g "$RG_AIO" -n "$name"; then
    skip "VM $name (estado: $(azv az vm get-instance-view -g "$RG_AIO" -n "$name" --query "instanceView.statuses[?starts_with(code,'PowerState')].displayStatus | [0]"))"
  else
    info "Criando a VM $name com cloud-init $(basename "$ci")"
    az vm create -g "$RG_AIO" -n "$name" -l "$LOCATION" --image "$VM_IMAGE" --size "$size" \
      --vnet-name "$VNET" --subnet "$snet" --private-ip-address "$ip" --public-ip-address "$pip" --nsg "" \
      --admin-username "$VM_USER" --ssh-key-values "$SSH_PUB_KEY" --os-disk-size-gb "$disk" \
      --storage-sku Premium_LRS --custom-data "$ci" --assign-identity '[system]' --tags $TAGS -o none
    info "Limpando a chave de host antiga do IP publico (VM recriada)"
    ssh-keygen -R "$(azv az network public-ip show -g "$RG_AIO" -n "$pip" --query ipAddress)" -f "$STATE_DIR/known_hosts" >/dev/null 2>&1 || true
  fi
  info "Desligamento automatico as 01:00 UTC (22:00 BRT)"
  az vm auto-shutdown -g "$RG_AIO" -n "$name" --time 0100 -o none
}
ensure_vm sim    "$VM_SIM"    "$SNET_SIM"  "$SIM_IP"      "$SIZE_SMALL" "$D/cloud-init/ot-sim.yaml"   64
ensure_vm aio    "$VM_AIO"    "$SNET_AIO"  "$AIO_NODE_IP" "$SIZE_K8S"   "$D/cloud-init/k8s-node.yaml" 128
ensure_vm client "$VM_CLIENT" "$SNET_APPS" "$CLIENT_IP"   "$SIZE_SMALL" "$D/cloud-init/client.yaml"   64

step "Gravando os IPs publicos em $STATE_DIR/ips.env"
{
  echo "IP_SIM=$(azv az network public-ip show -g "$RG_AIO" -n "pip-$VM_SIM" --query ipAddress)"
  echo "IP_AIO=$(azv az network public-ip show -g "$RG_AIO" -n "pip-$VM_AIO" --query ipAddress)"
  echo "IP_CLIENT=$(azv az network public-ip show -g "$RG_AIO" -n "pip-$VM_CLIENT" --query ipAddress)"
} > "$STATE_DIR/ips.env"
# shellcheck source=/dev/null
source "$STATE_DIR/ips.env"; export IP_SIM IP_AIO IP_CLIENT
cat "$STATE_DIR/ips.env"

step "Aguardando SSH e cloud-init nas 3 VMs (Docker, Azure CLI, Helm e pacotes)"
for r in sim aio client; do wait_ssh "$r"; ok "$(vm_name "$r") pronta"; done

step "Resumo"
az vm list -g "$RG_AIO" -d --query "[].{vm:name, ipPrivado:privateIps, ipPublico:publicIps, tamanho:hardwareProfile.vmSize, estado:powerState}" -o table
info "Acesso: ./tools/ssh.sh sim | aio | client"
