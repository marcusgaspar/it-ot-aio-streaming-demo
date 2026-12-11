# Real-Time Dashboard for the OT/IT demo

The dashboard separates three questions: are the assets publishing useful values, are the quality and ingestion paths producing records, and is the edge-to-Fabric path current? Its 15 visuals use the existing `uns` database, with a default 15-minute window and fixed refresh every 30 seconds.

The reusable sources are the [query catalogue](../fabric/05-dashboard-queries.kql) and [definition builder](../fabric/build_dashboard.py). Neither changes tables, schemas, identities, or ingestion routes. Environment-specific JSON exports contain workspace and endpoint references and must remain outside the public repository.

## Pages and visuals

| Page | Visuals | What to demonstrate |
| --- | --- | --- |
| **Operacao dos ativos** | Latest asset values/status; crusher current and RPM trends; conveyor temperature and load trends | OPC UA and Sparkplug converge into the same canonical envelope; the conveyor temperature is already in Celsius. |
| **Qualidade e ingestao** | Messages by class/minute; accepted versus rejected outputs; latest quarantine payloads; latest edge one-minute KPIs; events | Raw, canonical, aggregate, event, quarantine, and canary records have different roles. Rejections retain diagnostic context. |
| **Saude ponta a ponta** | Canary freshness; p95 source-to-Eventhouse latency; canary sequence; timestamp coverage; internal sequence continuity | Progress, stale data, missing metadata, duplicates, and possible restarts are distinguishable rather than collapsed into a green status. |

The time-range parameter is shared by all pages. Freshness is compared against the current clock, not the end of a historical selection; older selections therefore show delayed data intentionally. Trend charts use source time, while ingestion rates, quarantine, events, and received edge aggregates use `ingestion_time()`.

### Interpretation boundaries

- **Asset freshness:** an expected asset remains visible as `SEM DADOS` when it has no record in the selected window. More than two minutes old is `ATRASADO`; a source clock over five seconds ahead is `RELOGIO FUTURO`. These are demo thresholds, not SLAs.
- **Quality percentage:** rejected / (accepted + rejected) counts observed outputs, not unique source events. OPC UA delta frames can legitimately enter quarantine under the current full-message contract. This is not a direct measure of equipment health.
- **Latency:** p95 is calculated from `sourceTs` to Eventhouse ingestion. Negative values remain visible and require clock investigation. The separate timestamp table identifies missing edge, enqueue, or ingestion timestamps.
- **Canary continuity:** the visual detects internal gaps and duplicate copies within the selected sample. A backwards/non-increasing sequence yields an inconclusive restart/reordering status. No records or fewer than two samples cannot establish continuity; this is not a guarantee of zero loss.
- **Empty event/quarantine charts:** no matching records may be normal before a scenario. Native query/authentication/throttling errors must be resolved, not interpreted as zero messages.

## Create or reproduce the dashboard

