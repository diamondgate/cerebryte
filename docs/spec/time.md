# Time

Status: the backwards-clock guard on this page is implemented in `CerebryteStorage` (`ClockGuard`, `ClockMarkStore`), one of the targets that must build and test on Linux. The coordinator and the worker run on it and refuse new work as [In the coordinator and the worker](#in-the-coordinator-and-the-worker) says. The signed `clock-reset` object, a node's checks before it applies one, its delivery and the quarantine after it are implemented as [Reset](#reset) and [Quarantine](#quarantine) say. Each node's clock is measured against the coordinator's as [Measurement](#measurement) says, by the coordinator and by the worker, and judged by the operating limits [Limits](#limits) gives: the coordinator withholds work from a node beyond them, and a worker takes no work after it starts, and adopts no forward step, until its own measure agrees. A device measures its clock once as it enrolls, and stops before it sends anything when the two are certainly too far apart, and a client measures it at every session it opens, as [Enrollment](#enrollment) and [Sessions](#sessions) say.

Every signed object is judged against the verifier's clock, within a 120 s tolerance either way ([signed-object.md](signed-object.md#verification)). A clock turned back far enough would make an expired object fresh again, revive an expired signer or prekey, and, once the object's replay record has been pruned, let the same object be accepted twice. The guard keeps a node's judgment of time from going backwards, whatever its system clock does.

## Two clocks

- **Guarded time** is the system clock, never earlier than the node's **mark**: the latest second this node's clock has shown. Every verifier, the replay store and all time-driven work (expiries, offer timeouts, liveness, pruning) read guarded time. No expiry, signer expiry, prekey validity, checkpoint age or replay record is judged against a time earlier than one already seen.
- **Raw time** is the system clock itself. Signing uses it, on the coordinator as on a worker (a worker's requests and session handshakes, the coordinator's session accepts, either's directory requests while enrolling), and so does measuring: an object says what the signer's clock reads.

The two are kept apart by type: every verifier takes a `VerifyingClock` and every signer a `SigningClock`. On the coordinator and a worker the only clocks of either kind that read the present are the guard's guarded clock, which is no `SigningClock`, and its raw clock, which is no `VerifyingClock`, so handing a verifier the raw clock, or a signer the guarded one, does not compile. The only other verifying clocks are stopped at one second, for checks that are not about the present: the fixed time a restore re-verifies stored rosters at, with the node stopped, and the time a saved enrollment's authority prekey was issued at, re-read only to check its signature. Tests read every source in the package to hold these lists closed, and the package builds no library another package could link. A process without a guard, such as a client, judges and signs by one clock of both kinds.

Guarded time never decreases, including between concurrent readers. The only way the mark goes down is a [reset](#reset).

The mark records the node's own clock only. Times in objects from other nodes never raise it.

## States

| State | When | Guarded time | New work |
|---|---|---|---|
| `ok` | The system clock is at or past the mark | The system clock | Taken |
| `holding` | The system clock is behind the mark by no more than `clock_backwards_limit_seconds` | Stands still at the mark | Taken |
| `behind` | The system clock is behind the mark by more than `clock_backwards_limit_seconds` | Stands still at the mark | Refused |
| `unconfirmed` | The system clock stepped forward by `clock_backwards_limit_seconds` or more and has not settled ([Forward steps](#forward-steps)), or the latest reading of the clocks ran out of tries ([One sample](#one-sample)) | The old timeline, at the monotonic clock's pace; after a reading that ran out of tries, where the last reading within the spread limit left it | Refused |
| `quarantined` | A reset lowered the mark and the node has not completed its quarantine ([Reset](#reset)) | The system clock, never earlier than the new mark | Refused |

States are judged in whole seconds, as the freshness check is: the mark is a whole second, and so is the system clock it is compared with.

`holding` and `behind` end by themselves: once the system clock is back a second inside the limit of the mark, the node takes work again, and once it passes the mark, the node is `ok`. The second keeps a clock hovering at the limit from switching the node between taking and refusing work at every reading. Nothing needs an operator. A node whose system clock is behind its mark still starts, in `holding` or `behind`: a clock stepped back never stops a node.

## Forward steps

A step forward is caught by comparing how far the system clock moved between two readings with how far a monotonic clock, which never steps, moved. A difference of `clock_backwards_limit_seconds` or more, landing at least that limit past the mark, puts the node in `unconfirmed`. The difference is judged as the most it may be: each reading's uncertainty ([One sample](#one-sample)) is added to it, so a stall within the spread limit can never measure a step of the limit short of it. A step of exactly the limit counts, so that steps of the limit, one after another, cannot each pass as no step:

- guarded time stays on the old timeline, advancing at the monotonic clock's pace, so the mark never jumps ahead with the step;
- the new time is adopted once the system clock has held it, with no further step of the limit or more either way, for `clock_step_settle_seconds`;
- a further step while settling starts the settling again, a forward one judged with each reading's uncertainty as above;
- a system clock back to less than the limit ahead of the old timeline undoes the step, and the node returns to the state its clock shows. The step itself is not adopted; what the system clock is then ahead of the old timeline or of the mark, whichever is later, is, and the drift bucket is charged with it ([Creeping steps](#creeping-steps)). The old timeline is as uncertain as the reading it was taken from, so the step is undone only once it is certainly less than the limit ahead, both readings' uncertainty counted.

A forward step smaller than the limit is adopted at once. A step is only seen between two readings of the clock, which a running node takes all the time.

The monotonic clock is the one Swift's `ContinuousClock` reads, which counts time asleep: `CLOCK_MONOTONIC_RAW` on Darwin, and `CLOCK_BOOTTIME` on Linux. Linux's moves with the time service's frequency corrections (`adjtimex`), slightly faster or slower than true time, but never by a step.

### One sample

Each reading takes the two clocks as one sample: the monotonic clock, the system clock, then the monotonic clock again, with the system clock taken as read at the midpoint of the two monotonic reads. Read one after the other, anything that ran between them, such as the process being descheduled under load or paused, would show as a step of the system clock against the monotonic clock as long as the stall. So a sample whose two monotonic reads are further apart than `clock_read_spread_milliseconds`, 10 by default, is taken again, up to 4 samples in all, a cap fixed in the engine rather than a setting, since it only bounds the work one reading does and judges nothing, and the first within the limit is used.

A sample's midpoint may be up to half its spread either way from when the system clock was read: that is the reading's uncertainty. A forward step between two readings is judged with both readings' uncertainty added ([Forward steps](#forward-steps)), so a stall within the limit can make a step look larger, never smaller. Each comparison that counts the uncertainty leans to a step by a microsecond, far less than any spread: times near today's are held about a quarter of a microsecond apart, so a step of exactly the limit could otherwise round below it. The limit's range ends at 250 ms, a quarter of the least backwards limit, 1 s: two readings within it differ by at most the limit, and by at most twice the limit once both uncertainties are counted, so stalls within it alone never show a step of the least backwards limit.

A reading whose every sample is further apart than the limit ran out of tries, and its tightest sample can hold a stall of any length, which can hide a step of any size. It judges nothing: the node is `unconfirmed` and refuses new work, guarded time stays where the last reading within the limit left it, and that reading stays the baseline the next is judged against, so a step the stall hid is seen by the first reading within the limit. A write of the mark meanwhile stores the system and boot clocks of that last reading within the limit, never those of the one that ran out, so a restart sees the step too. Nothing is taken as confirmed that the clocks did not show. The node counts each sample taken again in `clock_read_retries_total` and each reading that ran out of tries in `clock_read_exhausted_total`, and logs `clock_read_exhausted` once as it next writes its mark, with how many readings that was and the widest spread among them ([operations.md](../operations.md#time-sync)).

Every reading also reads the boot clock ([At start](#at-start)) inside the same sample, after the system clock, so a write pairs the two clocks of one sample. A stall before the boot clock's read is caught as any stall in the sample is, and what is left of one within the limit only puts the boot clock later, so the next start within the boot measures from later and sees a step as larger, never smaller. A start reads the boot clock before the system clock too, for the same reason: it can only shorten the time the start takes to have passed since the mark was written.

### At start

A node that was stopped has no monotonic history of its own, so its mark is written with the time it trusts and a boot clock read together: the same monotonic clock, as time since boot, and the boot's id (`kern.bootsessionuuid` on Darwin, `/proc/sys/kernel/random/boot_id` on Linux), read once as the process starts, since a boot's id does not change while a process runs in it. An id the machine did not give then leaves the node with no boot clock for the life of the process. The time it trusts is the system clock, or, while a step settles, the old timeline less its uncertainty ([One sample](#one-sample)), the least it may be, so a restart in the middle of a settle, which measures from it exactly, sees the step again and settles it from the start. A start whose system clock is less than `clock_backwards_limit_seconds` ahead of the stored mark adopts it. Further ahead:

- **Within the same boot**, the boot clock says how far the system clock should have moved since the mark was written. Time that passed while the node was stopped is adopted at once, and the gap recorded in `started`. A system clock further ahead than that, by the limit or more, stepped: the node starts `unconfirmed`, on the old timeline where the boot clock puts it, records `stepped_forward`, and settles as for a step while running.
- **After a reboot**, or with no boot clock, time that passed and a step look the same. The node starts `unconfirmed` at its stored mark, records `start_unconfirmed`, and settles before it adopts the system clock.
- **A start whose reading ran out of tries** ([One sample](#one-sample)) starts `unconfirmed` at its stored mark, and its first reading within the spread limit is judged as the start would have been, by the rules above. A write of the mark before then stores the clocks written with the stored mark. A new node's mark is the one its migrations seeded ([The mark](#the-mark)), which has no boot reading, so a write before then stores none, and its next start, the limit or more past the mark, is `start_unconfirmed`: it fails closed. With no mark stored at all, which no database the engine makes has, the start holds guarded time at that reading's system clock instead, and a write before its first reading within the limit stores that time with no boot reading, to the same end.

A step made while a node was stopped across a reboot is therefore adopted once it settles, unseen by the node itself. For a worker, its [measured offset](#limits) against the coordinator closes that gap: once enrolled, it adopts a step only while its estimate is within its refuse limit, and takes no work after it starts until it is. The coordinator has nothing to compare with, so for it the gap remains.

### Creeping steps

Forward steps each smaller than the limit would each be adopted at once, so many of them could move the mark far ahead without any one settling. A drift bucket catches them. Every reading adds to it how far the mark moved beyond the monotonic clock's own advance, and it drains at `clock_drift_drain_ppm` of monotonic time. It adds each step as measured, without the readings' uncertainty, which every reading that stalls would otherwise add. A reading's measure of the monotonic clock's advance is off by the difference of its own pairing error and the reading before's, so over a run of readings the errors cancel but for the first's and the last's, and never add up: across the readings since the node started, or since a step last settled, the mark can run ahead of the monotonic clock by less than `clock_backwards_limit_seconds`, plus what the bucket drained in that time, plus one `clock_read_spread_milliseconds`, before the bucket holds the limit. A start, and a step that settles, begins such a run afresh, with a spread of its own. An undo does not: it is measured from the reading before the step, as below. Once it holds `clock_backwards_limit_seconds` or more, the node records `drift_detected` and goes `unconfirmed`: the reading that filled it is not adopted, and the new time settles exactly as after one large step, judged against the old timeline without the creep. The bucket keeps only what the mark adopted, so it stays under the limit after every reading: a clock turned back to the old timeline is then an undo charged nothing, not a creep caught again and taken off a second time. A start that catches a creep keeps only the bucket it carried, drained. Once the new time settles and is adopted, the bucket empties. An undo is charged what it adopts beyond the monotonic clock's advance, as a creeping step of that size would be. While the step settled the mark kept the old timeline's pace, or stood where it was if that was later, so the charge is how far the system clock is ahead of the old timeline or of the mark, whichever is later; the old timeline is measured from the reading before the step, whose own pairing error cancels as above. An undo back to that or below it is charged nothing, and credits nothing. The charge covers what the system clock ran ahead over the whole settle, so the bucket drains over the whole settle too, from the reading that began it, as it would have with the node `ok` all that time. Cycles of a step past the limit and an undo of part of it are therefore caught at the undo that brings their charges to the limit: with no time passing, a cycle that nets `n` seconds forward is caught at undo `ceil(limit / n)`, and guarded time leads by the charges of the cycles before it, under the limit. The bucket is otherwise left as it was, so creeping steps between a step and its undo still add up; a clock turned back after its creep was caught therefore settles once more, about 2 minutes, before the node takes work. A system clock that falls behind the mark and comes back adds only what it moves past the mark, so a clock that wavers about the mark does not fill it.

The default drain, 500 parts per million, is the kernel's limit on an NTP frequency correction. On Linux the monotonic clock is slewed with the system clock, so a slew adds nothing at all. On Darwin it is not: it reads `CLOCK_MONOTONIC_RAW`, and the kernel slews an `adjtime` correction at 5 000 parts per million while more than a second of it remains, then at 500 plus up to 500 of frequency correction. A forward correction of about 7 s or more, slewed rather than stepped, therefore fills the bucket: the node settles once, about 2 minutes, refusing new work, before it adopts the corrected time. Smaller corrections drain away. Steps of 4.9 s at every 64 s poll are caught at the second.

The bucket is stored with the mark, rounded up to the millisecond but never to the limit, and a start keeps it just under the limit once drained, so a bucket carried at the limit with nothing adopted, as a release before stored it after a catch, is not caught on its own. A restart within one boot drains it by the time the boot clock says passed. After a reboot nothing says how long the node was stopped, so it is kept undrained, and the time the start adopts, under the limit, counts into it: the start is the more likely to settle first, never the less.

A clock that runs ahead more slowly than the drain is never caught: the mark can creep about the drain rate times the time, about 43 s a day at 500 parts per million. For a worker, its [measured offset](#limits) against the coordinator bounds that drift: while its estimate is beyond its refuse limit, its guarded time advances only at its monotonic clock's pace. The coordinator has no clock to compare with, so for it this drift remains.

## In the coordinator and the worker

Each process builds its guard on its own state database as it starts, before it loads its roster chain, and hands its guarded time to everything that judges time. A guard that cannot be built, because its tables cannot be read or a setting is out of range, stops the start; a clock behind the mark never does. While the state refuses new work, each process gives the state as its reason: `clock_behind`, `clock_unconfirmed` or `clock_quarantined`.

The coordinator:

- answers every operation of the control API except `getHealth` with 503, the reason and `Retry-After`, as soon as the request reaches the operation, and records nothing of it; only the media type and parameters the API's decoding checks come first. The one exception is a reset ([Delivery](#delivery)): one of the coordinator's own mark is taken, and for one naming another node the coordinator first reads the body, within its limit, and its own id, to tell which it is. A client, or a worker, waits and sends again, as for an unavailable store; its own enrollment, which goes through the same API, waits too. The scrape listener, a listener of its own, still serves the metrics, so the clock's state can be read meanwhile;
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

From when the node falls `behind` for as long as that mark stands, the mark is written with the system and boot clocks read when it fell behind, rather than at the write, so a start within the boot can tell whether the system clock has gone back since ([Reset](#reset)); the drift bucket is written with what the boot time since will drain added back.

Writes are therefore never closer together than the write interval, and never further apart than the write interval and one sweep or heartbeat interval: 65 s on a coordinator at the longest sweep interval, 60 s, and 30 s on a worker. A crash loses at most that much of the mark, far inside the 120 s for which a pruned replay record is still covered against a clock stepped back ([signed-object.md](signed-object.md#verification)). A state directory put back from a copy takes its mark back with it; a restore from a snapshot never does ([Operations](../operations.md#snapshots)): it keeps the greater of the two marks, a pending quarantine of either, and every reset either applied, recorded again as it was. The mark is written with the clocks the replaced database last wrote it at, whichever mark is the greater, never the snapshot's, so a start within the boot goes on from that write as the live node would have, a set back counted since it fell behind included.

The stored mark is never lowered except by a reset recorded in the same transaction, and a quarantine starts only with a reset and ends only with its completion; triggers refuse any other change, and any deletion or replace of a row in either table.

## Reset

A mark far in the future, left by a clock that was ahead and was then corrected, would keep the node `behind` until true time passes it. A reset, signed by the fleet's authority, replaces it.

A reset is a [signed object](signed-object.md) of type `clock-reset`, audience `fleet`, with a lifetime of at most 300 s. It is signed as a roster is: by the identity key of a vault node in the node's current roster with the presence key of a `console` identity in it, or, under development trust, by the development key alone. A signer's standing is judged at its `issued_at`, as a roster's is ([roster.md](roster.md)). Its body is strict I-JSON:

| Member | Value |
|---|---|
| `node_id` | The roster id of the node whose mark it replaces |
| `replaces_high_water` | That mark, Unix seconds: an integer from 0 to 2^53 - 1 |
| `reason` | Why, for the record: 1 to 256 printable ASCII characters, spaces included |

An unknown member, a `null`, or a member twice refuses it, as for every signed body but the session accept ([session.md](session.md#the-accept)). Verifying it against the roster compares none of its times with any clock, and records nothing against replay: it is the one object judged against the node's raw clock, since the node's guarded time is the very mark it replaces, and it works once because it names that mark. The vectors in `spec/vectors/clock-reset.json` cover the object and the checks below.

The node applies a verified reset only when all of these hold, in this order, and otherwise changes nothing:

| Check | Refusal |
|---|---|
| It names this node | `other_node` |
| No quarantine from an earlier reset is pending. A quarantined node still reports how far its clock is behind its mark | `quarantine_pending` |
| It replaces the mark this node holds | `mark_mismatch` |
| Its `issued_at` is no more than the agreement limit ahead of this node's raw clock: the node's refuse limit, `clock_offset_refuse_milliseconds` ([Limits](#limits)), held to `clock_backwards_limit_seconds`, in whole seconds, rounded down. Both times are compared as whole seconds, and `issued_at` can be no finer, so a reset is refused only when certainly further ahead than that limit, and one signed up to a second further ahead can pass: never one a full second further. A limit that is not whole seconds is rounded down first: with a refuse limit of 1 500 ms the limit applied is 1 s, so a reset signed 1.2 s ahead, inside the configured limit, can be refused. The authority's clock and the node's agree | `clock_disagrees` |
| This node's raw clock is not past its `expires_at` | `expired` |
| The node is `behind`. One whose own reading for the reset ran out of tries ([One sample](#one-sample)) is `unconfirmed`, so it is refused `not_behind` too: no reason of its own says so | `not_behind` |
| Within this boot, its raw clock has not gone back since the node fell behind: against its monotonic clock, by no more than `clock_backwards_limit_seconds` and what `clock_drift_drain_ppm` lets a time service slew it by in the time | `clock_set_back` |
| It was never applied here: no reset with its content hash is in `clock_events`, checked in the transaction that records it. A node whose clock ran ahead to the same mark again, and was turned back to agree with the same `issued_at`, would otherwise take it twice | `already_applied` |

Its signers are checked against the roster before it reaches these checks. A reset that cannot be recorded is `store_unavailable`.

Only one side of the clock agreement is bounded by the limit. A reset reaches a node some time after it was signed, relayed in a heartbeat answer or brought by hand, so its `issued_at` is normally behind the node's raw clock; how far behind is bounded by its lifetime, judged by the same raw clock. Bounding that side by the limit too would refuse a reset delivered more than a few seconds late. It would add no protection either. A reset lowers the mark to the node's raw clock, so the danger is a raw clock behind true time. If the authority's clock is right and the reset is a seconds old in true time as the node applies it, a node whose clock lags true time by d reads its raw clock a - d past `issued_at`. Refusing an `issued_at` more than the limit ahead caps d at a plus the limit, the same cap both sides together give; nothing a node holds tells it a reset's true age, so no check against its clock caps d further. A node whose clock is ahead of the authority's only loses as much of the reset's lifetime.

What bounds the harm is that a reset applies once, to the one node and mark it names, and only while that node is `behind` that mark, and that it lowers the mark no earlier than its `issued_at` less the limit. Its expiry bounds nothing against someone who can set the node's clock, since it is judged by that clock. A reset never delivered, withheld by someone who saw it on its way, could be replayed to its node while the node is still behind the same mark, with the node's clock set back to agree with it: the node's time would go back to about the reset's issue, and it could accept again what expired since. So within one boot a node refuses a reset when its raw clock has gone back since it fell behind (`clock_set_back`, above). The count starts when the node falls behind and goes on for as long as that mark stands: through `holding`, through `ok` at the mark itself, and through a step past the mark that is undone before it settles, so stepping the clock up to the mark and back again does not start it afresh. It ends only when the mark is raised past the one the node fell behind of, which a reset of the old mark then no longer matches (`mark_mismatch`), or when a reset lowers it. The mark is written meanwhile with the clocks read when the node fell behind, so a restart within the boot keeps the count, and so does a restore from a snapshot. A reboot loses it: nothing says how far the clock moved while the machine was down, so a clock set back across a reboot is not seen. A withheld reset therefore stays usable by someone who can both set the node's clock and reboot the node, or wait for it to reboot, while it is behind the same mark. Every application raises `clock_reset_applied` with the reset's hash and the mark it replaced, so one nobody expected shows. A second correction back while a node is behind, such as a time source that steps it back twice, is refused the same way; the node then takes a reset only after a reboot, or once true time passes its mark.

Applying a reset records the object's exact bytes and its content hash in `clock_events`. The bytes carry its protected header, which names its signers, and their signatures, so the log alone shows who authorized each reset; there is no separate signer column. The content hash covers the header and body but not the signature bytes, so a copy with a re-encoded signature is still the same reset, and still `already_applied`. Applying it lowers the mark to the node's raw clock, and puts the node in `quarantined`. A clock that ran ahead also pruned replay records of objects still fresh in true time, so before taking work again the node carries out a [quarantine](#quarantine) that keeps a second copy of those objects from having a second effect, and then records its completion. The quarantine outlives a restart. Completing it again does nothing, so a quarantine interrupted part-way is carried out and completed again. Every application raises the alert `clock_reset_applied`, and every refusal is counted and logged as `clock_reset_refused` with its reason ([Operations](../operations.md#time-sync)). Anyone who can reach the API can publish a reset, so the coordinator logs a refusal at most once per reason within `clock_reset_refusal_log_window_seconds`, measured on its monotonic clock, which passes while its guarded time stands at the mark; the line says how many it suppressed since the last.

### Delivery

The authority publishes a reset to the coordinator with `PUT /nodes/{nodeId}/clock-reset`, `{nodeId}` being the node it names (`path_body_mismatch` otherwise). The coordinator checks it against its current roster as its node will, its signers and body, and its validity by the coordinator's own clock, then:

- **A reset naming the coordinator** is applied by the coordinator's own guard, with the checks above, answered `applied`, or 409 with the refusal. The coordinator then carries out its quarantine at once. This is the one request the coordinator answers while its clock refuses new work; every other is answered 503 as [above](#in-the-coordinator-and-the-worker). A coordinator not enrolled under its own id cannot be named.
- **Any other** must name an active `node` identity (404 `not_found` otherwise). It is kept, append-only, in `clock_resets`, and answered `held`; the same reset again changes nothing. One signed before the coordinator's latest reset of its own mark was applied is refused 409 `reset_predates_coordinator_reset` instead while that node's floor is ahead of the coordinator's time, since the node's heartbeats naming it would be refused all the same ([Claims and heartbeats signed before a reset](#claims-and-heartbeats-signed-before-a-reset)). While the coordinator's clock refuses new work, it is answered 503 like every other request.

The coordinator does not lower or raise anything for a reset it holds: it relays it. A worker reports its clock in every heartbeat, as `clock` (`state`, `high_water` and, once it has applied a reset, `applied_reset`, [job-spec.md](job-spec.md#heartbeat)). While a heartbeat reports `behind`, its answer carries the newest reset held for that node that replaces exactly the reported mark and has not expired by the coordinator's clock, as `clock_reset`. Nothing is recorded of the relay: once the node applies the reset, it reports another mark, and nothing is relayed to it again.

A worker whose clock ran ahead signed heartbeats ahead of true time, and the coordinator refuses a heartbeat issued before the last one it accepted (`stale_heartbeat`, [job-queue.md](job-queue.md#node-liveness)). So a `stale_heartbeat` refusal carries the reset its answer would have carried too, and the worker that applies it heartbeats again at once. The coordinator accepts that heartbeat, older than the last, once per reset: when a reset it holds for the node has not been reported yet, and the heartbeat's `clock` names it as `applied_reset`, the content hash of the latest reset the node applied ([job-spec.md](job-spec.md#heartbeat)). The node signs that only once it has applied the reset, so only a heartbeat signed since can name it. A lower mark is no proof: a heartbeat signed while the node's clock was ahead, earlier in its excursion, reports one too, and one withheld then and sent once the reset is held would otherwise take the exception and leave the node's own heartbeats `stale_heartbeat`. The report is recorded in `clock_reset_reports`, append-only, in the transaction that accepts the heartbeat, and from then on the node's heartbeats are judged against that one as before. After a reset of the coordinator's own mark, a heartbeat below its node's floor is taken only for a reset signed since the coordinator's was applied ([Claims and heartbeats signed before a reset](#claims-and-heartbeats-signed-before-a-reset)).

A worker no coordinator can relay to, such as one whose coordinator is itself waiting for a reset, is handed one with `cerebryte-worker clock-reset` ([cli.md](../cli.md#cerebryte-worker)). It leaves the object in the worker's state directory as `clock-reset.object`, mode 0600, at most 64 KiB; the worker service takes it up at its next check, within 15 s, or as it starts, and applies it with the same checks. The file carries no authority of its own, only the reset's signatures do. It is deleted once the reset is applied or refused for good, and only if it is still the file the worker read: a reset handed over in its place since is left waiting. A refusal that passes by itself (`roster_unavailable` or `roster_stale` before the worker holds the roster that signs it, `store_unavailable`, `quarantine_pending`, or `clock_disagrees` while the operator is still correcting the node's clock) keeps it, logged once, and the worker tries it again at each check until it applies, is refused for another reason, or has expired by the worker's raw clock, when it is refused `expired`: the file is the operator's only copy, and a refusal as the worker starts, before its roster is loaded, would otherwise use it up. One that cannot be read, such as one other users could write, is left in place and logged once as `clock_reset_handoff_unreadable`, with what is wrong and its path; one too large is deleted and refused `too_large`. What a hand-over interrupted by a crash left beside the file, `.clock-reset.object.<id>.tmp`, is deleted as the worker starts, once it was last written a minute or more before by the worker's raw clock: a younger one may be a hand-over still being written.

A worker logs each refusal of a reset relayed to it once per reset, since the coordinator relays one with every heartbeat answer, and every refusal of one handed to it; each refusal is counted in `clock_reset_refused_total`.

```mermaid
flowchart TD
  A["Authority signs<br/>clock-reset for<br/>node and mark"] --> P["PUT /nodes/{nodeId}/<br/>clock-reset"]
  P --> C{"Names the<br/>coordinator?"}
  C -- yes --> G["Coordinator's guard<br/>checks and applies"]
  C -- no --> H["Held for<br/>the node"]
  H --> R["Relayed in heartbeat<br/>answers while the node<br/>reports that mark, behind"]
  A -. no coordinator<br/>reaches the node .-> F["cerebryte-worker<br/>clock-reset hands<br/>it over in the<br/>state directory"]
  R --> W["Worker's guard<br/>checks and applies"]
  F --> W
  G --> Q["quarantined: mark<br/>lowered to the<br/>raw clock"]
  W --> Q
  Q --> D["Quarantine carried out,<br/>then completed"]
  D --> O["Takes work again"]
```

## Quarantine

A reset lowers the mark, and the clock that ran ahead pruned replay records of objects that are fresh again once the mark is back in true time. The quarantine keeps a second copy of any of them from having a second effect, then records `quarantine_completed`, and the node takes work again as its clock allows. It is carried out at once after a reset is applied, and, while one is pending, at the coordinator's every sweep and a worker's every check, the first of each at start, so one a restart or a failure interrupted is finished. A step that fails is logged as `clock_quarantine_failed` and carried out again at the next.

An object is **dated ahead** when its `issued_at` is more than the 120 s clock tolerance past the new time: a node whose clock had been right all along would refuse it as `not_yet_valid`. An object within the tolerance is valid at the new time, and is kept.

A worker:

1. deletes every private prekey, with its file, that no attempt not yet ended was sealed to, logging `prekey_deleted` with `cause` `clock_reset`. A job spec sealed to one of them no longer opens here: an offer of it is refused `prekey_not_held` ([worker.md](worker.md#verifying-an-offer)). The prekeys attempts not yet ended were sealed to are kept, so they still run, or settle after a restart;
2. drops its checkpoint if it is dated ahead, logging `dated_ahead_dropped` with `object_type` `roster-checkpoint` and its `issued_at`. It claims no work until it adopts a current one;
3. records the completion, then makes a new prekey and publishes it, as for a worker that holds none ([worker.md](worker.md#prekeys)).

The coordinator:

1. ends every session, logging `session_closed` with `reason` `clock_reset`; a client opens a new one;
2. drops every node's prekey, the authority's enrollment prekey, the checkpoint and the relay admission record that are dated ahead, logging `dated_ahead_dropped` with `object_type`, `issued_at` and, for a node's prekey, `node_id`. Each would otherwise shadow the newer genuine one published next. A node whose prekey was dropped is told it holds none (no `prekey_id` in its heartbeat answer) and publishes its own again;
3. keeps, for each node, the latest `issued_at` of a claim or heartbeat it took from that node as the node's floor for the reset, in the same transaction as step 2 ([Claims and heartbeats signed before a reset](#claims-and-heartbeats-signed-before-a-reset));
4. brings back every time it stamped by its own clock after the new time, in the same transaction as step 2, logging `dated_ahead_moved` with the `column` and the `count` of rows moved. Only a clock that ran ahead stamped those times, and each would otherwise hold off what it times until true time passed it. Then it does the same with the times it holds in memory;
5. records the completion.

The coordinator cannot tell how far ahead its clock was when it stamped each time: the clock may have stepped once or crept. It does know how far the reset lowered its mark, the mark replaced less the new one, and it stamped every time by its guarded time, which never passed the replaced mark, so a time moved back by that much lands no later than the new time; for a clock that stepped ahead once and stayed there it lands where true time was. A running attempt's start is moved back so, which keeps the runtime it has had: a fresh window would let an attempt run past its deadline by as long as it had run ahead. Moved back by more than its clock was ahead, as after a clock that crept, it has had a little more runtime counted than it ran. Any other time something began at becomes the new time, which gives it the whole of its window from the reset, as the coordinator's refusals do ([In the coordinator and the worker](#in-the-coordinator-and-the-worker)). A job's `not_before` is the end of a retry back-off rather than a start: moved back, it could still be after the new time, and the quarantine, carried out again after an interruption, would move it back a second time. So it becomes the new time, and a job requeued while the clock was ahead loses at most the rest of one back-off. An offer's timeout keeps its own length from the new time, rather than becoming the new time: that would lapse every offer standing at once and count each against a node that did nothing wrong. Times signed into an object are the signer's word and never move, nor do the times of a job or an attempt that has ended, or of a history:

| Time | At the quarantine |
|---|---|
| `nodes.last_heartbeat_received_at` | The new time, so a node is suspect and lost the usual windows after the reset |
| `attempts.offered_at`, `offer_expires_at`, of an offer standing or an attempt running | The new time, and the new time plus the offer's own timeout |
| `attempts.started_at`, of an attempt running | Moved back by as far as the reset lowered the mark, never to after the new time, so its runtime deadline keeps the runtime it has had |
| `jobs.submitted_at`, `not_before`, of a job not ended | The new time, so a job waits out no retry back-off dated ahead and is placed before any submitted after the reset. The jobs brought back are placed among themselves by job id |
| The coordinator's start, from which node silence is measured | The new time, when it started while its clock was ahead |
| When a node's report was taken, and since when an alive node has had no prekey, held in memory | The new time, so a report taken ahead goes stale on time and `node_without_prekey` is raised the usual window after the reset |
| When a rate-limited log line or alert was last let through, and the handshake refusals counted toward `session_handshake_refusals`, held in memory | A window begun after the new time is over, and a refusal counted after it is forgotten |
| `attempts.ended_at`, `job_refusals.refused_at`, `jobs.issued_at` and `expires_at`, `nodes.last_heartbeat_issued_at`, `enrollment_tokens.opened_at` and `expires_at`, `enrollment_requests.received_at` and `expires_at`, `rosters.accepted_at`, `roster_checkpoint.accepted_at`, `replay_entries.retain_until`, `clock_resets.received_at`, `clock_reset_reports.received_at`, `coordinator_identity.pinned_at`, and the `at` of `job_events`, `node_events`, `development_key_acceptances`, `scheduling_tunings.applied_at` and `scheduling_policy_events` | Kept. Each is a record, an ended row, a signed time, or one taken from a signed time; nothing judges a deadline from them again. A request's `received_at` only orders a listing, and a table of history never changes. A replay record's `retain_until` follows from its object's signed expiry |

For every other object, something besides the replay record refuses a second copy, or takes it without a second effect. Each is tested with a copy taken before an excursion and sent again after the reset, its record pruned:

| Object type | What a second copy meets |
|---|---|
| `job-spec` | Its job id is its content hash: a copy is the job that exists. A worker no longer holds the prekey it was sealed to, unless an attempt not yet ended was sealed to it |
| `job-cancel` | The job's state: a canceled job is terminal, and a copy changes nothing. A worker keeps the cancel with the attempt it stopped, which has ended |
| `job-claim` | Its node's floor: a copy signed no later than the latest claim or heartbeat the coordinator took from that node before the reset is `signed_before_reset` ([Claims and heartbeats signed before a reset](#claims-and-heartbeats-signed-before-a-reset)) |
| `attempt-start`, `attempt-result` | The attempt's state: a started or ended attempt changes nothing |
| `heartbeat` | Its node's floor, as for a claim: a copy is `signed_before_reset`, the node's last accepted one too, or `stale_heartbeat` when older than that ([Claims and heartbeats signed before a reset](#claims-and-heartbeats-signed-before-a-reset)). A heartbeat held in transit rather than copied decides a held `side_effects` offer it does not list only when signed after the claim that drew it ([job-queue.md](job-queue.md#offers-that-lapse)) |
| `node-metrics` | The run's `sequence`: a copy is `stale_report` |
| `scheduling-tuning` | The tuning chain: a copy no longer follows the tuning in force, and nothing is recorded |
| `roster` | The roster chain: a copy of a version held is no successor, and changes nothing |
| `roster-checkpoint` | The newest is held, and one dated ahead dropped: a copy is no newer than the one held |
| `relay-admission` | The newest of the current roster is held, and one dated ahead dropped: a copy is the one held, a repeat, or older, `stale_admission` ([relay.md](relay.md#ordering-repeats-and-conflicts)) |
| `prekey`, `enrollment-prekey` | The newest is held for each node, and for the authority, and one dated ahead dropped: a copy is the one held, or older |
| `enrollment-token` | The token's slot: swept at the ahead time, it may open again, but only until the token's own expiry, and the authority, which closed the token at its first use, answers a second request under it `token_used` |
| `enrollment-response` | Held with its request: a copy is the response held, and a request swept at the ahead time is not held at all (`not_found`) |
| `enrollment-pending`, `directory-request` | Reads: a copy is answered as a new one would be, and changes nothing |
| `session-hello`, `session-finish` | Every session was ended. A copied hello is answered with an accept under new keys, and the copied finish was sealed under the first handshake's, so no session opens. A `session-accept` is checked by the client, which keeps no mark |
| `clock-reset` | Its content hash: the coordinator holds it once, and a node never applies it twice (`already_applied`), besides naming a mark the node no longer holds |

### Claims and heartbeats signed before a reset

A copy of a claim or a heartbeat has nothing of its own to refuse it once its replay record is gone. A copied claim would be taken as a new one, and draw an offer the node never sees, which lapses at its timeout and counts toward excluding the node from that job ([job-queue.md](job-queue.md#offers-that-lapse)). A copy of the node's last heartbeat would be taken as its next, and the coordinator would act on what it lists.

So the coordinator keeps, for each node, the latest `issued_at` of a claim or heartbeat it took from that node, raised in the transaction that records the request against replay and never lowered. Its quarantine keeps that time as the node's floor for the reset ([Quarantine](#quarantine)), and from then on it refuses a `job-claim` or a `heartbeat` from the node signed no later than its highest floor. Every copy of what it took from the node before the reset is, the last one too, whether the node's clock was right, behind the coordinator's, or ahead along with it. The reason is `signed_before_reset` (HTTP 409), and the refusal is counted in `queue_rejections_total`. A heartbeat older than the node's last accepted one is refused `stale_heartbeat` first, so its refusal still relays the reset held for a node behind its own mark ([Delivery](#delivery)). The latest times and the floors are stored, so a restart keeps them. A restore keeps each node's greater latest time and every floor of either database, and refuses a snapshot without them over a database that holds any (`restoreWouldDropRequestFloors`). A node the coordinator never heard from before a reset has no floor. A coordinator upgraded from a release that kept no latest times seeds each node's from its last heartbeat, the only time of it that release kept, so the seed covers heartbeats only: a claim that release took, signed after the node's last heartbeat, is above the floor a reset then keeps, until the node is heard from again ([Operations](../operations.md#going-back-to-an-older-engine)). An `attempt-start` is not held to it: an offer standing from before the reset survives the quarantine and may still be started, and the attempt's state refuses a second start.

A node whose clock is right, or behind the coordinator's by as much as freshness allows, signs everything after the reset later than all the coordinator took from it before, and is never refused. The cost falls on a node whose clock ran ahead with the coordinator's, from the same wrong time source: it signed its claims and heartbeats at the ahead time. Once its clock is corrected it is `behind` its own mark too, and takes a reset of its own ([Reset](#reset)). A heartbeat of it below its floor is taken all the same when both hold:

- its `clock` names, as `applied_reset`, a reset of that node the coordinator holds, signed at or after the time the coordinator's latest reset was applied, that of its `reset_applied` event;
- the heartbeat itself is signed at or after that time.

Nothing signed before the coordinator's reset can name such a reset, which the authority, by its own clock, had not yet signed; and a copy of a heartbeat signed since meets its replay record, which the coordinator's corrected clock keeps. So the node's reset is signed after the coordinator's is applied, and published to the coordinator, which must hold it for the heartbeat to be taken. The coordinator refuses to hold one signed before while the node's floor is ahead of its time (`reset_predates_coordinator_reset`, [Delivery](#delivery)). One signed before and handed to the node, which no coordinator checks, leaves the node's heartbeats refused until its clock passes its floor, and the node is taken for lost meanwhile, since once it has applied a reset it is no longer `behind` and takes no other. A claim names no reset, so the node's claims are refused until its clock passes its floor: it waits about as long as it ran ahead to take work again, while its heartbeats keep it alive and its running attempts going. A worker logs the first of these refusals as `claim_refused`, and none of the rest until a claim is answered otherwise; the coordinator counts every one.

A node that ran ahead for long, by days or more, would wait as long. The way out is to give it a new identity: enroll a new, empty state directory under a new node id, with a token that names the old id it supersedes ([Operations](../operations.md#worker-state)). The new id has no floor. It costs what the old directory held: its prekeys, so a job sealed only to them cannot run; the attempts it had not yet ended, which the new id does not take over; and the results it had not yet delivered.

## Measurement

Every heartbeat exchange measures the node's clock against the coordinator's, on both sides. Each side reports the measure in its metrics, and judges the node's clock by it as [Limits](#limits) says.

An exchange has four times, each in whole Unix milliseconds, floored, from the raw clock of the side that reads it, never its guarded time:

| Time | Read by | When |
|---|---|---|
| Sent | the node | as it signs the heartbeat, from the one reading its `issued_at` is made from too, so it is in that second |
| Received | the coordinator | as the request reaches the operation, before its body is read |
| Replied | the coordinator | as it answers: the received time plus what its monotonic clock measured since |
| Answered | the node | as the answer arrives: the sent time plus what its monotonic clock measured since |

A step of either system clock during an exchange therefore moves none of its times. The heartbeat carries its sent time in its `clock` as `sent_at_milliseconds` ([job-spec.md](job-spec.md#heartbeat)). The coordinator's answer carries the received and replied times as `clock`, `received_at_milliseconds` and `replied_at_milliseconds`: its reply to a heartbeat it took, and a refusal that carries rosters, which it gives only once the heartbeat's signatures verified ([job-queue.md](job-queue.md#rosters)).

The node measures from every answer with these times, a refusal's included. The coordinator holds in memory the sent, received and replied times of its last reply to each node, and only of a heartbeat it took. So the node echoes, as `last_exchange` in its next heartbeat, the sent and answered times of the last heartbeat the coordinator took and answered with its times, never of a refusal, and the coordinator completes the same exchange from it, matched by the sent time. An echo of any other answer, one lost on the way or one given before a restart, completes nothing. A heartbeat sent again unchanged after `roster_changed` keeps its sent time, and the exchange of its second answer is measured from it; were the node to echo the refusal, the coordinator would pair the refusal's answered time with the times of the second answer.

The heartbeat reached the coordinator after it was signed, and the answer reached the node after it was sent, so the node's clock less the coordinator's lies strictly between sent − received − 1 and answered − replied + 1 milliseconds, each bound widened by one for the flooring. The estimate is the midpoint of those bounds, and its bound half their width: the estimate is within its bound of the true offset whatever the delays each way, to the precision the clocks are read at. The round trip is the width less 2 ms, the node's wait less the coordinator's hold, and never less than 0, which flooring could otherwise make it. An exchange whose bounds meet or cross, which honest clocks cannot give, or with a time beyond I-JSON's range, is discarded and counted.

Each sample is made at a reading of its side's monotonic clock: the worker's as it signs the heartbeat, the coordinator's as it receives it. As a sample ages, its bounds are widened on each side by its dispersion, as NTP's are: `clock_offset_restart_drift_ppm` of its age plus its width, 500 parts per million by default, from 100 to 1000, rounded up to the microsecond. The width covers the coordinator's sample, made after its exchange began, so while the two clocks drift apart by no more than that, measured on the monotonic clock of the side that holds the sample, the offset stays within the widened bounds however long ago the sample was made. Each side's estimate is the narrowest of its latest `clock_offset_window` samples once each is so widened, 8 by default, from 1 to 32, the latest among equals, as NTP's clock filter takes, so one slow exchange widens nothing but itself. A narrow sample from before a gap in the exchanges gives way to a fresh one at once, rather than staying the estimate with a bound its age has made false. The estimate's bound is half the chosen sample's width plus its dispersion, as of when the side reports it: the worker at each answer it measures, the coordinator at each heartbeat it takes from the node. A discarded exchange takes no place in the window. Samples are kept in memory only, and either side starts its estimate again, dropping what it held, when they no longer describe the same clocks:

- **A step either side's samples show.** Every sample of a constant offset contains it, so any two share an offset, and two clocks that drift apart share one less only by the drift between the samples. A sample whose unwidened bounds are further from the estimate's than `clock_offset_restart_floor_milliseconds`, 5 by default, from 1 to 1000, plus `clock_offset_restart_drift_ppm` of the time between the two, shows a clock stepped between them, by either side: the estimate starts again from that sample alone. That time counts up to the window's span of heartbeats at their 15 s interval, 2 minutes at the defaults, and no more: after a longer gap in the exchanges, the drift since would otherwise let a step of seconds go unseen. The floor covers the times' resolution and the drift during the two exchanges themselves: at the defaults, round trips of up to 10 s together. The cost is a step within the tolerance, which goes unseen: until the window moves past the samples from before it, the estimate may miss the offset by up to the tolerance plus the width of the sample after the step, beyond its bound.
- **A step the worker's guard sees** ([Forward steps](#forward-steps)): a step forward, creeping steps caught, or a fall from `ok` or `holding` into a worse state by 2 s or more. The guard counts in whole seconds, so a fall of 1 s may be a step back of a millisecond across a second, and a return from `behind` to `holding` is a recovery: neither counts. The worker drops its samples, and measures nothing from an answer to a heartbeat signed before the step, counted `stale`, since it would bring a sample from before the step back; the coordinator, holding the answer to that heartbeat, counts the next echo `unmatched`. The exchange it echoes stays: its answered time is its sent time plus what the monotonic clock measured, which no step moves, so the coordinator's estimate goes on.
- **A heartbeat that echoes nothing.** A node echoes nothing only in its first heartbeat after it starts, so the coordinator drops what it held for that node when a heartbeat echoes nothing.

A restart of the coordinator loses what it held for every node, and it measures each again from the next echo; the worker keeps its own samples, which still describe the same clocks unless one stepped. The coordinator forgets a node once its roster no longer lists it.

The coordinator reports each node's estimate as `node_clock_offset_seconds`, the node's clock less its own, and counts in `node_clock_samples_total` what each heartbeat it took did. An echo counts what it did to the estimate: `taken`, `discarded`, `reset` (the estimate started again from it), or `unmatched` (an echo of no answer held). A heartbeat that echoes nothing counts `reset` if it dropped an estimate, and nothing otherwise, as a node's first heartbeat does. Every heartbeat says when it was signed: one without `clock`, or whose `clock` has no `sent_at_milliseconds`, is refused `malformed_body` ([job-spec.md](job-spec.md#heartbeat)), so no node is measured, or judged, by its header's `issued_at` alone. The worker reports its own estimate as `clock_offset_seconds`, the coordinator's clock less its own, as a client's `clock_offset_seconds` is, and counts `taken`, `discarded` (an answer no offset fits), `reset` and `stale` (an answer to a heartbeat signed before a step its guard saw) ([operations.md](../operations.md#worker-metrics)). Each side's gauges are absent while it holds no estimate: the coordinator's after a heartbeat that echoes nothing, the worker's after a step its guard saw, and both until an exchange is taken.

The received and replied times reach the node in the coordinator's answer, sealed in the worker's session with the coordinator ([worker.md](worker.md#sessions)), and the worker measures only from an answer that opens there. The sent and answered times reach the coordinator inside the node's signed heartbeat, and the signature vouches that the node read them: the answered time is when the coordinator's own answer arrived. What a party on the path can still do to the checks is under [What a party on the path can do](#what-a-party-on-the-path-can-do).

## Limits

Each side judges the node's clock by its measure against limits, always by its bounds, never by the estimate alone: the estimate's bounds widened by their dispersion, or a one-way bound ([Readings](#readings)). Against a limit `L`, in milliseconds either way, the node's clock is:

- **certainly beyond** `L` when its lower bound is at or past `L`, its upper bound at or below `-L`, or its bounds more than `2L` apart. Bounds that wide can never show the clock within `L`, and a node can always widen its own: one whose round trips grow could otherwise never be judged beyond. So a node too uncertain to show within a limit is judged beyond it;
- **certainly within** `L` when both bounds are within `-L` and `L`;
- otherwise neither: no move is made for it.

So no node passes for a slow network. A network slow enough to widen a node's bounds past twice a limit is judged beyond that limit on its own, however right the clock: the bound in the alert tells that case from a wrong clock ([Clock offset limits](../operations.md#clock-offset-limits)).

### Readings

The coordinator judges every heartbeat it takes, as it takes it:

- by its estimate of the node, when it holds one, unless the heartbeat's own lower bound, below, shows the node further ahead than the estimate's upper bound: the estimate is then certainly stale, as after a step since the exchanges it holds, and the heartbeat is judged by that bound;
- otherwise by the heartbeat's own sent time: the heartbeat arrived after it was sent, so the node's clock less the coordinator's is at least sent − received − 1 ms. That is a lower bound only: it can show the node ahead, beyond a limit, but never within one, nor behind.

A heartbeat the coordinator refuses is not judged: a node set back is first refused `stale_heartbeat`, and judged once its heartbeats are taken again. One whose `clock` shows its node set back still counts toward the node's liveness, and toward nothing else ([job-queue.md](job-queue.md#node-liveness)). So does one refused `expired` or `not_yet_valid`, its node's clock set back or ahead further, that a recent frame of the node's own session carried; its `clock` is never read, so it is no reading either. A node so far off is therefore judged by nothing until its clock is corrected: its standing stays as it was, as does its estimate, and it is offered no work meanwhile, its claims refused for their time.

### The coordinator's standing of a node

| Setting | Default | Range |
|---|---|---|
| `clock_offset_warn_milliseconds` | 1 000 | 250 to 30 000 |
| `clock_offset_refuse_milliseconds` | 5 000 | 1 000 to 60 000, and no less than the warn limit |
| `clock_offset_samples` | 3 | 1 to 20 |
| `clock_offset_vault_warn_milliseconds` | 1 000 | 250 to 30 000 |
| `clock_offset_vault_refuse_milliseconds` | 2 000 | 1 000 to 60 000, and no less than the vault warn limit |
| `clock_offset_refused_share_percent` | 50 | 10 to 99 |
| `clock_offset_refused_share_min_nodes` | 3 | 2 to 1 000 |

A node the roster names in `vault_nodes` is judged by the lesser of each vault limit and the fleet's, so the vault's can never loosen them. Every limit is under the 120 s freshness tolerance. `serve` refuses to start with a warn limit at or under what a step can go unseen by in an estimate: `clock_offset_restart_floor_milliseconds` plus `clock_offset_restart_drift_ppm` over the window's span of heartbeats ([Measurement](#measurement)), 65 ms at the defaults. A step under that tolerance leaves an estimate stale by up to it until the window moves past the step, so a smaller limit could be passed by a clock that stepped past it. A limit too close to the tolerance is refused rather than widened, because a limit the operator did not set is a limit nobody checks.

Each node has a standing, moved by readings in a row, `N` being `clock_offset_samples`:

| Standing | When | Work |
|---|---|---|
| `unmeasured` | The coordinator started and has had no reading of the node within the refuse limit since | No new work offered |
| `ok` | Within the warn limit, or not shown beyond it | Offered |
| `warning` | `N` readings in a row beyond the warn limit | Offered; raises `clock_offset_warning` |
| `refused` | `N` readings in a row beyond the refuse limit, from any standing | None; raises `clock_offset_refused` |

- `unmeasured` moves at the first reading within the refuse limit: to `warning` if the last `N` were beyond the warn limit, to `ok` otherwise. A one-way reading is never within, so the first complete exchange decides it, which is the heartbeat after the first since the coordinator started: a worker told it is `unmeasured` sends that heartbeat at once, at most once a round, so the gap after a coordinator restart is a second, not 15 s.
- `ok` moves to `warning` after `N` readings beyond the warn limit; `warning` back to `ok` after `N` within it.
- `refused` moves once `N` readings in a row are within the refuse limit: to `ok` if they are within the warn limit too, to `warning` otherwise.

```mermaid
flowchart TD
  U["unmeasured:<br/>no new work"] -- "a reading within<br/>the refuse limit" --> O["ok"]
  U -- "that, after N beyond<br/>the warn limit" --> W["warning:<br/>alert"]
  O -- "N beyond<br/>the warn limit" --> W
  W -- "N within<br/>the warn limit" --> O
  O -- "N beyond the<br/>refuse limit" --> R["refused: no new<br/>work, alert"]
  W -- "N beyond the<br/>refuse limit" --> R
  U -- "N beyond the<br/>refuse limit" --> R
  R -- "N within the<br/>warn limit" --> O
  R -- "N within the refuse<br/>limit, not the warn" --> W
```

The standings are in memory only: a coordinator that restarts judges every node again from its next heartbeats, and a node it has not heard from since it started is offered nothing. While a node is `unmeasured` or `refused` it is offered no new work. While it is `refused`, its claims and starts are refused 403 `clock_offset_exceeded`, with the reading as `clock_offset_milliseconds` and `clock_offset_bound_milliseconds`, and an offer its heartbeat lists is answered `withdrawn`. Its move into `refused` ends its waiting claims with no work and every offer it holds and has not started, but a lapsed `side_effects` offer, which waits for the node's next heartbeat signed after the claim as ever ([job-queue.md](job-queue.md#offers-that-lapse)): each attempt is abandoned with the reason `clock_offset`, and the job queued again at once, with no retry counted and nothing toward excluding the node, so a job only that node can take still runs there once its clock is back. What it runs goes on, its heartbeats are taken, and its results delivered. The heartbeat whose reading makes a move answers the offers it lists by the standing before it.

When more than `clock_offset_refused_share_percent` of the nodes measured, 50 % by default, stand `refused` at once, and at least `clock_offset_refused_share_min_nodes` of them, 3, are measured, the coordinator raises `clock_offset_refused_share`: so many clocks out of step together point at its own. Half is not more than half, so one refused of two, the other agreeing with the coordinator, raises nothing. Only alive nodes count, neither suspect nor lost, so a refused node switched off does not hold the alert up, nor do silent ones dilute it. A node `unmeasured` is not measured and counts neither way, nor in the median. It is checked at each move of a standing and at each sweep, with or without a roster held, raised once per crossing, with the counts and the nodes' median offset, and noted when the share is no longer past the threshold. It is an alert only: no node is judged otherwise, nor offered other work, for it.

When an alive node has been heard `unmeasured` for longer than `clock_offset_unmeasured_after_seconds`, 60 by default, from 30 to 3 600, the coordinator logs `node_clock_unmeasured` for it, once, and raises `clock_unmeasured_nodes`: it is offered no work, because no exchange has completed, its readings straddle the refuse limit, or fewer than `clock_offset_samples` readings in a row are certainly beyond it. Only alive nodes count, and only one whose latest heartbeat came that long after it was first heard, so a node heard once and then silent never does. It is checked at each move of a standing and at each sweep, but not while the coordinator's clock refuses new work, after which a node not yet logged is timed from when work is taken again. It is raised once while any node counts, and noted when none does. It is an alert only: no node is judged otherwise, nor offered other work, for it.

Each heartbeat answer carries the node's standing as `clock_standing`, with the reading and the limits that heartbeat was judged by. Like the times beside it, it is unsigned: the node reports it, and acts only on its own measure.

### The worker

| Setting | Default | Range |
|---|---|---|
| `clock_offset_refuse_milliseconds` | 5 000 | 1 000 to 60 000, and over what a step can go unseen by in its estimate, as the coordinator's warn limit is |

The worker judges its own estimate by its own refuse limit, never by limits the coordinator's answer gives, since the same limit guards the reset agreement, which no coordinator may loosen:

- **Start gate.** After every start it claims nothing until its estimate is certainly within its refuse limit, logging `clock_unmeasured` once, and `clock_offset_measured` when it opens; `clock_offset_measured` is 0 until then. Once open it stays open until the worker starts again: a step its guard sees refuses work by the guard's state.
- **Forward-step veto.** A forward step, or creeping steps caught, settles as [Forward steps](#forward-steps) says, but is adopted only while the estimate is certainly within the refuse limit. Otherwise the guard writes `step_vetoed` once and stays `unconfirmed`, on the old timeline; it settles again, for `clock_step_settle_seconds`, from the next estimate within the limit. Its guard is fed the estimate from the start of its engine, once enrolled, at every answer and at every check, so an estimate aged past the limit by its dispersion, or none at all, as after a step its guard saw, vetoes too. While it enrolls it has nothing to measure by, so a step settles there as on the coordinator: left unadopted, it would have the worker refuse its approval, signed on the new time, as more than 120 s ahead.
- **Pace while disputed.** While the estimate is certainly beyond the refuse limit, guarded time advances only at the monotonic clock's pace, whatever the system clock does. The mark then does not follow a clock creeping ahead too slowly for the drift bucket. Once the dispute ends, what the system clock gained meanwhile counts as one move of the mark: under `clock_backwards_limit_seconds` it is adopted at once, at or over it the bucket catches it, and it settles as a step does.
- **Reset agreement.** A reset is applied only while issued no further ahead of the raw clock than the refuse limit, held to the backwards limit ([Reset](#reset)). The coordinator holds a reset of its own mark to its own `clock_offset_refuse_milliseconds`.
- **The coordinator's word.** The worker logs each move of the standing the coordinator reports, `clock_standing_changed`, raises `clock_offset_warning` or `clock_offset_refused` for a move into either, and exports it as `clock_standing`, but refuses nothing on it.

The coordinator never feeds its own guard a measure: it has nothing to measure against, so it adopts a settled step, and follows its clock, as it always has.

### What a party on the path can do

A worker's heartbeats and their answers travel in its session with the coordinator ([worker.md](worker.md#sessions)). Each answer is sealed in the session's direction from the coordinator, and the session's strict turn order binds it to the heartbeat it answers, so the worker measures only from the coordinator's own answer to that heartbeat. An answer forged on the way, plain or not sealed under the session's keys, measures nothing: it is no answer, and it ends the session. A party on the path can therefore delay or drop a heartbeat or its answer, but neither forge the coordinator's times nor give the worker an answered time of its own choosing.

Delay only widens. A heartbeat held before it reaches the coordinator, or an answer held before it reaches the worker, widens that exchange's bounds by the time held, on both sides, and the bounds still hold the true offset ([Measurement](#measurement)). Each side's estimate is the narrowest of its recent samples, so a narrow estimate cannot be shifted, and no exchange that only arrived late lies far enough from the estimate to start it again. So, against the checks above:

- no node can be made to read within the coordinator's limits when it is not, and no worker can be made to agree with a clock out of step: its start gate, its forward-step veto and its reset agreement hold;
- held long or often enough, a node's bound grows until it is too uncertain to show within a limit, and is judged beyond it ([Readings](#readings)): an honest node is then refused work, and an honest worker kept from claiming after a start, from adopting a correct forward step, or made to hold its guarded time to the monotonic pace. That is a denial of service, as dropping its traffic is.

## Enrollment

A device that enrolls, a worker, the coordinator through its own queue, or an operator device with `cerebryte enroll`, measures its clock against the coordinator's once, as it reads the authority (`GET /enrollment/authority`), before it makes a key or sends anything. The coordinator's answer carries `clock`, `received_at_milliseconds` and `replied_at_milliseconds`, read as for a heartbeat's answer, and the device times the read as a worker times a heartbeat ([Measurement](#measurement)): its raw clock as the read starts, after its monotonic clock, and its monotonic clock to the answer. The coordinator's clock less the device's is then strictly between replied − answered − 1 and received − sent + 1 milliseconds, the negative of that one sample's bounds, and the offset is their midpoint, to the millisecond, a half taken away from zero, within its bound of either.

The device logs `enrollment_clock_offset` with `offset_milliseconds`, the coordinator's clock less its own, `bound_milliseconds` and `limit_milliseconds`: at info, or at warning when it stops. It stops only when the offset is certainly further than its limit either way, the whole sample past it, so a slow read, which widens the sample, never stops it. It then ends the enrollment, `enrollment_failed` with the reason `clock_offset_exceeded`, having sent nothing: the token is not used, and its bundle, if it is still at hand, enrolls once the clock is set right, until the token expires. The limit is:

| Device | Limit |
|---|---|
| A worker | its `clock_offset_refuse_milliseconds` ([The worker](#the-worker)) |
| The coordinator | its own `clock_offset_refuse_milliseconds` ([Limits](#limits)). It reads its own clock on both sides, so it measures about 0, and logs it all the same |
| An operator device | `cerebryte enroll --clock-offset-limit-seconds`, 5 by default, 2 to 120 ([cli.md](../cli.md#enrollment)) |

An answer without `clock`, or with times no offset fits, measures nothing: the device logs `enrollment_clock_unmeasured` at info, with `reason` `absent` or `impossible`, and the enrollment goes on. While the coordinator's clock refuses work it answers the read 503, as it answers every operation but `getHealth`, and the device waits within the token's window ([In the coordinator and the worker](#in-the-coordinator-and-the-worker)). The answer is not signed, on loopback or beyond it. Before it holds a roster, the device has no key of the coordinator's to check a signature by, and the authority's key is not the coordinator's to use. A party on the path between the device and the coordinator, on the local network once the listener is beyond loopback, can therefore forge the times or hold the answer back, and so make the device stop, or go on, as it chooses. This is an accepted risk, and narrow. A device made to stop has sent nothing: the token is not used, and the bundle enrolls on a path the party is not on until the token expires. A device made to go on signs its request with its own time, which the coordinator and the authority judge as ever, within the 120 s tolerance ([signed-object.md](signed-object.md#verification)). So forged times can deny an enrollment, as dropping its traffic can, and get through none that those checks would refuse. The vectors are in [`spec/vectors/clock-offset.json`](../../spec/vectors/clock-offset.json), under `enrollments`.

## Sessions

A client's session handshake also shows the coordinator's clock against the client's ([session.md](session.md#the-client)). The client reads its clock, in whole milliseconds, before it signs the hello, after its monotonic clock, and times the handshake on its monotonic clock to its check of the accept, rounded up to the millisecond. The coordinator read its clock for the accept's `issued_at`, in whole seconds, somewhere in between, so its clock less the client's is strictly more than `issued_at` × 1000 − hello − 1 − elapsed and strictly less than `issued_at` × 1000 + 1000 − hello, in milliseconds. The offset is the midpoint of those bounds to the nearest second, a half taken up, and its bound the whole seconds, rounded up, from it to the further of the two: at least 1, since `issued_at` is a whole second, and more for a handshake that took longer. A step of the client's clock during the handshake moves neither.

The client logs both in `session_opened`, `clock_offset_seconds` and `clock_offset_bound_seconds`, `whoami` prints them, and every command that opens a session warns on standard error when the offset is further than `--clock-offset-warning-seconds` ([cli.md](../cli.md#sessions)). The accept is signed, so the time is the coordinator's word. The vectors are in [`spec/vectors/clock-offset.json`](../../spec/vectors/clock-offset.json), under `sessions`.

## Event log

`clock_events` is append-only. Each entry has the raw clock (`at`), the mark after it (`high_water`), and:

| `event` | Also |
|---|---|
| `started` | `to_state`; `seconds`, the system clock less the stored mark, absent when no mark was stored or seeded |
| `state_changed` | `from_state`, `to_state`; `seconds`, how far the system clock is behind the mark |
| `stepped_forward` | `seconds`, the size of the step, the most it may have been with each reading's uncertainty counted |
| `reset_applied` | `from_state` (`behind`), `to_state` (`quarantined`), `replaced_high_water`, `reset_object`, `reset_hash` |
| `quarantine_completed` | `from_state` (`quarantined`), `to_state` |
| `start_unconfirmed` | `seconds`, how far the system clock is ahead of the stored mark at a start that cannot tell a step from time that passed ([Forward steps](#forward-steps)) |
| `restored` | `seconds`, how far the restore raised the mark above the snapshot's ([The mark](#the-mark)) |
| `drift_detected` | `seconds`, how far the mark had crept ahead of the monotonic clock ([Creeping steps](#creeping-steps)) |
| `step_vetoed` | `seconds`, how far the system clock is ahead of the old timeline when a settled step is not adopted ([Limits](#the-worker)) |

The kinds are a closed list, checked by the database, so a mistaken write is refused. `step_vetoed` was in it before anything wrote it, because widening it later would mean rebuilding an append-only table.

## Settings

Each is refused outside its range before the guard starts.

| Setting | Default | Range |
|---|---|---|
| `clock_backwards_limit_seconds` | 5 | 1 to 60 |
| `clock_step_settle_seconds` | 120 | 30 to 3 600 |
| `clock_drift_drain_ppm` | 500 | 100 to 1 000 |
| `clock_read_spread_milliseconds` | 10 | 1 to 250 |

The backwards limit's range stays under the 120 s tolerance, so no setting can loosen what the protocol accepts. The drain's range keeps it above a clock oscillator's own error, tens of parts per million, which a Darwin node's monotonic clock shows against a disciplined system clock, and low enough that a day's undetected creep, 86 s at 1 000, stays under that tolerance. The spread limit's range keeps it at most half the least backwards limit ([One sample](#one-sample)). Its default is far more than reading the clocks takes, microseconds, and a five-hundredth of the default backwards limit.
