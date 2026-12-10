#!/usr/bin/env bash
# =============================================================================
# F1 - Rede (South Central US): resource groups, NSGs com regras de entrada SOMENTE a partir
# do IP do operador, VNet e tres subnets. Sem Bastion, sem NAT Gateway e sem Private Endpoints:
# cada VM recebe um IP publico Standard no F2 (acesso direto por SSH e saida para a Internet).
# Idempotente: rode de novo a qualquer momento; se o IP da sua estacao mudar, ele so atualiza as regras.
#   ./infra/01-network.sh
# =============================================================================
source "$(dirname "$0")/00-env.sh" || exit 1
init_script

step "Resource groups $RG_AIO e $RG_CLOUD em $LOCATION"
for rg in "$RG_AIO" "$RG_CLOUD"; do
  if [ "$(az group exists -n "$rg")" = "true" ]; then skip "resource group $rg"
  else info "Criando o resource group $rg"; az group create -n "$rg" -l "$LOCATION" --tags $TAGS -o none; fi
done

step "NSGs $NSG_SIM, $NSG_AIO e $NSG_APPS"
for nsg in "$NSG_SIM" "$NSG_AIO" "$NSG_APPS"; do
  if exists az network nsg show -g "$RG_AIO" -n "$nsg"; then skip "NSG $nsg"
  else info "Criando o NSG $nsg"; az network nsg create -g "$RG_AIO" -n "$nsg" -l "$LOCATION" --tags $TAGS -o none; fi
done

step "IP de origem permitido"
SRC=$(allowed_source_ip)
info "Somente $SRC entra nas VMs (todo o resto da Internet continua bloqueado pela regra padrao do NSG)"

ensure_rule() { # nsg nome prioridade porta descricao
  local nsg=$1 name=$2 prio=$3 port=$4 desc=$5 cur
  cur=$(azv az network nsg rule show -g "$RG_AIO" --nsg-name "$nsg" -n "$name" --query "sourceAddressPrefix || join(',', sourceAddressPrefixes)")
  if [ -z "$cur" ]; then
    info "Criando a regra $name em $nsg: $desc (tcp/$port) a partir de $SRC"
    az network nsg rule create -g "$RG_AIO" --nsg-name "$nsg" -n "$name" --priority "$prio" --direction Inbound --access Allow \
      --protocol Tcp --source-address-prefixes "$SRC" --destination-port-ranges "$port" --description "$desc" -o none
  elif [ "$cur" = "$SRC" ]; then skip "regra $name em $nsg (origem $SRC)"
  else
    info "Atualizando a origem da regra $name em $nsg: $cur -> $SRC"
    az network nsg rule update -g "$RG_AIO" --nsg-name "$nsg" -n "$name" --source-address-prefixes "$SRC" -o none
  fi
}
drop_rule() { # nsg nome
  if exists az network nsg rule show -g "$RG_AIO" --nsg-name "$1" -n "$2"; then
    info "Removendo a regra $2 de $1 (EXPOSE_EDGE_PORTS=false)"; az network nsg rule delete -g "$RG_AIO" --nsg-name "$1" -n "$2"
  else noop "regra $2 ausente em $1"; fi
}

step "Regras de entrada: SSH nas 3 VMs e API do Kubernetes no no AIO"
ensure_rule "$NSG_SIM"  Allow-Operator-SSH     200 22   "SSH do operador"
ensure_rule "$NSG_APPS" Allow-Operator-SSH     200 22   "SSH do operador"
ensure_rule "$NSG_AIO"  Allow-Operator-SSH     200 22   "SSH do operador"
ensure_rule "$NSG_AIO"  Allow-Operator-K8sAPI  210 6443 "API do K3s (kubectl, helm e Arc a partir da estacao)"

step "Regras de entrada: broker MQTTS (8883) e gateway do APIM (8080) no no AIO"
if [ "$EXPOSE_EDGE_PORTS" = "true" ]; then
  ensure_rule "$NSG_AIO" Allow-Operator-MQTTS 220 8883 "Broker MQTT do AIO (mTLS X.509)"
  ensure_rule "$NSG_AIO" Allow-Operator-APIM  230 8080 "Gateway self-hosted do APIM (API LKV)"
else
  drop_rule "$NSG_AIO" Allow-Operator-MQTTS; drop_rule "$NSG_AIO" Allow-Operator-APIM
fi

step "VNet $VNET ($VNET_CIDR)"
if exists az network vnet show -g "$RG_AIO" -n "$VNET"; then skip "VNet $VNET"
else info "Criando a VNet $VNET"; az network vnet create -g "$RG_AIO" -n "$VNET" -l "$LOCATION" --address-prefixes "$VNET_CIDR" --tags $TAGS -o none; fi

ensure_subnet() { # nome faixa nsg
  local sn=$1 cidr=$2 nsg=$3 cur
  if exists az network vnet subnet show -g "$RG_AIO" --vnet-name "$VNET" -n "$sn"; then
    cur=$(azv az network vnet subnet show -g "$RG_AIO" --vnet-name "$VNET" -n "$sn" --query "networkSecurityGroup.id")
    if [ "${cur##*/}" = "$nsg" ]; then skip "subnet $sn ($cidr) com $nsg"
    else info "Associando $nsg a subnet $sn"; az network vnet subnet update -g "$RG_AIO" --vnet-name "$VNET" -n "$sn" --network-security-group "$nsg" -o none; fi
  else
    info "Criando a subnet $sn ($cidr) com $nsg (saida pela IP publica de cada VM)"
    az network vnet subnet create -g "$RG_AIO" --vnet-name "$VNET" -n "$sn" --address-prefixes "$cidr" \
      --network-security-group "$nsg" --default-outbound-access false -o none
  fi
}
step "Subnets"
ensure_subnet "$SNET_SIM"  "$SNET_SIM_CIDR"  "$NSG_SIM"
ensure_subnet "$SNET_AIO"  "$SNET_AIO_CIDR"  "$NSG_AIO"
ensure_subnet "$SNET_APPS" "$SNET_APPS_CIDR" "$NSG_APPS"

step "Resumo da rede"
az network vnet subnet list -g "$RG_AIO" --vnet-name "$VNET" --query "[].{subnet:name, faixa:addressPrefix, nsg:networkSecurityGroup.id}" -o table
az network nsg rule list -g "$RG_AIO" --nsg-name "$NSG_AIO" --query "[].{regra:name, porta:destinationPortRange, origem:sourceAddressPrefix}" -o table
