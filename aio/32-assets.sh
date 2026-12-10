#!/usr/bin/env bash
# =============================================================================
# F10 - Device + asset OPC UA no Azure Device Registry. Executado da estacao.
# O conector OPC UA da instancia AIO_INST le o OPC PLC simulado (VM_SIM, porta 4840, SignAndEncrypt)
# e publica no UNS em UNS_ROOT/<ativo>/raw | raw-lento | evt.
# Idempotente: device, endpoint, asset, datasets, data points, grupo de eventos e eventos sao
# verificados antes de cada 'create/add' (e "ja existe" conta como sucesso).
#   ./aio/32-assets.sh
# =============================================================================
source "$(dirname "$0")/../infra/00-env.sh" || exit 1
init_script
RG=$RG_AIO; INST=$AIO_INST; DEV=opcplc; EP=opcplc-ep; ASSET=britador01; T="$UNS_ROOT"
ensure_extension azure-iot-ops

step "Device $DEV (servidor OPC UA simulado)"
if exists az iot ops ns device show -n "$DEV" -g "$RG" --instance "$INST"; then skip "device $DEV"
else info "Criando o device $DEV"; az iot ops ns device create -n "$DEV" -g "$RG" --instance "$INST" -o none; fi

step "Endpoint de entrada $EP: opc.tcp://$SIM_IP:$OPC_PORT (Basic256Sha256, SignAndEncrypt)"
if [ -n "$(azv az iot ops ns device show -n "$DEV" -g "$RG" --instance "$INST" --query "properties.endpoints.inbound.\"$EP\".address")" ]; then
  skip "endpoint $EP"
else
  info "Adicionando o endpoint $EP"
  create_tolerant az iot ops ns device endpoint inbound add opcua --device "$DEV" -g "$RG" -i "$INST" --name "$EP" \
    --endpoint-address "opc.tcp://$SIM_IP:$OPC_PORT" --security-policy Basic256Sha256 --security-mode signAndEncrypt --accept-certs
fi
# Producao: em vez de --accept-certs, confie no certificado do servidor:
#   az iot ops connector opcua trust add --instance $INST -g $RG --certificate-file ./opcplc.der

step "Asset $ASSET"
if exists az iot ops ns asset show -n "$ASSET" -g "$RG" --instance "$INST"; then skip "asset $ASSET"
else
  info "Criando o asset $ASSET"
  az iot ops ns asset opcua create --name "$ASSET" -i "$INST" -g "$RG" --device "$DEV" --endpoint "$EP" \
    --description "Britador primario - ${UNS_LINE} (simulado OPC PLC)" -o none
fi
# Listas atuais do asset (para pular o que ja existe)
has() { # has <JMESPath> -> 0 se a consulta devolver algo
  [ -n "$(azv az iot ops ns asset show -n "$ASSET" -g "$RG" --instance "$INST" --query "$1")" ]
}
dataset() { # nome publish-ms sampling-ms queue keyframe topico retain ttl
  if has "properties.datasets[?name=='$1'].name | [0]"; then skip "dataset $1"
  else info "Adicionando o dataset $1 (publica a cada $2 ms) -> $6"
    create_tolerant az iot ops ns asset opcua dataset add --asset "$ASSET" -i "$INST" -g "$RG" --name "$1" --data-source "" \
      --publish-int "$2" --sampling-int "$3" --queue-size "$4" --key-frame-count "$5" \
      --dest topic="$6" retain="$7" qos=Qos1 ttl="$8"
  fi
}
datapoint() { # dataset nome no-OPC-UA
  if has "properties.datasets[?name=='$1'] | [0].dataPoints[?name=='$2'].name | [0]"; then skip "data point $1/$2"
  else info "Adicionando o data point $1/$2 ($3)"
    create_tolerant az iot ops ns asset opcua datapoint add --asset "$ASSET" -i "$INST" -g "$RG" --dataset "$1" --name "$2" --data-source "$3"
  fi
}

step "Dataset CRITICO (1 s, amostragem 500 ms, key frame a cada 10) -> $T/$ASSET/raw"
dataset critico 1000 500 5 10 "$T/$ASSET/raw" Keep 3600
datapoint critico seq "ns=3;s=StepUp"
datapoint critico corrente_motor_a "ns=3;s=SpikeData"
datapoint critico vibracao_mm_s "ns=3;s=DipData"
datapoint critico rpm "ns=3;s=FastUInt1"

step "Dataset LENTO (10 s) -> $T/$ASSET/raw-lento"
dataset lento 10000 5000 1 0 "$T/$ASSET/raw-lento" Keep 86400
datapoint lento temp_mancal_c "ns=3;s=PositiveTrendData"
datapoint lento horimetro_h "ns=3;s=SlowUInt1"

step "Grupo de eventos 'alarmes' (alarmes do servidor) -> $T/$ASSET/evt"
if has "properties.eventGroups[?name=='alarmes'].name | [0]"; then skip "grupo de eventos alarmes"
else info "Adicionando o grupo de eventos alarmes"
  create_tolerant az iot ops ns asset opcua event-group add --asset "$ASSET" -i "$INST" -g "$RG" --name alarmes --data-source "" \
    --dest topic="$T/$ASSET/evt" retain=Never qos=Qos1 ttl=604800
fi
if has "properties.eventGroups[?name=='alarmes'] | [0].events[?name=='server-alarms'].name | [0]"; then skip "evento server-alarms"
else info "Adicionando o evento server-alarms (ns=0;i=2253)"
  create_tolerant az iot ops ns asset opcua event add --asset "$ASSET" -i "$INST" -g "$RG" --event-group alarmes --name server-alarms --data-source "ns=0;i=2253"
fi

# Heartbeat do SERVIDOR OPC UA (AIO 2607+): ligado por padrao em todo endpoint de entrada (serverHeartbeat.enabled=true).
# Abre UMA sessao de monitoramento (no CurrentTime, i=2258) e marca o endpoint como nao saudavel poucos segundos depois que o
# servidor para -> sinal nativo de produtor desconectado (cenario 5). Metrica: aio.opc.commander.server.heartbeat.state
# O heartbeat de DATASET (2610) NAO e usado: ele escreve um contador no servidor OPC UA (contraria a postura somente leitura).
step "Resumo dos assets"
az iot ops ns asset query -g "$RG" --instance "$INST" -o table 2>/dev/null || az iot ops ns asset list -g "$RG" -i "$INST" -o table
