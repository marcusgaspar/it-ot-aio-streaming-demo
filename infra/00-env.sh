#!/usr/bin/env bash
# shellcheck shell=bash
# =============================================================================
# Ambiente da demo AIO v4.1 (South Central US, no unico, sem HA, endpoints publicos).
# Carrega config/demo.env e DERIVA todos os nomes a partir de COMPANY, para que dois
# ambientes (COMPANY diferentes) convivam na mesma assinatura sem conflito.
#   Nos scripts:   source "$(dirname "$0")/../infra/00-env.sh" || exit 1; init_script
#   No terminal:   source infra/00-env.sh    (exporta as variaveis e o KUBECONFIG do cluster)
# =============================================================================
_ENV_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
export PKG_ROOT; PKG_ROOT="$(cd "$_ENV_DIR/.." && pwd)"
if [ -f "$PKG_ROOT/config/demo.local.env" ]; then
  # shellcheck source=/dev/null
  source "$PKG_ROOT/config/demo.local.env"
fi
# shellcheck source=/dev/null
source "$PKG_ROOT/config/demo.env"
# shellcheck source=/dev/null
source "$PKG_ROOT/lib/common.sh"

# ---- Empresa: namespace de todos os nomes ---------------------------------------------------
COMPANY="$(printf '%s' "$COMPANY" | tr '[:upper:]' '[:lower:]')"
if ! [[ "$COMPANY" =~ ^[a-z][a-z0-9]{2,11}$ ]]; then
  echo "ERRO: COMPANY='$COMPANY' invalido: use 3 a 12 caracteres, minusculas e digitos, comecando por letra." >&2
  return 1 2>/dev/null || exit 1
fi
[ -n "$COMPANY_DISPLAY" ] || COMPANY_DISPLAY="$(printf '%s' "${COMPANY:0:1}" | tr '[:lower:]' '[:upper:]')${COMPANY:1}"
export COMPANY COMPANY_DISPLAY LOCATION EXPOSE_EDGE_PORTS SSH_PUB_KEY SSH_PRIVATE_KEY K3S_VERSION SIZE_K8S SIZE_SMALL FABRIC_SKU
export ARC_LOCATION="${ARC_LOCATION:-$LOCATION}"   # Arc, AIO, Device Registry e schema registry

# ---- Assinatura e tenant (padrao: sessao atual do az) ---------------------------------------
if [ -z "$SUBSCRIPTION_ID" ] || [ -z "$TENANT_ID" ]; then
  _acct=$(az account show --query "[id, tenantId]" -o tsv 2>/dev/null | tr '\n' ' ' || true)
  [ -n "$SUBSCRIPTION_ID" ] || SUBSCRIPTION_ID=$(echo "$_acct" | awk '{print $1}')
  [ -n "$TENANT_ID" ] || TENANT_ID=$(echo "$_acct" | awk '{print $2}')
fi
if [ -z "$SUBSCRIPTION_ID" ]; then
  echo "ERRO: assinatura nao definida. Rode 'az login' ou preencha SUBSCRIPTION_ID em config/demo.env." >&2
  return 1 2>/dev/null || exit 1
fi
export SUBSCRIPTION_ID TENANT_ID ADMIN_UPN

# ---- Estado local por empresa (.state/<COMPANY>): sufixo, kubeconfig, PKI, IPs, known_hosts --
export STATE_DIR="$PKG_ROOT/.state/$COMPANY"
export LOG_DIR="$PKG_ROOT/logs/$COMPANY"
mkdir -p "$STATE_DIR"
if [ -z "${SUFFIX:-}" ]; then
  if [ ! -s "$STATE_DIR/suffix" ]; then
    _c=abcdefghijklmnopqrstuvwxyz0123456789; _s=""
    for _i in 1 2 3 4 5; do _s="$_s${_c:$((RANDOM % 36)):1}"; done
    printf '%s\n' "$_s" > "$STATE_DIR/suffix"
  fi
  SUFFIX="$(cat "$STATE_DIR/suffix")"
fi
if ! [[ "$SUFFIX" =~ ^[a-z0-9]{3,6}$ ]]; then
  echo "ERRO: SUFFIX='$SUFFIX' invalido (3 a 6 minusculas ou digitos). Apague $STATE_DIR/suffix." >&2
  return 1 2>/dev/null || exit 1
fi
export SUFFIX
export KUBECONFIG_FILE="$STATE_DIR/kubeconfig"
export PKI_DIR="$STATE_DIR/pki"
# shellcheck source=/dev/null
[ -f "$STATE_DIR/ips.env" ] && source "$STATE_DIR/ips.env"      # IP_SIM, IP_AIO, IP_CLIENT (gravado no F2)
[ -s "$KUBECONFIG_FILE" ] && export KUBECONFIG="$KUBECONFIG_FILE"

# ---- Resource groups ------------------------------------------------------------------------
export RG_AIO="rg-${COMPANY}-aio"            # rede, VMs, cluster Arc, instancia AIO, Key Vault, identidades
export RG_CLOUD="rg-${COMPANY}-aio-cloud"    # Event Hubs, schema registry, ACR, monitoracao, APIM, Fabric
export TAGS="demo=aio-ot-streaming company=${COMPANY}"

