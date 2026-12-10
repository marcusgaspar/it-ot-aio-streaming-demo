#!/usr/bin/env bash
# shellcheck shell=bash
# =============================================================================
# Funcoes comuns dos scripts de deploy (carregada por infra/00-env.sh):
#  - log com data e hora: um echo antes de cada bloco de comandos (step/info/skip/ok/warn)
#  - tratamento de erro: mostra o passo que falhou e como retomar
#  - idempotencia: verificar antes de criar, papeis RBAC sem duplicar, "ja existe" como sucesso
#  - templates (__CHAVE__ -> valor da variavel), SSH para as VMs e kubeconfig do cluster
# =============================================================================

# ---- Log (echo com carimbo de hora) ----------------------------------------------------------
_ts()  { date '+%Y-%m-%d %H:%M:%S'; }
_STEP=0
step() { _STEP=$((_STEP + 1)); echo ""; echo "[$(_ts)] [${SCRIPT_NAME:-shell}] PASSO ${_STEP}: $*"; }
info() { echo "[$(_ts)]     -> $*"; }
skip() { echo "[$(_ts)]     JA EXISTE, pulando: $*"; }
noop() { echo "[$(_ts)]     JA ESTA OK, nada a fazer: $*"; }
ok()   { echo "[$(_ts)]     OK: $*"; }
warn() { echo "[$(_ts)]     AVISO: $*" >&2; }
die()  { echo "[$(_ts)]     ERRO: $*" >&2; exit 1; }

# ---- Inicio de script: modo estrito, log em arquivo, armadilhas de erro -----------------------
_ERR_TRAP='_on_err $? $LINENO "$BASH_COMMAND"'
init_script() {
  SCRIPT_NAME="$(basename "${BASH_SOURCE[1]:-$0}" .sh)"
  set -Eeuo pipefail
  shopt -u patsub_replacement 2>/dev/null || true
  mkdir -p "$LOG_DIR"
  if [ -z "${_LOG_TEED:-}" ]; then
    LOG_FILE="$LOG_DIR/$(date +%Y%m%d-%H%M%S)-${SCRIPT_NAME}.log"
    export LOG_FILE _LOG_TEED=1
    exec > >(tee -a "$LOG_FILE") 2>&1
  fi
  trap "$_ERR_TRAP" ERR
  trap '_on_exit $?' EXIT
  echo "=================================================================================="
  echo "[$(_ts)] INICIO: ${SCRIPT_NAME} | empresa=${COMPANY} | regiao=${LOCATION}"
  echo "[$(_ts)] Assinatura: ${SUBSCRIPTION_ID} | log: ${LOG_FILE}"
  echo "=================================================================================="
  _ensure_subscription
}
_on_err() {
  local rc=$1 line=$2 cmd=$3
  trap - ERR
  echo "" >&2
  echo "[$(_ts)] [${SCRIPT_NAME}] FALHOU no passo ${_STEP} (linha ${line}, codigo ${rc}): ${cmd}" >&2
  echo "[$(_ts)] Corrija a causa e rode de novo: ${RESUME_HINT:-o mesmo script}. O que ja foi criado sera pulado." >&2
  echo "[$(_ts)] Log completo: ${LOG_FILE:-}" >&2
  exit "$rc"
}
_on_exit() {
  local rc=$1
  if [ "$rc" -eq 0 ]; then echo ""; echo "[$(_ts)] [${SCRIPT_NAME}] Concluido com sucesso."; fi
}
_ensure_subscription() {
  local cur
  cur=$(az account show --query id -o tsv 2>/dev/null || true)
  [ -n "$cur" ] || die "Sessao do Azure CLI nao encontrada. Rode 'az login' (e 'az account set -s <assinatura>')."
  if [ "$cur" != "$SUBSCRIPTION_ID" ]; then
    info "Selecionando a assinatura $SUBSCRIPTION_ID no Azure CLI"
    az account set -s "$SUBSCRIPTION_ID"
  fi
}

