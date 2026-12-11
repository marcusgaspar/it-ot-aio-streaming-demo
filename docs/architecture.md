# Demo architecture

The demo decouples industrial data collection from IT consumption: an OPC UA connector and a Sparkplug B gateway feed one MQTT-based Unified Namespace (UNS), while independent consumers process, serve, and forward those messages. A single-node Azure IoT Operations (AIO) installation connects this edge path to Microsoft Fabric.

This guide reconstructs the supplied architecture images using public, generic examples. The [deployment scripts](../deploy.sh) define the configuration described here; the images are design references, not evidence that a particular deployment is healthy. Continue with the [data flow](data-flow.md), [target outcome](demo-outcome.md), or operational [runbook](../RUNBOOK.md).

## Application architecture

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
flowchart TD
    subgraph aSources["Simulated OT sources"]
        aOpc["OPC PLC"]
        aSpb["Sparkplug B gateway"]
    end
    subgraph aEdge["Single-node K3s - Azure IoT Operations"]
        aConnector["OPC UA connector"]
        aListener["External MQTT listener"]
        aBroker["MQTT broker - UNS"]
        aApps["Graphs, Sparkplug decoder and LKV service"]
        aFlows["Six disk-backed cloud data flows"]
    end
    subgraph aCloud["Azure and Microsoft Fabric"]
        aHubs["Event Hubs Standard"]
        aStream["Fabric Eventstream"]
        aHouse[("Eventhouse")]
        aLake[("Lakehouse - raw branch")]
        aViews["Real-Time Dashboard and Activator"]
    end
    aOpc -->|"OPC UA 4840 - SignAndEncrypt"| aConnector
    aConnector -->|"Raw JSON and events"| aBroker
    aSpb -->|"MQTTS 8883 - mTLS"| aListener
    aListener --> aBroker
    aBroker -->|"Subscriptions"| aApps
    aApps -->|"Decoded, contextualized and retained data"| aBroker
    aBroker --> aFlows
    aFlows -->|"Kafka 9093 - managed identity"| aHubs
    aHubs -->|"Six sources - independent consumer group"| aStream
    aStream -->|"Filtered branches"| aHouse
    aStream -->|"Raw only"| aLake
    aHouse -->|"Queries and configured alerts"| aViews
    aBroker -->|"MQTT delivery"| aConsumers["IT consumers"]
    aApps -->|"LKV through APIM and MQTT RPC"| aConsumers
    aHubs -->|"Kafka or AMQP"| aConsumers
```

### Technology stack summary

| Layer | Technology / default | Purpose | Source |
| --- | --- | --- | --- |
| OT simulation | OPC PLC container; Python Sparkplug B simulator | Produce heterogeneous industrial telemetry and alarms | [OT setup](../ot/node/ot-sim-setup.sh), [gateway](../tools/spb_sim.py) |
| Edge runtime | Ubuntu 24.04; K3s `v1.33.6+k3s1`; AIO Standard | Host the broker, connector, data flows, and demo applications on one node | [defaults](../config/demo.env), [AIO deployment](../aio/30-aio-deploy.sh) |
| Edge processing | Built-in graphs; Python decoder and LKV service | Validate contracts, normalize units, aggregate, and serve last-known values | [graphs](../aio/dataflows/edge/), [applications](../tools/k8s/apps.yaml) |
| Cloud transport | Event Hubs Standard, 1 TU, 4 partitions per hub | Separate six message classes and independent consumers | [cloud deployment](../cloud/20-cloud-base.sh) |
| Analytics | Fabric capacity F8; Eventstream; Eventhouse; Lakehouse | Route streams into queryable tables and raw storage | [Fabric setup](../fabric/40-fabric.sh) |
| Operations | Arc, Device Registry, schema registry, Key Vault, ACR, Azure Monitor, Grafana | Manage resources, trust, contracts, images, metrics, and logs | [cloud](../cloud/20-cloud-base.sh), [observability](../aio/34-observability.sh) |

South Central US is the configured Azure region. `ARC_LOCATION` can override the Arc/AIO/Device Registry region when required; service availability, quotas, and Fabric workspace capacity placement must still be checked. These are repository defaults, not sizing recommendations or a live inventory.

### Deployment boundaries

| VM example | Private lab address | Default size | Responsibility |
| --- | --- | --- | --- |
| `vm-contoso-ot-sim` | `10.50.0.4` | `Standard_D2s_v5` | OPC PLC and Sparkplug B gateway |
| `vm-contoso-aio-01` | `10.50.1.4` | `Standard_D8s_v5` | The only K3s node; AIO and demo applications |
| `vm-contoso-client` | `10.50.2.4` | `Standard_D2s_v5` | Corporate MQTT, RPC, REST, and replay tools |

These private addresses are the package's lab defaults. No public VM addresses or real tenant identifiers are included. Names and the UNS hierarchy derive from `COMPANY` and the [configuration](../config/demo.env); environment-specific overrides belong in the Git-ignored local configuration.

### Data storage and external services

The [broker configuration](../aio/config/broker.json) reserves 10 GB of local persistence and a 2 GB disk-backed message buffer. Retained values, state-store entries, and configured subscriber queues serve different purposes; persistence on this single node does not provide high availability. Subscriber queues are bounded at 100,000 messages with `DropOldest`, and session/message expiry settings are finite.

The six cloud data flows request disk persistence. Event Hubs provides retention and consumer-group isolation after successful cloud delivery. Fabric then stores raw, contextualized, aggregate, event, quarantine, and canary data. The [data-flow guide](data-flow.md#cloud-routing-and-retention) distinguishes Event Hubs retention from Eventhouse table policies.

### Key architectural decisions

- **Collect once, consume independently.** New MQTT consumers subscribe to the broker; they do not establish another OPC UA session to the PLC. Event Hubs consumers use separate consumer groups.
- **Serve locally without cloud dependency.** LKV reads the broker state store for MQTT RPC and REST. Cloud transport failure does not inherently stop this local path, but the node and local services must remain healthy.
- **Keep the lab deliberately small.** One K3s node and one AIO instance simplify demonstrations. No production HA, Purdue zoning, private endpoints, or unbounded loss-free buffering is claimed.

## Component relationships

The source-specific adapters converge on JSON `raw` topics. Quality graphs branch to either the canonical `ctx` envelope or quarantine, so normalization, local serving, and cloud delivery remain separate responsibilities.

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
    subgraph cIngestion["Ingestion"]
        cOpc["OPC UA connector"]
        cFrames["Sparkplug frames"]
        cDecoder["Decoder"]
        cRaw["Raw topics"]
    end
    subgraph cQuality["Quality and normalization"]
        cBranch["Schema and sequence"]
        cMap["Canonical map"]
        cQuarantine["Payload and rejection reason"]
        cCtx["Ctx topics"]
    end
    subgraph cServing["Aggregation and serving"]
        cWindow["One-minute aggregate"]
        cLkv["LKV"]
        cState[("State store and retained state")]
        cApi["RPC and REST"]
    end
    cOpc --> cRaw
    cFrames --> cDecoder
    cDecoder --> cRaw
    cRaw --> cBranch
    cBranch -->|"Valid"| cMap
    cBranch -->|"Rejected"| cQuarantine
    cMap --> cCtx
    cCtx --> cWindow
    cCtx --> cLkv
    cLkv -->|"Update and read"| cState
    cLkv --> cApi
    cRaw --> cEgress["Six cloud data flows"]
    cCtx --> cEgress
    cQuarantine --> cEgress
    cWindow --> cEgress
    cEvents["Events and canary"] --> cEgress
```

