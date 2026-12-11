# Target outcome and demonstration evidence

The final demo should make one industrial signal visible at successive boundaries: source ingestion, raw MQTT, canonical MQTT, local last-known value, cloud transport, and Fabric analytics. The supplied images describe that target topology; they are not screenshots proving live ingestion, alert delivery, or a loss-free test.

This page defines what to show and what each observation establishes. It complements the [architecture](architecture.md), [data flow](data-flow.md), and executable procedures in the [runbook](../RUNBOOK.md).

## What the finished environment contains

| Surface | Expected result | Completion boundary |
| --- | --- | --- |
| Edge ingestion | OPC UA `britador01/raw` and decoded Sparkplug `transportador02/raw` with changing values and timestamps | Receiving fresh MQTT messages, not just `Running` pods |
| Edge normalization | Both assets publish `ctx`; the conveyor uses °C in its canonical measures | Valid payload, sequence, source topic, and current `edgeTs` |
| Edge aggregation | `britador01/agg` publishes a one-minute result with samples and `windowEnd` | An observed completed window, not merely an installed graph |
| Local serving | Retained `state`, state-store key `lkv/<asset>`, MQTT RPC, and APIM-backed REST | Reading a current LKV without another PLC request |
| Transport | Six event hubs and three consumer groups in each | Fresh traffic in active classes; events and quarantine depend on the input |
| Fabric storage | Six mapped ingestion tables, `silver_from_raw`, `gold_kpi_1m`, and raw Lakehouse storage | Published sources and configured destinations, plus queryable records |
| Analytics and actions | Real-Time Dashboard tiles and Activator rules | Tiles show current data; the intended alert actually reaches its configured recipient |
| Operations | Grafana metrics and Container Insights logs | Recent samples/logs, not just successful extension provisioning |

### Final Fabric topology

![Target Fabric canvas with six isolated branches and a raw Lakehouse destination](../fabric/es-uns-fluxo-final.svg)

The green Eventhouse boxes represent destinations in **one Eventhouse and one KQL database**, not six Eventhouses. `s-raw` has the additional Lakehouse destination; the combined stream must not feed every table without filtering.

With the public defaults, the workspace is `ws-contoso-ot-streaming`, the Eventhouse is `eh-contoso`, the KQL database is `uns`, the Lakehouse is `lh_contoso_uns`, and the dashboard is `rtd-contoso-ot`. These are examples derived from configuration, not deployed-resource evidence.

## Script output versus portal completion

[F15](../fabric/40-fabric.sh) creates or reuses the workspace and Fabric items, and applies the KQL tables, mappings, policies, and functions. Creating those objects does **not** configure the Eventstream's six sources and routes or populate dashboard tiles. Dashboard creation can also require the documented portal fallback.