# ---- Idempotencia ----------------------------------------------------------------------------
# exists <comando 'show' do az ...>  -> 0 se o recurso existe (use antes de cada 'create')
exists() { "$@" --only-show-errors -o none >/dev/null 2>&1; }
# azv <comando az ... --query ...>  -> imprime o valor (tsv) ou vazio se o recurso nao existir
azv() { "$@" -o tsv --only-show-errors 2>/dev/null || true; }
# retry <tentativas> <espera_s> <comando...>  -> repete erros transitorios (replicacao do Entra ID, APIs)
retry() {
  local max=$1 wait=$2 n=1; shift 2
  until "$@"; do
    if [ "$n" -ge "$max" ]; then return 1; fi
    warn "tentativa $n de $max falhou; nova tentativa em ${wait}s: $*"
    sleep "$wait"; n=$((n + 1))
  done
}
# create_tolerant <comando de criacao...>  -> "ja existe"/Conflict conta como sucesso
create_tolerant() {
  local out rc=0
  out=$("$@" 2>&1) || rc=$?
  if [ "$rc" -eq 0 ]; then [ -z "$out" ] || printf '%s\n' "$out"; return 0; fi
  if printf '%s' "$out" | grep -qiE 'already exist|alreadyexist|RoleAssignmentExists|conflict|already been|is already|duplicate'; then
    skip "$(printf '%s' "$out" | grep -iE 'already|exist|conflict|duplicate' | head -1 | cut -c1-180)"
    return 0
  fi
  printf '%s\n' "$out" >&2
  return "$rc"
}
# ensure_role <principalId> <User|ServicePrincipal|Group> <papel> <escopo>
ensure_role() {
  local pid=$1 ptype=$2 role=$3 scope=$4 n
  [ -n "$pid" ] || die "principalId vazio ao atribuir o papel '$role'"
  n=$(az role assignment list --scope "$scope" --role "$role" --query "[?principalId=='$pid'] | length(@)" -o tsv --only-show-errors 2>/dev/null || true)
  if [ -n "$n" ] && [ "$n" != "0" ]; then skip "papel '$role' para $pid em ${scope##*/}"; return 0; fi
  info "Atribuindo o papel '$role' para $pid em ${scope##*/}"
  retry 6 20 create_tolerant az role assignment create --assignee-object-id "$pid" --assignee-principal-type "$ptype" \
    --role "$role" --scope "$scope" -o none --only-show-errors
}
# ensure_provider <namespace>  -> registra o provedor se ainda nao estiver registrado
ensure_provider() {
  local st
  st=$(azv az provider show -n "$1" --query registrationState)
  if [ "$st" = "Registered" ]; then skip "provedor $1 registrado"; else
    info "Registrando o provedor $1 (estado atual: ${st:-desconhecido})"; az provider register -n "$1" -o none --only-show-errors; fi
}
# ensure_extension <nome>  -> instala ou atualiza a extensao do Azure CLI
ensure_extension() {
  if az extension show -n "$1" -o none >/dev/null 2>&1; then skip "extensao do az '$1' instalada"; else
    info "Instalando a extensao do az '$1'"; az extension add --upgrade -n "$1" -y -o none --only-show-errors; fi
}

# ---- Templates: troca __CHAVE__ pelo valor da variavel de mesmo nome -------------------------
_TPL_KEYS="COMPANY COMPANY_DISPLAY UNS_ROOT UNS_SITE_ROOT UNS_REGION UNS_SITE UNS_AREA UNS_LINE UNS_CELL \
UNS_QUARANTINE UNS_CANARY_PREFIX LKV_REQUEST_TOPIC SPB_GROUP SR_NS EH_NS ACR_NAME TOOLS_IMAGE DEMO_NS \
CA_ISSUER CA_SECRET AUTHN_NAME AUTHZ_NAME MQTT_DNS AIO_NODE_IP AIO_PUBLIC_IP AIO_PUBLIC_FQDN TENANT_ID \
API_AUDIENCE AIO_INST"
render() { # render <arquivo-template>  -> imprime o conteudo com os valores do ambiente
  local s k left
  s="$(cat "$1")"
  for k in $_TPL_KEYS; do s="${s//__${k}__/${!k:-}}"; done
  left=$(printf '%s' "$s" | grep -oE '__[A-Z][A-Z0-9_]+__' | sort -u | tr '\n' ' ' || true)
  [ -z "$left" ] || die "Template $1 com chaves sem valor: $left"
  printf '%s\n' "$s"
}

