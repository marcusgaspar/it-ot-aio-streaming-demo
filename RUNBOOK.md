---
title: Contoso OT/IT Streaming – Runbook do Ambiente de Demo (v4.1, endpoints públicos e deploy idempotente)
subject: Azure IoT Operations 2610, Event Hubs Standard e Microsoft Fabric – foco no fluxo de ingestão
author: Microsoft Brasil – Solution Engineering
---

# Contoso OT/IT Streaming – Runbook do Ambiente de Demo (v4.1)

South Central US · nó único · endpoints públicos · deploy idempotente — dezembro de 2026

[TOC]

# 1. Objetivo e como usar este documento

Este runbook descreve como montar, no Azure, a versão 4.1 do laboratório de demonstração do RFI de Streaming de Dados OT/IT da Contoso. A v4.1 mantém tudo o que a v4 definiu (South Central US, um cluster K3s de um nó, uma instância do Azure IoT Operations, sem zonas Purdue e sem alta disponibilidade) e simplifica a implantação em quatro pontos: todos os serviços usam endpoint público, sem private connectivity; todos os scripts são idempotentes e podem ser executados de novo depois de um erro; cada bloco de comandos imprime a ação com data e hora e grava log; e o nome da empresa vem de uma variável de ambiente, COMPANY, da qual derivam todos os nomes.

Os 16 requisitos marcados como "Demo Requested = Yes" continuam cobertos, em cinco cenários. O documento acompanha o deck "Contoso OT-IT Streaming – Arquitetura Simplificada (v4.1)" e o pacote Contoso_AIO_Demo_Scripts_v4.1_SCUS_Publico.zip. A seção 2 descreve a arquitetura, a seção 3 a configuração e o modelo de execução, a seção 4 provisiona a fundação e as seções 5 a 9 detalham os cenários.

| Cenário                                          | Requisitos cobertos                        |
| ------------------------------------------------ | ------------------------------------------ |
| 1. Ingestão, LKV e fan-out                       | DAT-002, DAT-003, EVT-001, EVT-003, RF-014 |
| 2. UNS, protocolos e request/reply               | EVT-002, EVT-004, INT-002                  |
| 3. Proteção da fonte, store-and-forward e replay | DAT-006, EVT-005                           |
| 4. Qualidade de dados, camadas e linhagem        | RF-017, MOD-002, MOD-004, MOD-006, GOV-004 |
| 5. Observabilidade da informação                 | OPS-005                                    |

Fora do escopo da demo: ARQ-001 (arquitetura em zonas com IDMZ), IDMZ-003 (broker, gateway ou proxy dedicado por zona) e PER-003 (escala horizontal, clustering, balanceamento e ausência de ponto único de falha). As respostas do RFI a esses itens continuam válidas para produção.

Convenções: os exemplos usam COMPANY=contoso, então os nomes aparecem como rg-contoso-aio, vm-contoso-aio-01 e tópicos contoso/…; com outro valor de COMPANY, troque "contoso" pelo valor escolhido. <sufixo> é o código de 5 caracteres gerado uma vez por empresa. "Estação" é o seu terminal com Azure CLI logado, onde rodam todos os scripts de deploy. Itens marcados como **validar** dependem de sintaxe ou comportamento a conferir no primeiro uso.

# 2. Arquitetura do laboratório

## 2.1 O que mudou em relação à v4

| Tema                      | v4                                                 | v4.1                                                                                                                                                          |
| ------------------------- | -------------------------------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| Conectividade com o Azure | Event Hubs público; demais serviços no padrão      | Todos os serviços com endpoint público (Event Hubs, Storage, Key Vault, ACR, Monitor, Grafana, APIM, Fabric, Arc e AIO), sem Private Endpoint nem DNS privado |
| Acesso às VMs             | Bastion Standard (SSH e túnel); VMs sem IP público | IP público Standard em cada VM; SSH direto, liberado só para o IP do operador                                                                                 |
| Saída para a Internet     | NAT Gateway                                        | IP público de cada VM; sem NAT Gateway                                                                                                                        |
| Onde os scripts rodam     | Estação e vm-aio-01 (az login no nó)               | Tudo na estação: SSH para as VMs; kubectl, helm e Arc pela API pública do K3s (porta 6443)                                                                    |
| Broker MQTTS e API LKV    | 10.50.1.4, só dentro da VNet                       | 10.50.1.4 na VNet e o IP público do nó para o operador (8883 e 8080)                                                                                          |
| Nomes                     | Fixos                                              | Derivados de COMPANY (config/demo.env): recursos, UNS_ROOT, grupo Sparkplug B, certificados, namespace das apps e itens do Fabric                             |
| Execução                  | Scripts em sequência, sem retomada                 | Idempotentes, com echo de cada ação, log por empresa e ./deploy.sh all (retomada com ./deploy.sh from Fn)                                                     |

Ficam sem mudança a região, o cluster de nó único, a cardinalidade do broker, o namespace UNS (agora parametrizado), os assets OPC UA, os quatro graphs, o decoder Sparkplug B, o LKV service, o gateway do API Management, os seis event hubs, o Eventhouse com o medalhão Bronze/Silver/Gold e as funções KQL de observabilidade.

## 2.2 Visão lógica

O caminho do dado tem cinco etapas:

1. Fontes simuladas na vm-contoso-ot-sim: o OPC PLC (OPC UA na porta 4840, SignAndEncrypt) e um gateway Sparkplug B, que publica no broker em 10.50.1.4:8883 com mTLS.
2. Borda: na vm-contoso-aio-01, o K3s de nó único roda a instância aio-contoso. Ela lê o OPC PLC com o conector OPC UA, publica no broker MQTT (UNS) e processa o dado com data flow graphs (validação de schema, padronização, quarentena, KPI de 1 minuto e throttle). O decoder Sparkplug B e o LKV service rodam como pods no mesmo nó.
3. Entrega à nuvem: seis data flows com persistência em disco publicam cada classe UNS no seu event hub, pelo endpoint público do Event Hubs, com identidade gerenciada.
4. Nuvem: o Fabric Eventstream lê o Event Hubs e grava no Eventhouse (Bronze, Silver e Gold) e no Lakehouse. O Activator e o Real-Time Dashboard consomem o Eventhouse.
5. Consumidores de TI, na vm-contoso-client: MQTT em 10.50.1.4:8883, REST pelo gateway do APIM em 10.50.1.4:8080 e Kafka ou AMQP no Event Hubs. A estação do operador também pode consumir MQTT e REST pelo IP público do nó.

## 2.3 Rede, acesso e endereçamento

| VNet / subnet e NSG            | Faixa        | Conteúdo e regras de entrada                                                           |
| ------------------------------ | ------------ | -------------------------------------------------------------------------------------- |
| vnet-contoso-aio             | 10.50.0.0/22 | VNet única em South Central US                                                         |
| snet-sim + nsg-contoso-sim   | 10.50.0.0/27 | vm-contoso-ot-sim 10.50.0.4 e IP público; entrada: SSH 22 do operador                |
| snet-aio + nsg-contoso-aio   | 10.50.1.0/26 | vm-contoso-aio-01 10.50.1.4 e IP público; entrada do operador: 22, 6443, 8883 e 8080 |
| snet-apps + nsg-contoso-apps | 10.50.2.0/27 | vm-contoso-client 10.50.2.4 e IP público; entrada: SSH 22 do operador                |

Cada VM tem um IP público Standard estático com rótulo DNS contoso-<sufixo>-{sim|aio|client}.southcentralus.cloudapp.azure.com. A saída para a Internet usa esse IP; as subnets são criadas sem saída padrão. Não há Bastion, NAT Gateway nem load balancer.

A entrada é aberta somente para ALLOWED_SOURCE_IP: por padrão, o IP público atual da estação, detectado a cada execução. Os scripts recusam 0.0.0.0/0. Se o seu IP mudar, rode de novo ./infra/01-network.sh: ele só atualiza a origem das regras. Com EXPOSE_EDGE_PORTS=false, as portas 8883 e 8080 deixam de ser expostas e a estação usa só SSH e a API do Kubernetes.

O tráfego dentro da VNet segue as regras padrão. O ServiceLB do K3s publica os serviços do tipo LoadBalancer (lst-ext na 8883 e o gateway do APIM na 8080) no IP do nó; dentro da VNet o endereço é 10.50.1.4 e, de fora, o Azure encaminha o IP público da VM para o mesmo nó. Nos cenários 3 e 5, regras de saída DEMO no nsg-contoso-aio simulam a queda do Event Hubs ou da Internet; o SSH e o kubectl do operador, que são de entrada, continuam funcionando.

## 2.4 Computação e cluster

| VM                  | Tamanho         | Função                                                               |
| ------------------- | --------------- | -------------------------------------------------------------------- |
| vm-contoso-ot-sim | Standard_D2s_v5 | OPC PLC e gateway Sparkplug B simulados                              |
| vm-contoso-aio-01 | Standard_D8s_v5 | K3s v1.33.6 de nó único, Azure Arc, AIO aio-contoso (SKU Standard) |
| vm-contoso-client | Standard_D2s_v5 | Consumidores, replay e testes                                        |

O conjunto soma 3 VMs e 12 vCPU. O nó não recebe Azure CLI nem Helm: o Arc, o AIO, o kubectl e o helm rodam da estação, com o kubeconfig que o F5 grava em .state/contoso/kubeconfig apontando para a API pública do K3s. O certificado da API inclui o IP privado, o IP público e o FQDN do nó.

A configuração do broker é a mesma da v4 e é definida no deploy:

| Parâmetro                                          | Valor                                                                                  |
| -------------------------------------------------- | -------------------------------------------------------------------------------------- |
| Frontend (réplicas × workers)                      | 1 × 2                                                                                  |
| Backend (partições, fator de redundância, workers) | 1, RF 2, 1                                                                             |
| Perfil de memória                                  | Medium                                                                                 |
| Limites de CPU gerados pelo broker                 | Desabilitados                                                                          |
| Persistência em disco                              | 10 GB: mensagens retidas, state store e filas dos data flows e de sessões persistentes |
| Buffer de mensagens em disco                       | 2 GB                                                                                   |
| Expiração de sessão e de mensagem                  | 24 h                                                                                   |
| Fila por assinante                                 | 100.000 mensagens (DropOldest)                                                         |

O broker tem dois listeners:

- aio-broker:18883, interno, com Service Account Token, usado pelos data flows e pelas apps do cluster.
- lst-ext:8883, com mTLS X.509 e autorização allow-only, em 10.50.1.4 e no IP público do nó. O certificado de servidor inclui os dois IPs, o FQDN público e mqtt.contoso.lab. O gateway Sparkplug B só publica em spBv1.0/contoso-site1/#; as apps de TI leem contoso/#, chamam a RPC do LKV e só leem o state store.

Os perfis de data flow pf-stateless, pf-stateful e pf-cloud têm 1 instância cada.

## 2.5 Dados: UNS, graphs e Fabric

O namespace UNS é UNS_ROOT/{ativo}/{classe}, com UNS_ROOT = COMPANY/region1/site1/area1/line1/cell1 (no exemplo, `contoso/region1/site1/area1/line1/cell1`). Região, site, área, linha e célula também são variáveis em config/demo.env. As classes são raw, ctx, agg, evt, state e \_quarantine.

1. O conector OPC UA lê o britador01 (dataset crítico de 1 s, dataset lento de 10 s e grupo de alarmes) e publica em …/britador01/raw, raw-lento e evt.
2. O gateway Sparkplug B (grupo contoso-site1) publica o transportador02 em °F. O decoder republica em …/transportador02/raw, no mesmo formato do conector.
3. Os graphs dfg-q-britador01 e dfg-q-transportador02 validam o raw contra o contrato do schema registry. O válido vira o envelope canônico (ctx, em °C) e o inválido vai para contoso/region1/site1/\_quarantine/{ativo} com o payload original e o motivo.
4. O dfg-agg-britador01 calcula KPIs de 1 minuto (agg) e o dfg-throttle-loadgen limita um tópico ruidoso a 50 mensagens por segundo.
5. O LKV service grava o último valor no state store e no tópico retido …/state, e responde a RPC (contoso/svc/lkv/request) e a API REST.
6. Seis data flows, com persistência em disco, publicam cada classe no seu event hub.
7. O Eventstream grava as tabelas bronze_raw, silver_ctx, gold_edge_agg, events, bronze_quarantine e canary. A materialized view gold_kpi_1m e a update policy silver_from_raw completam o medalhão.

