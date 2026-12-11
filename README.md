# Demo Azure IoT Operations – OT/IT Streaming (v4.1)

South Central US · cluster K3s de nó único (sem HA) · endpoints públicos · deploy idempotente.

## O que a demo entrega

A demo conecta duas fontes industriais simuladas ao mesmo **Unified Namespace (UNS)**: OPC UA para `britador01` e Sparkplug B para `transportador02`. No AIO, graphs validam contratos, padronizam os dados em `ctx`, convertem °F para °C e calculam KPIs de um minuto. O último valor é servido localmente por MQTT, RPC e REST, sem consultar novamente o PLC.

Seis data flows com persistência em disco enviam as classes de mensagens para o Event Hubs. No Fabric, o Eventstream separa os destinos do Eventhouse e encaminha também a classe raw ao Lakehouse; consultas alimentam o Real-Time Dashboard e as regras configuradas no Activator.

## Arquitetura de ponta a ponta

<!-- mermaid-checked: no \n, no em-dash/en-dash, no {} in labels, subgraphs are id["label"], arrows are --&gt;|"label"|, all subgraphs closed by end, ids unique -->
```mermaid
%%{init: {'theme':'base', 'themeVariables': {
  'primaryColor':'#FFB3BA',
  'primaryTextColor':'#000',
  'primaryBorderColor':'#FF8B94',
  'lineColor':'#BAE1FF',
  'secondaryColor':'#BAE1FF',
  'tertiaryColor':'#FFFFFF'
}}}%%
flowchart LR
    rOpc["OPC UA"] --> rAio["AIO - UNS e processamento"]
    rSpb["Sparkplug B"] --> rAio
    rAio -->|"Seis data flows"| rEh["Event Hubs Standard"]
    rAio --> rLocal["LKV, RPC e REST local"]
    rEh --> rEs["Fabric Eventstream"]
    rEs -->|"Classes separadas"| rHouse[("Eventhouse")]
    rEs -->|"Somente raw"| rLake[("Lakehouse")]
    rHouse --> rResults["Dashboard e Activator"]
```

O caminho é direto da borda para a nuvem, com consumidores independentes. O nó único é um limite deliberado do laboratório, não uma arquitetura de alta disponibilidade.

## Documentação e resultado final

Os guias técnicos em inglês reconstruem os desenhos de referência com exemplos públicos Contoso e refletem os scripts do repositório, sem reproduzir nomes ou dados de um ambiente real.

| Documento | Conteúdo |
| --- | --- |
| [Arquitetura](docs/architecture.md) | Visão lógica, componentes, VMs, protocolos, segurança, persistência e diferenças em relação às imagens de referência. |
| [Fluxo de dados e UNS](docs/data-flow.md) | Sete etapas da origem ao Fabric, tópicos, envelope canônico, rotas, retenções e tratamento de rejeições. |
| [Resultado final e evidências](docs/demo-outcome.md) | Estado esperado, canvas final do Fabric, verificações por camada e limites do que cada evidência comprova. |
| [Real-Time Dashboard da demo](docs/realtime-dashboard.md) | Três páginas e 15 visuais para ativos, qualidade e saúde ponta a ponta; consultas e definição reproduzível com atualização de 30 s. |
| [Canvas final do Fabric](fabric/es-uns-fluxo-final.svg) | Seis filtros, streams derivados e destinos; [fonte editável](fabric/es-uns-fluxo-final.excalidraw). |
| [Runbook](RUNBOOK.md) | Deploy F0–F16, configuração no portal, validação, cenários e operação do laboratório. |
| [Roteiro de terminal](deploy-script.txt) | Sequência de comandos para a estação do operador. |

Ao final, devem ser observáveis:

- **Borda:** mensagens raw das duas fontes, `ctx` padronizado, agregados e último valor disponível localmente.
- **Nuvem:** dados nas tabelas Bronze/Silver/Gold e de observabilidade, além da classe raw no Lakehouse.
- **Experiência de demonstração:** indicadores atuais no dashboard e alertas entregues conforme as regras do Activator configuradas.

**Criar recursos não comprova ingestão.** O F15 ainda requer conexões, filtros, destinos, publicação, regras e blocos no portal. Os documentos descrevem o resultado esperado e como verificá-lo; as imagens não substituem evidências de execução.

**Diferenças importantes das imagens:** os scripts usam Event Hubs **Standard, 1 TU**, não Premium, e retenção de **7 dias para `uns-evt`**, não 30 dias. O canário auxilia a verificar avanço e lacunas em um intervalo controlado, sem constituir garantia universal de perda zero.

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
