# Demo Azure IoT Operations – OT/IT Streaming (v4.1)

South Central US · cluster K3s de nó único (sem HA) · endpoints públicos · deploy idempotente.

## Configuração pública e local

[config/demo.env](config/demo.env) contém somente valores de exemplo, sem assinatura, tenant, conta ou IP pessoal. Para personalizar sem versionar dados do seu ambiente, copie esse arquivo para `config/demo.local.env`, que é ignorado pelo Git, e edite a cópia local.

Os scripts carregam a configuração local antes dos defaults públicos; variáveis definidas no terminal continuam tendo prioridade quando os valores usam o formato `${VAR:-valor}`. Não versione `.state/`, logs, kubeconfig, certificados ou chaves. A criação dos recursos pode gerar cobranças na sua assinatura Azure.

## Início rápido (tudo na sua estação)

```bash
az login && az account set -s <assinatura>
vi config/demo.local.env           # COMPANY e, se quiser, ALLOWED_SOURCE_IP; arquivo não versionado
./deploy.sh all                    # F0..F16; se algo falhar: corrija e ./deploy.sh from <Fn>
source infra/00-env.sh             # variáveis e KUBECONFIG no seu terminal
./tools/ssh.sh aio|sim|client      # SSH nas VMs
```

Depois: passos do Fabric no portal (RUNBOOK.md, F15) e os cenários 1 a 5.

Se as VMs já usam JIT no Defender for Cloud, solicite antes a janela de acesso (3 h, IP /32, somente políticas existentes):

```bash
bash tools/jit-access.sh --dry-run
bash tools/jit-access.sh
```

Portas, pré-requisitos e limitações: [acesso JIT no runbook](RUNBOOK.md#acesso-jit-antes-da-validação).

Antes dos cenários, valide a fundação sem alterar recursos:

```bash
bash tools/validate-env.sh                  # cloud + edge + fabric
bash tools/validate-env.sh --scope fabric   # repetir somente uma camada
```

Saída por verificação e relatórios `.log`/`.json` em `logs/<COMPANY>/`. Código 0 significa checagens automatizadas aprovadas, 1 indica falhas e 2 indica pendências. Pré-requisitos, credenciais opcionais e limites: [validação pré-demo no runbook](RUNBOOK.md#validação-pré-demo-somente-leitura).

## Regras do pacote

- **Nome da empresa:** COMPANY (config/demo.env ou variável do terminal) deriva todos os nomes:
  recursos Azure, UNS_ROOT, grupo Sparkplug B, certificados, namespace das apps e itens do Fabric.
  `COMPANY=contoso ./deploy.sh all` cria um segundo ambiente sem conflito.
- **Idempotência:** cada script verifica antes de criar; rodar de novo pula o que já existe.
- **Rastreabilidade:** echo com data e hora antes de cada bloco ("PASSO n") e de cada ação;
  log em logs/<COMPANY>/; estado local em .state/<COMPANY>/ (sufixo, IPs, kubeconfig, PKI).
- **Conectividade:** todos os serviços com endpoint público; VMs com IP público e entrada
  (22, 6443, 8883, 8080) só a partir do IP do operador. Sem Bastion, NAT Gateway ou Private Endpoint.
- **Templates:** JSON/YAML em aio/ e tools/k8s usam marcadores __CHAVE__ preenchidos no apply.

| Passo | Script |
|---|---|
| F0 Pré-check | infra/00-preflight.sh |
| F1 Rede e NSGs | infra/01-network.sh |
| F2 VMs | infra/02-vms.sh |
| F3 PKI | tools/pki.sh |
| F4 Nuvem | cloud/20-cloud-base.sh |
| F5 K3s | cluster/10-k3s-node.sh |
| F6 Arc | cluster/11-arc-connect.sh |
| F7 AIO | aio/30-aio-deploy.sh |
| F8 Listener | aio/31-aio-security.sh |
| F9 Simuladores | ot/run-ot-sim.sh |
| F10 Assets | aio/32-assets.sh |
| F11 Data flows | aio/33-dataflows.sh |
| F12 Observabilidade | aio/34-observability.sh |
| F13 Apps | aio/35-apps.sh |
| F14 APIM | aio/36-apim-gateway.sh |
| F15 Fabric | fabric/40-fabric.sh |
| F16 VM cliente | tools/client-setup.sh |

Cenários: scenarios/s3-outage.sh e scenarios/s5-signals.sh. Pausa: tools/lab-stop.sh / lab-start.sh.
Remoção: infra/98-teardown.sh (pede o nome da empresa). Detalhes: RUNBOOK.md.
