# Data flow and Unified Namespace

The UNS gives consumers a stable asset-oriented contract even though the two sources use different protocols and payload formats. This guide follows the seven stages in the supplied flow image, while retaining the topic filters, routes, and limits implemented in the repository.

Read the [architecture](architecture.md) for deployment boundaries and the [target outcome](demo-outcome.md) for acceptance evidence. These examples are synthetic; they do not contain captured messages or identifiers from an operational environment.

## Seven stages from source to analytics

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
    dOpc["1 - OPC UA connector"] --> dRaw["Asset raw JSON"]
    dGateway["2 - Sparkplug gateway"] -->|"Protobuf"| dDecoder["Sparkplug decoder"]
    dDecoder --> dRaw
    dRaw --> dQuality["3 - Quality graphs"]
    dQuality -->|"Valid"| dCtx["Canonical ctx JSON"]
    dQuality -->|"Rejected"| dRejected["Quarantine and reason"]
    dCtx --> dAgg["4 - One-minute edge aggregation"]
    dCtx --> dLkv["5 - LKV, retained state and RPC"]
    dRaw --> dFlows["6 - Six persistent cloud data flows"]
    dCtx --> dFlows
    dAgg --> dFlows
    dRejected --> dFlows
    dSignals["Events and edge canary"] --> dFlows
    dFlows --> dHubs["Six Event Hubs"]
    dHubs --> dFabric["7 - Fabric filters and derived streams"]
    dFabric --> dHouse[("Eventhouse")]
    dFabric -->|"Raw branch only"| dLake[("Lakehouse")]
    dHouse --> dExperience["Dashboard and configured alerts"]
```

**1. Read the OPC UA asset.** The connector reads `britador01` from the simulated OPC PLC. The critical dataset publishes on a 1 s interval, the slow dataset on a 10 s interval, and alarms follow the event group. Output topics are `raw`, `raw-lento`, and `evt`; the actual publication count also depends on value changes, queues, and key frames. See [asset configuration](../aio/32-assets.sh).

**2. Decode Sparkplug B.** The [gateway](../tools/spb_sim.py) sends protobuf under `spBv1.0/<SPB_GROUP>/...`. The [decoder](../tools/spb_decoder.py) uses NBIRTH/DBIRTH names and aliases to turn DDATA into the same metric-object structure as OPC UA, then publishes `transportador02/raw`. The Sparkplug frame counter wraps at 255; it is not the same counter as the payload metric `seq.Value`.

**3. Validate and contextualize.** The [quality graphs](../aio/dataflows/edge/) validate the source schema and test `seq.Value >= 0`. Accepted data becomes `ctx`; the transportador graph converts `temp_motor_F` to `measures.temp_motor_c`. The rejection path preserves the payload and adds reason, expected schema, graph version, and original topic as MQTT properties. These properties identify the rejection route; `SCHEMA_VALIDATION_FAILED` is the configured generic reason, not a detailed validator report.

**4. Aggregate and control noisy traffic.** `dfg-agg-britador01` collects `ctx` values over 60 s and publishes `agg`. Separately, `dfg-throttle-loadgen` limits the optional synthetic load topic to 50 messages/s; it is not a throttle on all production-source messages. The load generator is inactive in the default baseline.

**5. Serve the last-known value.** The LKV service consumes `ctx`, updates state-store key `lkv/<asset>`, and publishes a retained `state` message. MQTT v5 RPC and the APIM-backed REST endpoint read this state rather than issuing another PLC query. The [RPC client](../tools/rpc_client.py) uses a response topic and correlation data.

**6. Forward each class independently.** Six [cloud data flows](../aio/dataflows/cloud/) request disk persistence, attach `_uns_topic`, and write to six event hubs over Kafka/TLS. `raw` means raw at the UNS boundary: Sparkplug has already been decoded, and cloud egress adds routing fields. It is not a bit-for-bit archive of OPC UA or Sparkplug network frames.

**7. Route and analyze in Fabric.** The six Event Hubs sources feed `es-uns-stream`. Filters on `_uns_topic` produce separate derived streams for the Eventhouse destinations; only `s-raw` also feeds the Lakehouse. Eventhouse update policies and a materialized view add cloud-side Silver/Gold paths. Publication, destination configuration, Activator rules, and dashboard tiles require the [F15 portal steps](../RUNBOOK.md#f15-microsoft-fabric-script--portal).

## Topic and payload contracts

The public hierarchy is:

```text
UNS_ROOT = COMPANY/region1/site1/area1/line1/cell1
Asset topic = UNS_ROOT/<asset>/<class>
```

| Purpose | Contoso example | Important distinction |
| --- | --- | --- |
| OPC UA fast telemetry | `contoso/region1/site1/area1/line1/cell1/britador01/raw` | Critical dataset, before quality processing |
| OPC UA slow telemetry | `contoso/region1/site1/area1/line1/cell1/britador01/raw-lento` | Not selected by the `/raw` cloud filter |
| Sparkplug input | `spBv1.0/contoso-site1/DDATA/gw-ot01/transportador02` | Protobuf; not an asset UNS topic |
| Decoded Sparkplug | `contoso/region1/site1/area1/line1/cell1/transportador02/raw` | JSON metric objects |
| Canonical data | `contoso/region1/site1/area1/line1/cell1/transportador02/ctx` | Validated envelope and normalized measures |
| Retained state | `contoso/region1/site1/area1/line1/cell1/transportador02/state` | A snapshot for local consumers, not a historical log |
| Rejection | `contoso/region1/site1/_quarantine/transportador02` | Site-level exception path, outside `UNS_ROOT` |
| Canary | `contoso/_canary/edge` | Separate diagnostic namespace |
| RPC request | `contoso/svc/lkv/request` | Request/reply, not process telemetry |

The decoder publishes DDEATH to the device's `evt` topic. For NDEATH without a device segment, its current implementation uses the node ID, for example `.../gw-ot01/evt`; do not assume every death notification has `transportador02` in the path.

### Canonical example

The following illustrative message represents a raw temperature of 158 °F converted to 70 °C. Its timestamps and sequence are examples, not measured performance.

```json
{
  "asset": "transportador02",
  "site": "site1",
  "area": "area1",
  "line": "line1",
  "cell": "cell1",
  "sourceTs": "2026-01-01T12:00:00.000Z",
  "edgeTs": "2026-01-01T12:00:00.100Z",
  "seq": 42,
  "schemaVersion": "uns-ctx:1",
  "transform": "dfg-q-transportador02@1",
  "srcTopic": "contoso/region1/site1/area1/line1/cell1/transportador02/raw",
  "measures": {
    "velocidade_mps": 3.2,
    "carga_tph": 1800.0,
    "temp_motor_c": 70.0
  }
}
```

`sourceTs` comes from `seq.SourceTimestamp`; `edgeTs` is the processing clock from `now()`. The map module that evaluates this function is `1.1.0`. Replacing `edgeTs` with the source timestamp would conceal propagation delay and invalidate the intended latency comparison.

### Partial OPC UA messages

The critical dataset emits a key frame every ten cycles. Delta frames can omit unchanged values such as `rpm`, while the [raw schema](../aio/schemas/britador-raw.json) requires all four metrics. Consequently, a partial frame can be quarantined even when the asset is healthy; a complete frame can still become `ctx`. Do not interpret that rejection rate as equipment failure without inspecting the payload. Emitting full snapshots every cycle or reconstructing state before validation would be a separate behavioral change.

## Cloud routing and retention

These values come from the [cloud deployment](../cloud/20-cloud-base.sh) and the [Eventhouse definitions](../fabric/01-eventhouse.kql), not from the older slide annotations.

| MQTT subscription pattern | Event hub | Event Hubs retention | Eventhouse table | JSON mapping |
| --- | --- | --- | --- | --- |
| `COMPANY/+/+/+/+/+/+/raw` | `uns-raw` | 24 h | `bronze_raw` | `map_raw` |
| `COMPANY/+/+/+/+/+/+/ctx` | `uns-ctx` | 168 h / 7 days | `silver_ctx` | `map_ctx` |
| `COMPANY/+/+/+/+/+/+/agg` | `uns-agg` | 168 h / 7 days | `gold_edge_agg` | `map_agg` |
| `COMPANY/+/+/+/+/+/+/evt` | `uns-evt` | 168 h / 7 days | `events` | `map_evt` |
| `COMPANY/+/+/_quarantine/#` | `uns-quarantine` | 168 h / 7 days | `bronze_quarantine` | `map_q` |
| `COMPANY/_canary/#` | `uns-canary` | 24 h | `canary` | `map_canary` |

