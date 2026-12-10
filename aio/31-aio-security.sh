#!/usr/bin/env bash
# =============================================================================
# F8 - Listener MQTTS 8883 (mTLS X.509) para clientes fora do cluster: gateway Sparkplug B (VM_SIM),
# aplicacoes de TI (VM_CLIENT) e, se EXPOSE_EDGE_PORTS=true, a estacao do operador pelo IP publico.
# Apps dentro do cluster usam o listener interno padrao (aio-broker:18883) com Service Account Token.
# Executado da estacao (kubectl pela API publica + az). Idempotente: tudo e 'apply'.
#   ./aio/31-aio-security.sh
# =============================================================================
source "$(dirname "$0")/../infra/00-env.sh" || exit 1
init_script
need_kubeconfig
D=$(cd "$(dirname "$0")" && pwd); NSK=azure-iot-operations; TMP=$(mktemp -d)
[ -s "$PKI_DIR/root-ca.crt" ] || die "PKI nao encontrada em $PKI_DIR. Rode antes ./tools/pki.sh"
[ -n "$AIO_PUBLIC_IP" ] || die "IP publico da $VM_AIO desconhecido. Rode antes ./infra/02-vms.sh"

step "Segredo $CA_SECRET com a raiz '$COMPANY_DISPLAY Lab Root CA' e Issuer $CA_ISSUER do cert-manager"
kubectl -n "$NSK" create secret tls "$CA_SECRET" --cert="$PKI_DIR/root-ca.crt" --key="$PKI_DIR/root-ca.key" \
  --dry-run=client -o yaml | kapply
kapply <<Y
apiVersion: cert-manager.io/v1
kind: Issuer
metadata: {name: $CA_ISSUER, namespace: $NSK}
spec: {ca: {secretName: $CA_SECRET}}
Y

step "ConfigMap client-ca (raiz que valida os certificados de cliente)"
kubectl -n "$NSK" create configmap client-ca --from-file=ca.pem="$PKI_DIR/root-ca.crt" --dry-run=client -o yaml | kapply

step "Gerando os arquivos de configuracao a partir dos templates (empresa $COMPANY)"
for f in authn authz listener; do render "$D/config/$f.json" > "$TMP/$f.json"; info "$f.json pronto"; done

step "Autenticacao X.509 ($AUTHN_NAME) e autorizacao allow-only ($AUTHZ_NAME)"
az iot ops broker authn apply -g "$RG_AIO" --instance "$AIO_INST" --broker default --name "$AUTHN_NAME" --config-file "$TMP/authn.json" -o none
az iot ops broker authz apply -g "$RG_AIO" --instance "$AIO_INST" --broker default --name "$AUTHZ_NAME" --config-file "$TMP/authz.json" -o none

step "Listener lst-ext (LoadBalancer 8883; SAN: $AIO_NODE_IP, $AIO_PUBLIC_IP, $MQTT_DNS, $AIO_PUBLIC_FQDN)"
az iot ops broker listener apply -g "$RG_AIO" --instance "$AIO_INST" --broker default --name lst-ext --config-file "$TMP/listener.json" -o none

step "Aguardando o servico e o certificado do listener"
retry 12 10 kubectl -n "$NSK" get svc lst-ext >/dev/null
kubectl -n "$NSK" get svc lst-ext -o wide
kubectl -n "$NSK" get certificate
rm -rf "$TMP"
info "Clientes na VNet: $AIO_NODE_IP:8883 | Estacao do operador: $AIO_PUBLIC_IP:8883 (EXPOSE_EDGE_PORTS=$EXPOSE_EDGE_PORTS)"
