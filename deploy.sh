#!/usr/bin/env bash
# =============================================================================
# Orquestrador da fundacao da demo AIO v4.1 - tudo executado DA ESTACAO (SSH e kubeconfig).
# Cada passo e idempotente: se algo falhar, corrija e rode de novo (ou retome com 'from').
#   ./deploy.sh all            pre-check + F1..F16, na ordem
#   ./deploy.sh from F7        retoma a partir de um passo
#   ./deploy.sh F5             executa um unico passo
#   ./deploy.sh list           lista os passos
#   COMPANY=contoso ./deploy.sh all    outro ambiente, sem conflito com o primeiro
# =============================================================================
source "$(dirname "$0")/infra/00-env.sh" || exit 1
STEPS=(
  "F0|Pre-check e preparacao da estacao|infra/00-preflight.sh"
  "F1|Rede, NSGs e regras de acesso do operador|infra/01-network.sh"
  "F2|VMs com IP publico|infra/02-vms.sh"
  "F3|PKI de laboratorio|tools/pki.sh"
  "F4|Servicos de nuvem (endpoints publicos)|cloud/20-cloud-base.sh"
  "F5|K3s de no unico e kubeconfig|cluster/10-k3s-node.sh"
  "F6|Azure Arc|cluster/11-arc-connect.sh"
  "F7|Azure IoT Operations|aio/30-aio-deploy.sh"
  "F8|Listener mTLS e autorizacao|aio/31-aio-security.sh"
  "F9|Simuladores OT|ot/run-ot-sim.sh"
  "F10|Device e asset OPC UA|aio/32-assets.sh"
  "F11|Schemas, graphs e data flows|aio/33-dataflows.sh"
  "F12|Observabilidade|aio/34-observability.sh"
  "F13|Apps de demo|aio/35-apps.sh"
  "F14|Gateway do API Management|aio/36-apim-gateway.sh"
  "F15|Microsoft Fabric|fabric/40-fabric.sh"
  "F16|VM cliente de TI|tools/client-setup.sh"
)
list() { for s in "${STEPS[@]}"; do IFS='|' read -r id desc script <<<"$s"; printf '  %-4s %-45s %s\n' "$id" "$desc" "$script"; done; }
run() { # run <id>
  local s id desc script
  for s in "${STEPS[@]}"; do
    IFS='|' read -r id desc script <<<"$s"
    if [ "$id" = "$1" ]; then
      RESUME_HINT="./deploy.sh from $id"
      step "$id - $desc ($script)"
      bash "$PKG_ROOT/$script"
      ok "$id concluido"
      return 0
    fi
  done
  die "passo desconhecido: $1 (veja ./deploy.sh list)"
}
case "${1:-}" in
  list|"") echo "Passos (empresa $COMPANY):"; list; [ -n "${1:-}" ] || echo "uso: ./deploy.sh all | from <Fn> | <Fn> | list" ;;
  all)  init_script; for s in "${STEPS[@]}"; do run "${s%%|*}"; done
        step "Fundacao concluida para $COMPANY"; info "Proximo: passos do Fabric no portal (runbook, F15) e os cenarios" ;;
  from) init_script; START=${2:?informe o passo, ex.: ./deploy.sh from F7}; GO=0
        for s in "${STEPS[@]}"; do
          id=${s%%|*}
          if [ "$id" = "$START" ]; then GO=1; fi
          if [ "$GO" = 1 ]; then run "$id"; fi
        done
        [ "$GO" = 1 ] || die "passo desconhecido: $START" ;;
  F*)   init_script; run "$1" ;;
  *)    die "uso: ./deploy.sh all | from <Fn> | <Fn> | list" ;;
esac