Os arquivos de graphs, data flows, autorização, listener e apps do pacote são templates com marcadores (**UNS_ROOT**, **COMPANY**, **SR_NS**, **EH_NS** e outros); os scripts trocam os marcadores pelos valores do ambiente antes de cada apply. As apps do cluster recebem os mesmos valores pelo ConfigMap demo-config.

## 2.6 Resource groups, região e convenção de nomes

| Resource group         | Conteúdo                                                                                                                                                                                      | Região           |
| ---------------------- | --------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- | ---------------- |
| rg-contoso-aio       | VNet, NSGs, 3 VMs com IP público, Key Vault, identidades id-contoso-aio-secrets e id-contoso-aio-cloud; cluster Arc arc-contoso-aio, instância aio-contoso, namespace adrns-contoso | South Central US |
| rg-contoso-aio-cloud | Event Hubs Standard, schema registry e storage, ACR, Log Analytics, Azure Monitor workspace, Managed Grafana, API Management Developer e capacidade Fabric F8                                 | South Central US |

| Item                               | Padrão do nome                                                                                           | Exemplo (COMPANY=contoso) |
| ---------------------------------- | -------------------------------------------------------------------------------------------------------- | --------------------------- |
| Resource groups                    | rg-COMPANY-aio e rg-COMPANY-aio-cloud                                                                    | rg-contoso-aio            |
| VMs                                | vm-COMPANY-ot-sim, -aio-01 e -client                                                                     | vm-contoso-aio-01         |
| Cluster, instância e namespace ADR | arc-COMPANY-aio, aio-COMPANY, adrns-COMPANY                                                              | aio-contoso               |
| Nomes globais                      | ehns-, kv-, apim-, amg-, sr-COMPANY-<sufixo>; acrCOMPANY<sufixo>; stCOMPANYsr<sufixo>; fcCOMPANY<sufixo> | ehns-contoso-<sufixo>     |
| Kubernetes                         | namespace COMPANY-demo; imagem COMPANY-demo-tools:1                                                      | contoso-demo              |
| UNS e Sparkplug B                  | COMPANY/region1/site1/…; spBv1.0/COMPANY-site1                                                       | contoso/region1/site1/… |
| Fabric                             | ws-COMPANY-ot-streaming, eh-COMPANY, lh_COMPANY_uns                                                      | ws-contoso-ot-streaming   |

COMPANY aceita de 3 a 12 caracteres (minúsculas e dígitos, começando por letra). Um segundo ambiente com outro valor convive na mesma assinatura sem conflito: os nomes, o sufixo, a PKI, o kubeconfig e os logs ficam separados por empresa.

## 2.7 Segurança com endpoints públicos

- O AIO publica no Event Hubs com a identidade gerenciada da extensão (papel Azure Event Hubs Data Sender), sem segredo na borda.
- O Eventstream lê com a política SAS fabric-listen, somente Listen.
- Key Vault com RBAC; storage sem acesso anônimo e com TLS 1.2; Event Hubs com TLS 1.2 mínimo.
- O broker exige mTLS no listener externo e aplica autorização por atributo do certificado.
- Os segredos do cluster vêm do Key Vault pelo secret sync.
- Entrada nas VMs só a partir do IP do operador, com autenticação por chave SSH.
- O conector OPC UA só lê: nenhum recurso grava no servidor OPC UA.

Endpoints públicos são uma simplificação da demo. Em produção valem Private Link, o proxy ou gateway do Arc e a arquitetura em zonas respondida no RFI.

# 3. Pré-requisitos, configuração e modelo de execução

## 3.1 Pré-requisitos

- Permissão de Owner (ou Contributor mais User Access Administrator) na assinatura ou nos dois resource groups, porque os scripts criam atribuições de papel.
- Permissão de administrador de capacidade no Fabric.
- Cota de 12 vCPU da família DSv5 (e 12 vCPU regionais) em South Central US.
- Estação Linux, macOS (com bash 4 ou superior) ou WSL com Azure CLI 2.75 ou superior, kubectl, helm, ssh, openssl, curl, tar e python 3.10 ou superior. As extensões do az (azure-iot-ops, connectedk8s, k8s-extension, amg e microsoft-fabric) são instaladas pelo pré-check.
- O par de chaves SSH é criado automaticamente em ~/.ssh/id_rsa se não existir.

## 3.2 Configuração: config/demo.env

O arquivo [config/demo.env](config/demo.env) contém defaults públicos e genéricos. Para personalizar, copie-o para `config/demo.local.env` e edite a cópia, ignorada pelo Git. Os scripts carregam os valores locais antes dos defaults públicos; variáveis do terminal continuam tendo prioridade quando a configuração usa `${VAR:-valor}`. Não inclua assinatura, tenant, administrador, IP pessoal ou caminhos locais nos arquivos versionados.

| Variável                                           | Padrão                                    | Uso                                        |
| -------------------------------------------------- | ----------------------------------------- | ------------------------------------------ |
| COMPANY                                            | contoso                                 | Nome da empresa; deriva todos os nomes     |
| COMPANY_DISPLAY                                    | COMPANY com inicial maiúscula             | Nome nos certificados, no APIM e no Fabric |
| SUBSCRIPTION_ID e TENANT_ID                        | Os da sessão do az                        | Assinatura e tenant                        |
| ADMIN_UPN                                          | Usuário logado                            | Administrador do Fabric e e-mail do APIM   |
| LOCATION                                           | southcentralus                            | Região de todos os recursos                |
| ALLOWED_SOURCE_IP                                  | IP público da estação                     | Origem permitida nas regras de entrada     |
| EXPOSE_EDGE_PORTS                                  | true                                      | Expõe 8883 e 8080 para o operador          |
| UNS_REGION, UNS_SITE, UNS_AREA, UNS_LINE, UNS_CELL | region1, site1, area1, line1, cell1 | Hierarquia ISA-95 do UNS                   |
| K3S_VERSION, SIZE_K8S, SIZE_SMALL, FABRIC_SKU      | v1.33.6+k3s1, D8s_v5, D2s_v5, F8          | Versões e tamanhos                         |

Exemplo de um segundo ambiente, sem editar nada:

```bash
COMPANY=fabrikam ./deploy.sh all
```

## 3.3 Idempotência, logs e retomada

Todos os scripts carregam infra/00-env.sh e lib/common.sh e seguem as mesmas regras:

- Antes de cada bloco de comandos, um echo com data e hora mostra o passo ("PASSO n: …") e cada ação ("-> Criando…", "JA EXISTE, pulando…", "OK…").
- Cada recurso é verificado antes de ser criado; o que já existe é pulado. Configurações do cluster usam apply ou helm upgrade --install. Atribuições de papel são conferidas antes (sem duplicar) e repetidas em caso de atraso de replicação do Entra ID.
- Key Vault excluído (soft-delete) é recuperado; APIM excluído é purgado antes de recriar.
- A PKI não é regerada se já existir, para não quebrar a confiança do cluster.
- Em caso de erro, o script para, mostra o passo, a linha e o comando que falhou e indica como retomar. Corrija a causa e rode de novo: o que já foi criado é pulado.
- O log de cada execução fica em logs/COMPANY/\*.log.
- O estado local por empresa fica em .state/COMPANY/: sufixo, IPs públicos, kubeconfig, PKI e known_hosts.

| Comando                  | Efeito                                                  |
| ------------------------ | ------------------------------------------------------- |
| `./deploy.sh list`       | Lista os passos F0 a F16                                |
| `./deploy.sh all`        | Executa a fundação inteira, na ordem                    |
| `./deploy.sh from F7`    | Retoma a partir de um passo                             |
| `./deploy.sh F11`        | Executa um passo isolado                                |
| `source infra/00-env.sh` | Carrega as variáveis e o KUBECONFIG no seu terminal     |
| `./tools/ssh.sh aio`     | SSH na VM do nó (também sim e client; ip mostra os IPs) |

O comportamento foi testado em simulação, com Azure CLI, kubectl, helm e SSH simulados: a primeira execução criou todos os recursos, a segunda pulou todos (apenas um PUT idempotente foi repetido) e um segundo ambiente com outro COMPANY não reaproveitou nenhum nome do primeiro. O deploy real no Azure ainda não foi executado.

## 3.4 Pré-check

```bash
./infra/00-preflight.sh
```

O pré-check não cria recursos. Ele confere as ferramentas locais, instala as extensões do az, mostra todos os nomes derivados de COMPANY, valida o tamanho dos nomes globais e a disponibilidade deles (um nome em uso por outro ambiente aparece como PENDENCIA), confere os tipos de recurso em South Central US, registra os provedores que faltam e mostra as restrições de tamanho de VM, a cota e o IP de origem que será liberado.

# 4. Fundação (comum a todos os cenários)

A fundação leva de duas a três horas, a maior parte em espera (API Management, Arc e AIO). Todos os passos rodam na estação; o acesso às VMs é feito pelos próprios scripts, por SSH.

```bash
./deploy.sh all            # ou passo a passo, na ordem da tabela
```

| Passo                     | Script                    | O que faz                                                               |
| ------------------------- | ------------------------- | ----------------------------------------------------------------------- |
| F0 Pré-check              | infra/00-preflight.sh     | Ferramentas, nomes, região, provedores e cota                           |
| F1 Rede                   | infra/01-network.sh       | Resource groups, NSGs, regras do operador, VNet e subnets               |
| F2 VMs                    | infra/02-vms.sh           | 3 VMs com IP público e cloud-init                                       |
| F3 PKI                    | tools/pki.sh              | Raiz, intermediárias e certificados de cliente                          |
| F4 Serviços de nuvem      | cloud/20-cloud-base.sh    | Schema registry, Key Vault, ACR, Event Hubs, monitoração, APIM e Fabric |
| F5 K3s                    | cluster/10-k3s-node.sh    | K3s de nó único, kubeconfig e teste de storage                          |
| F6 Azure Arc              | cluster/11-arc-connect.sh | Conexão ao Arc, issuer OIDC e custom locations                          |
| F7 AIO                    | aio/30-aio-deploy.sh      | Instância Standard, secret sync e papéis                                |
| F8 Listener e autorização | aio/31-aio-security.sh    | Issuer, authn, authz e lst-ext                                          |
| F9 Simuladores            | ot/run-ot-sim.sh          | OPC PLC e gateway Sparkplug B                                           |
| F10 Assets OPC UA         | aio/32-assets.sh          | Device, endpoint, asset, datasets e eventos                             |
| F11 Graphs e data flows   | aio/33-dataflows.sh       | Schemas, perfis, graphs, endpoint e data flows                          |
| F12 Observabilidade       | aio/34-observability.sh   | Prometheus, Container Insights, OTel e Grafana                          |
| F13 Apps de demo          | aio/35-apps.sh            | Imagem no ACR e apps no cluster                                         |
| F14 Gateway do APIM       | aio/36-apim-gateway.sh    | API LKV e gateway self-hosted                                           |
| F15 Microsoft Fabric      | fabric/40-fabric.sh       | Workspace, Eventhouse, KQL e itens do Fabric                            |
| F16 VM cliente            | tools/client-setup.sh     | Ferramentas, certificados e corp-app.env                                |

## F1. Rede, NSGs e regras do operador

```bash
./infra/01-network.sh
```

Cria os resource groups rg-contoso-aio e rg-contoso-aio-cloud, os NSGs nsg-contoso-sim, -aio e -apps, as regras de entrada Allow-Operator-SSH (22) nas três VMs e, no nó AIO, Allow-Operator-K8sAPI (6443), Allow-Operator-MQTTS (8883) e Allow-Operator-APIM (8080), todas com origem no IP do operador. Depois cria a VNet e as três subnets, sem saída padrão. Numa nova execução, se o IP da estação mudou, o script só atualiza a origem das regras.