### Component inventory

| Component | Responsibility and boundary |
| --- | --- |
| OPC UA connector | Reads `britador01`; critical dataset at 1 s, slow dataset at 10 s, plus alarms. It does not write process values to the PLC. |
| [Sparkplug decoder](../tools/spb_decoder.py) | Resolves BIRTH aliases, converts DDATA protobuf into JSON for `transportador02/raw`, and reports sequence gaps through MQTT properties. |
| `dfg-q-britador01` / `dfg-q-transportador02` | Validate required fields, route rejected messages, and produce the common envelope. Maps calculating `edgeTs` use module `1.1.0`. |
| `dfg-agg-britador01` | Computes one-minute KPIs from the crusher's `ctx` stream. This is separate from the cloud materialized view. |
| `dfg-throttle-loadgen` | Caps the optional load-generator path at 50 messages/s. It does not normalize that payload into the asset contract; `loadgen` starts at zero replicas. |
| [LKV service](../tools/lkv_service.py) | Subscribes to `ctx`, writes `lkv/<asset>` and retained `state`, and serves last-known values through RPC and REST. |
| Cloud data flows | Add source-topic metadata and send each subscribed class to its corresponding event hub. |

### Access and trust boundaries

| Path | Configuration |
| --- | --- |
| PLC to connector | OPC UA/TCP 4840 with `SignAndEncrypt`. Automatic certificate acceptance is a lab convenience, not a production trust policy. |
| Applications inside K3s | MQTT/TLS 18883, Kubernetes service account token (SAT), and internal CA bundle. |
| Gateway and IT MQTT clients | Listener `lst-ext`, MQTTS 8883, client certificates, and [role-based topic authorization](../aio/config/authz.json). Corporate clients cannot subscribe to the raw `spBv1.0` namespace. |
| Operator workstation | SSH/22 to the three VMs and Kubernetes/6443 to the AIO node, restricted to the configured source IP. JIT requests apply only where policies already exist. |
| Optional public edge endpoints | 8883 and HTTP/8080 are exposed to the operator IP only when `EXPOSE_EDGE_PORTS=true`. The lab APIM HTTP endpoint is not encrypted end to end; authenticated validation uses a Kubernetes port-forward. |
| AIO to Event Hubs | Kafka/TLS 9093, managed identity, and `Azure Event Hubs Data Sender`; compression is `None`. |
| Fabric to Event Hubs | SAS policy `fabric-listen` with Listen only; consumer group `fabric-es` in each hub. No SAS keys belong in documentation or Git. |

## Differences from the supplied images

| Image annotation | Repository-aligned interpretation |
| --- | --- |
| Event Hubs Premium | The scripts create **Standard**, 1 TU. Premium requires an intentional deployment and cost decision; it is not enabled by these documents. |
| Event retention of 30 days | `uns-evt` is configured for **168 hours / 7 days**. Thirty days is the explicit `bronze_raw` Eventhouse retention, not the event hub setting. |
| Environment-specific resource names and UNS path | Public examples use **Contoso** and `region1/site1/area1/line1/cell1`. They are not a copy of a deployed environment. |
| A single arrow from Event Hubs to Fabric | All six sources participate; filters and derived streams keep their destinations separate inside `es-uns`. |
| Canary proves zero loss | The canary supports bounded evidence of progress and sequence continuity. It is not a universal delivery guarantee; see [acceptance boundaries](demo-outcome.md#what-the-canary-can-and-cannot-prove). |

Maintain these pages alongside changes to the linked templates. Track any proposed SKU, retention, or topology change as a repository issue before changing the deployment; do not silently make the implementation match an older slide.
