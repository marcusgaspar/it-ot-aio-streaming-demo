#!/usr/bin/env bash
# =============================================================================
# F3 - PKI de laboratorio (substitui a PKI corporativa). Gera em .state/<COMPANY>/pki:
#   "<COMPANY_DISPLAY> Lab Root CA"
#      |- Issuer do cert-manager no cluster (certificado de servidor do listener lst-ext)
#      |- "<COMPANY_DISPLAY> Lab OT Devices CA" -> ot-spb-gw (gateway Sparkplug B)
#      |- "<COMPANY_DISPLAY> Lab Corp Apps CA"  -> corp-app-01..03 (aplicacoes de TI)
# Idempotente: arquivos existentes NAO sao regerados (regerar a raiz quebraria a confianca do cluster).
#   ./tools/pki.sh
# =============================================================================
source "$(dirname "$0")/../infra/00-env.sh" || exit 1
init_script
mkdir -p "$PKI_DIR"; cd "$PKI_DIR"

step "Configuracao OpenSSL das extensoes (CA, intermediaria e cliente)"
cat > ext.cnf <<'C'
[req]
distinguished_name = dn
prompt = no
[dn]
CN = placeholder
[ca]
basicConstraints=critical,CA:TRUE
keyUsage=critical,keyCertSign,cRLSign
subjectKeyIdentifier=hash
[inter]
basicConstraints=critical,CA:TRUE,pathlen:0
keyUsage=critical,keyCertSign,cRLSign
subjectKeyIdentifier=hash
authorityKeyIdentifier=keyid
[client]
basicConstraints=CA:FALSE
keyUsage=critical,digitalSignature
extendedKeyUsage=clientAuth
subjectKeyIdentifier=hash
authorityKeyIdentifier=keyid
C
key() { openssl ecparam -name prime256v1 -genkey -noout -out "$1.key"; }

step "Raiz: $COMPANY_DISPLAY Lab Root CA"
if [ -s root-ca.crt ] && [ -s root-ca.key ]; then skip "root-ca.crt"
else key root-ca; openssl req -x509 -new -key root-ca.key -sha256 -days 730 -subj "/CN=$COMPANY_DISPLAY Lab Root CA" \
       -out root-ca.crt -extensions ca -config ext.cnf; ok "root-ca.crt gerado"; fi

step "Intermediarias: OT Devices e Corp Apps"
for n in ot corp; do
  CN=$([ "$n" = ot ] && echo "$COMPANY_DISPLAY Lab OT Devices CA" || echo "$COMPANY_DISPLAY Lab Corp Apps CA")
  if [ -s "int-$n.crt" ]; then skip "int-$n.crt ($CN)"; continue; fi
  key "int-$n"; openssl req -new -key "int-$n.key" -subj "/CN=$CN" -out "int-$n.csr" -config ext.cnf
  openssl x509 -req -in "int-$n.csr" -CA root-ca.crt -CAkey root-ca.key -CAcreateserial -days 365 -sha256 \
    -extfile ext.cnf -extensions inter -out "int-$n.crt" 2>/dev/null
  ok "int-$n.crt ($CN)"
done

leaf() { # nome intermediaria
  if [ -s "$1.crt" ]; then skip "$1.crt"; return 0; fi
  key "$1"; openssl req -new -key "$1.key" -subj "/CN=$1" -out "$1.csr" -config ext.cnf
  openssl x509 -req -in "$1.csr" -CA "$2.crt" -CAkey "$2.key" -CAcreateserial -days 180 -sha256 \
    -extfile ext.cnf -extensions client -out "$1.crt" 2>/dev/null
  cat "$1.crt" "$2.crt" > "$1-chain.crt"; ok "$1.crt (emitido por $2)"
}
step "Certificado do gateway Sparkplug B (ot-spb-gw)"
leaf ot-spb-gw int-ot
step "Certificados das aplicacoes de TI (corp-app-01 a 03)"
for c in corp-app-01 corp-app-02 corp-app-03; do leaf "$c" int-corp; done

step "Limpeza e conteudo de $PKI_DIR"
rm -f ./*.csr ./*.srl; chmod 600 ./*.key; ls -1
