#!/usr/bin/env bash
# Solicita uma janela JIT existente; nao cria politicas, regras NSG ou planos Defender.
set -euo pipefail
HOURS=3
PORTS=validation
SOURCE_IP=""
DRY_RUN=0
usage() {
  echo "Uso: bash tools/jit-access.sh [--dry-run] [--hours 3] [--source-ip IPv4] [--ports validation|ssh-only]"
  echo "Padrao: 3 horas; TCP/22 nas tres VMs e TCP/6443,8883,8080 no AIO."
  echo "8883/8080 so entram com EXPOSE_EDGE_PORTS=true. Todas as portas devem existir nas politicas JIT."
}
while [ "$#" -gt 0 ]; do
  case "$1" in
    --help|-h) usage; exit 0 ;;
    --dry-run) DRY_RUN=1; shift ;;
    --hours|--source-ip|--ports)
      [ "$#" -ge 2 ] || { usage >&2; exit 2; }
      case "$1" in --hours) HOURS=$2 ;; --source-ip) SOURCE_IP=$2 ;; --ports) PORTS=$2 ;; esac
      shift 2 ;;
    *) usage >&2; exit 2 ;;
  esac
done
[[ "$HOURS" =~ ^[1-9][0-9]?$ ]] && [ "$HOURS" -le 24 ] || { echo "ERRO: --hours deve ser de 1 a 24." >&2; exit 2; }
[[ "$PORTS" = validation || "$PORTS" = ssh-only ]] || { usage >&2; exit 2; }
PYTHON="${PYTHON:-python3}"
export PYTHON PYTHONDONTWRITEBYTECODE=1 AZURE_EXTENSION_USE_DYNAMIC_INSTALL=no
command -v "$PYTHON" >/dev/null 2>&1 || { echo "ERRO: Python 3.10+ necessario." >&2; exit 2; }
"$PYTHON" -c 'import sys; sys.exit(0 if sys.version_info >= (3, 10) else "ERRO: use Python 3.10+.")'
source "$(dirname "$0")/../infra/00-env.sh" || exit 1
init_script
umask 077
TMP=$(mktemp -d)
cleanup() {
  local rc=$?
  trap - EXIT
  rm -f -- "$TMP/sim.json" "$TMP/aio.json" "$TMP/client.json" "$TMP/policies.json" \
    "$TMP/request-0.json" "$TMP/request-1.json" "$TMP/request-2.json" "$TMP/requests.tsv" "$TMP/response.json" \
    || warn "Nao foi possivel remover os arquivos temporarios de $TMP"
  rmdir "$TMP" || warn "Diretorio temporario nao removido: $TMP"
  _on_exit "$rc"
  exit "$rc"
}
trap cleanup EXIT
native_path() {
  if [ "$PYTHON_OS" = nt ]; then cygpath -aw "$1"; else printf '%s\n' "$1"; fi
}
PYTHON_OS=$("$PYTHON" -c 'import os; print(os.name)')
HELPER=$(native_path "$PKG_ROOT/tools/jit_access.py")
NATIVE_TMP=$(native_path "$TMP")
if [ -z "$SOURCE_IP" ]; then SOURCE_IP=$(allowed_source_ip); fi

step "Lendo as tres VMs e as politicas JIT existentes (nenhuma configuracao sera alterada)"
for role in sim aio client; do
  az vm show -g "$RG_AIO" -n "$(vm_name "$role")" --subscription "$SUBSCRIPTION_ID" \
    --query '{id:id,name:name}' --only-show-errors -o json > "$TMP/$role.json"
done
az security jit-policy list -g "$RG_AIO" --subscription "$SUBSCRIPTION_ID" \
  --only-show-errors -o json > "$TMP/policies.json"

step "Validando IP /32, portas TCP e duracao nas politicas das tres VMs"
"$PYTHON" "$HELPER" plan --directory "$NATIVE_TMP" --source-ip "$SOURCE_IP" --hours "$HOURS" --ports "$PORTS"
if [ "$DRY_RUN" = 1 ]; then
  info "Dry-run concluido: nenhum pedido enviado e nenhuma politica alterada."
  exit 0
fi

info "Somente POST initiate nas politicas acima. Uma falha pode deixar pedidos anteriores ativos ate expirarem."
while IFS=$'\t' read -r index policy_id; do
  [[ "$index" =~ ^[0-2]$ ]] || die "Indice inesperado no plano JIT."
  step "Solicitando acesso na politica ${policy_id##*/}"
  az rest --method post --url "https://management.azure.com${policy_id}/initiate?api-version=2020-01-01" \
    --resource https://management.azure.com/ --subscription "$SUBSCRIPTION_ID" --only-show-errors \
    --body "$(cat "$TMP/request-$index.json")" -o json > "$TMP/response.json"
  "$PYTHON" "$HELPER" verify --request "$(native_path "$TMP/request-$index.json")" \
    --response "$(native_path "$TMP/response.json")"
done < "$TMP/requests.tsv"
ok "Pedidos JIT aceitos para as tres VMs. Aguarde a propagacao e execute o validador edge."
info "Aceitacao da API nao comprova conectividade TCP; cloud/fabric usam HTTPS e nao precisam dessa janela."
