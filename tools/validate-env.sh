#!/usr/bin/env bash
# Validacao pre-demo, sem deploy, reinicio, publicacao de mensagens ou troca de assinatura.
# bash tools/validate-env.sh [--scope all|cloud|edge|fabric] [--help]
set -eo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
PYTHON="${PYTHON:-python3}"
command -v "$PYTHON" >/dev/null 2>&1 || { echo "ERRO: Python 3.10+ nao encontrado: $PYTHON" >&2; exit 2; }
"$PYTHON" -c 'import sys; sys.exit(0 if sys.version_info >= (3, 10) else "ERRO: use Python 3.10 ou superior.")'
for arg in "$@"; do
  if [ "$arg" = --help ] || [ "$arg" = -h ]; then
    exec "$PYTHON" "$ROOT/tools/validate_environment.py" --help
  fi
done

if [ -f "$ROOT/config/demo.local.env" ]; then
  source "$ROOT/config/demo.local.env"
fi
source "$ROOT/config/demo.env"
company="$(printf '%s' "$COMPANY" | tr '[:upper:]' '[:lower:]')"
if [ -z "${SUFFIX:-}" ] && [ ! -s "$ROOT/.state/$company/suffix" ]; then
  echo "ERRO: estado do deploy ausente para $company; a validacao nao gera outro sufixo." >&2
  exit 2
fi
source "$ROOT/infra/00-env.sh" || exit 2
if [ "$("$PYTHON" -c 'import os; print(os.name)')" = nt ]; then
  command -v cygpath >/dev/null 2>&1 || { echo "ERRO: Python Windows exige Git Bash/cygpath; no WSL use Python Linux." >&2; exit 2; }
  for name in PKG_ROOT LOG_DIR STATE_DIR KUBECONFIG_FILE KUBECONFIG PKI_DIR SSH_PRIVATE_KEY; do
    if [ -n "${!name:-}" ]; then
      printf -v "$name" '%s' "$(cygpath -aw "${!name}")"
      export "$name"
    fi
  done
fi
export PYTHONDONTWRITEBYTECODE=1
umask 077
exec "$PYTHON" "$ROOT/tools/validate_environment.py" "$@"