`COMPANY` in the table denotes its configured value, not a literal topic segment. Every hub has four partitions and the `fabric-es`, `py-consumer`, and `spark-nb` consumer groups. Fabric uses `fabric-es`; replay and notebook consumers must not compete for that same group's partitions.

`state` and `raw-lento` have no dedicated route among these six flows. The cloud quarantine flow copies the MQTT rejection properties into JSON fields such as `_quarantine_reason` and `_original_topic`, so the Eventhouse mapping can retain them.

### Fabric branch isolation

For `raw`, `ctx`, `agg`, and `evt`, match the class suffix **and** exclude topics containing `/_quarantine/` or starting with the company's `/_canary/` prefix. Match quarantine and canary explicitly in their own branches. This prevents a quarantined original topic from being misrouted into an asset table.

The final canvas and editable source are available as [SVG](../fabric/es-uns-fluxo-final.svg) and [Excalidraw](../fabric/es-uns-fluxo-final.excalidraw). Direct ingestion is an Eventhouse destination mode, not a substitute for these filters.

Within the Eventhouse, `bronze_raw` also feeds `silver_from_raw` through `fn_parse_raw` and an update policy. `silver_ctx` feeds the `gold_kpi_1m` materialized view. Therefore, `gold_edge_agg` is a received edge aggregate, whereas `gold_kpi_1m` is computed in the cloud. The script explicitly sets 30-day `bronze_raw` retention, 365-day `silver_ctx` retention, and 30-day hot caching on `silver_ctx`; do not extend those policies to other tables by assumption.

## Timestamps, delivery, and evidence

Source timestamps, edge processing time, Event Hubs enqueue metadata, and Eventhouse ingestion time describe different boundaries. Confirm that `EventEnqueuedUtcTime` reaches the JSON mapping before relying on the `enqueued` column or derived latency charts; a null column is not evidence of zero latency.

QoS 1, broker queues, cloud-flow persistence, and Event Hubs retention reduce different failure risks. They do not form an exactly-once transaction. Reconnection can create duplicates, finite queues can overflow, credentials can expire, and loss of the single node can interrupt the entire edge path. Use the [outcome checklist](demo-outcome.md) to turn this design into observable, bounded evidence.
