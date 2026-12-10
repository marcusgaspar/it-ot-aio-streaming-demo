#!/usr/bin/env bash
# =============================================================================
# Executado NA VM_SIM (via SSH, como azureuser) por ot/run-ot-sim.sh. Idempotente.
# Sobe o OPC PLC (OPC UA 4840, SignAndEncrypt) e o gateway Sparkplug B (servico spb-gw).
# Variaveis recebidas: REMOTE_DIR, MQTT_HOST, COMPANY, SPB_GROUP
# =============================================================================
set -euo pipefail
log() { echo "[$(date '+%Y-%m-%d %H:%M:%S')]     [ot-sim] $*"; }
: "${REMOTE_DIR:?}" "${MQTT_HOST:?}" "${SPB_GROUP:?}"
cd "$REMOTE_DIR/tools"
OT_IP=$(hostname -I | awk '{print $1}')

log "OPC PLC (alarmes, eventos, nos lentos e rapidos; SignAndEncrypt; aceita o certificado do cliente)"
if docker ps --format '{{.Names}}' | grep -qx opcplc; then log "container opcplc ja esta rodando"
elif docker ps -a --format '{{.Names}}' | grep -qx opcplc; then log "container opcplc parado: iniciando"; docker start opcplc >/dev/null
else
  log "criando o container opcplc"
  docker run -d --restart unless-stopped --name opcplc -p 4840:4840 mcr.microsoft.com/iotedge/opc-plc:latest \
    --pn=4840 --autoaccept --ph=opcplc-ot --cdn="$OT_IP,opcplc-ot" --alm --ses \
    --sn=5 --sr=10 --st=uint --fn=5 --fr=1 --ft=uint --gn=2 --msec=10 >/dev/null
  sleep 10
fi
docker logs --tail 5 opcplc 2>&1 | sed 's/^/        /'

log "Certificado do servidor OPC UA (para 'az iot ops connector opcua trust add' em producao)"
docker cp opcplc:/app/pki/own/certs ./opcplc-certs >/dev/null 2>&1 || log "certificado ainda nao disponivel (sem impacto na demo)"

log "Ambiente Python do gateway Sparkplug B"
[ -x "$HOME/venv/bin/python" ] || python3 -m venv "$HOME/venv"
"$HOME/venv/bin/pip" install -q -r requirements.txt
if [ ! -f sparkplug_b_pb2.py ]; then
  log "gerando sparkplug_b_pb2.py a partir do proto oficial (Eclipse Tahu)"
  curl -fsSL -o sparkplug_b.proto https://raw.githubusercontent.com/eclipse-tahu/tahu/master/sparkplug_b/sparkplug_b.proto
  protoc --python_out=. sparkplug_b.proto
fi

log "Servico spb-gw -> broker $MQTT_HOST:8883 (mTLS ot-spb-gw), grupo $SPB_GROUP"
ENVF="$HOME/spb.env"
NEWENV=$(cat <<E
MQTT_HOST=$MQTT_HOST
MQTT_PORT=8883
MQTT_CA=$REMOTE_DIR/pki/root-ca.crt
MQTT_CERT=$REMOTE_DIR/pki/ot-spb-gw-chain.crt
MQTT_KEY=$REMOTE_DIR/pki/ot-spb-gw.key
COMPANY=$COMPANY
SPB_GROUP=$SPB_GROUP
E
)
UNIT=$(cat <<S
[Unit]
Description=Gateway Sparkplug B simulado ($SPB_GROUP)
After=network-online.target docker.service
[Service]
User=$USER
WorkingDirectory=$REMOTE_DIR/tools
EnvironmentFile=$ENVF
ExecStart=$HOME/venv/bin/python $REMOTE_DIR/tools/spb_sim.py
Restart=always
[Install]
WantedBy=multi-user.target
S
)
CHANGED=0
[ -f "$ENVF" ] && [ "$(cat "$ENVF")" = "$NEWENV" ] || { printf '%s\n' "$NEWENV" > "$ENVF"; CHANGED=1; }
if [ -f /etc/systemd/system/spb-gw.service ] && [ "$(cat /etc/systemd/system/spb-gw.service)" = "$UNIT" ]; then :; else
  printf '%s\n' "$UNIT" | sudo tee /etc/systemd/system/spb-gw.service >/dev/null; CHANGED=1; fi
sudo systemctl daemon-reload
sudo systemctl enable spb-gw >/dev/null 2>&1
if [ "$CHANGED" = 1 ] || ! systemctl is-active --quiet spb-gw; then log "(re)iniciando spb-gw"; sudo systemctl restart spb-gw; sleep 3
else log "spb-gw ja ativo e sem mudancas"; fi
systemctl status spb-gw --no-pager | head -5 | sed 's/^/        /'