# ---- IP de origem permitido nas regras de entrada -------------------------------------------
allowed_source_ip() {
  local ip="${ALLOWED_SOURCE_IP:-}"
  if [ -z "$ip" ]; then
    ip=$(curl -fsS --max-time 10 https://api.ipify.org 2>/dev/null || curl -fsS --max-time 10 https://ifconfig.me 2>/dev/null || true)
  fi
  [[ "$ip" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}(/[0-9]{1,2})?$ ]] || die "IP de origem invalido ou nao detectado ('$ip'). Defina ALLOWED_SOURCE_IP em config/demo.env."
  case "$ip" in 0.0.0.0*|*/0) die "ALLOWED_SOURCE_IP nao pode liberar a Internet inteira ($ip).";; esac
  [[ "$ip" == */* ]] || ip="$ip/32"
  printf '%s\n' "$ip"
}

# ---- VMs: nomes, IPs publicos (cache em .state) e SSH ---------------------------------------
vm_name() {
  case "$1" in
    sim) echo "$VM_SIM";; aio) echo "$VM_AIO";; client) echo "$VM_CLIENT";;
    *) die "VM desconhecida '$1' (use sim, aio ou client)";;
  esac
}
vm_ip() {
  local role=$1 var ip
  var="IP_$(echo "$role" | tr '[:lower:]' '[:upper:]')"
  ip="${!var:-}"
  if [ -z "$ip" ]; then ip=$(azv az network public-ip show -g "$RG_AIO" -n "pip-$(vm_name "$role")" --query ipAddress); fi
  [ -n "$ip" ] || die "IP publico da VM $(vm_name "$role") nao encontrado. Rode antes ./infra/02-vms.sh"
  printf '%s\n' "$ip"
}
ssh_opts() {
  printf '%s\n' -i "$SSH_PRIVATE_KEY" -o StrictHostKeyChecking=accept-new -o "UserKnownHostsFile=$STATE_DIR/known_hosts" \
    -o ConnectTimeout=15 -o ServerAliveInterval=30 -o BatchMode=yes -o LogLevel=ERROR
}
ssh_vm() { # ssh_vm <sim|aio|client> [comando...]
  local role=$1 ip; shift
  ip=$(vm_ip "$role")
  local -a o; mapfile -t o < <(ssh_opts)
  ssh "${o[@]}" "$VM_USER@$ip" "$@"
}
ssh_vm_tty() { # sessao interativa (ou comando com terminal)
  local role=$1 ip; shift
  ip=$(vm_ip "$role")
  local -a o; mapfile -t o < <(ssh_opts)
  ssh -t "${o[@]}" "$VM_USER@$ip" "$@"
}
wait_ssh() { # wait_ssh <role>  -> aguarda o SSH e o fim do cloud-init
  info "Aguardando SSH em $(vm_name "$1")"
  retry 30 10 ssh_vm "$1" true
  info "Aguardando o cloud-init terminar em $(vm_name "$1")"
  ssh_vm "$1" "cloud-init status --wait >/dev/null 2>&1 || true"
}
push_dir() { # push_dir <role> <pasta-local> <pasta-remota>  -> copia (sobrescreve) via tar sobre SSH
  local role=$1 src=$2 dst=$3
  info "Copiando $src para $(vm_name "$role"):$dst"
  tar -C "$src" -czf - . | ssh_vm "$role" "mkdir -p '$dst' && tar -xzf - -C '$dst'"
}

# ---- Kubernetes ------------------------------------------------------------------------------
need_kubeconfig() {
  [ -s "$KUBECONFIG_FILE" ] || die "kubeconfig do cluster nao encontrado ($KUBECONFIG_FILE). Rode antes ./cluster/10-k3s-node.sh"
  export KUBECONFIG="$KUBECONFIG_FILE"
}
kapply() { kubectl apply -f - ; }   # le o YAML da entrada padrao (idempotente)
