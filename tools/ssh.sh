#!/usr/bin/env bash
# =============================================================================
# Acesso as VMs pelo IP publico (somente a partir do IP liberado no F1).
#   ./tools/ssh.sh aio|sim|client              sessao interativa
#   ./tools/ssh.sh aio|sim|client <comando>    executa um comando
#   ./tools/ssh.sh ip                          mostra os IPs publicos
# =============================================================================
source "$(dirname "$0")/../infra/00-env.sh" || exit 1
case "${1:-}" in
  ip) for r in sim aio client; do printf '%-8s %-28s %s\n' "$r" "$(vm_name $r)" "$(vm_ip $r)"; done ;;
  sim|aio|client) r=$1; shift; echo "[$(_ts)] SSH em $(vm_name "$r") ($(vm_ip "$r"))"; ssh_vm_tty "$r" "$@" ;;
  *) echo "uso: $0 aio|sim|client [comando] | ip"; exit 1 ;;
esac
