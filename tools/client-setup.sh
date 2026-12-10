#!/usr/bin/env bash
# =============================================================================
# F16 - VM cliente de TI (VM_CLIENT), executado DA ESTACAO: copia ferramentas e certificados
# corp-app-01..03, cria o venv e grava ~/corp-app.env com broker, certificados, Event Hubs e
# os topicos derivados de COMPANY. Idempotente (sobrescreve os arquivos com os valores atuais).
#   ./tools/client-setup.sh            depois:  ./tools/ssh.sh client  ->  source ~/corp-app.env
# =============================================================================
source "$(dirname "$0")/../infra/00-env.sh" || exit 1
init_script
[ -s "$PKI_DIR/corp-app-01.key" ] || die "Certificados corp-app nao encontrados em $PKI_DIR. Rode antes ./tools/pki.sh"
STAGE=$(mktemp -d)

step "Aguardando SSH e cloud-init na $VM_CLIENT"
wait_ssh client

step "Copiando ferramentas Python e certificados (raiz + corp-app-01..03) para $VM_CLIENT:$REMOTE_DIR"
mkdir -p "$STAGE/tools" "$STAGE/pki"
cp "$PKG_ROOT"/tools/*.py "$PKG_ROOT/tools/requirements.txt" "$STAGE/tools/"
cp "$PKI_DIR/root-ca.crt" "$PKI_DIR"/corp-app-0*-chain.crt "$PKI_DIR"/corp-app-0*.key "$STAGE/pki/"
cat > "$STAGE/corp-app.env" <<E
# Gerado por tools/client-setup.sh para a empresa $COMPANY ($(date '+%Y-%m-%d %H:%M'))
export MQTT_HOST=$AIO_NODE_IP MQTT_PORT=8883
export MQTT_CA=$REMOTE_DIR/pki/root-ca.crt MQTT_CERT=$REMOTE_DIR/pki/corp-app-01-chain.crt MQTT_KEY=$REMOTE_DIR/pki/corp-app-01.key
export EH_NS=$EH_NS
export COMPANY=$COMPANY COMPANY_DISPLAY=$COMPANY_DISPLAY UNS_ROOT=$UNS_ROOT SPB_GROUP=$SPB_GROUP
export LKV_REQUEST_TOPIC=$LKV_REQUEST_TOPIC UNS_CANARY_PREFIX=$UNS_CANARY_PREFIX
cd $REMOTE_DIR/tools && source ~/venv/bin/activate
E
push_dir client "$STAGE" "$REMOTE_DIR"
rm -rf "$STAGE"

step "Ambiente Python e arquivo ~/corp-app.env na $VM_CLIENT"
ssh_vm client "set -e; chmod 600 $REMOTE_DIR/pki/*.key; cp $REMOTE_DIR/corp-app.env ~/corp-app.env
  [ -x ~/venv/bin/python ] || python3 -m venv ~/venv
  ~/venv/bin/pip install -q -r $REMOTE_DIR/tools/requirements.txt
  echo '    [client] venv e ~/corp-app.env prontos'"
info "Uso: ./tools/ssh.sh client   e, na VM:   source ~/corp-app.env"
