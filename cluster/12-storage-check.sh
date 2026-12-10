#!/usr/bin/env bash
# =============================================================================
# Valida se a storage class local-path aceita ReadWriteOncePod (persistencia do broker). Executado da estacao.
# Idempotente: recria o PVC e o pod de teste e os remove no final.
#   ./cluster/12-storage-check.sh
# =============================================================================
source "$(dirname "$0")/../infra/00-env.sh" || exit 1
init_script
need_kubeconfig

step "Removendo restos de um teste anterior"
kubectl delete pod/rwop-test pvc/rwop-test -n default --ignore-not-found --wait=true >/dev/null

step "Criando PVC ReadWriteOncePod e pod de teste"
kapply <<'Y'
apiVersion: v1
kind: PersistentVolumeClaim
metadata: {name: rwop-test, namespace: default}
spec: {accessModes: [ReadWriteOncePod], storageClassName: local-path, resources: {requests: {storage: 1Gi}}}
---
apiVersion: v1
kind: Pod
metadata: {name: rwop-test, namespace: default}
spec:
  containers: [{name: c, image: busybox, command: ["sh","-c","echo ok > /d/t && sleep 30"], volumeMounts: [{name: v, mountPath: /d}]}]
  volumes: [{name: v, persistentVolumeClaim: {claimName: rwop-test}}]
Y

step "Aguardando o pod (ate 2 min)"
if kubectl wait --for=condition=Ready pod/rwop-test -n default --timeout=120s; then ok "RWOP OK em local-path"
else warn "RWOP FALHOU: use Azure Container Storage enabled by Azure Arc (ACSA) ou outro provisionador"; fi

step "Limpando o teste"
kubectl delete pod/rwop-test pvc/rwop-test -n default --ignore-not-found --wait=false >/dev/null
