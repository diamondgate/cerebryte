# Metrics

Status: the library is implemented (`CerebryteMetrics`, tested on macOS and Linux). Nothing records into it yet and nothing exports it: the coordinator's and the worker's counters, the export operations and the local scrape endpoint come with later changes. The names below are the reserved names of [operations.md](../operations.md#observability).

A process keeps one registry of counters, gauges and durations. Every metric is declared in a compiled catalogue, so the set of names, labels and label values is closed: nothing is created at run time, and nothing a request carries becomes a label value.

## Metric types

| Type | Meaning | Exported as |
|---|---|---|
| Counter | A count that only rises. It lives in memory and starts at zero when the process starts. | `counter` |
| Gauge | A value that moves both ways. | `gauge` |
| Duration | A count and a sum of seconds, with no buckets, until a dashboard needs quantiles. | `summary`, with `_sum` and `_count` lines |

A value that is not finite is dropped, and so is a negative duration. A counter saturates at the largest count instead of wrapping.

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
| Distinct `node` values in one family | 64 | The sample counts under `node="other"`. A node id cannot be `other`. |
| Series in one process | 5 000 | A sample that would start a new series is dropped. Existing series still count. |
| A sample that does not fit its family (wrong type, label count or label value) | none | The sample is dropped. |

Every sample dropped or moved to `other` increments `metrics_series_dropped_total{family}`. That counter and the other bookkeeping families sit outside the series cap, so a full registry can still say what it dropped.

An unlabeled family appears in the export once it has been recorded to.

## Formats

One snapshot of the registry, two encoders. Both order the output by name, so the same snapshot gives the same bytes.

- **Text** is the Prometheus text exposition format, version 0.0.4, `text/plain; version=0.0.4`. OpenMetrics is not emitted. Each family has one `HELP` and one `TYPE` line, then its samples. A label value escapes backslash, double quote and line feed; help text escapes backslash and line feed. A value is `NaN`, `+Inf`, `-Inf`, an integer without a fraction, or the shortest decimal that reads back the same.
- **JSON** has `process` (`role`, `node_id`, `version`, `started_at`, `collected_at`) and `families`. Each family has `name`, `type`, `help`, an optional `unit` and `samples`. A sample has a `labels` object and either a `value`, or a `count` and a `sum` for a duration. Times are Unix seconds.

## Tests

The catalogue's tests hold every name unique and valid, every counter's name to `_total`, and every reserved name of `operations.md` to a family. The encoders are tested against a parser written from the text grammar. The registry's tests cover the caps, the overflow counting and concurrent recording.