The builder creates a [schema 52](https://dataexplorer.azure.com/static/d/schema/52/dashboard.json) JSON definition with page, query, visual, time-parameter, and data-source bindings. It performs no Azure/Fabric calls.

From the project root, inspect its options:

```bash
python3 fabric/build_dashboard.py --help
```

| Option | Value to provide |
| --- | --- |
| `--cluster-uri` | The Eventhouse `queryServiceUri`, an HTTPS `*.kusto.fabric.microsoft.com` endpoint, without a path. |
| `--workspace-id` | The Fabric workspace ID containing the database. |
| `--database-id` | The Fabric **item ID** of the KQL database named `uns`, not the text `uns` and not the parent Eventhouse ID. |
| `--title` | A new dashboard name. For example, append `-demo` to the dashboard name derived by the environment. |
| `--output` | A new JSON file outside the repository. Existing files are not overwritten. |

Use the real values from your own Fabric items, not identifiers copied from another environment. Keep the generated definition private: it contains references to your workspace and database, although it contains no access token.

The native `kusto-trident` source stores the KQLDatabase item ID in its `database` field. Kusto REST queries can use the database's display name, but the native dashboard binding must not reuse that alias. A wrong binding can produce **Entity ID ... of kind Database was not found** even while direct KQL queries succeed. Correct the data-source reference; do not recreate or delete the database to address this dashboard error.

For portal import:

1. In the demo workspace, create a **new Real-Time Dashboard**. Preserve any existing dashboard.
2. On the new item, use **Manage > Replace with file** and select the generated JSON.
3. Check that the source points to the intended `uns` database and that all three pages are present, then **Save**.
4. Confirm a 15-minute default time range and a 30-second fixed refresh interval. This is interval refresh, not a subsecond streaming guarantee.
5. Open each page and run one visual query manually before leaving auto-refresh active for the demonstration. Start with **Ativos: ultimo valor e frescor** and **Canario de ingestao**.

For API creation, [Create KQL Dashboard](https://learn.microsoft.com/rest/api/fabric/kqldashboard/items/create-kql-dashboard) accepts the builder's `creation_payload` result, containing the `RealTimeDashboard.json` part. Create a new item rather than replacing an unrelated item's definition. The source database must be readable by the dashboard viewer; creating the dashboard does not grant those permissions or make it public.

## Validate the saved result

Successful item creation establishes only that Fabric saved the definition. It does not establish that the database accepted every query or that current data is flowing.

Check all of the following:

1. Three pages, 15 visuals, the intended database binding, and the 30-second refresh setting persist after reopening.
2. Both expected assets appear in the status table, with explicit missing/stale states where appropriate.
3. Current telemetry produces trends; the conveyor's temperature uses `measures.temp_motor_c`, not Fahrenheit.
4. Quarantine rows expose the original topic, graph, schema, reason, and payload without disabling validation.
5. Canary timestamp and sequence advance between refreshes; inspect the continuity visual together with the sample count.
6. Missing `EventEnqueuedUtcTime` mapping is visible in **Cobertura de timestamps**, rather than silently treated as a measured zero delay.

An engine response such as **`TooManyRequests`**, including on a minimal query, leaves query execution and data verification blocked. It is not a healthy empty result and is not solved by opening inbound JIT access. Review Fabric capacity metrics/throttling, stop repeated dashboard refresh attempts while investigating, and retry once the engine accepts queries. Capacity changes or stopping producers require a separate operational decision; this dashboard does neither.

### Recovery after a capacity pause

Resuming a Fabric capacity does not automatically restart Eventstream ingestion. In the Eventstream's live view, inspect the sources and derived streams. If they remain inactive, choose **Activate all > When last stopped > Continue**, then wait for the required nodes to become active. This resumes from retained positions where available; selecting **Now** instead intentionally skips the previous backlog.

Check MQTT authentication independently. The current [demo helper](../tools/common.py) reads its SAT once at startup and can reuse an expired token on reconnect even though Kubernetes has refreshed the mounted file. Repeated `CONNACK Bad user name or password` is not a healthy idle publisher. A controlled application restart is a temporary recovery, not a durable token-renewal fix. Restarting the Sparkplug decoder also requires BIRTH information again; restarting the canary starts a new sequence baseline.

If `ctx` is correct at the broker but its identity or measures are null in the Eventhouse, inspect Eventstream schema inference/projection as well as `map_ctx`. Do not populate missing measures artificially or remove the asset filter just to make a chart nonempty. Fresh records must retain their canonical fields through the actual ingestion path.

Local regression tests for the builder:

```bash
python3 -m unittest discover -s tests -p 'test_fabric_dashboard.py' -v
```

Those tests cover bindings, layout, payload encoding, and input safety; they do not execute KQL. The [operational runbook](../RUNBOOK.md#f15-microsoft-fabric-script--portal) and [demo evidence guide](demo-outcome.md) define the remaining live checks. Track reproducibility issues without attaching private exports to public issues.

## References

- [Create and manage Real-Time Dashboards](https://learn.microsoft.com/fabric/real-time-intelligence/dashboard-real-time-create).
- [KQL Dashboard item definition](https://learn.microsoft.com/rest/api/fabric/articles/item-management/definitions/kql-dashboard-definition).
- [Create and manage dashboard parameters](https://learn.microsoft.com/fabric/real-time-intelligence/dashboard-parameters-manage).