## F2. VMs com IP público

```bash
./infra/02-vms.sh
```

Gera a chave SSH se faltar, cria um IP público Standard estático com rótulo DNS para cada VM e as três VMs com cloud-init (sysctl do AIO na vm-contoso-aio-01; Docker e a imagem do OPC PLC na vm-contoso-ot-sim; Azure CLI, mosquitto-clients, kcat e tcpdump na vm-contoso-client), e o desligamento automático às 22h (horário de Brasília). Grava os IPs em .state/contoso/ips.env e espera o SSH e o fim do cloud-init. Acesso: `./tools/ssh.sh aio`, `./tools/ssh.sh sim` ou `./tools/ssh.sh client`.

## F3. PKI de laboratório

```bash
./tools/pki.sh
```

Gera em .state/contoso/pki a raiz "Contoso Lab Root CA", as intermediárias "Contoso Lab OT Devices CA" e "Contoso Lab Corp Apps CA", o certificado do gateway Sparkplug B (ot-spb-gw) e três certificados de aplicação de TI (corp-app-01 a 03). Arquivos existentes não são regerados.

## F4. Serviços de nuvem (endpoints públicos)

```bash
./cloud/20-cloud-base.sh
```

Cria, todos em South Central US e com acesso público:

- o storage com namespace hierárquico, o container schemas e o schema registry;
- o Key Vault com RBAC e as identidades id-contoso-aio-secrets e id-contoso-aio-cloud;
- o ACR;
- o Event Hubs Standard (1 TU) com seis event hubs de 4 partições, os consumer groups fabric-es, py-consumer e spark-nb, e a política SAS fabric-listen;
- Log Analytics, Azure Monitor workspace e Managed Grafana Standard, com os papéis de leitura do Grafana;
- o API Management Developer (em segundo plano, de 30 a 45 minutos);
- a capacidade Fabric F8.

| Event hub      | Retenção |
| -------------- | -------- |
| uns-raw        | 24 h     |
| uns-ctx        | 7 dias   |
| uns-agg        | 7 dias   |
| uns-evt        | 7 dias   |
| uns-quarantine | 7 dias   |
| uns-canary     | 24 h     |

