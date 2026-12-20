# Metrics

Status: the library is implemented (`CerebryteMetrics`, tested on macOS and Linux). The coordinator records into it, in one registry shared by its queue, sessions and alert sink ([operations.md](../operations.md#coordinator-metrics)); the worker's counters, the export operations and the local scrape endpoint come with later changes, and nothing exports it yet. The names below are the reserved names of [operations.md](../operations.md#observability).

A process keeps one registry of counters, gauges and durations. Every metric is declared in a compiled catalogue, so the set of names, labels and label values is closed: nothing is created at run time, and nothing a request carries becomes a label value.

## Metric types

| Type | Meaning | Exported as |
|---|---|---|
| Counter | A count that only rises. It lives in memory and starts at zero when the process starts. | `counter` |
| Gauge | A value that moves both ways. | `gauge` |
| Duration | A count and a sum of seconds, with no buckets, until a dashboard needs quantiles. | `summary`, with `_sum` and `_count` lines |

A value that is not finite is dropped, and so is a negative duration, or one that would make the sum overflow. A dropped sample is counted like any other (see below). Counters are kept as exact integers but exported as floating point, so a count above 2^53 loses precision in the export. A counter saturates at the largest count instead of wrapping.

## Names

- An exported name is the catalogue name with the namespace `cerebryte_`. The reserved names of `operations.md` keep their spelling after it.
- Names and label names match `[a-z][a-z0-9_]*`. A label is never named `le` or `quantile`, or starts with `__`.
- A counter's name ends in `_total`; no other type's does.
- A family with a unit (`seconds`, `bytes` or `millis`) says it in its name.
- Every family has one line of help.
- Each process also exports `start_time_seconds` (when its counters began), `build_info{version}` (always 1), `metrics_series` (series held, not counting these bookkeeping families) and `metrics_series_dropped_total{family}`. The registry writes these itself.

## Labels and cardinality

A label's values are either the cases of a compiled enum (states, reasons, results, object types, operation ids, permissions, alert tokens) or a node id. A reason enum has an `other` case: the caller maps a reason it does not know to it, since no other value can be built. Never a job id, session id, token id, request id, hash, address or text a user supplied.

| Limit | Value | When exceeded |
|---|---|---|
| Distinct `node` values in one family | 64 | The sample counts under `node="other"`. A node id is a roster token (1 to 255 bytes of printable ASCII without spaces), and cannot be `other`. |
| Series in one process | 5 000 | A sample that would start a new series is dropped. Existing series still count. |
| A sample that does not fit its family (wrong type, label count or label value) | none | The sample is dropped. |

A node's slot is taken when its first series is created. A process whose nodes come from a roster, the coordinator, gives a slot back by retaining only the nodes the roster lists (`retainNodes`), which drops the series of the others in every family; a process with no roster keeps its 64 nodes until it restarts. A gauge that has no value to report, such as an age with no source, is removed with `clear`. A gauge counted under `other` holds the last value written by any node past the cap. A sample refused at the series cap takes no slot.

Each sample counts at most once, however many limits it meets: a sample moved to `other` and then refused at the series cap is one drop. Every sample dropped or moved to `other` increments `metrics_series_dropped_total{family}`. That counter and the other bookkeeping families sit outside the series cap, so a full registry can still say what it dropped.

An unlabeled family appears in the export once it has been recorded to.

A sample that does not fit its family is dropped and counted in every build. Reporting it as an error in debug builds, as the metrics plan proposed, is not done, so the drop path can be tested.

## Formats

One snapshot of the registry, two encoders. Both order the output by name, so the same snapshot gives the same bytes.

- **Text** is the Prometheus text exposition format, version 0.0.4, `text/plain; version=0.0.4`. OpenMetrics is not emitted. Each family has one `HELP` and one `TYPE` line, then its samples. A label value escapes backslash, double quote and line feed; help text escapes backslash and line feed. A value is `NaN`, `+Inf`, `-Inf`, an integer without a fraction, or the shortest decimal that reads back the same.
- **JSON** has `process` (`role`, `node_id`, `version`, `started_at`, `collected_at`) and `families`. Each family has `name`, `type`, `help`, an optional `unit` and `samples`. A sample has a `labels` object and either a `value`, or a `count` and a `sum` for a duration. Times are Unix seconds.

## Tests

The catalogue's tests hold every name unique and valid, every counter's name to `_total`, and every reserved name of `operations.md` to a family. The encoders are tested against a parser written from the text grammar. The registry's tests cover the output order, the caps, the overflow counting and concurrent recording.
