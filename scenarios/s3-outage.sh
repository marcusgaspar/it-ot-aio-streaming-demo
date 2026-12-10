#!/usr/bin/env bash
# =============================================================================
# Cenario 3 - quedas controladas para provar store-and-forward e protecao da fonte (DAT-006 / EVT-005).
# Executado da estacao. Idempotente: derrubar o que ja esta derrubado (ou religar) nao duplica nada.
#   ./scenarios/s3-outage.sh cloud-down|cloud-up   no AIO -> Event Hubs (Kafka 9093): fila cresce em disco nos df-*-to-eh
#   ./scenarios/s3-outage.sh wan-down|wan-up       no AIO sem Internet (Azure inteiro): a planta segue, LKV/RPC respondem localmente
#   ./scenarios/s3-outage.sh spb-down|spb-up       gateway Sparkplug B parado de forma abrupta (NDEATH como Will)
#   ./scenarios/s3-outage.sh status                regras DEMO ativas no NSG do no AIO
# As regras sao de SAIDA: o SSH e o kubectl do operador (entrada) continuam funcionando.
# =============================================================================
source "$(dirname "$0")/../infra/00-env.sh" || exit 1
init_script
now() { date -u +%FT%TZ; }
blk() { # nome prioridade destino portas
  if exists az network nsg rule show -g "$RG_AIO" --nsg-name "$NSG_AIO" -n "$1"; then noop "regra $1 ja ativa"
  else info "Criando a regra de saida $1 (Deny para $3, portas $4) em $NSG_AIO"
    az network nsg rule create -g "$RG_AIO" --nsg-name "$NSG_AIO" -n "$1" --priority "$2" --direction Outbound \
      --destination-address-prefixes "$3" --destination-port-ranges "$4" --protocol '*' --access Deny -o none; fi
}
unblk() {
  if exists az network nsg rule show -g "$RG_AIO" --nsg-name "$NSG_AIO" -n "$1"; then info "Removendo a regra $1"; az network nsg rule delete -g "$RG_AIO" --nsg-name "$NSG_AIO" -n "$1"
  else noop "regra $1 ja removida"; fi
}
case ${1:?uso: cloud-down|cloud-up|wan-down|wan-up|spb-down|spb-up|status} in
  cloud-down) step "Derrubando o link no AIO -> Event Hubs"; blk DEMO-Block-EH 100 EventHub 9093;  echo "$(now) no AIO -> Event Hubs DERRUBADO";;
  cloud-up)   step "Restaurando o link no AIO -> Event Hubs"; unblk DEMO-Block-EH;                 echo "$(now) no AIO -> Event Hubs RESTAURADO";;
  wan-down)   step "Isolando o no AIO da Internet (Azure, Arc e Event Hubs)"; blk DEMO-Block-WAN 110 Internet '*'; echo "$(now) no AIO SEM Internet";;
  wan-up)     step "Restaurando a Internet do no AIO"; unblk DEMO-Block-WAN;                        echo "$(now) Internet RESTAURADA";;
  spb-down)   step "Matando o gateway Sparkplug B na $VM_SIM (SIGKILL, sem desconexao limpa)"
              ssh_vm sim "sudo systemctl kill -s SIGKILL spb-gw; sudo systemctl stop spb-gw"; echo "$(now) gateway Sparkplug B morto (o broker publica o NDEATH)";;
  spb-up)     step "Religando o gateway Sparkplug B na $VM_SIM"
              ssh_vm sim "sudo systemctl start spb-gw"; echo "$(now) gateway Sparkplug B religado (NBIRTH/DBIRTH)";;
  status)     step "Regras DEMO no $NSG_AIO"
              az network nsg rule list -g "$RG_AIO" --nsg-name "$NSG_AIO" --query "[?starts_with(name,'DEMO')].{regra:name, prioridade:priority}" -o table;;
  *) die "acao desconhecida: $1";;
esac
# NSG nao derruba conexoes TCP ja estabelecidas. Se o fluxo continuar depois do *-down, force a reconexao (da estacao):
#   kubectl -n azure-iot-operations delete pod -l app.kubernetes.io/name=aio-dataflow