O plano Standard permite retenção de até [7 dias](https://learn.microsoft.com/azure/event-hubs/event-hubs-quotas). Os hubs raw e canary mantêm 24 h. Essa configuração vale para recursos novos: o F4 não converte namespaces existentes nem altera a retenção de hubs já criados.

Se a criação retornar `NamespaceCreationIsRestricted` mesmo com Standard em South Central US, solicite a liberação ao suporte Azure; a troca de plano não garante disponibilidade na assinatura. Depois de resolver a restrição, retome com `./deploy.sh from F4`, sem recriar os recursos anteriores.

## F5. K3s de nó único e kubeconfig

```bash
./cluster/10-k3s-node.sh
source infra/00-env.sh && kubectl get nodes -o wide      # 1 nó Ready
```

Por SSH, instala o K3s v1.33.6 como servidor único (SQLite embutido, sem etcd), com node-ip 10.50.1.4, o IP público e o FQDN no certificado da API e o Traefik desabilitado. Se o K3s já estiver na versão certa, só reinicia quando a configuração muda. Traz o kubeconfig para .state/contoso/kubeconfig, apontando para https://<IP público>:6443, e roda o teste de storage (local-path com ReadWriteOncePod).

A autenticação na API usa o certificado de cliente do kubeconfig; não há usuário e senha a informar. As entradas de cluster, contexto e usuário no arquivo local usam o mesmo nome `arc-COMPANY-aio`, mantendo válidas as referências às credenciais.

## F6. Azure Arc

```bash
./cluster/11-arc-connect.sh
```

A extensão `connectedk8s` usa o Python embutido do Azure CLI da estação. Após atualizar o CLI, dependências nativas já instaladas podem ficar incompatíveis. Se `az connectedk8s connect --help` falhar com `No module named 'rpds.rpds'`, reinstale a extensão no mesmo ambiente WSL, preservando a versão desejada, e valide o `--help` antes de retomar. Não altere o Python ou os pacotes do nó K3s para corrigir esse erro local.

Da estação, registra os provedores e conecta o cluster com `--custom-locations-oid`, `--enable-oidc-issuer`, `--enable-workload-identity` e `--disable-auto-upgrade`, sem proxy. Grava o issuer OIDC no K3s num arquivo próprio (/etc/rancher/k3s/config.yaml.d/20-oidc-issuer.yaml) e reinicia o K3s só se o issuer mudou. Por fim, habilita cluster-connect e custom-locations. Se o recurso do Arc existir mas os agentes não estiverem no cluster (VM recriada), o script para e indica o comando de limpeza.

## F7. Azure IoT Operations

```bash
./aio/30-aio-deploy.sh
```

Antes de consultar ou provisionar recursos, o F7 verifica o carregamento local dos comandos de `azure-iot-ops` e `k8s-extension`. Erros na consulta das extensões de bootstrap interrompem o script, em vez de serem tratados como ausência. Isso evita repetir o bootstrap quando a causa real é uma extensão local incompatível com o Python do Azure CLI.

Cria o namespace adrns-contoso do Device Registry, roda `az iot ops init` (pulado quando as extensões de cert-manager e Azure Secret Store estão Succeeded) e `az iot ops create` com SKU Standard e aio/config/broker.json, habilita o secret sync, atribui a identidade de nuvem, habilita o resource sync e dá à identidade da extensão os papéis Azure Event Hubs Data Sender e AcrPull. O estado da instância existente é lido de `properties.provisioningState` para evitar repetir sua criação. Confira com `kubectl -n azure-iot-operations get pods`: um frontend e duas réplicas de backend do broker devem estar Running.

Na criação da instância, use `--location "$ARC_LOCATION"`: o comando `az iot ops create` não aceita o atalho `-l`.

## F8. Listener mTLS e autorização

```bash
./aio/31-aio-security.sh
```

Cria o Issuer contoso-ca-issuer com a raiz da PKI, o ConfigMap client-ca, a autenticação authn-x509, a autorização authz-contoso e o listener lst-ext (LoadBalancer, 8883), a partir dos templates de aio/config. O certificado de servidor inclui 10.50.1.4, o IP público e o FQDN do nó e mqtt.contoso.lab.

## F9. Simuladores

```bash
./ot/run-ot-sim.sh
```

Copia por SSH as ferramentas e os certificados do gateway para a vm-contoso-ot-sim e sobe o OPC PLC (porta 4840, SignAndEncrypt, alarmes e eventos) e o serviço spb-gw, que publica em 10.50.1.4:8883 no grupo contoso-site1 e registra o NDEATH como Will. Container e serviço existentes são mantidos.

## F10. Device e assets OPC UA

```bash
./aio/32-assets.sh
```

Cria o device opcplc com o endpoint opc.tcp://10.50.0.4:4840 e o asset britador01 com o dataset crítico (1 s, amostragem de 500 ms, key frame a cada 10 mensagens), o dataset lento (10 s) e o grupo de alarmes, publicando em UNS_ROOT/britador01/raw, raw-lento e evt. Cada dataset, data point e evento é verificado antes de ser adicionado. O heartbeat do servidor OPC UA vem ligado por padrão (sinal de produtor desconectado no cenário 5); o heartbeat de dataset não é usado.

Se a validação do endpoint falhar com `No module named 'rpds.rpds'` após uma atualização do Azure CLI, confira a compatibilidade das dependências nativas da extensão `azure-iot-ops` com o Python embutido da estação. Reinstale somente a extensão afetada no mesmo ambiente WSL, preservando a versão desejada. O `--help` pode funcionar mesmo com essa dependência incompatível, porque ela é carregada apenas durante a validação de schema. Esse erro local não exige recriar a instância AIO nem o device já criado.

## F11. Schemas, graphs e data flows

```bash
./aio/33-dataflows.sh
```

Registra os três schemas (britador-raw, transportador-raw e uns-ctx), cria os perfis pf-stateless, pf-stateful e pf-cloud (1 instância cada), gera os JSON a partir dos templates e aplica os quatro graphs, o endpoint ep-eventhubs (Kafka 9093 público, identidade gerenciada, batching de 100 ms) e os seis data flows com persistência em disco.

As referências `validate.output.true` e `validate.output.false` seguem a [sintaxe oficial de branch](https://learn.microsoft.com/azure/iot-operations/connect-to-cloud/howto-dataflow-graphs-filter-route#connect-branch-outputs). A extensão `azure-iot-ops` 2.11.2 rejeita essas referências na validação local de `dataflowgraph apply`. O F11 preserva os templates e usa o formato ARM documentado para [graphs](https://learn.microsoft.com/azure/templates/microsoft.iotoperations/2025-10-01/instances/dataflowprofiles/dataflowgraphs), [endpoints](https://learn.microsoft.com/azure/templates/microsoft.iotoperations/2025-10-01/instances/dataflowendpoints) e [data flows](https://learn.microsoft.com/azure/templates/microsoft.iotoperations/2025-10-01/instances/dataflowprofiles/dataflows), com validação no Azure e modo Incremental. Isso também evita a autenticação auxiliar da extensão que pode expirar após 10 segundos em estações onde a CLI demora para obter o token, sem alterar credenciais, TLS ou identidade gerenciada.

As dependências ARM preservam a aplicação sequencial: quatro graphs, endpoint ep-eventhubs e seis data flows. Os graphs de qualidade continuam em pf-stateless; agregação e throttle, em pf-stateful; os data flows de nuvem, em pf-cloud. O resumo apresenta o estado das onze operações ARM e propaga erros, em vez de ocultá-los.

Os três nós de mapa que calculam timestamps com `now()` usam `azureiotoperations/graph-dataflow-map:1.1.0`: `standardize` nos dois graphs de qualidade e `contexto` no graph de agregação. O módulo `1.0.0` pode deixar o graph Available, mas descarta as mensagens nesse ponto com `Function identifier is not bound to anything by context: "now"`. Atualizar apenas esses módulos preserva `edgeTs` como horário real de processamento; copiar `sourceTs` para esse campo falsearia as medições de latência. Os mapas de quarentena, que não usam essa função, permanecem na versão anterior.

Para verificar o runtime, assine os tópicos raw e ctx e confira os logs de `aio-dataflow-pf-stateless-0` no namespace azure-iot-operations. O seletor de pods deste ambiente é `app=aio-dataflow`, não `app=dataflow`. Estado ARM Succeeded ou saúde Available, sozinhos, não comprovam que mensagens estão saindo do graph.

O dataset OPC UA crítico usa key frame a cada dez ciclos e também produz delta frames, que podem omitir campos sem alteração. O schema de qualidade exige seq, corrente_motor_a, vibracao_mm_s e rpm em cada mensagem; por isso, quadros parciais podem ir para a quarentena, enquanto os completos seguem para ctx. Confira os key frames antes de concluir que um datapoint está ausente no servidor. Para validar cada mensagem como um snapshot completo, seria necessário escolher key frames em todos os ciclos ou reconstruir o estado antes da validação; essa mudança de comportamento não faz parte da correção do módulo de timestamp.

O endpoint Kafka usa `compression: None` para ser compatível com o namespace Event Hubs Standard. A [compressão Kafka do Event Hubs](https://learn.microsoft.com/azure/event-hubs/azure-event-hubs-apache-kafka-overview#compression) exige Premium ou Dedicated; usar Gzip no Standard pode causar `UnsupportedForMessageFormat`.

## F12. Observabilidade

```bash
./aio/34-observability.sh
```

Instala as extensões de métricas e de logs do Azure Monitor e o coletor OpenTelemetry, aponta as métricas do AIO para o coletor (só se ainda não estiver apontado), aplica a configuração de scrape e importa o dashboard de exemplo do AIO no Grafana. **Validar:** o nome no Prometheus da métrica aio.opc.commander.server.heartbeat.state.

O chart OpenTelemetry está fixado em 0.184.3 e a imagem do coletor em 0.143.0. Os valores removem a extensão `memory_ballast`, inexistente nessa imagem, e desabilitam os atributos de telemetria interna que o chart adiciona em um formato incompatível com o coletor. A recepção OTLP e a exportação Prometheus permanecem iguais; o timeout do Helm continua em 5 minutos. A configuração resultante deve iniciar sem erros e o pod deve ficar Ready, não apenas existir.

O dashboard é importado pelo caminho do arquivo JSON, sem o prefixo `@`, e sua variável `subscriptionId` recebe `SUBSCRIPTION_ID` antes da importação. Os placeholders de datasource são substituídos pelos UIDs reais: o Prometheus é selecionado pela URL do Azure Monitor workspace e o datasource Azure Monitor deve ser único. Ambiguidades e falhas de importação interrompem o F12, em vez de serem tratadas como conclusão com aviso; o arquivo temporário é removido após o sucesso.

O ConfigMap de scrape contém outro documento YAML dentro de `prometheus-config`. As expressões regulares precisam estar entre aspas nesse documento interno. Após aplicar, confirme `up{job="otel"} = 1` no managed Prometheus; criar o ConfigMap não comprova que a configuração foi aceita ou que as métricas chegaram ao Azure.

## F13. Apps de demo

```bash
./aio/35-apps.sh            # FORCE_BUILD=1 para reconstruir a imagem
```

Faz o build da imagem contoso-demo-tools:1 no ACR (só se ainda não existir), cria o token de pull e aplica tools/k8s/apps.yaml renderizado: ConfigMap demo-config, spb-decoder, canary-edge, loadgen (0 réplicas), lkv-svc com o serviço lkv-api e o Job suspenso bad-publisher, no namespace contoso-demo.

## F14. Gateway do API Management

```bash
./aio/36-apim-gateway.sh
```

Espera o APIM ficar pronto, cria o gateway gw-contoso-edge, a API LKV (GET /assets/{asset}/lastvalue) e instala o gateway self-hosted por Helm (1 réplica, porta 8080 no IP do nó). Gera um token novo de 29 dias a cada execução e grava a política opcional validate-jwt em .state/contoso/lkv-policy.xml.

O chart está fixado em 1.17.2 (gateway 2.13.2). A porta HTTP é um inteiro em `service.ports.http=8080`, não um objeto em `service.ports.http.port`; a URI de configuração inclui `https://`. O Helm aguarda o gateway ficar pronto por até 5 minutos. Como o chart fornece a URI e o token por variáveis de ambiente de ConfigMap e Secret, o F14 também reinicia o deployment e aguarda o rollout para carregar os valores renovados. Recursos APIM, API e associação existentes são reutilizados.

A API REST `generateToken` retorna o token bruto; o F14 verifica seu formato e acrescenta `GatewayKey ` antes de passá-lo ao chart. Sem esse prefixo, o contêiner pode ficar Ready, mas falhar ao inicializar o gateway por falta de autenticação válida. A validação deve incluir uma chamada à API, não apenas o estado do pod.

Uma chamada sem assinatura deve retornar HTTP 401. Se uma chamada autenticada retornar HTTP 404 com `detail: asset sem LKV`, compare com o backend: essa resposta vem do serviço LKV e exige verificar a camada ctx e a leitura do state store (F11/F13), não reinstalar o gateway.

## F15. Microsoft Fabric (script + portal)

```bash
./fabric/40-fabric.sh
```

Retoma a capacidade se estiver pausada e cria, se ainda não existirem, o workspace ws-contoso-ot-streaming, o Eventhouse eh-contoso com o banco uns, o Lakehouse lh_contoso_uns, o Eventstream es-uns e o Real-Time Dashboard rtd-contoso-ot. Aplica 01-eventhouse.kql e 02-functions-observability.kql (comandos idempotentes).

Se o Eventhouse retornar uma falha interna transitória ao criar uma função, reaplicar o F15 reutiliza os objetos existentes; não é necessário recriar o banco nem desabilitar validações. A função `fn_parse_raw` precisa existir antes da update policy de `silver_from_raw`. Na leitura da chave do Event Hubs, a regra é informada por `--authorization-rule-name fabric-listen`, não por `-n`.

Os passos abaixo são feitos no [portal Microsoft Fabric](https://app.fabric.microsoft.com), exceto a consulta da chave no portal Azure:

1. **Em es-uns, adicione seis fontes do tipo Azure Event Hubs, uma por event hub.** São seis fontes dentro do mesmo Eventstream, não seis Eventstreams.

   **1.1. Localize o namespace e copie a chave no portal Azure.**

   - Abra [portal.azure.com](https://portal.azure.com), entre no resource group rg-contoso-aio-cloud e selecione o namespace `ehns-contoso-<sufixo>`. Use o nome real completo do recurso: `ehns-contoso-` é apenas o prefixo.
   - No menu do **namespace**, abra **Settings > Shared access policies** (Configurações > Políticas de acesso compartilhado) e selecione `fabric-listen`. Essa política é criada no F4 com somente **Listen**; não use `RootManageSharedAccessKey`.
   - Copie o valor completo de **Primary key** (Chave primária), usando o botão de exibir/copiar se necessário. Não copie **Connection string-primary key**: o campo do Fabric pede a chave, não a string que começa com `Endpoint=`.
   - A política está no namespace e atende aos seis hubs. Já o consumer group `fabric-es` existe separadamente dentro de cada hub, também criado no F4. Para conferir, abra **Entities > Event Hubs > uns-raw > Consumer groups** e repita para os demais hubs. Se a política, os hubs ou os grupos não existirem, valide o F4 antes de continuar.

   A chave é um segredo: cole-a somente no campo de credenciais da conexão, nunca neste runbook, em commits, no chat ou em capturas de tela. O F15 imprime apenas um prefixo mascarado da chave; esse trecho não serve para autenticar.

   **1.2. Abra o assistente de fontes no Fabric.**

   - No portal Fabric, abra **Workspaces > ws-contoso-ot-streaming > es-uns**. É necessário ter papel **Contributor** ou superior no workspace.
   - Se o Eventstream estiver publicado, clique em **Edit** para entrar no modo de edição.
   - No canvas vazio, clique em **Connect data sources**. Para acrescentar fontes, use **Add source > Connect data sources** na barra superior.
   - Procure **Azure Event Hubs** e clique em **Connect** no cartão desse conector.
   - Se aparecer **Choose feature level**, selecione **Basic** para este procedimento com JSON, sem configurar schemas no conector. Clique em **New connection**.

   **1.3. Cadastre a primeira conexão, para uns-raw.**

   Preencha a tela de conexão assim:

   | Campo no Fabric | Valor |
   | --- | --- |
   | **Event Hub namespace** | `ehns-contoso-<sufixo>`: nome real do recurso, sem `sb://` nem `.servicebus.windows.net` |
   | **Event Hub** | `uns-raw` |
   | **Connection name** | `cn-eh-uns-raw` (nome sugerido para identificar a conexão) |
   | **Authentication kind** | **Shared Access Key** |
   | **Shared Access Key Name** | `fabric-listen` |
   | **Shared Access Key** | Valor completo de **Primary key** copiado no item 1.1 |

   Clique em **Connect** para salvar a conexão. Na configuração da fonte, selecione essa conexão e preencha:

   | Campo no Fabric | Valor |
   | --- | --- |
   | **Consumer group** | `fabric-es`; substitua `$Default` se estiver preenchido |
   | **Data format** | **JSON** |
   | **Source name**, em **Source details** | `uns-raw`; use o ícone de lápis para renomear |

   Clique em **Next** e, em **Review + connect**, revise o hub e o consumer group antes de clicar em **Add**. O nó `uns-raw` deve aparecer no canvas de es-uns.

   **1.4. Repita o cadastro para completar as seis fontes.**

   Use os nomes abaixo. Namespace, autenticação, política, chave, consumer group e formato continuam iguais; altere o event hub, o nome da conexão e o nome da fonte:

   | Nome da fonte | Event Hub | Nome sugerido da conexão |
   | --- | --- | --- |
   | `uns-raw` | `uns-raw` | `cn-eh-uns-raw` |
   | `uns-ctx` | `uns-ctx` | `cn-eh-uns-ctx` |
   | `uns-agg` | `uns-agg` | `cn-eh-uns-agg` |
   | `uns-evt` | `uns-evt` | `cn-eh-uns-evt` |
   | `uns-quarantine` | `uns-quarantine` | `cn-eh-uns-quarantine` |
   | `uns-canary` | `uns-canary` | `cn-eh-uns-canary` |

   A primeira linha já foi feita no item 1.3: acrescente somente as outras cinco. Cada conexão aponta para um par namespace/event hub; não reutilize a conexão de `uns-raw` nas outras fontes. Se já houver uma conexão para o mesmo namespace e o mesmo hub, pode reutilizá-la em vez de criar outra.

   **1.5. Confira as fontes antes de configurar os destinos.**

   Confirme os seis nós no canvas e selecione cada fonte para conferir o hub e `fabric-es`. Use **Data preview > Refresh**, quando disponível, para verificar eventos JSON nas fontes com tráfego. `uns-evt` e `uns-quarantine` podem ficar sem mensagens até ocorrer um evento ou uma rejeição; uma prévia vazia, sozinha, não comprova falha de conexão. A publicação para ingestão contínua fica para depois dos destinos dos passos 2 e 3.

2. **Separe as seis classes do fluxo combinado antes de adicionar os destinos Eventhouse.** As fontes alimentam `es-uns-stream`; **Direct ingestion** é um modo do destino Eventhouse, não um filtro que seleciona automaticamente o hub de origem. Para manter um único es-uns, crie seis ramos filtrados e um **Derived stream** em cada ramo.

   **2.1. Adicione os filtros a partir de es-uns-stream.**

   Use **Transform events > Filter** e configure as condições sobre o campo JSON `_uns_topic`, que os seis dataflows de nuvem acrescentam ao payload. Os nomes de filtros e streams abaixo são sugestões.

   Nos quatro ramos de telemetria, aplique também a condição de guarda **G**: `_uns_topic` **não contém** `/_quarantine/` **e não começa com** `contoso/_canary/`. Combine todas as condições de cada filtro com **AND**. Isso evita classificar como raw ou ctx uma mensagem de quarentena cujo tópico termine nesses mesmos sufixos.

   | Filtro | Condições sobre `_uns_topic` | Derived stream |
   | --- | --- | --- |
   | `f-raw` | G e termina em `/raw` | `s-raw` |
   | `f-ctx` | G e termina em `/ctx` | `s-ctx` |
   | `f-agg` | G e termina em `/agg` | `s-agg` |
   | `f-evt` | G e termina em `/evt` | `s-evt` |
   | `f-quarantine` | Contém `/_quarantine/` | `s-quarantine` |
   | `f-canary` | Começa com `contoso/_canary/` | `s-canary` |

   Na saída de cada **Filter**, adicione **Stream** e informe o nome da terceira coluna. São streams derivados dentro do mesmo es-uns, não novos Eventstreams. Preserve os campos do JSON original para manter os mapeamentos de ingestão. Se COMPANY foi alterado, substitua `contoso` no prefixo do canário.

   **2.2. Adicione um destino Eventhouse a cada stream derivado.**

   Use **Add destination > Eventhouse > Direct ingestion**, selecione ws-contoso-ot-streaming e eh-contoso, e conecte cada destino somente ao stream derivado correspondente. Não conecte os seis destinos ao fluxo combinado sem os filtros.

   | Origem do destino | Banco KQL | Tabela existente | Mapeamento JSON existente |
   | --- | --- | --- | --- |
   | `s-raw` | `uns` | `bronze_raw` | `map_raw` |
   | `s-ctx` | `uns` | `silver_ctx` | `map_ctx` |
   | `s-agg` | `uns` | `gold_edge_agg` | `map_agg` |
   | `s-evt` | `uns` | `events` | `map_evt` |
   | `s-quarantine` | `uns` | `bronze_quarantine` | `map_q` |
   | `s-canary` | `uns` | `canary` | `map_canary` |

3. Adicione o Lakehouse lh_contoso_uns como segundo destino de **s-raw**, depois do filtro. Assim, somente a classe raw segue também para o Lakehouse.

   Após criar os ramos e os nós de destino dos passos 2 e 3, clique em **Publish**. Para cada destino Eventhouse, em **Live view**, clique em **Configure** e conclua o assistente: banco `uns`, tabela existente da linha correspondente, formato **JSON** e o mapeamento existente nas opções avançadas. Finalize com **Finish**; apenas publicar o nó ainda não conclui essa configuração.

   Confirme a atividade nas fontes com tráfego e a chegada dos dados às tabelas corretas e ao Lakehouse. Salvar as conexões ou visualizar uma prévia não publica o Eventstream.

   Desenho para reproduzir no canvas: [SVG](fabric/es-uns-fluxo-final.svg) e [Excalidraw editável](fabric/es-uns-fluxo-final.excalidraw).

   ![Fluxo final de es-uns com filtros, streams derivados e destinos separados](fabric/es-uns-fluxo-final.svg)

4. Crie o Activator act-contoso-ot com duas regras: alarme em uns-evt com mensagem no Teams, e corrente_motor_a acima do limite por 30 s em silver_ctx.
5. No rtd-contoso-ot, crie os blocos com as consultas de fabric/03-demo-queries.kql.

   Para uma versão completa com três páginas e 15 visuais, use o [guia do Real-Time Dashboard](docs/realtime-dashboard.md), o [catálogo KQL](fabric/05-dashboard-queries.kql) e o [gerador da definição](fabric/build_dashboard.py). A definição usa intervalo inicial de 15 minutos, atualização fixa de 30 s e estados explícitos para ausência de dados. Importe em um novo item para preservar o dashboard existente; o gerador não publica nem altera recursos automaticamente.

Referências oficiais: [conector Azure Event Hubs no Eventstream](https://learn.microsoft.com/fabric/real-time-intelligence/event-streams/add-source-azure-event-hubs), [streams padrão e derivados](https://learn.microsoft.com/fabric/real-time-intelligence/event-streams/create-default-derived-streams), [destino Eventhouse e ingestão direta](https://learn.microsoft.com/fabric/real-time-intelligence/event-streams/add-destination-kql-database) e [edição e publicação do Eventstream](https://learn.microsoft.com/fabric/real-time-intelligence/event-streams/edit-publish).

## F16. VM cliente de TI

```bash
./tools/client-setup.sh
./tools/ssh.sh client       # e, na VM:  source ~/corp-app.env
```

Copia as ferramentas e os certificados corp-app-01 a 03, cria o ambiente Python e grava ~/corp-app.env com o broker (10.50.1.4:8883), os certificados, o namespace do Event Hubs e as variáveis COMPANY, UNS_ROOT, SPB_GROUP e LKV_REQUEST_TOPIC. O arquivo também entra na pasta das ferramentas. Para o replay do Event Hubs na VM, faça `az login` nela uma vez.

## Acesso JIT antes da validação

Se as três VMs já têm políticas de Just-in-time VM access no Defender for Cloud, use [tools/jit-access.sh](tools/jit-access.sh) para solicitar uma janela antes dos testes de borda. Conforme o modo escolhido, o script **somente solicita acesso em políticas existentes**: não habilita JIT, não cria ou edita políticas, não modifica NSGs diretamente e não ativa o Defender for Servers Plan 2.

Na estação do operador, com o mesmo config/demo.env do deploy, confira primeiro o plano e depois envie os pedidos:

```bash
bash tools/jit-access.sh --dry-run
bash tools/jit-access.sh
```

O padrão é **3 horas**, para um único IPv4 **/32**. A origem vem de ALLOWED_SOURCE_IP, se configurado, ou da detecção de IP público já usada no F1. Para informar explicitamente a origem ou reduzir o prazo, use `--source-ip <IPv4>` e `--hours 1`.

| VM derivada de COMPANY | Portas solicitadas |
| --- | --- |
| VM_SIM | 22 |
| VM_AIO | 22 e 6443; também 8883 e 8080 se EXPOSE_EDGE_PORTS=true |
| VM_CLIENT | 22 |

O script lê as VMs e todas as políticas do resource group, identifica a política de cada VM pelo ID completo e valida **as três antes de enviar o primeiro pedido**. Não presume que a política se chame `default` nem que sua localização seja LOCATION. Políticas compartilhadas são preservadas; outras VMs nelas não entram no pedido.

Todas as portas da tabela precisam estar configuradas nas políticas existentes, permitir TCP (ou protocolo `*`), aceitar o IP solicitado e admitir a duração escolhida. O pedido usa os protocolos da política, sem alterá-los. Se faltar uma política/porta ou o máximo permitido for menor que 3 horas, o script interrompe com o motivo, sem criar configuração nem reduzir o prazo silenciosamente. Uma porta ausente na política não é necessariamente bloqueada pela rede; apenas não pode ser solicitada por JIT nesse modo. `--ports ssh-only` limita os pedidos à porta 22 nas três VMs, quando isso for suficiente.

Pré-requisitos: Azure CLI autenticado, Python 3.10+, JIT previamente habilitado nas três VMs e as permissões de leitura e `Microsoft.Security/locations/jitNetworkAccessPolicies/initiate/action` descritas na [documentação oficial](https://learn.microsoft.com/azure/defender-for-cloud/enable-just-in-time-access). O Defender for Servers Plan 2 é um pré-requisito do serviço e não é contratado pelo script. No Git Bash com Python Windows, use `PYTHON=python` se necessário; os arquivos Bash devem permanecer em LF.

A única operação de alteração é **POST initiate** para cada política envolvida. A resposta precisa confirmar as VMs, portas, origem /32 e prazo solicitados, com estado Initiated ou Initiating. Código 0 significa **pedido aceito**, não comprovação de conectividade; aguarde a propagação e execute o validador edge. Falhas da API interrompem a execução; se houver várias políticas, pedidos anteriores podem continuar ativos até expirar. Não há revogação automática nem retentativa silenciosa. Cada nova execução solicita outra janela a partir daquele momento.

Os logs seguem o padrão logs/COMPANY. O script não audita se regras permanentes de Allow do F1 deixam portas abertas fora da janela; a eficácia da restrição depende das políticas e prioridades efetivas dos NSGs. Não rode o F1 automaticamente para contornar uma negativa de JIT.

O escopo cloud usa HTTPS nas APIs Azure e não depende de acesso de entrada às VMs. O JIT atende principalmente ao escopo edge e às sessões SSH; não corrige por si só timeouts de comandos Azure CLI.

## Validação pré-demo (somente leitura)

Na mesma estação Bash usada no deploy (Linux, WSL ou Git Bash no Windows), a partir da raiz do pacote:

```bash
bash tools/validate-env.sh
```

O launcher reutiliza config/demo.env, o sufixo e o kubeconfig de .state/COMPANY. Se o estado do deploy não existir, ele interrompe sem gerar outro sufixo. Requer Python 3.10+, Azure CLI autenticado e, no escopo edge, kubectl, SSH e OpenSSL. No Git Bash, converte os caminhos locais para o Python Windows; se o interpretador se chama `python`, use `PYTHON=python bash tools/validate-env.sh`. Não instala extensões, não troca a assinatura ativa e não corrige recursos automaticamente. Cada comando Azure usa explicitamente SUBSCRIPTION_ID.

Se o Bash/Linux retornar `set: pipefail: invalid option name` logo no início, a cópia do launcher pode estar com finais de linha Windows (**CRLF**). Converta somente esse arquivo para **LF** na estação onde ele será executado:

```bash
sed -i 's/\r$//' ./tools/validate-env.sh
```

Também é possível mudar **CRLF → LF** na barra inferior do VS Code e salvar. Não remova `pipefail`: o problema é o caractere `\r`, não essa opção do Bash. Os arquivos [`.gitattributes`](.gitattributes) e [`.editorconfig`](.editorconfig) especificam LF para scripts e arquivos `.env`; a regressão do launcher verifica o arquivo e seus sources sem depender da tolerância do Git Bash a CRLF.

Para repetir somente uma camada ou ajustar os limites:

```bash
bash tools/validate-env.sh --scope cloud
bash tools/validate-env.sh --scope cloud --timeout 180
bash tools/validate-env.sh --scope edge
bash tools/validate-env.sh --scope fabric
bash tools/validate-env.sh --scope fabric --observe-seconds 90 --max-age-seconds 180
bash tools/validate-env.sh --help
```

| Escopo | Verificações |
| --- | --- |
| `cloud` | Três VMs running; Arc Connected; AIO e APIM Succeeded; capacidade Fabric Active; recursos-base presentes; extensões de bootstrap/AIO/monitoramento Succeeded; nenhum bloqueio DEMO no NSG; seis hubs, quatro partições e três consumer groups por hub; política fabric-listen somente Listen; quatro graphs e seis data flows Enabled; contratos versão 1; datasets e alarmes do britador01; amostra real `up{job="otel"}=1` no Prometheus. |
| `edge` | Nó único Ready e sem pressão; pods Ready (Jobs concluídos são aceitos); deployments e statefulsets reconciliados; PVCs Bound; loadgen com zero réplicas; bad-publisher suspenso; certificados cliente válidos; OPC PLC e spb-gw ativos; NTP e disco das VMs sim/aio; SSH e configuração do F16; leitura atual do LKV dos dois ativos; conexão MQTT v5 com mTLS; APIM 401 sem assinatura e teste autenticado quando a chave for informada. |
| `fabric` | Acesso ao workspace e seus itens; Activator presente; pelo menos uma tabela no Lakehouse; consulta KQL das seis tabelas; tópicos compatíveis com cada camada; raw e ctx dos dois ativos, agg do britador01 e canário edge recentes; avanço de sequência e timestamp do canário entre consultas. |

O escopo `all` executa os três. Os testes leem o tráfego que a demo já gera; não publicam mensagens, não param produtores, não ativam o bad-publisher e não escalam o loadgen. `evt` e `quarantine` podem estar vazios antes dos cenários; nesse caso, o relatório informa que essas rotas não foram exercitadas. A consulta também pode ser aberta no Eventhouse: [fabric/04-validate.kql](fabric/04-validate.kql).

Por padrão, o frescor máximo é 120 s para raw/ctx/canário/LKV e 300 s para agg, com tolerância de até 5 s no futuro. A janela KQL é de 15 min, por isso os limites de frescor devem ser de até 900 s. O canário tem até 30 s para avançar; ajuste `--observe-seconds` se a latência de ingestão exigir. Disco deve estar abaixo de 85%, e a amostra de scrape do Prometheus deve ter até 180 s. Essas são tolerâncias de prontidão da demo, não SLAs.

O timeout por comando/requisição é de **120 s**, configurável por `--timeout`. Um erro `timed out after 30 seconds` em relatórios da versão anterior indica que o validador encerrou a consulta nesse limite local; não comprova que o recurso está indisponível. Se a consulta ainda exceder o prazo, ela continua como **FAIL**, com o estado do recurso explicitamente não validado e a saída de erro parcial, quando houver. Não há retentativa automática nem conversão de timeout em aprovação. A causa da lentidão precisa ser investigada se persistir com um prazo maior.

Para provar também o caminho autenticado APIM → backend, disponibilize `APIM_SUBSCRIPTION_KEY` no ambiente do processo. Se a política opcional validate-jwt do F14 foi aplicada, forneça também `APIM_BEARER_TOKEN`. Não coloque os valores em arquivos versionados nem em argumentos de linha de comando. O validador não consulta listSecrets: sem chave, marca o teste autenticado como **WARN**. Esse teste usa um port-forward local sobre a conexão TLS do Kubernetes, não envia a chave pela porta HTTP pública 8080, não usa proxies HTTP do sistema e não segue redirecionamentos.

O edge cria somente conexões temporárias de port-forward, encerradas ao final de cada teste, inclusive em caso de falha. O operador precisa de permissão de `pods/portforward`, além da leitura dos recursos. Com EXPOSE_EDGE_PORTS=true, o MQTT é testado pelo IP público; caso contrário, usa port-forward. O SSH usa o known_hosts existente, sem desabilitar validação de host. O acesso ao Prometheus também exige permissão de consulta dos dados de monitoramento.

Cada verificação imprime horário, **PASS**, **FAIL** ou **WARN**. Ao final, são gravados relatórios locais `.log` e `.json` em logs/COMPANY, sem chaves nem tokens:

- **Código 0:** todas as checagens automatizadas do escopo foram aprovadas.
- **Código 1:** pelo menos uma falha, erro de consulta, resposta parcial ou pré-requisito obrigatório ausente.
- **Código 2:** sem falhas, mas com pendências, como F16 ainda não configurado ou APIM autenticado não testado.

Os scripts F1–F15 não substituem a configuração manual do portal no F15. O campo `manual_checks` do JSON mantém explícitos os pontos que não podem ser comprovados por esses testes: conteúdo/frescor do Lakehouse, regras e entrega do Activator/Teams, blocos do dashboard, renderização do Grafana, logs recentes e saúde detalhada do endpoint OPC UA. O código 0 não é aprovação automática desses itens nem dos testes de falha dos cenários.

Regressões locais dos próprios validadores, sem Azure nem cluster:

```bash
python3 -m unittest discover -s tests -p 'test_validate_*.py' -v
```

## Checklist da fundação

| Verificação              | Comando (estação, após source infra/00-env.sh)                           | Esperado                                                          |
| ------------------------ | ------------------------------------------------------------------------ | ----------------------------------------------------------------- |
| Nó do cluster            | `kubectl get nodes`                                                      | 1 nó Ready                                                        |
| Cluster Arc              | `az connectedk8s show -g $RG_AIO -n $CLUSTER --query connectivityStatus` | Connected                                                         |
| Pods do AIO              | `kubectl -n azure-iot-operations get pods`                               | Todos Running                                                     |
| Serviços expostos        | `kubectl get svc -A \| grep LoadBalancer`                                | lst-ext (8883) e gateway do APIM (8080) com EXTERNAL-IP 10.50.1.4 |
| Saúde do endpoint OPC UA | operations experience, device opcplc                                     | Endpoint saudável                                                 |
| Dado no broker           | `mosquitto_sub` na vm-contoso-client em `contoso/#`                  | raw, ctx, agg, evt e state dos dois ativos                        |
| Event Hubs               | métrica Incoming Messages dos hubs                                       | Tráfego em raw/ctx/agg/canary; evt/quarantine podem estar vazios     |
| Fabric                   | `canary \| summarize max(sourceTs)`                                      | Canário atualizando a cada segundo                                |
| Idempotência             | `./deploy.sh all` de novo                                                | Só "JA EXISTE", sem erros                                         |

# 5. Cenário 1 – Ingestão, LKV e fan-out sem sobrecarregar a fonte

**Requisitos:** DAT-002 (modos de ingestão e frequência por fonte), DAT-003 (último valor conhecido sem consultar a fonte), EVT-001 (pub/sub no lugar de ponto a ponto), EVT-003 (fan-out sem sobrecarga da fonte) e RF-014 (comunicação orientada a eventos).

**O que provar:** um único asset atende vários modos de ingestão e frequências; o OPC PLC mantém o mesmo número de sessões OPC UA (dados e monitoramento do conector), não importa quantos consumidores existam; o último valor é servido pelo broker e pelo state store; e alarmes viram eventos com metadados CloudEvents que disparam ações.

## Preparação

O canário e os dois ativos devem estar fluindo. Abra dois terminais na vm-contoso-client (`./tools/ssh.sh client`), carregue `source ~/corp-app.env` (que também entra na pasta das ferramentas) e defina o atalho usado em todos os cenários. Os comandos kubectl e os scripts de cenário rodam na estação, depois de `source infra/00-env.sh`.

```bash
S="mosquitto_sub -h $MQTT_HOST -p 8883 --cafile $MQTT_CA --cert $MQTT_CERT --key $MQTT_KEY -V mqttv5 -v"
```

## Passos – ingestão e frequência (DAT-002)

1. Mostre na operations experience os dois datasets do britador01, crítico (1 s) e lento (10 s), e o grupo de eventos de alarmes.
2. No Eventhouse, mostre as duas cadências do mesmo ativo:

```kusto
bronze_raw
| where enqueued > ago(10m) and uns_topic has "britador01"
| summarize msgs = count() by uns_topic, bin(enqueued, 1m)
| render timechart
```

3. Mostre os outros modos de ingestão:
   - **Tempo real:** a assinatura OPC UA publicada em MQTT QoS 1.
   - **Quase tempo real:** o endpoint Kafka com batching de 100 ms ou 1.000 mensagens (`az iot ops dataflow endpoint show -n ep-eventhubs --in aio-contoso -g rg-contoso-aio`).
   - **Batch:** um copy job do Fabric Data Factory carregando um CSV de histórico no Lakehouse lh_contoso_uns.
   - **Eventos:** o grupo de alarmes.
   - **Logs:** a tabela ContainerLogV2 no Log Analytics.

## Passos – LKV (DAT-003)

4. Conecte um consumidor "atrasado", que nunca assinou antes, e mostre que ele recebe imediatamente o valor retido:

```bash
$S -C 1 -t 'contoso/region1/site1/area1/line1/cell1/britador01/state'
```

5. Leia a mesma informação no state store (chave lkv/britador01). O certificado corp-app só tem leitura:

```bash
python statestore.py get lkv/britador01
python statestore.py set lkv/britador01 hack      # esperado: erro de autorização
```

6. Mostre que o key frame do dataset (a cada 10 mensagens) reenvia o estado completo, útil para consumidores que entram no meio do fluxo.

## Passos – fan-out (EVT-001 e EVT-003)

7. Registre a linha de base no Grafana (dashboard do AIO): sessões e taxa de leitura do conector OPC UA, mensagens publicadas e entregues no broker.
8. Suba 30 consumidores sem compartilhamento e 10 consumidores num grupo compartilhado:

```bash
python consumers.py --n 30 --topic 'contoso/+/+/+/+/+/+/ctx'
python consumers.py --n 10 --shared grupoA --prefix corp-shared --topic 'contoso/+/+/+/+/+/+/ctx'
```

9. Mostre no Grafana que a saída do broker cresce em proporção ao número de consumidores, enquanto as sessões OPC UA e a taxa de leitura na fonte continuam iguais. No grupo compartilhado, cada mensagem é entregue a um só membro.
10. Mostre os consumer groups independentes do Event Hubs: Fabric (fabric-es) e Python (py-consumer). Rode `python eh_replay.py --hub uns-ctx --minutes 5 --cg py-consumer` enquanto o Eventstream continua recebendo.
11. Adicione um consumidor novo ao vivo, por exemplo um destino extra no Eventstream ou mais um `mosquitto_sub`, sem mudar nada no produtor. A conta "N produtores × M consumidores" vira "N + M conexões ao barramento".

## Passos – eventos (RF-014)

12. O OPC PLC com `--alm` emite alarmes de forma cíclica. Mostre a mensagem no tópico …/britador01/evt com as user properties CloudEvents (id, source, type, time e subject):

```bash
mosquitto_sub -h $MQTT_HOST -p 8883 --cafile $MQTT_CA --cert $MQTT_CERT --key $MQTT_KEY -V mqttv5 -F '%t %P %p' \
  -t 'contoso/+/+/+/+/+/+/evt'
```

13. Mostre o Activator disparando a mensagem no Teams a partir de uns-evt, e a tabela events no Eventhouse.

## Critério de sucesso

O consumidor tardio recebe o LKV em menos de 1 s. Com 40 consumidores, o número de sessões OPC UA no PLC não muda: continuam só a sessão de dados do conector e a sessão de monitoramento do heartbeat do servidor. Os dois consumer groups leem o mesmo evento de forma independente, e o alarme chega ao Teams em segundos.

# 6. Cenário 2 – UNS ISA-95, protocolos e request/reply

**Requisitos:** EVT-002 (desacoplamento por tópicos com namespace ISA-95), EVT-004 (request/reply mediado, sem tocar a fonte) e INT-002 (MQTT 3.1.1, MQTT 5 e Sparkplug B).

**O que provar:** os consumidores assinam por contexto (site, área, ativo) sem conhecer os produtores; Sparkplug B é decodificado e normalizado; e perguntas síncronas ("qual o valor atual?") são respondidas em milissegundos, por MQTT v5 ou REST, sem nenhuma consulta ao PLC.

## Passos – UNS (EVT-002)

1. Mostre a árvore de tópicos no MQTT Explorer ou no MQTTX, conectado da vm-contoso-client com o certificado corp-app-01 (ou da sua estação, apontando para o IP público do nó na porta 8883, com o mesmo certificado).
2. Assine por níveis diferentes da hierarquia:

```bash
$S -t 'contoso/region1/site1/#' -C 5                 # site inteiro
$S -t 'contoso/+/+/area1/+/+/+/ctx' -C 5            # área, todas as linhas
$S -t 'contoso/+/+/+/+/+/transportador02/#' -C 5       # um ativo, todas as classes
```

3. Mostre a separação por domínio no Kafka: um event hub por classe (uns-raw, uns-ctx, uns-evt…) e o roteamento por tabela no Eventstream.
4. Mostre a negação por tópico: publique em `contoso/region1/site1/area1/line1/cell1/britador01/cmd` com corp-app-01. O PUBACK vem com o código 135 (Not authorized), porque comandos estão desabilitados por padrão.

```bash
mosquitto_pub -h $MQTT_HOST -p 8883 --cafile $MQTT_CA --cert $MQTT_CERT --key $MQTT_KEY -V mqttv5 -q 1 \
  -t 'contoso/region1/site1/area1/line1/cell1/britador01/cmd' -m 'teste' -d
```

5. Opcional: no Fabric IQ (preview), crie a ontologia Site → Área → Linha → Ativo ligada às colunas site, area, line e asset da silver_ctx. Confirme o status do produto antes da sessão.

## Passos – MQTT e Sparkplug B (INT-002)

6. Mostre o gateway conectado com mTLS ao broker (`./tools/ssh.sh sim systemctl status spb-gw`) e as mensagens spBv1.0 brutas (NBIRTH, DBIRTH e DDATA, em protobuf) chegando ao decoder (`kubectl -n contoso-demo logs deploy/spb-decoder -f` na estação). As apps de TI não têm permissão para assinar spBv1.0/#: elas só veem o tópico decodificado no UNS.
7. Mostre o decoder republicando no UNS no mesmo formato do conector OPC UA (…/transportador02/raw), com as user properties spb_seq e spb_seq_gap.
8. Mate o gateway sem desconectar de forma limpa e mostre o NDEATH publicado pelo broker como Will. O decoder converte o NDEATH em evento DEATH em …/transportador02/evt, e o Activator alerta.

```bash
./scenarios/s3-outage.sh spb-down      # estação
sleep 40; ./scenarios/s3-outage.sh spb-up     # NBIRTH/DBIRTH novamente
```

9. Mostre MQTT 3.1.1 e 5 lado a lado: `mosquitto_sub -V mqttv311` e `-V mqttv5` no mesmo tópico. Mostre também uma sessão persistente (`-c -i corp-app-01-persist -x 600`).

Ressalvas a declarar: o broker não aceita QoS 2. A semântica Sparkplug (aliases, sequência, estado do host primário) é tratada pelo gateway ou por uma transformação customizada; não há decodificador Sparkplug fornecido pela Microsoft no AIO. Em produção, o decoder deste laboratório (Python) vira um módulo WASM num data flow graph, publicado no ACR.

## Passos – request/reply (EVT-004)

10. Mostre o lkv-svc (1 réplica) e explique o padrão: a requisição vai para `contoso/svc/lkv/request` com Response Topic e Correlation Data, o serviço assina por assinatura compartilhada (réplicas novas dividem as requisições sem mudança no cliente), e a resposta vem do state store.

```bash
python rpc_client.py britador01 10
```

O resultado esperado são respostas status=200 em poucos milissegundos, com o último valor e o sourceTs.

11. REST pelo gateway self-hosted do API Management, no IP do nó. Pegue a subscription key no portal do APIM:

```bash
curl -s -H "Ocp-Apim-Subscription-Key: <chave>" http://10.50.1.4:8080/lkv/assets/britador01/lastvalue | jq      # vm-contoso-client
curl -s -H "Ocp-Apim-Subscription-Key: <chave>" http://$IP_AIO:8080/lkv/assets/britador01/lastvalue             # estação
```

Com a política validate-jwt aplicada, inclua `-H "Authorization: Bearer $(az account get-access-token --resource api://contoso-lkv-demo --query accessToken -o tsv)"`.

12. Prove que nenhuma consulta chegou ao PLC: rode `./tools/ssh.sh sim sudo tcpdump -ni eth0 port 4840` durante as chamadas. Só aparecem as sessões do conector OPC UA (dados e monitoramento), vindas do nó 10.50.1.4. A vm-contoso-client (10.50.2.4) nunca aparece.

## Critério de sucesso

As assinaturas por contexto funcionam sem configuração no produtor. O NDEATH chega aos consumidores como evento. A RPC e o REST respondem em milissegundos. A escrita em tópico de comando é negada. O tcpdump na vm-contoso-ot-sim mostra apenas as sessões do conector.

# 7. Cenário 3 – Proteção da fonte, store-and-forward e replay

**Requisitos:** DAT-006 (proteção da fonte sob estresse: rate limit, backpressure, prioridade, batching e store-and-forward) e EVT-005 (retenção, replay, LKV, filas e consumidores offline).

**O que provar:** com o Event Hubs ou a Internet inteira fora do ar, a leitura no PLC não muda, a planta continua processando e servindo dados localmente, as mensagens ficam em disco no cluster e, na volta, tudo é entregue sem lacunas. Qualquer período pode ser reprocessado a partir do Event Hubs ou do Eventhouse, sem tocar a fonte.

## Preparação

O canary-edge deve estar rodando há pelo menos 15 minutos. Confirme a linha de base com `fn_canary_gaps(2h)`, que deve voltar vazia. Abra no Grafana o painel do broker e dos data flows: mensagens enfileiradas, uso do armazenamento persistente e taxa de saída dos data flows para o Event Hubs.

## Passos – proteção sob estresse (DAT-006)

1. Escale o gerador de carga e mostre o throttle limitando o tópico ruidoso a 50 mensagens por segundo, enquanto os tópicos críticos seguem sem atraso:

```bash
kubectl -n contoso-demo scale deploy/loadgen --replicas=1          # estação
timeout 30 mosquitto_sub -h $MQTT_HOST -p 8883 --cafile $MQTT_CA --cert $MQTT_CERT --key $MQTT_KEY \
  -t 'contoso/+/+/+/+/+/+/loadgen01/ctx' | wc -l                  # vm-contoso-client; dividir por 30 = msgs/s
```

2. Mostre as alavancas: publishingInterval, samplingInterval e queueSize por dataset; perfis de data flow separados (sem estado, com estado e nuvem); batching do endpoint Kafka; fila por assinante de 100.000 mensagens; e a fila do QoS 1 no broker.

## Passos – queda do link para o Event Hubs

3. Derrube só a entrega para a nuvem (Kafka 9093) e anote o horário:

```bash
./scenarios/s3-outage.sh cloud-down
```

4. Durante 10 a 15 minutos, mostre:
   - no Grafana, as filas dos data flows df-\*-to-eh crescendo em disco;
   - na vm-contoso-ot-sim, `./tools/ssh.sh sim docker logs --tail 20 opcplc`, com a sessão e a taxa de leitura inalteradas;
   - na vm-contoso-client, o dado continuando a chegar por MQTT e a RPC respondendo: a borda não depende da nuvem;
   - no Eventhouse, o canário parado.

```kusto
canary | summarize ultimo = max(sourceTs) by canary
```

5. Restaure e mostre o catch-up:

```bash
./scenarios/s3-outage.sh cloud-up
```

```kusto
fn_canary_gaps(2h)          // vazio = zero perda
fn_canary_dups(2h)          // duplicatas possíveis (at-least-once), sem perda
canary | where sourceTs > ago(1h) | summarize n = count() by canary, bin(sourceTs, 1m) | render columnchart
```

Se o fluxo continuar por conexões TCP já estabelecidas depois do bloqueio, reinicie os pods de data flow (comando no próprio script, executado na estação). As regras DEMO são de saída: o SSH e o kubectl da estação continuam funcionando durante a queda.

## Passos – planta isolada do Azure

6. Corte toda a saída do nó para a Internet (a entrada do operador continua aberta, então o kubectl segue funcionando):

```bash
./scenarios/s3-outage.sh wan-down
```

Mostre que o conector, o broker, os graphs, o LKV, a RPC e o REST continuam funcionando, e que o cluster passa a Disconnected no portal do Arc depois de alguns minutos. Restaure com `wan-up` e mostre a volta para Connected e o catch-up do canário. A mensagem para o cliente: perder o Azure não para a planta, e o dado acumulado é entregue na volta. O AIO tem recuperação validada após até 45 dias sem conectividade com a nuvem, em configurações testadas.

## Passos – retenção e replay (EVT-005)

7. Mostre a retenção diferente por classe no Event Hubs (24 h e 7 dias) e a expiração de sessão e mensagem de 24 h no broker.
8. Mostre um consumidor offline com sessão persistente: conecte `$S -c -i corp-app-01-offline -x 3600 -q 1 -t 'contoso/+/+/+/+/+/britador01/ctx'`, desconecte por 2 minutos e reconecte. As mensagens acumuladas chegam.
9. Faça o replay da última hora pelo Event Hubs, por tempo, sem tocar a fonte:

```bash
python eh_replay.py --hub uns-ctx --minutes 60
python eh_replay.py --hub uns-canary --offset -1
```

10. Reprocesse no Fabric a partir do Bronze:

```kusto
.set-or-append silver_from_raw <| fn_parse_raw() | where sourceTs between (ago(2h) .. ago(1h))
```

## Critério de sucesso

`fn_canary_gaps` volta vazio depois de cada queda de 10 a 15 minutos. A taxa de leitura no OPC PLC não muda. Durante as quedas, MQTT, RPC e REST continuam respondendo na borda. O replay por tempo devolve a última hora sem acessar a fonte.

# 8. Cenário 4 – Qualidade de dados, camadas, padronização e linhagem

**Requisitos:** RF-017 (processamento de streaming na borda e na nuvem), MOD-002 (camadas de dados com rastreabilidade), MOD-004 (padronização sem perder o dado bruto), MOD-006 (quarentena ou DLQ com payload original e motivo) e GOV-004 (linhagem de ponta a ponta).

**O que provar:** cada mensagem é validada contra um contrato versionado. A válida vira um envelope canônico comum a fontes heterogêneas (OPC UA e Sparkplug B, °F e °C). A inválida vai para a quarentena com o payload intacto e o motivo. As camadas raw, ctx e agg têm correspondência com Bronze, Silver e Gold no Fabric, e um valor pode ser rastreado da tag até o KPI.

## Passos – processamento na borda e na nuvem (RF-017)

1. Na operations experience, abra o graph dfg-q-britador01 e mostre os nós: source raw (com o schema britador-raw:1 na conexão), branch com validação de schema, map "standardize", map "quarantine", concatenate e o destino dinâmico.
2. Abra o dfg-agg-britador01: janela de 60 s com média, mínimo e máximo, no perfil pf-stateful com 1 instância, obrigatório para transformações com estado.
3. Mostre lado a lado o raw, o ctx e o agg do mesmo ativo:

```bash
$S -t 'contoso/+/+/+/+/+/britador01/raw' -C 1
$S -t 'contoso/+/+/+/+/+/britador01/ctx' -C 1
$S -t 'contoso/+/+/+/+/+/britador01/agg' -C 1
```

4. Na nuvem, mostre a update policy (bronze_raw → silver_from_raw), a materialized view gold_kpi_1m e uma regra do Activator sobre silver_ctx.

## Passos – padronização (MOD-004)

5. Compare as duas fontes no mesmo envelope: o transportador02 chega em °F pelo Sparkplug B e sai em °C (fToC) com os mesmos campos do britador01 (asset, site, area, line, cell, sourceTs, edgeTs, seq, schemaVersion, transform, srcTopic e measures).

```kusto
silver_ctx | where enqueued > ago(5m) | summarize arg_max(sourceTs, *) by asset
| project asset, transform, schemaVersion, srcTopic, measures
```

6. Mostre os três schemas no registry (`az iot ops schema list --registry sr-contoso-<sufixo> -g rg-contoso-aio-cloud -o table`) e explique o versionamento: uma versão 2 roda em paralelo, com um novo graph, até a migração dos consumidores.

## Passos – quarentena (MOD-006)

7. Dispare o publicador de mensagens fora do contrato:

```bash
kubectl -n contoso-demo patch job bad-publisher -p '{"spec":{"suspend":false}}'
kubectl -n contoso-demo logs job/bad-publisher
```

8. Mostre as mensagens em `contoso/region1/site1/_quarantine/britador01`, com o payload original e as user properties quarantine_reason, expected_schema, original_topic e quarantined_by. Depois mostre a mesma informação na tabela bronze_quarantine e o painel de taxa:

```kusto
bronze_quarantine | top 10 by enqueued desc
fn_quarantine_rate(1h)
```

O caso "JSON inválido" não chega a ser desserializado. Ele aparece como erro de processamento nas métricas e nos logs do data flow, e não na quarentena. Explique isso ao cliente: para guardar bytes não-JSON, uma rota de passagem crua (sem schema) envia o payload para um tópico de arquivo.

9. Remedie e reinjete: corrija o payload num notebook do Fabric ou em Python e publique de novo no tópico raw. Ele passa pela validação e aparece na silver_ctx.

## Passos – camadas e linhagem (MOD-002 e GOV-004)

10. Rastreie um valor da tag ao KPI:

```kusto
fn_trace("britador01", toscalar(silver_ctx | where asset == "britador01" | top 1 by sourceTs desc | project seq) - 120)
```

11. Mostre a linhagem nativa do Fabric (workspace → Lineage view: Eventstream → Eventhouse → Real-Time Dashboard/Power BI).
12. Opcional, se o tenant tiver uma conta do Purview: publique a linhagem customizada da borda e mostre o grafo único, do servidor OPC UA ao Eventhouse (OPC PLC → asset britador01 → tópico raw → dfg-q-britador01 → tópico ctx → df-ctx-to-eh → uns-ctx → Eventstream → silver_ctx):

```bash
source infra/00-env.sh && PURVIEW_ACCOUNT=<conta> python3 tools/purview_lineage.py   # estação
```

Ressalva: a linhagem de borda é uma customização (entidades Atlas publicadas por script), não um recurso nativo. A governança clássica do Purview está em manutenção até 12/11/2027. Antes de investir nessa parte, confirme com a Contoso qual experiência de governança ela usa.

## Critério de sucesso

As mensagens inválidas aparecem na quarentena com o motivo e o payload original, sem afetar o fluxo válido. As duas fontes saem com o mesmo envelope, e `fn_trace` mostra o mesmo seq nas três camadas.

# 9. Cenário 5 – Observabilidade da informação

**Requisito:** OPS-005 (observabilidade da informação: detectar silêncio por item, desconexão de produtor, atraso de propagação, divergência de contrato, degradação de qualidade, defasagem de modelo e deriva de relógio, incluindo verificação sintética de ponta a ponta).

**O que provar:** a plataforma detecta problemas na informação, não só na infraestrutura, e alerta em minutos. O canário prova de forma contínua, de ponta a ponta, que nenhuma mensagem se perde.

## Preparação

Deixe o canário rodando e abra o painel do Grafana (broker, data flows e heartbeat do servidor OPC UA) e o Real-Time Dashboard. Na estação, confira o ponto de partida:

```bash
./scenarios/s5-signals.sh status      # sem regras DEMO no nsg-contoso-aio; opcplc e spb-gw ativos
```

Cada ação do script usa SSH ou kubectl a partir da estação e leva poucos segundos. Ações repetidas não duplicam regras.

## Passos – sinais nativos e regras

1. Mostre os sinais nativos: a saúde do device, do endpoint e do asset na operations experience (alimentada pelo heartbeat do servidor OPC UA), o NDEATH como Will (cenário 2) e as métricas do broker e dos data flows por OTLP → Prometheus → Grafana.
2. Mostre as funções KQL do Eventhouse:
   - **Atraso de propagação:** `fn_latency`, de ponta a ponta e por trecho (borda e nuvem).
   - **Deriva de relógio:** `fn_clock_drift`, comparando o sourceTs com o edgeTs.
   - **Silêncio por item:** `fn_silence`, quando um ativo passa de N vezes o intervalo esperado sem dados.
   - **Divergência de contrato:** `fn_quarantine_rate`.
   - **Perda:** `fn_canary_gaps`.
3. Mostre no Activator uma regra para cada sinal (silêncio, atraso p95 acima de 5 s, deriva acima de 2 s, taxa de quarentena acima de 1% e lacuna no canário) e os mesmos sinais no Real-Time Dashboard.

## Passos – provocar cada condição ao vivo

4. Silêncio e servidor parado na fonte OPC UA:

```bash
./scenarios/s5-signals.sh silence-on     # OPC PLC parado
# em segundos, o endpoint fica não saudável; em 1 a 2 minutos, fn_silence e o alerta do Activator disparam
./scenarios/s5-signals.sh silence-off
```

5. Produtor Sparkplug B morto, com o NDEATH virando evento DEATH em …/transportador02/evt:

```bash
./scenarios/s5-signals.sh producer-down
./scenarios/s5-signals.sh producer-up
```

6. Atraso de propagação: bloqueie a entrega ao Event Hubs por cerca de 3 minutos e restaure.

```bash
./scenarios/s5-signals.sh delay-on
./scenarios/s5-signals.sh delay-off
```

```kusto
fn_latency(1h) | render timechart       // pico no trecho borda → nuvem
fn_canary_gaps(2h)                      // vazio = zero perda
```

7. Deriva de relógio na fonte:

```bash
./scenarios/s5-signals.sh drift-on       # relógio da vm-contoso-ot-sim adiantado 5 s
./scenarios/s5-signals.sh drift-off
```

```kusto
fn_clock_drift(30m)
```

8. Divergência de contrato:

```bash
./scenarios/s5-signals.sh contract       # bad-publisher publica mensagens fora do contrato
```

```kusto
fn_quarantine_rate(1h)
```

A ação contract reaplica o manifesto das apps para recriar o Job. Isso também volta o loadgen para 0 réplicas.

9. Verificação sintética: mostre o canário (contoso/\_canary/edge, uma mensagem por segundo) e as funções `fn_canary_gaps` e `fn_canary_dups` como prova contínua de ponta a ponta.

## Critério de sucesso

O endpoint OPC UA aparece como não saudável em segundos quando o PLC para. Cada condição provocada gera o alerta correspondente em menos de 2 minutos. Depois de cada condição, `fn_canary_gaps` volta vazio: atrasos e quedas não causam perda.

# 10. Operação, custo e encerramento

| Ação                          | Comando                           | Observação                                                                                                       |
| ----------------------------- | --------------------------------- | ---------------------------------------------------------------------------------------------------------------- |
| Pausar                        | `./tools/lab-stop.sh`             | Desaloca as 3 VMs e suspende a capacidade Fabric                                                                 |
| Retomar                       | `./tools/lab-start.sh`            | Liga tudo e atualiza as regras para o IP atual da estação; espere cerca de 5 minutos                             |
| IP da estação mudou           | `./infra/01-network.sh`           | Só atualiza a origem das regras de entrada                                                                       |
| Renovar o token do APIM       | `./aio/36-apim-gateway.sh`        | Gera um token novo de 29 dias; o resto é pulado                                                                  |
| Reconstruir a imagem das apps | `FORCE_BUILD=1 ./aio/35-apps.sh`  | Depois de mudar o código em tools/                                                                               |
| Segundo ambiente              | `COMPANY=contoso ./deploy.sh all` | Nomes, PKI, kubeconfig e logs separados                                                                          |
| Remover um ambiente           | `./infra/98-teardown.sh`          | Pede o nome da empresa; remove o workspace Fabric e os 2 resource groups e purga Key Vault e APIM do soft-delete |

Mesmo com o laboratório pausado, continuam cobrando o Event Hubs Standard, o API Management Developer, os 3 IPs públicos Standard, os discos e o armazenamento. A v4.1 não tem Bastion nem NAT Gateway.

Ensaie a sessão completa uma vez com antecedência, na ordem 1 → 2 → 4 → 3 → 5, com o canário rodando desde o início. Acompanhe a CPU da vm-contoso-aio-01 com `kubectl top node`; acima de 70% de forma sustentada, redimensione para Standard_D16s_v5.

# 11. Pontos de atenção e itens a validar

| Item                                     | Situação                                               | Ação                                                                                                                     |
| ---------------------------------------- | ------------------------------------------------------ | ------------------------------------------------------------------------------------------------------------------------ |
| Endpoints públicos                       | Simplificação da demo                                  | Em produção: Private Link, proxy ou gateway do Arc e arquitetura em zonas do RFI                                         |
| Exposição das VMs                        | 22, 6443, 8883 e 8080 só para o IP do operador         | Rodar de novo infra/01-network.sh se o IP mudar; os scripts recusam 0.0.0.0/0; EXPOSE_EDGE_PORTS=false fecha 8883 e 8080 |
| Escopo                                   | ARQ-001, IDMZ-003 e PER-003 fora da demo               | Apresentar zonas e HA multinó de forma conceitual                                                                        |
| Nó único                                 | Ponto único de falha, aceito na demo                   | Mensagens persistidas em disco sobrevivem a reinício de pod ou da VM                                                     |
| Região                                   | South Central US suportada para clusters Arc do AIO    | Rodar o pré-check; em produção, escolher a região pela residência de dados                                               |
| SKU do AIO                               | Standard obrigatório                                   | O Essentials não tem conector OPC UA e limita a 2 data flow graphs                                                       |
| Cardinalidade do broker                  | Definida no deploy                                     | Mudar exige reimplantar a instância                                                                                      |
| Idempotência                             | Testada em simulação                                   | Confirmar no primeiro deploy real rodando ./deploy.sh all duas vezes                                                     |
| VM do nó recriada                        | O recurso do Arc fica órfão                            | O F6 detecta e indica `az connectedk8s delete` antes de reconectar                                                       |
| Sintaxe dos graphs                       | Artefatos branch, map, window, throttle e concatenate  | Validar no primeiro deploy                                                                                               |
| Métrica do heartbeat no Grafana          | Nome no Prometheus pode usar sublinhados               | Validar no primeiro deploy                                                                                               |
| QoS 2                                    | Não suportado pelo broker                              | QoS 1 + idempotência pelo id CloudEvents e deduplicação no Eventhouse                                                    |
| Sparkplug B, LKV/RPC e linhagem de borda | Customizações da demo                                  | Em produção: WASM em graph, AIO SDK e governança escolhida pelo cliente                                                  |
| Fabric IQ e Purview clássico             | Preview; Purview clássico em manutenção até 12/11/2027 | Confirmar status e a experiência de governança da Contoso                                                              |

# Apêndice A – Conteúdo do pacote de scripts v4.1

| Pasta     | Arquivos                                                                                       | Função                                                                                                  |
| --------- | ---------------------------------------------------------------------------------------------- | ------------------------------------------------------------------------------------------------------- |
| (raiz)    | deploy.sh, README.md, RUNBOOK.md                                                               | Orquestrador (all, from, passo, list) e documentação                                                    |
| config    | demo.env                                                                                       | Única configuração a editar: COMPANY, região, IP de origem, UNS e tamanhos                              |
| lib       | common.sh                                                                                      | Log com data e hora, tratamento de erro, idempotência, templates, SSH e kubeconfig                      |
| infra     | 00-env.sh, 00-preflight.sh, 01-network.sh, 02-vms.sh, 98-teardown.sh, cloud-init/              | Nomes derivados, pré-check, rede, VMs e remoção                                                         |
| cloud     | 20-cloud-base.sh                                                                               | Serviços de nuvem com endpoint público                                                                  |
| cluster   | 10-k3s-node.sh, 11-arc-connect.sh, 12-storage-check.sh, node/k3s-install.sh                    | K3s por SSH, kubeconfig, Azure Arc e teste de storage                                                   |
| aio       | 30 a 36, config/, dataflows/, schemas/                                                         | Instância AIO, listener, assets, graphs, data flows, observabilidade, apps e APIM (JSON como templates) |
| ot        | run-ot-sim.sh, node/ot-sim-setup.sh                                                            | OPC PLC e gateway Sparkplug B por SSH                                                                   |
| fabric    | 40-fabric.sh, run_kql.py e consultas KQL                                                       | Workspace, Eventhouse, medalhão e observabilidade                                                       |
| tools     | pki.sh, ssh.sh, client-setup.sh, lab-start.sh, lab-stop.sh, k8s/apps.yaml e ferramentas Python | PKI, acesso, VM cliente, pausa e retomada, apps (nomes lidos do ambiente)                               |
| scenarios | s3-outage.sh, s5-signals.sh                                                                    | Quedas controladas e sinais de observabilidade, idempotentes                                            |
| (gerados) | .state/COMPANY/, logs/COMPANY/                                                                 | Sufixo, IPs, kubeconfig, PKI, known_hosts e logs de cada execução                                       |

# Apêndice B – Referências oficiais

| Tema                                                      | Referência                                                                                     |
| --------------------------------------------------------- | ---------------------------------------------------------------------------------------------- |
| Versões, regiões e SKUs do AIO                            | learn.microsoft.com/azure/iot-operations/overview-support                                      |
| Planejamento do deploy (nó único, cardinalidade, memória) | learn.microsoft.com/azure/iot-operations/deployment-plan/deployment-planning                   |
| Preparar o cluster e conectar ao Arc                      | learn.microsoft.com/azure/iot-operations/deploy-iot-ops/howto-prepare-cluster                  |
| Requisitos de rede do Arc (endpoints públicos)            | learn.microsoft.com/azure/azure-arc/kubernetes/network-requirements                            |
| Configuração do broker                                    | learn.microsoft.com/azure/iot-operations/manage-mqtt-broker/howto-configure-availability-scale |
| Persistência do broker                                    | learn.microsoft.com/azure/iot-operations/manage-mqtt-broker/howto-broker-persistence           |
| Data flow graphs                                          | learn.microsoft.com/azure/iot-operations/connect-to-cloud/concept-dataflow-graphs              |
| Endpoint do Event Hubs (Kafka)                            | learn.microsoft.com/azure/iot-operations/connect-to-cloud/howto-configure-kafka-endpoint       |
| Conector OPC UA e heartbeat do servidor                   | learn.microsoft.com/azure/iot-operations/discover-manage-assets/overview-opc-ua-connector      |
| Observabilidade                                           | learn.microsoft.com/azure/iot-operations/deploy-iot-ops/howto-configure-observability          |
| Configuração do K3s (arquivo e drop-ins)                  | docs.k3s.io/installation/configuration                                                         |
| Saída padrão em VNets novas                               | learn.microsoft.com/azure/virtual-network/ip-services/default-outbound-access                  |
| Disponibilidade regional do Fabric                        | learn.microsoft.com/fabric/admin/region-availability                                           |
| Eventstream com Azure Event Hubs                          | learn.microsoft.com/fabric/real-time-intelligence/event-streams/add-source-azure-event-hubs    |
