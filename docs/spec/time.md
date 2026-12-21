# Time

Status: the backwards-clock guard on this page is implemented in `CerebryteStorage` (`ClockGuard`, `ClockMarkStore`), one of the targets that must build and test on Linux. The coordinator and the worker run on it and refuse new work as [In the coordinator and the worker](#in-the-coordinator-and-the-worker) says. The signed `clock-reset` object and a node's checks before it applies one are implemented as [Reset](#reset) says; delivering one, and the quarantine after it, are not yet, so no node is ever `quarantined`. Measuring clock offset between nodes and the operating limits are designed, not implemented, and are not yet specified here.

Every signed object is judged against the verifier's clock, within a 120 s tolerance either way ([signed-object.md](signed-object.md#verification)). A clock turned back far enough would make an expired object fresh again, revive an expired signer or prekey, and, once the object's replay record has been pruned, let the same object be accepted twice. The guard keeps a node's judgment of time from going backwards, whatever its system clock does.

## Two clocks

- **Guarded time** is the system clock, never earlier than the node's **mark**: the latest second this node's clock has shown. Every verifier, the replay store and all time-driven work (expiries, offer timeouts, liveness, pruning) read guarded time. No expiry, signer expiry, prekey validity, checkpoint age or replay record is judged against a time earlier than one already seen.
- **Raw time** is the system clock itself. Signing uses it, on the coordinator as on a worker (a worker's requests, the coordinator's session accepts, either's directory requests while enrolling), and so does measuring: an object says what the signer's clock reads.

The two are kept apart by type: every verifier takes a `VerifyingClock` and every signer a `SigningClock`. On the coordinator and a worker the only clocks of either kind that read the present are the guard's guarded clock, which is no `SigningClock`, and its raw clock, which is no `VerifyingClock`, so handing a verifier the raw clock, or a signer the guarded one, does not compile. The only other verifying clocks are stopped at one second, for checks that are not about the present: the fixed time a restore re-verifies stored rosters at, with the node stopped, and the time a saved enrollment's authority prekey was issued at, re-read only to check its signature. Tests read every source in the package to hold these lists closed, and the package builds no library another package could link. A process without a guard, such as a client, judges and signs by one clock of both kinds.

Guarded time never decreases, including between concurrent readers. The only way the mark goes down is a [reset](#reset).

The mark records the node's own clock only. Times in objects from other nodes never raise it.

## States

| State | When | Guarded time | New work |
|---|---|---|---|
| `ok` | The system clock is at or past the mark | The system clock | Taken |
| `holding` | The system clock is behind the mark by no more than `clock_backwards_limit_seconds` | Stands still at the mark | Taken |
| `behind` | The system clock is behind the mark by more than `clock_backwards_limit_seconds` | Stands still at the mark | Refused |
| `unconfirmed` | The system clock stepped forward by `clock_backwards_limit_seconds` or more and has not settled ([Forward steps](#forward-steps)) | The old timeline, at the monotonic clock's pace | Refused |
| `quarantined` | A reset lowered the mark and the node has not completed its quarantine ([Reset](#reset)) | The system clock, never earlier than the new mark | Refused |

States are judged in whole seconds, as the freshness check is: the mark is a whole second, and so is the system clock it is compared with.

`holding` and `behind` end by themselves: once the system clock is back a second inside the limit of the mark, the node takes work again, and once it passes the mark, the node is `ok`. The second keeps a clock hovering at the limit from switching the node between taking and refusing work at every reading. Nothing needs an operator. A node whose system clock is behind its mark still starts, in `holding` or `behind`: a clock stepped back never stops a node.

## Forward steps

A step forward is caught by comparing how far the system clock moved between two readings with how far a monotonic clock, which never steps, moved. A difference of `clock_backwards_limit_seconds` or more, landing at least that limit past the mark, puts the node in `unconfirmed`. A step of exactly the limit counts, so that steps of the limit, one after another, cannot each pass as no step:

- guarded time stays on the old timeline, advancing at the monotonic clock's pace, so the mark never jumps ahead with the step;
- the new time is adopted once the system clock has held it, with no further step of the limit or more either way, for `clock_step_settle_seconds`;
- a further step while settling starts the settling again;
- a system clock back to less than the limit ahead of the old timeline undoes the step, and the node returns to the state its clock shows, with nothing adopted.

A forward step smaller than the limit is adopted at once. A step is only seen between two readings of the clock, which a running node takes all the time.

The monotonic clock is the one Swift's `ContinuousClock` reads, which counts time asleep: `CLOCK_MONOTONIC_RAW` on Darwin, and `CLOCK_BOOTTIME` on Linux. Linux's moves with the time service's frequency corrections (`adjtimex`), slightly faster or slower than true time, but never by a step.

### At start

A node that was stopped has no monotonic history of its own, so its mark is written with the time it trusts and a boot clock read together: the same monotonic clock, as time since boot, and the boot's id (`kern.bootsessionuuid` on Darwin, `/proc/sys/kernel/random/boot_id` on Linux). The time it trusts is the system clock, or, while a step settles, the old timeline, so a restart in the middle of a settle sees the step again and settles it from the start. A start whose system clock is less than `clock_backwards_limit_seconds` ahead of the stored mark adopts it. Further ahead:

- **Within the same boot**, the boot clock says how far the system clock should have moved since the mark was written. Time that passed while the node was stopped is adopted at once, and the gap recorded in `started`. A system clock further ahead than that, by the limit or more, stepped: the node starts `unconfirmed`, on the old timeline where the boot clock puts it, records `stepped_forward`, and settles as for a step while running.
- **After a reboot**, or with no boot clock, time that passed and a step look the same. The node starts `unconfirmed` at its stored mark, records `start_unconfirmed`, and settles before it adopts the system clock.

A step made while a node was stopped across a reboot is therefore adopted once it settles, unseen by the node itself. For a worker, the planned measurement of its offset against the coordinator closes that gap; the coordinator has nothing to compare with, so for it the gap remains.

### Creeping steps

Forward steps each smaller than the limit would each be adopted at once, so many of them could move the mark far ahead without any one settling. A drift bucket catches them. Every reading adds to it how far the mark moved beyond the monotonic clock's own advance, and it drains at `clock_drift_drain_ppm` of monotonic time. Once it holds `clock_backwards_limit_seconds` or more, the node records `drift_detected` and goes `unconfirmed`: the reading that filled it is not adopted, and the new time settles exactly as after one large step, judged against the old timeline without the creep. Once the new time settles and is adopted, the bucket empties. An undo leaves it as it was, so creeping steps between a step and its undo still add up; a clock turned back after its creep was caught therefore settles once more, about 2 minutes, before the node takes work. A system clock that falls behind the mark and comes back adds only what it moves past the mark, so a clock that wavers about the mark does not fill it.

The default drain, 500 parts per million, is the kernel's limit on an NTP frequency correction. On Linux the monotonic clock is slewed with the system clock, so a slew adds nothing at all. On Darwin it is not: it reads `CLOCK_MONOTONIC_RAW`, and the kernel slews an `adjtime` correction at 5 000 parts per million while more than a second of it remains, then at 500 plus up to 500 of frequency correction. A forward correction of about 7 s or more, slewed rather than stepped, therefore fills the bucket: the node settles once, about 2 minutes, refusing new work, before it adopts the corrected time. Smaller corrections drain away. Steps of 4.9 s at every 64 s poll are caught at the second.

The bucket is stored with the mark. A restart within one boot drains it by the time the boot clock says passed. After a reboot nothing says how long the node was stopped, so it is kept undrained, and the time the start adopts, under the limit, counts into it: the start is the more likely to settle first, never the less.

A clock that runs ahead more slowly than the drain is never caught: the mark can creep about the drain rate times the time, about 43 s a day at 500 parts per million. For a worker, the planned measurement of its offset against the coordinator bounds that drift, and while the coordinator disputes a worker's clock the worker's guarded time is to advance only at its monotonic clock's pace. The coordinator has no clock to compare with, so for it this drift remains.

## In the coordinator and the worker

Each process builds its guard on its own state database as it starts, before it loads its roster chain, and hands its guarded time to everything that judges time. A guard that cannot be built, because its tables cannot be read or a setting is out of range, stops the start; a clock behind the mark never does. While the state refuses new work, each process gives the state as its reason: `clock_behind`, `clock_unconfirmed` or `clock_quarantined`.

The coordinator:

- answers every operation of the control API except `getHealth` with 503, the reason and `Retry-After`, before anything about the request is checked or recorded. A client, or a worker, waits and sends again, as for an unavailable store; its own enrollment, which goes through the same API, waits too. The scrape listener, a listener of its own, still serves the metrics, so the clock's state can be read meanwhile;
- changes nothing in the queue at its sweep, and runs no sealing check, so no offer lapses, no expired job is ended and no node is taken for lost on a clock it does not trust, least of all nodes whose heartbeats it is refusing. The sweep still raises a stale roster and reads the gauges, sessions are still swept, and the mark still written;
- once it takes work again, makes up for the refusal before anything judges a deadline or places an offer. Node silence is measured from then, so every node has its full suspect and lost windows to heartbeat again. The timeout of every offer standing since before then, and the runtime deadline of every attempt running since before then, is pushed out by the guarded time the refusal lasted, so nothing lapses or overruns for time in which no node could start, heartbeat or report. An offer placed since, such as for a claim that waited through the refusal, keeps its own timeout. That time includes a forward step the refusal settled, and, after a start that could not tell time that passed from a step, the time the coordinator was stopped. A spec's own expiry is never pushed out: it is the submitter's signed word.

A worker:

- claims nothing, and refuses an offer it is given with the reason `clock_refused`, signed at what its clock reads, without checking it. The coordinator ends the attempt and offers the job again at once, without counting it toward the exclusion lapsed offers cause, so a job only that node can take still runs there once its clock is back. A node that refuses one job for its clock `clock_refusals_exclusion_threshold` times (3 by default) is excluded from it, and `clock_refusals_repeated` is raised ([job-queue.md](job-queue.md#offer-then-start)). An honest worker sends one at most each time its clock refuses work, so it rarely gets there: with the default, only across three separate times its clock refused. Nothing else of the offer is recorded;
- refuses an attempt it admitted but has not asked to start the same way;
- makes and rotates no prekey ([worker.md](worker.md#prekeys));
- still checks a cancel relayed for a running attempt, and obeys and spends it, at guarded time, which never goes back, so no cancel can be obeyed twice. While a forward step settles, a cancel issued on the new time is not yet valid by the old timeline: it is held, neither spent nor refused, logging `stop_not_obeyed` with `clock_unconfirmed`; the same cancel comes with every heartbeat reply and is checked again once the step settles;
- carries on with everything else: heartbeats, starts already sent, running attempts and their results, and its metrics reports, signed at what its clock reads; a report's `started_at` and `collected_at` are read from that clock too ([metrics.md](metrics.md#worker-reports)).

Both take new work again by themselves once the state allows it, with nothing done by hand.

## The mark

The mark is stored in the node's state database: one row in `clock_mark`, storage component `clock`, migration 1, beside the append-only `clock_events` log. Like every migration, it applies after a snapshot of a database that already has history ([Operations](../operations.md#going-back-to-an-older-engine)). In such a database it seeds the mark from the latest time a migration was applied there, a time the node's clock has shown, so even the first start after the upgrade has a mark: one whose system clock is `clock_backwards_limit_seconds` or more ahead of it starts `unconfirmed` ([At start](#at-start)).

Reading guarded time never touches the database. The mark is written:

- at a checkpoint, which the coordinator makes with each sweep and a worker every heartbeat interval, 15 s, when the mark has advanced and its write interval has passed since the last write: 5 s on the coordinator, 15 s on a worker;
- at every state change, with the change's event;
- at shutdown.

Writes are therefore never closer together than the write interval, and never further apart than the write interval and one sweep or heartbeat interval: 65 s on a coordinator at the longest sweep interval, 60 s, and 30 s on a worker. A crash loses at most that much of the mark, far inside the 120 s for which a pruned replay record is still covered against a clock stepped back ([signed-object.md](signed-object.md#verification)). A state directory put back from a copy takes its mark back with it; a restore from a snapshot never does ([Operations](../operations.md#snapshots)): it keeps the greater of the two marks, and a pending quarantine of either.

The stored mark is never lowered except by a reset recorded in the same transaction, and a quarantine starts only with a reset and ends only with its completion; triggers refuse any other change, and any deletion or replace of a row in either table.

## Reset

A mark far in the future, left by a clock that was ahead and was then corrected, would keep the node `behind` until true time passes it. A reset, signed by the fleet's authority, replaces it.

A reset is a [signed object](signed-object.md) of type `clock-reset`, audience `fleet`, with a lifetime of at most 300 s. It is signed as a roster is: by the identity key of a vault node in the node's current roster with the presence key of a `console` identity in it, or, under development trust, by the development key alone. A signer's standing is judged at its `issued_at`, as a roster's is ([roster.md](roster.md)). Its body is strict I-JSON:

| Member | Value |
|---|---|
| `node_id` | The roster id of the node whose mark it replaces |
| `replaces_high_water` | That mark, Unix seconds: an integer from 0 to 2^53 - 1 |
| `reason` | Why, for the record: 1 to 256 printable ASCII characters, spaces included |

An unknown member, a `null`, or a member twice refuses it, as for every signed body. Verifying it against the roster compares none of its times with any clock, and records nothing against replay: it is the one object judged against the node's raw clock, since the node's guarded time is the very mark it replaces, and it works once because it names that mark. The vectors in `spec/vectors/clock-reset.json` cover the object and the checks below.

The node applies a verified reset only when all of these hold, in this order, and otherwise changes nothing:

| Check | Refusal |
|---|---|
| It names this node | `other_node` |
| No quarantine from an earlier reset is pending. A quarantined node still reports how far its clock is behind its mark | `quarantine_pending` |
| It replaces the mark this node holds | `mark_mismatch` |
| Its `issued_at` is no more than `clock_backwards_limit_seconds` ahead of this node's raw clock: the authority's clock and the node's agree | `clock_disagrees` |
| This node's raw clock is not past its `expires_at` | `expired` |
| The node is `behind` | `not_behind` |
| It was never applied here: no reset with its content hash is in `clock_events`, checked in the transaction that records it. A node whose clock ran ahead to the same mark again, and was turned back to agree with the same `issued_at`, would otherwise take it twice | `already_applied` |

Its signers are checked against the roster before it reaches these checks. A reset that cannot be recorded is `store_unavailable`.

Only one side of the clock agreement is bounded by the limit. A reset reaches a node some time after it was signed, relayed in a heartbeat answer or brought by hand, so its `issued_at` is normally behind the node's raw clock; how far behind is bounded by its lifetime, judged by the same raw clock. Bounding that side by the limit too would refuse a reset delivered more than a few seconds late. It would add no protection either. A reset lowers the mark to the node's raw clock, so the danger is a raw clock behind true time. If the authority's clock is right and the reset is a seconds old in true time as the node applies it, a node whose clock lags true time by d reads its raw clock a - d past `issued_at`. Refusing an `issued_at` more than the limit ahead caps d at a plus the limit, the same cap both sides together give; nothing a node holds tells it a reset's true age, so no check against its clock caps d further. What bounds the harm is that a reset applies once, to the one node and mark it names, and only to a node that is `behind`, and that it expires by that node's clock 300 s after it was issued. A node whose clock is ahead of the authority's only loses as much of the reset's lifetime. A reset never delivered could still be replayed to its node, behind the same mark, by a clock set back by about the reset's age; the quarantine covers what such a node could take twice.

Applying a reset records the object's exact bytes and its content hash in `clock_events`. The bytes carry its protected header, which names its signers, and their signatures, so the log alone shows who authorized each reset; there is no separate signer column. The content hash covers the header and body but not the signature bytes, so a copy with a re-encoded signature is still the same reset, and still `already_applied`. Applying it lowers the mark to the node's raw clock, and puts the node in `quarantined`. A clock that ran ahead also pruned replay records of objects still fresh in true time, so before taking work again the node carries out a quarantine that refuses any second copy of those objects, and then records its completion. The quarantine outlives a restart. Completing it again does nothing, so a quarantine interrupted part-way is carried out and completed again.

## Event log

`clock_events` is append-only. Each entry has the raw clock (`at`), the mark after it (`high_water`), and:

| `event` | Also |
|---|---|
| `started` | `to_state`; `seconds`, the system clock less the stored mark, absent when no mark was stored or seeded |
| `state_changed` | `from_state`, `to_state`; `seconds`, how far the system clock is behind the mark |
| `stepped_forward` | `seconds`, the size of the step |
| `reset_applied` | `from_state` (`behind`), `to_state` (`quarantined`), `replaced_high_water`, `reset_object`, `reset_hash` |
| `quarantine_completed` | `from_state` (`quarantined`), `to_state` |
| `start_unconfirmed` | `seconds`, how far the system clock is ahead of the stored mark at a start that cannot tell a step from time that passed ([Forward steps](#forward-steps)) |
| `restored` | `seconds`, how far the restore raised the mark above the snapshot's ([The mark](#the-mark)) |
| `drift_detected` | `seconds`, how far the mark had crept ahead of the monotonic clock ([Creeping steps](#creeping-steps)) |
| `step_vetoed` | Reserved for a check not yet built; nothing writes it |

The kinds are a closed list, checked by the database, so a mistaken write is refused. It already holds the kind the planned clock-offset checks may need, because widening it later would mean rebuilding an append-only table.

## Settings

Each is refused outside its range before the guard starts.

| Setting | Default | Range |
|---|---|---|
| `clock_backwards_limit_seconds` | 5 | 1 to 60 |
| `clock_step_settle_seconds` | 120 | 30 to 3 600 |
| `clock_drift_drain_ppm` | 500 | 100 to 1 000 |

The backwards limit's range stays under the 120 s tolerance, so no setting can loosen what the protocol accepts. The drain's range keeps it above a clock oscillator's own error, tens of parts per million, which a Darwin node's monotonic clock shows against a disciplined system clock, and low enough that a day's undetected creep, 86 s at 1 000, stays under that tolerance.
