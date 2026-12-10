#!/usr/bin/env bash
# =============================================================================
# F9 - Simuladores de campo na VM_SIM, executado DA ESTACAO: copia as ferramentas e os certificados
# do gateway Sparkplug B e roda ot/node/ot-sim-setup.sh por SSH (OPC PLC + servico spb-gw).
# Idempotente: container e servico existentes sao mantidos (so reinicia se algo mudou).
#   ./ot/run-ot-sim.sh
# =============================================================================
source "$(dirname "$0")/../infra/00-env.sh" || exit 1
init_script
[ -s "$PKI_DIR/ot-spb-gw.key" ] || die "Certificado ot-spb-gw nao encontrado em $PKI_DIR. Rode antes ./tools/pki.sh"
STAGE=$(mktemp -d)

step "Aguardando SSH e cloud-init na $VM_SIM"
wait_ssh sim

step "Copiando ferramentas Python e certificados (raiz + ot-spb-gw) para $VM_SIM:$REMOTE_DIR"
mkdir -p "$STAGE/tools" "$STAGE/pki"
cp "$PKG_ROOT"/tools/*.py "$PKG_ROOT/tools/requirements.txt" "$STAGE/tools/"
cp "$PKI_DIR/root-ca.crt" "$PKI_DIR/ot-spb-gw-chain.crt" "$PKI_DIR/ot-spb-gw.key" "$STAGE/pki/"
push_dir sim "$STAGE" "$REMOTE_DIR"
ssh_vm sim "chmod 600 '$REMOTE_DIR/pki/ot-spb-gw.key'"
rm -rf "$STAGE"

step "Subindo OPC PLC e gateway Sparkplug B na $VM_SIM (broker em $AIO_NODE_IP:8883, grupo $SPB_GROUP)"
ssh_vm sim "REMOTE_DIR='$REMOTE_DIR' MQTT_HOST='$AIO_NODE_IP' COMPANY='$COMPANY' SPB_GROUP='$SPB_GROUP' bash -s" \
  < "$PKG_ROOT/ot/node/ot-sim-setup.sh"
info "OPC UA: opc.tcp://$SIM_IP:$OPC_PORT | Sparkplug B: spBv1.0/$SPB_GROUP/#"
