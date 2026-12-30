# Metrics

Status: implemented for the coordinator, the worker and the library of the conversational client ([Client](#client)). The library (`CerebryteMetrics`) is tested on macOS and Linux. The coordinator records into it, in one registry shared by its queue, sessions and alert sink ([operations.md](../operations.md#coordinator-metrics)), and exports it inside encrypted sessions and to a local scraper ([Export](#export)). The worker keeps a registry of its own, serves it to a local scraper of its own Mac, and reports it to the coordinator, signed ([Worker reports](#worker-reports)). The names below are the reserved names of [operations.md](../operations.md#observability).

A process keeps one registry of counters, gauges and durations. Every metric is declared in a compiled catalog, so the set of names, labels and label values is closed: nothing is created at run time, and nothing a request carries becomes a label value.

## Metric types

| Type | Meaning | Exported as |
|---|---|---|
| Counter | A count that only rises. It lives in memory and starts at zero when the process starts. | `counter` |
| Gauge | A value that moves both ways. | `gauge` |
| Duration | A count and a sum of seconds, with no buckets, until a dashboard needs quantiles. | `summary`, with `_sum` and `_count` lines |

A value that is not finite is dropped, and so is a negative duration, or one that would make the sum overflow. A dropped sample is counted like any other (see below). Counters are kept as exact integers but exported as floating point, so a count above 2^53 loses precision in the export. A counter saturates at the largest count instead of wrapping.

## Names

- An exported name is the catalog name with the namespace `cerebryte_`. The reserved names of `operations.md` keep their spelling after it.
- Names and label names match `[a-z][a-z0-9_]*`. A label is never named `le` or `quantile`, or starts with `__`.
- A counter's name ends in `_total`; no other type's does.
- A family with a unit (`seconds`, `bytes` or `millis`) says it in its name.
- Every family has one line of help.
- Each process also exports `start_time_seconds` (when its counters began), `build_info{version}` (always 1), `metrics_series` (series held, not counting these bookkeeping families) and `metrics_series_dropped_total{family}`. The registry writes these itself.

## Labels and cardinality

A label's values are either the cases of a compiled enum (states, reasons, results, object types, operation ids, permissions, alert tokens, and the client's routes, providers, tools and decisions) or a node id. A reason enum has an `other` case: the caller maps a reason it does not know to it, since no other value can be built. Never a job id, session id, token id, request id, hash, address or text a user supplied.

| Limit | Value | When exceeded |
|---|---|---|
| Distinct `node` values in one family | 64 | The sample counts under `node="other"`. A node id is a roster token (1 to 255 bytes of printable ASCII without spaces), and cannot be `other`. |
| Series in one process | 5 000 | A sample that would start a new series is dropped. Existing series still count. |
| A sample that does not fit its family (wrong type, label count or label value) | none | The sample is dropped. |

A node's slot is taken when its first series is created. A process whose nodes come from a roster, the coordinator, gives a slot back by retaining only the nodes the roster lists (`retainNodes`), which drops the series of the others in every family; a process with no roster keeps its 64 nodes until it restarts. A gauge that has no value to report, such as an age with no source, is removed with `clear`. A gauge counted under `other` holds the last value written by any node past the cap, and clearing one node's series leaves it as it is: a node past the cap has no series of its own to clear. A sample refused at the series cap takes no slot.

Each sample counts at most once, however many limits it meets: a sample moved to `other` and then refused at the series cap is one drop. Every sample dropped or moved to `other` increments `metrics_series_dropped_total{family}`. That counter and the other bookkeeping families sit outside the series cap, so a full registry can still say what it dropped.

An unlabeled family appears in the export once it has been recorded to.

A sample that does not fit its family is dropped and counted in every build. Reporting it as an error in debug builds, as the metrics plan proposed, is not done, so the drop path can be tested.

## Formats

One snapshot of the registry, two encoders. Both order the output by name, so the same snapshot gives the same bytes.

- **Text** is the Prometheus text exposition format, version 0.0.4, `text/plain; version=0.0.4`. OpenMetrics is not emitted. Each family has one `HELP` and one `TYPE` line, then its samples. A label value escapes backslash, double quote and line feed; help text escapes backslash and line feed. A value is `NaN`, `+Inf`, `-Inf`, an integer without a fraction, or the shortest decimal that reads back the same.
- **JSON** has `process` (`role`, `node_id`, `version`, `started_at`, `collected_at`) and `families`. `role` is `coordinator`, `worker`, `client` or `gateway`; a client's snapshot, and a model gateway's, stays in its own process ([Client](#client), [Gateway](#gateway)), so the control API serves only the first two. Each family has `name`, `type`, `help`, an optional `unit` and `samples`. A sample has a `labels` object and either a `value`, or a `count` and a `sum` for a duration. Times are Unix seconds. The coordinator's JSON also has `nodes`, the workers' reports it holds ([Worker reports](#worker-reports)).

## Export

A snapshot of the registry is taken in memory: reading the metrics runs no database query, and the gauges the sweep sets are as old as the last sweep. The coordinator's registry, with the workers' reports it holds, leaves the process these ways, all of them reads:

| Operation | Format | Authorization | Document |
|---|---|---|---|
| `getMetrics`, `GET /metrics` | JSON | `metrics.read`, inside an encrypted session only | the control API, `Sources/CerebryteAPI/openapi.yaml` |
| `getMetricsText`, `GET /metrics/text` | text | `metrics.read`, inside an encrypted session only | the control API |
| `getNodeMetricsReport`, `GET /nodes/{nodeId}/metrics-report` | a node's report, as it signed it | `metrics.read`, inside an encrypted session only | the control API |
| `getLocalMetrics`, `GET /metrics` on the scrape listener | text, `text/plain; version=0.0.4` | the scrape token | the node-local API, `Sources/CerebryteLocalAPI/openapi.yaml` |

A worker serves its own registry the last way only, on a scrape listener of its own Mac ([operations.md](../operations.md#worker-metrics)), and so does a model gateway ([Gateway](#gateway)).

`cerebryte metrics` reads the first two from an operator device ([cli.md](../cli.md#fleet)). The scrape listener is off unless `--metrics-listen` names a loopback address, and it is a listener of its own: the control API's listener never serves the scrape, and the scrape listener serves nothing of the control API ([permissions.md](../permissions.md#node-local-operations), [operations.md](../operations.md#scraping-the-metrics)). Its text is cached for `metrics_scrape_cache_seconds`, 1 s by default, so scrapes that arrive together render it once.

```mermaid
flowchart TD
  R["Metric registry<br/>in the coordinator's memory"]
  R --> A["Control API<br/>getMetrics, getMetricsText"]
  R --> S["Scrape listener<br/>loopback only, off by default"]
  A -- "encrypted session,<br/>metrics.read" --> C["cerebryte metrics<br/>on an operator device"]
  S -- "bearer scrape token" --> P["Local scraper,<br/>such as Prometheus"]
  C -- "text, on a schedule" --> F["File-based collector"]
```

Every read is counted: `metrics_reads_total{operation,result}` for the three session reads inside a session, by `accepted` or `refused`; `session_required_total{operation}` for one outside a session, refused before its body is read; and `metrics_scrapes_total{result}` for every request to a scrape listener ([operations.md](../operations.md#scraping-the-metrics)).

## Worker reports

Every `metrics_report_interval_seconds`, 60 s by default (15 to 600), the worker sends the coordinator a signed `node-metrics` with `reportNodeMetrics` (`PUT /nodes/metrics`), authorized by `node.heartbeat`, inside its control session ([worker.md](worker.md#sessions)). Its body:

| Field | Meaning |
|---|---|
| `run_id` | This run of reports: 16 random bytes, as 32 lowercase hex digits, new at each start of the worker, and whenever its clock reads before the run's start, as after a [reset](time.md#reset) or a forward step undone since it started, which would put `collected_at` before `started_at`. |
| `started_at` | The run's start, whole Unix seconds: the worker's start, or, for a run begun because its clock read before that, the time it read. |
| `sequence` | From 1, per run, at most 2^53 − 1. |
| `collected_at` | When the snapshot was taken, Unix seconds on the worker's clock: what it reads, as the report is signed, never its guarded time ([time.md](time.md#in-the-coordinator-and-the-worker)). |
| `samples` | At most 512, each a `name` of the catalog's worker section without the namespace (`worker_offers_total`), its `labels` and a whole-number `value`, at least 0 and at most 2^53 − 1. |

The object's audience is `coordinator` and its lifetime at most 120 s; the request is at most 64 KiB. Its fields are those and no others, the samples' too ([job-spec.md](job-spec.md#node-metrics)).

- **Totals, not deltas.** Every report carries the worker's totals since its process started, so a report lost on the way loses no count: the next carries it. A run begun because the clock read before the start carries on from the same totals. Nothing is queued: a report that gets no answer, or a refusal worth trying again, is followed by a new one with the totals as they are then; after `roster_changed`, the same bytes while they are valid. Sending never holds up a heartbeat or work, and the first report after an outage carries everything counted during it.
- **De-duplication.** The coordinator keeps one report per node. A report of the held report's run (`run_id`) replaces it only with a greater `sequence`: an older or equal one is refused with 409 `stale_report` and changes nothing. A report of another run replaces it whatever its `started_at` and `sequence`, so a restarted worker counts from zero at once, even when its clock stepped back. Each such replacement is counted in `node_metrics_run_changes_total{node}`: one per restart, one per run begun because the worker's clock read before its run's start, and one every interval while two processes report under one identity. A genuine report of the old run, sent late, can still replace the new run's for as long as it is valid, up to 240 s after it was signed (its 120 s lifetime and the 120 s clock tolerance), until the new run's next report replaces it again. The same object again is `replayed`, as any object is.
- **What the coordinator checks.** The report is checked as every node request is ([job queue](job-queue.md#what-the-coordinator-checks)): the signature, the signer's standing and kind, `node.heartbeat`, the roster it was checked under. A node reports for itself only: the coordinator takes the node from the signer, and the body names none. More than 512 samples is 400 `invalid_body`, as is a sample value past 2^53 − 1, the largest integer JSON carries exactly between implementations, or a `started_at` past the header's `issued_at` + 120 s or a `collected_at` before `started_at` or past that bound, so a report cannot pin its node's slot with a time far ahead; more than 64 KiB is 413 `body_too_large`. Then each sample: a name the worker section does not hold, labels other than exactly its family's, a label value outside its compiled set, a negative value, or a series sent twice (after the first) is dropped and counted in `node_metrics_samples_dropped_total{node}`, never refused whole, so a newer worker does not lose its report to an older coordinator. No label value is taken from a report: only the compiled values, and the node the signer names.
- **Storage.** The newest report of each node, with its signed bytes, in memory: a coordinator restart loses them, and each worker's next report refills them within an interval. At most 64 nodes and 5 000 samples in all, as a registry holds. A 65th node's report takes the place of the report taken longest ago, so a node that stopped reporting cannot keep out one that reports; a report past the sample cap keeps what fits, and the rest count as dropped. A node the roster no longer lists as active, removed, suspended, revoked or past its expiry, loses its report and its `node_metrics_report_age_seconds` at the next sweep.
- **Staleness.** A report taken more than `node_metrics_stale_after_seconds` ago, 180 s by default (60 to 3 600; the default is the heartbeat's lost threshold), measured on the coordinator's clock from when it took it, is marked `stale` in the JSON and left out of the text, so a scraper sees the node's series end rather than hold still. `node_metrics_report_age_seconds{node}` shows the age at every sweep, stale or not.
- **Export.** The coordinator's JSON lists the reports under `nodes`: `node_id`, `started_at`, `sequence`, `received_at`, `stale`, and `families` labeled with `node`. `received_at` is the coordinator's guarded time; how long ago a report was taken, which `stale` and `node_metrics_report_age_seconds` go by, is measured on its monotonic clock, which no step of the system clock moves ([time.md](time.md)). Its text, read in a session or scraped, carries each fresh report's series under the worker's names with the `node` label, each family once, unless `metrics_export_node_reports` is off.
- **Double counting.** Scrape the workers, or the coordinator's aggregate, not both: the same counts would be summed twice. Turn `metrics_export_node_reports` off when the workers are scraped themselves ([operations.md](../operations.md#worker-metrics)).
- **Trust.** The coordinator relays reports and holds no authority over them, and a report authorizes nothing. `getNodeMetricsReport` serves a node's newest report as it signed it, stale or not, so `cerebryte metrics --node <id> --verify` checks it against the client's own roster ([cli.md](../cli.md#fleet)). A coordinator can withhold a report or serve an older genuine one, but cannot forge one: the client says when the report was signed and how long ago, and warns `report_old` past its bound.

```mermaid
flowchart TD
  W["Worker registry"]
  W --> L["Worker scrape listener<br/>loopback only, off by default"]
  L -- "bearer scrape token" --> P1["Scraper on<br/>the worker's Mac"]
  W -- "signed node-metrics,<br/>every 60 s" --> Q["Coordinator<br/>newest report per node,<br/>in memory"]
  Q --> J["getMetrics nodes<br/>and the text output"]
  Q --> B["getNodeMetricsReport<br/>the signed bytes"]
  B -- "encrypted session,<br/>metrics.read" --> V["cerebryte metrics<br/>--node --verify"]
  R["The client's<br/>own roster"] -- "checks the<br/>worker's signature" --> V
```

The vectors in [`spec/vectors/node-metrics.json`](../../spec/vectors/node-metrics.json) give, for a set of report bodies, what a coordinator keeps of each, and how many samples it drops, or the reason it refuses the body whole, each under the signed header's `issued_at`. Their `encoded_cases` are exact body bytes, in base64, for what only bytes can show: one taken in another member order and spacing, and the rest each with the reason strict parsing refuses it first: an unknown member (`unknown_field`), a key given twice (`duplicate_member_name`), a fraction or an exponent (`non_integer_number`), a missing member, a `null` or an integer past Int64 (`malformed_body`), and a negative time (`invalid_body`).

## Client

A conversational client (`CerebryteAgent`) keeps a registry of its own, with the role `client`, of the `tui_*` families and of the alerts it raises ([operations.md](../operations.md#the-conversational-client)). `tui_ant_events_total` is the one `tui_*` family the client's own lookup of credentials through `ant` counts, in the same registry; `CerebryteAgent` counts the rest. Its `event` label is `timed_out`, `output_held`, `not_started`, `left_running`, `not_exited` or `swept`; `swept` also counts groups whose killed members were still exiting when the run's 500 ms ended. The registry is in-process only and is not exported: the client opens no scrape listener and sends no reports, and what it counted ends with the process. The `/stats` command of [`cerebryte tui`](../tui.md) shows it. Whether to export it is an open question.

## Gateway

A model gateway (`CerebryteGateway`) keeps a registry of its own, of the session table's, clock guard's, alert and grant-decision families, its decisions and roster gauges under `verifier` `gateway` ([operations.md](../operations.md#gateway-metrics)). It adds families of its own, none labeled with an identity, a route or a model, each label a compiled enum: `model_refusals_total{reason}`, the model request starts it refused for a limit of its own, `over_capacity`, `rate_limited` and `quota_exceeded`, and `model_replies_evicted_total`, with no label, the replies read to their end it let go before their retention passed, to keep `model_retained_bytes` ([gateway.md](gateway.md#capacity)); and what its requests spend, in millionths of a USD: `model_budget_refusals_total{budget}`, `model_settlements_total{basis}`, `model_charged_microusd_total{basis}`, `model_released_microusd_total`, `model_tokens_total{kind}`, `model_unpriced_replies_total`, the gauges `model_fleet_month_charged_microusd` and `model_fleet_month_budget_microusd`, cleared while the budget is unlimited, the gauge `model_usage_journal_rows` and `model_usage_pruned_total` ([gateway.md](gateway.md#settlement)); and `model_usage_reads_total{result}`, each `getModelUsage` read once, under one result: `served`, `denied`, `invalid`, `rate_limited`, `unavailable` or `roster_stale` ([gateway.md](gateway.md#reading-the-journal)). Its registry carries the role `gateway`. It serves it on a scrape listener of its own Mac, off unless `--metrics-listen` is given, as a worker does, its series with no `node` label, and sends no reports; the control API's `role` does not take `gateway`, since the coordinator serves only its own registry and its workers' reports.

## Tests

The catalog's tests hold every name unique and valid, every counter's name to `_total`, and every reserved name of `operations.md` to a family. The encoders are tested against a parser written from the text grammar. The registry's tests cover the output order, the caps, the overflow counting and concurrent recording. The export's tests cover each read inside and outside a session, with and without `metrics.read`, and for a suspended subject; the scrape listener's address, token file, refusals, cache and counting; a connection either listener accepts as it stops, closed and counted in `listener_connections_unserved_total`; the listeners' bounds on delivering answers, a connection closed at the rate counted in `listener_write_stall_closed_total` and one at the cap in `listener_write_wait_closed_total`, with `listener_connections_waiting` following each wait, on virtual time at two look intervals and on real connections; the separation of the two listeners; and `cerebryte metrics` in both formats. The worker's tests count each family at its event, and serve its scrape while the coordinator is unreachable. The gateway's tests count each of its own families at its event, raise each alert once for its period or condition, and serve its scrape to the token alone, on loopback alone. The reports' tests cover totals surviving a lost report, `stale_report` within a run, a new run's report replacing the old one whatever its start, `replayed`, a report from a non-node, a suspended node, one without the grant or for another node, times past the header's bound, the dropped samples and caps with the eviction of the stalest report, an inactive node's report dropped at the sweep, staleness and the export switch; and `--verify` refusing a report altered, another node's, the coordinator's own, signed before an epoch change or under a newer roster.
