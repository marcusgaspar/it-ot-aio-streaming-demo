#!/usr/bin/env bash
# =============================================================================
# Cenario 5 - Observabilidade da informacao (OPS-005): provoca cada condicao para mostrar deteccao e alerta.
# Executado da estacao (SSH para a VM_SIM e kubectl pela API publica; cada acao leva poucos segundos).
#   ./scenarios/s5-signals.sh silence-on|silence-off      OPC PLC parado: endpoint OPC UA nao saudavel (heartbeat do servidor) + fn_silence
#   ./scenarios/s5-signals.sh producer-down|producer-up   gateway Sparkplug B morto: NDEATH (Will) -> evento DEATH + Activator
#   ./scenarios/s5-signals.sh drift-on|drift-off          relogio da VM_SIM adiantado 5 s: fn_clock_drift
#   ./scenarios/s5-signals.sh delay-on|delay-off          entrega ao Event Hubs bloqueada: fn_latency sobe; na volta, catch-up sem perda
#   ./scenarios/s5-signals.sh contract                    publicador fora do contrato: quarentena + fn_quarantine_rate
#   ./scenarios/s5-signals.sh status                      regras DEMO no NSG e estado do opcplc e do spb-gw
# =============================================================================
source "$(dirname "$0")/../infra/00-env.sh" || exit 1
init_script
D=$(cd "$(dirname "$0")" && pwd)
now() { date -u +%FT%TZ; }
case ${1:?uso: silence-on|silence-off|producer-down|producer-up|drift-on|drift-off|delay-on|delay-off|contract|status} in
  silence-on)    step "Parando o OPC PLC na $VM_SIM"; ssh_vm sim "docker stop opcplc >/dev/null"; echo "$(now) OPC PLC PARADO (silencio na fonte)";;
  silence-off)   step "Religando o OPC PLC na $VM_SIM"; ssh_vm sim "docker start opcplc >/dev/null"; echo "$(now) OPC PLC religado";;
  producer-down) bash "$D/s3-outage.sh" spb-down;;
  producer-up)   bash "$D/s3-outage.sh" spb-up;;
  drift-on)      step "Adiantando o relogio da $VM_SIM em 5 s (NTP desligado)"
                 ssh_vm sim "sudo timedatectl set-ntp false && sudo date -s '+5 seconds' >/dev/null && docker restart opcplc >/dev/null"
                 echo "$(now) relogio da $VM_SIM adiantado 5 s";;
  drift-off)     step "Religando o NTP na $VM_SIM"
                 ssh_vm sim "sudo timedatectl set-ntp true && sleep 5 && docker restart opcplc >/dev/null"; echo "$(now) NTP religado";;
  delay-on)      bash "$D/s3-outage.sh" cloud-down;;
  delay-off)     bash "$D/s3-outage.sh" cloud-up;;
  contract)      need_kubeconfig
                 step "Disparando o Job bad-publisher (mensagens fora do contrato) no namespace $DEMO_NS"
                 kubectl -n "$DEMO_NS" delete job bad-publisher --ignore-not-found
                 render "$PKG_ROOT/tools/k8s/apps.yaml" | kapply >/dev/null
                 kubectl -n "$DEMO_NS" patch job bad-publisher -p '{"spec":{"suspend":false}}'
                 echo "$(now) bad-publisher disparado";;
  status)        bash "$D/s3-outage.sh" status
                 step "Estado do opcplc e do spb-gw na $VM_SIM"
                 ssh_vm sim "docker ps -a --filter name=opcplc --format '{{.Names}} {{.Status}}'; echo spb-gw: \$(systemctl is-active spb-gw)";;
  *) die "acao desconhecida: $1";;
esac