The remaining [F15 portal work](../RUNBOOK.md#f15-microsoft-fabric-script--portal) includes the six source connections, filters, derived streams, Eventhouse mappings, raw Lakehouse destination, publication, Activator rules, and dashboard queries. In direct-ingestion mode, complete **Live view > Configure** for each Eventhouse destination after publication.

The target alerting experience includes an alarm/event rule and a current-threshold rule over contextualized data. An Activator item merely existing does not prove that either rule is enabled, has the correct input, or can post to Teams.

## A practical evidence walkthrough

### 1. Observe the broker, before involving Fabric

On the VM client prepared by [F16](../tools/client-setup.sh), load its environment and observe a small number of new messages:

```bash
source ~/corp-app.env
sub() {
  mosquitto_sub -h "$MQTT_HOST" -p "$MQTT_PORT" \
    --cafile "$MQTT_CA" --cert "$MQTT_CERT" --key "$MQTT_KEY" \
    -V mqttv5 -q 1 -R -F '%t | %P | %p' "$@"
}
sub -t "$UNS_ROOT/britador01/raw" -C 5 -W 20
sub -t "$UNS_ROOT/transportador02/raw" -C 5 -W 20
sub -t "$UNS_ROOT/+/ctx" -C 10 -W 20
```

`-R` excludes the initial retained delivery. A timeout means that the requested number of fresh messages was not observed within the window; it is not enough to assign a cause. Corporate certificates can read the company UNS, but not the original `spBv1.0` namespace.

Compare the asset ID, sequence, and `sourceTs` across the raw/canonical observations, then inspect the unit conversion. Do not compare the modulo-256 Sparkplug frame counter directly with the asset sequence.

### 2. Check local serving and cloud ingestion independently

The LKV service and cloud data flows are parallel consumers of `ctx`. A healthy local LKV does not prove cloud delivery, and a healthy Fabric canary does not prove that both asset contracts pass their quality graphs.

The [pre-demo validator](../tools/validate-env.sh) provides separate `cloud`, `edge`, and `fabric` scopes. Its JSON report distinguishes failures and pending checks, and lists manual verification gaps. Follow the [validation procedure](../RUNBOOK.md#validação-pré-demo-somente-leitura), including credentials and permissions, before interpreting a zero exit code as an automated pass.

### 3. Inspect the final analytical objects

Use the [read-only ingestion query](../fabric/04-validate.kql) for fresh records and table routing. Inspect `silver_ctx` for both asset names and measures, `gold_edge_agg` for received one-minute aggregates, and `gold_kpi_1m` for cloud-calculated KPIs. The latter is a materialized view, not another Event Hubs input.

Use the [demo queries](../fabric/03-demo-queries.kql) and [observability functions](../fabric/02-functions-observability.kql) as the dashboard's starting point. Check timestamps and non-null enqueue metadata before interpreting latency. Confirm the Lakehouse table's content and freshness separately.

### 4. Exercise failure scenarios only after the baseline is healthy

The [five scenarios](../RUNBOOK.md#5-cenário-1--ingestão-lkv-e-fan-out-sem-sobrecarregar-a-fonte) cover independent consumers, local LKV/RPC, controlled outage/replay, quality and lineage, and information observability. Fault-injection scripts intentionally stop producers, change time, or block traffic; they are not part of a read-only readiness check.

Collect a before/after comparison for the selected test window and restore its baseline afterward. Keep raw logs, IPs, tokens, certificates, and operational exports in ignored local storage; only sanitized examples belong in public documentation.

## What the canary can and cannot prove

The [edge canary](../tools/canary.py) normally publishes once per second. A useful observation requires **records to exist, timestamps and sequence to advance, and the gap check to be evaluated over the same controlled interval**.

`fn_canary_gaps` detects gaps between observed sequence values after deduplication. An empty result alone does not detect missing records before the first or after the last observed record, and also occurs when there are no records at all. The current generator resets its sequence on process restart and has no persistent run ID; exclude restarts from a continuity claim or establish a new test baseline.

Consequently, report “no internal sequence gaps observed during the measured interval,” not “the architecture guarantees zero data loss.” Persistence, retention, and duplicate handling must also be considered when interpreting outage and replay results.

## Troubleshooting boundaries

| Observation | Investigate next | Avoid concluding |
| --- | --- | --- |
| No Sparkplug `raw` | Gateway CONNACK, decoder authentication, BIRTH aliases, and topic namespace | A `Running` decoder is authenticated |
| `raw` present, `ctx` absent | Quality-graph logs, schema rejection/quarantine, and map module version | Fabric is responsible for a local transformation failure |
| Partial OPC UA frames in quarantine | Compare full key frames with required metrics | The PLC datapoint is necessarily missing or broken |
| Graph Available but messages discarded | Runtime transformation errors; `now()` requires map `1.1.0` in these templates | ARM provisioning success means payload processing succeeded |
| `ctx` present, LKV missing | LKV MQTT authentication, subscriptions, and state-store writes | The APIM gateway must be reinstalled |
| Local data present, Fabric stale | Cloud-flow authentication, network, consumer group, publication, filters, and mappings | Opening inbound JIT ports fixes outbound/API timeouts |
| Activator/dashboard exists but no result | Input binding, rule/recipient configuration, query data, and publication | Item existence proves a delivered alert or a populated tile |

This is the expected final experience, not a production acceptance certificate. Changes to the target outcome should be reflected in the [README](../README.md), these guides, and the operational runbook; track unresolved reproducibility gaps in repository issues without attaching private environment exports.