# ---- Rede: uma VNet, tres subnets, VMs com IP publico (sem Bastion, sem NAT Gateway) --------
export VNET="vnet-${COMPANY}-aio";  export VNET_CIDR="10.50.0.0/22"
export SNET_SIM="snet-sim";         export SNET_SIM_CIDR="10.50.0.0/27"     # simuladores de campo
export SNET_AIO="snet-aio";         export SNET_AIO_CIDR="10.50.1.0/26"     # no unico do K3s
export SNET_APPS="snet-apps";       export SNET_APPS_CIDR="10.50.2.0/27"    # VM cliente de TI
export NSG_SIM="nsg-${COMPANY}-sim"; export NSG_AIO="nsg-${COMPANY}-aio"; export NSG_APPS="nsg-${COMPANY}-apps"
export SIM_IP="10.50.0.4"           # IP privado da VM do simulador OT
export AIO_NODE_IP="10.50.1.4"      # IP privado do no: broker 8883 e gateway APIM 8080 (ServiceLB do K3s)
export CLIENT_IP="10.50.2.4"        # IP privado da VM cliente
export OPC_PORT=4840

# ---- Compute --------------------------------------------------------------------------------
export VM_SIM="vm-${COMPANY}-ot-sim"; export VM_AIO="vm-${COMPANY}-aio-01"; export VM_CLIENT="vm-${COMPANY}-client"
export VM_IMAGE="Canonical:ubuntu-24_04-lts:server:latest"
export VM_USER="azureuser"
export DNS_PREFIX="${COMPANY}-${SUFFIX}"                                   # rotulo DNS dos IPs publicos
export AIO_PUBLIC_FQDN="${DNS_PREFIX}-aio.${LOCATION}.cloudapp.azure.com"
export AIO_PUBLIC_IP="${IP_AIO:-}"
export REMOTE_DIR="/home/${VM_USER}/aio-demo-${COMPANY}"                    # ferramentas nas VMs sim e client

# ---- Kubernetes / Arc / AIO -----------------------------------------------------------------
export CLUSTER="arc-${COMPANY}-aio"; export AIO_INST="aio-${COMPANY}"; export ADR_NS="adrns-${COMPANY}"
export SR_NAME="sr-${COMPANY}-${SUFFIX}"; export SR_NS="${COMPANY}-schemas"
export ST_SR="st${COMPANY}sr${SUFFIX}"                                     # storage HNS do schema registry
export UAMI_SECRETS="id-${COMPANY}-aio-secrets"; export UAMI_CLOUD="id-${COMPANY}-aio-cloud"
export KV_NAME="kv-${COMPANY}-${SUFFIX}"; export ACR_NAME="acr${COMPANY}${SUFFIX}"
export DEMO_NS="${COMPANY}-demo"                                           # namespace das apps de demo
export TOOLS_IMAGE="${COMPANY}-demo-tools:1"
export CA_SECRET="${COMPANY}-lab-ca"; export CA_ISSUER="${COMPANY}-ca-issuer"
export AUTHN_NAME="authn-x509"; export AUTHZ_NAME="authz-${COMPANY}"
export MQTT_DNS="mqtt.${COMPANY}.lab"

# ---- Nuvem ----------------------------------------------------------------------------------
export EH_NS="ehns-${COMPANY}-${SUFFIX}"                                   # Event Hubs Standard (Kafka 9093)
export LAW_NAME="law-${COMPANY}-aio"; export AMW_NAME="amw-${COMPANY}-aio"; export GRAFANA_NAME="amg-${COMPANY}-${SUFFIX}"
export APIM_NAME="apim-${COMPANY}-${SUFFIX}"; export APIM_GW="gw-${COMPANY}-edge"
export API_AUDIENCE="api://${COMPANY}-lkv-demo"
export FABRIC_CAPACITY="fc${COMPANY}${SUFFIX}"; export FABRIC_WS="ws-${COMPANY}-ot-streaming"
export FABRIC_EVENTHOUSE="eh-${COMPANY}"; export FABRIC_LAKEHOUSE="lh_${COMPANY}_uns"
export FABRIC_EVENTSTREAM="es-uns"; export FABRIC_DASHBOARD="rtd-${COMPANY}-ot"; export FABRIC_KQLDB="uns"

# ---- UNS (ISA-95) e topicos derivados -------------------------------------------------------
export UNS_REGION UNS_SITE UNS_AREA UNS_LINE UNS_CELL
export UNS_SITE_ROOT="${COMPANY}/${UNS_REGION}/${UNS_SITE}"
export UNS_ROOT="${UNS_SITE_ROOT}/${UNS_AREA}/${UNS_LINE}/${UNS_CELL}"      # empresa/regiao/site/area/linha/celula
export UNS_QUARANTINE="${UNS_SITE_ROOT}/_quarantine"
export UNS_CANARY_PREFIX="${COMPANY}/_canary"
export LKV_REQUEST_TOPIC="${COMPANY}/svc/lkv/request"
export SPB_GROUP="${COMPANY}-${UNS_SITE}"                                  # group_id Sparkplug B
