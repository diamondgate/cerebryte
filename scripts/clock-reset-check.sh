#!/usr/bin/env bash
# Development only: checks clock resets end to end on real processes of a debug build, on this Mac, in a throwaway
# development fleet. Clock faults are injected with the debug-only --clock-offset-seconds, and a running worker's
# clock is stepped with the debug-only --clock-offset-file; the system clock is never changed. See
# docs/operations.md, "Checking clock resets end to end".
#
# Usage: scripts/clock-reset-check.sh [work directory]
#   The work directory must not exist; by default a new one under $TMPDIR. It is kept, with every process's log.
#   CEREBRYTE_CHECK_PORT sets the coordinator's port (default 23740); the next two serve its and the worker's
#   metrics.
set -euo pipefail

repo_root="$(git -C "$(dirname "$0")" rev-parse --show-toplevel)"
port="${CEREBRYTE_CHECK_PORT:-23740}"
coordinator_scrape="127.0.0.1:$((port + 1))"
worker_scrape="127.0.0.1:$((port + 2))"
url="http://127.0.0.1:$port"
ahead=3600
settle=30
# Under the 120 s freshness tolerance, so the coordinator takes the worker's heartbeats signed this far ahead, and
# under the worker's widest refuse limit, 60 s, so the worker agrees to its own step.
worker_ahead=50
# Past the 240 s a heartbeat stays fresh, and past the 120 s tolerance ahead: the running worker's steps, in
# milliseconds, which have every heartbeat refused for its time.
step_back=-300000
step_ahead=150000

umask 077
if [[ $# -gt 0 ]]; then
  mkdir -m 700 "$1"
  work="$(cd "$1" && pwd -P)"
else
  work="$(cd "$(mktemp -d "${TMPDIR:-/tmp}/cerebryte-clock-check.XXXXXX")" && pwd -P)"
fi
fleet="$work/fleet"
coordinator_state="$work/coordinator"
worker_state="$work/worker"
device_state="$work/device"
mkdir -m 700 "$coordinator_state" "$worker_state"

say() { printf 'clock-reset-check: %s\n' "$*"; }
fail() {
  printf 'clock-reset-check: FAILED: %s\nclock-reset-check: logs are in %s\n' "$*" "$work" >&2
  exit 1
}

# Every process this script started and has not yet seen end, by PID; only these are ever stopped.
started=""

forget() {
  local pid kept=""
  for pid in $started; do [[ $pid == "$1" ]] || kept="$kept $pid"; done
  started=$kept
}

# Starts a command in the background, reading what launch reads, with its output in file $1, and keeps its PID in
# $launched. Each line of pids is a PID, its program and its subcommand, separated by tabs.
launch() {
  local output=$1
  shift
  "$@" <&0 >"$output" 2>&1 &
  launched=$!
  started="$started $launched"
  printf '%s\t%s\t%s\n' "$launched" "$1" "${2:-}" >>"$work/pids"
}

# Whether PID $1 is still the process launch started under it: a child of this script running the program pids
# records for it, not a process that took the PID once it had ended.
still_ours() {
  local program parent command
  program="$(awk -F'\t' -v pid="$1" '$1 == pid { program = $2 } END { print program }' "$work/pids")"
  read -r parent command < <(ps -p "$1" -o ppid= -o command= 2>/dev/null) || return 1
  [[ -n $program && $parent == "$$" && $command == "$program "* ]]
}

# Stops one process this script started, if it still runs: SIGTERM, then SIGKILL if it has not exited within 30 s.
stop() {
  local pid=$1 deadline=$((SECONDS + 30))
  if still_ours "$pid"; then
    kill -TERM "$pid" 2>/dev/null || true
    while still_ours "$pid"; do
      if ((SECONDS >= deadline)); then
        kill -KILL "$pid" 2>/dev/null || true
        break
      fi
      sleep 1
    done
    wait "$pid" 2>/dev/null || true
  fi
  forget "$pid"
}

# Waits at most $2 seconds for process $1, which this script started, to end, and returns its status; one still
# running then is stopped, and 124 returned.
await() {
  local pid=$1 deadline=$((SECONDS + $2)) status=0
  while kill -0 "$pid" 2>/dev/null; do
    if ((SECONDS >= deadline)); then
      stop "$pid"
      return 124
    fi
    sleep 1
  done
  wait "$pid" || status=$?
  forget "$pid"
  return "$status"
}

# Runs a command for at most $1 seconds, its output in file $2.
bounded() {
  local limit=$1
  shift
  launch "$@"
  await "$launched" "$limit"
}

stop_all() {
  local pid
  for pid in $started; do stop "$pid"; done
}
trap stop_all EXIT
trap 'exit 130' INT TERM

# Runs the command after it until it succeeds, once a second, for at most $1 seconds.
wait_until() {
  local deadline=$((SECONDS + $1))
  shift
  until "$@"; do
    ((SECONDS < deadline)) || return 1
    sleep 1
  done
}

# Whether log $1 has a line for event $2 with every field=value after it.
logged() {
  local file=$1 event=$2 field line
  shift 2
  while IFS= read -r line; do
    for field in "$@"; do [[ " $line " == *" $field "* ]] || continue 2; done
    return 0
  done < <(grep -E " $event\$" "$file" 2>/dev/null)
  return 1
}

# The number of the first line of log $1 for event $2 with every field=value after it, or nothing.
line_of() {
  local file=$1 event=$2 field number line
  shift 2
  while IFS=: read -r number line; do
    for field in "$@"; do [[ " $line " == *" $field "* ]] || continue 2; done
    echo "$number"
    return 0
  done < <(grep -nE " $event\$" "$file" 2>/dev/null)
}

# Whether log $1 has a line after line $2 for event $3 with every field=value after it.
logged_after() {
  local file=$1 after=$2 event=$3 field number line
  shift 3
  while IFS=: read -r number line; do
    ((number > after)) || continue
    for field in "$@"; do [[ " $line " == *" $field "* ]] || continue 2; done
    return 0
  done < <(grep -nE " $event\$" "$file" 2>/dev/null)
  return 1
}

# The number of lines in log $1 so far: what logged_after looks past.
lines_of() { wc -l <"$1" | tr -d ' '; }

# Sets variable $1 to the value of field $4 in the last line of log $2 for event $3; fails the check if there is
# none.
field_of() {
  local value
  value="$({ grep -E " $3\$" "$2" || true; } | tail -1 | tr ' ' '\n' | sed -n "s/^$4=//p" | tail -1)"
  [[ -n $value ]] || fail "no $4 in the last $3 of $2"
  printf -v "$1" '%s' "$value"
}

# Whether the JSON answer in file $1 has member $2 with the string value $3.
answered() { grep -Eq "^ *\"$2\" *: *\"$3\",?\$" "$1"; }

# Every request to a listener is bounded, so one that takes a connection but never answers cannot stall the check.
http() { curl --max-time 10 "$@"; }

say "building the debug executables"
swift build --package-path "$repo_root" >"$work/build.log" 2>&1 || fail "the build failed; see build.log"
bin="$(swift build --package-path "$repo_root" --show-bin-path)"
dev() { "$bin/cerebryte-dev" "$@"; }
device=(--state-directory "$device_state" --coordinator "$url")
http -fs -o /dev/null "$url/health" && fail "something already answers on port $port; set CEREBRYTE_CHECK_PORT"

coordinator_pid=""
coordinator_starts=0
# Starts the coordinator, at the offset $1, logging to coordinator-<n>.log.
start_coordinator() {
  coordinator_starts=$((coordinator_starts + 1))
  coordinator_log="$work/coordinator-$coordinator_starts.log"
  launch "$coordinator_log" "$bin/cerebryte-coordinator" serve --state-dir "$coordinator_state" --port "$port" \
    --metrics-listen "$coordinator_scrape" --clock-step-settle-seconds "$settle" --clock-offset-seconds "$1" \
    </dev/null
  coordinator_pid=$launched
  wait_until 60 http -fs -o /dev/null "$url/health" || fail "the coordinator did not answer its health check"
  kill -0 "$coordinator_pid" 2>/dev/null || fail "the coordinator stopped; see $coordinator_log"
}

worker_pid=""
worker_starts=0
# Starts the worker, at the offset $1 and with any options after it, logging to worker-<n>.log. Its waits after a
# refusal for its clock are kept short, so it is back soon after the coordinator's clock is.
start_worker() {
  worker_starts=$((worker_starts + 1))
  worker_log="$work/worker-$worker_starts.log"
  launch "$worker_log" "$bin/cerebryte-worker" run --state-dir "$worker_state" --coordinator "$url" \
    --metrics-listen "$worker_scrape" --clock-step-settle-seconds "$settle" --clock-skew-backoff-floor-seconds 10 \
    --clock-skew-backoff-cap-seconds 60 --clock-offset-seconds "$1" "${@:2}" </dev/null
  worker_pid=$launched
}

# The words an enrolling side printed in file $1, and its request id.
request_of() { sed -n 's/^Request \([0-9a-f-]*\) is waiting.*/\1/p' "$1" | head -1; }
last_six_of() { grep -E '^  [a-z]+( +[a-z]+){11} *$' "$1" | head -1 | awk '{ print $7, $8, $9, $10, $11, $12 }'; }
first_six_of() { grep -E '^  [a-z]+( +[a-z]+){11} *$' "$1" | head -1 | awk '{ print $1, $2, $3, $4, $5, $6 }'; }

# Approves the request the enrolling side printed in file $1, once the authority shows the same first six words.
approve() {
  local printed=$1 request pending
  request="$(request_of "$printed")"
  [[ -n $request ]] || fail "no request in $printed"
  pending="$work/pending-$request.txt"
  dev enrollment pending --dir "$fleet" --send --coordinator "$url" >"$pending" 2>&1 ||
    fail "enrollment pending failed; see $pending"
  local shown
  shown="$(grep -A12 "^Request $request" "$pending" | sed -n 's/^  Words: *//p' |
    awk '{ print $1, $2, $3, $4, $5, $6 }')"
  [[ $shown == "$(first_six_of "$printed")" ]] || fail "the authority's words for $request do not match"
  last_six_of "$printed" | dev enrollment approve --dir "$fleet" --request "$request" --send --coordinator "$url" \
    >"$work/approve-$request.txt" 2>&1 || fail "approving $request failed; see approve-$request.txt"
}

# Signs a new checkpoint for the newest roster and publishes it.
publish_checkpoint() {
  local newest checkpoint
  newest="$(ls "$fleet" | sed -n 's/^roster-\([0-9]*\)\.cbo$/\1/p' | sort -n | tail -1)"
  checkpoint="$fleet/checkpoint-$newest-at-$SECONDS.cbo"
  dev checkpoint sign --dir "$fleet" --roster "$fleet/roster-$newest.cbo" --output "$checkpoint" >/dev/null
  http -fsS -o /dev/null -X PUT -H 'Content-Type: application/vnd.cerebryte.signed-object' \
    --data-binary @"$checkpoint" "$url/roster/checkpoint" ||
    fail "the coordinator refused a new checkpoint"
}

# Submits a job that runs for $2 seconds, 1 by default, and waits for it in the background, keeping its PID in
# $job_pid.
submit_job() {
  local run=${2:-1}
  launch "$work/job-$1.txt" "$bin/cerebryte" submit "${device[@]}" --run-seconds "$run" \
    --max-runtime-seconds $((run + 60)) --exit-code 0 --wait --verbose </dev/null
  job_pid=$launched
}

# Waits at most $2 seconds, 180 by default, for the job submitted as $1 to succeed.
job_succeeded() {
  await "$job_pid" "${2:-180}" || fail "the job ($1) did not end in time, or was refused; see job-$1.txt"
  grep -q '^state: succeeded ' "$work/job-$1.txt" || fail "the job ($1) did not succeed; see job-$1.txt"
}

# Submits a short job and waits at most 180 s for it to succeed.
job_succeeds() {
  submit_job "$1"
  job_succeeded "$1"
}

# Whether the job submitted as $1 is still waiting.
waiting() { kill -0 "$job_pid" 2>/dev/null; }

# Whether the worker's offer of the job submitted as $1 came after line $2 of its log.
offered_after() {
  local job offered
  job="$(sed -n 's/^job_id: //p' "$work/job-$1.txt" | head -1)"
  offered="$(line_of "$worker_log" offer_admitted "job_id=$job")"
  [[ -n $job && -n $offered ]] && ((offered > $2))
}

# The scrape token is read here only to pass it to curl through a file descriptor, never on the command line.
scrape() {
  http -fsS -H @<(printf 'Authorization: Bearer %s\n' "$(cat "$1/metrics-scrape-token")") "http://$2/metrics"
}

# Whether the worker, once it has run until $SECONDS reaches $1, is still behind its mark.
still_behind() {
  ((SECONDS >= $1)) || return 1
  scrape "$worker_state" "$worker_scrape" | grep -qE '^cerebryte_clock_state\{.*state="behind".*\} 1'
}

say "making a development fleet in $work"
dev fleet init --dir "$fleet" --coordinator-state-dir "$coordinator_state" >"$work/fleet-init.txt"
start_coordinator 0
for object in roster-1 checkpoint-1; do
  endpoint=/roster
  [[ $object == checkpoint-1 ]] && endpoint=/roster/checkpoint
  http -fsS -o /dev/null -X PUT -H 'Content-Type: application/vnd.cerebryte.signed-object' \
    --data-binary @"$fleet/$object.cbo" "$url$endpoint" || fail "the coordinator refused $object"
done
dev enrollment prekey --dir "$fleet" --send --coordinator "$url" >"$work/prekey.txt" 2>&1

say "enrolling the coordinator"
dev enrollment token --dir "$fleet" --id coordinator-1 --role coordinator --send --coordinator "$url" 2>/dev/null |
  "$bin/cerebryte-coordinator" enroll --state-dir "$coordinator_state" --bundle - --node-id coordinator-1 \
    --software-key >"$work/enroll-coordinator.txt" 2>&1 || fail "the coordinator's enrollment failed"
approve "$work/enroll-coordinator.txt"
wait_until 30 logged "$coordinator_log" enrollment_completed || fail "the coordinator did not complete enrollment"

say "enrolling a worker"
start_worker 0
dev enrollment token --dir "$fleet" --id mac-1 --label macos --send --coordinator "$url" 2>/dev/null |
  "$bin/cerebryte-worker" enroll --state-dir "$worker_state" --bundle - --node-id mac-1 --software-key \
    >"$work/enroll-worker.txt" 2>&1 || fail "the worker's enrollment failed"
approve "$work/enroll-worker.txt"
wait_until 60 logged "$worker_log" prekey_published || fail "the worker did not publish its prekey"

say "enrolling an operator device"
launch "$work/enroll-device.txt" "$bin/cerebryte" enroll "${device[@]}" --bundle - --id laptop-1 --software-key \
  < <(dev enrollment token --dir "$fleet" --kind operator-device --id laptop-1 --tier routine --send \
    --coordinator "$url" 2>/dev/null)
device_enroll=$launched
wait_until 60 grep -q '^Request ' "$work/enroll-device.txt" || fail "the device printed no words"
approve "$work/enroll-device.txt"
await "$device_enroll" 60 || fail "the device's enrollment failed; see enroll-device.txt"
job_succeeds before

# The coordinator judges each heartbeat's own time against its offset limits, and refuses a worker work once three
# in a row are past its refuse limit, 5 s; the worker's own estimate vetoes a step past its refuse limit.
say "the worker's clock steps 8 s ahead: it vetoes the step, the coordinator refuses it work, and no job is offered"
stop "$worker_pid"
seen="$(lines_of "$coordinator_log")"
start_worker 8
wait_until 30 logged "$worker_log" clock_gap_at_start state=unconfirmed ||
  fail "the worker did not start unconfirmed"
logged "$worker_log" clock_stepped_forward cause=step || fail "the worker logged no clock_stepped_forward"
submit_job step-ahead
wait_until $((settle + 60)) logged "$worker_log" clock_step_vetoed || fail "the worker did not veto its step"
wait_until 90 logged_after "$coordinator_log" "$seen" node_clock_standing_changed node_id=mac-1 to=refused ||
  fail "the coordinator did not refuse the worker"
logged_after "$coordinator_log" "$seen" clock_offset_refused node_id=mac-1 alert=true ||
  fail "the coordinator raised no clock_offset_refused"
scrape "$coordinator_state" "$coordinator_scrape" |
  grep -qE '^cerebryte_node_clock_standing\{.*node="mac-1".*standing="refused".*\} 1' ||
  fail "the coordinator's scrape does not show the worker refused"
wait_until 30 logged "$worker_log" clock_offset_refused alert=true ||
  fail "the worker raised no clock_offset_refused for the coordinator's standing"
logged "$worker_log" clock_state_changed from=unconfirmed && fail "the worker adopted its step"
logged "$worker_log" offer_admitted && fail "the worker was offered a job while refused"
waiting || fail "the job (step-ahead) ended while the worker was refused; see job-step-ahead.txt"

# A clock set back has its heartbeats refused as older than the last one taken, stale_heartbeat, until it passes
# that one.
say "the worker's clock is set right: its mark never moved, the coordinator takes it back, and the job runs"
stop "$worker_pid"
seen="$(lines_of "$coordinator_log")"
start_worker 0
wait_until 30 logged "$worker_log" clock_gap_at_start || fail "the worker did not start"
if ! logged "$worker_log" clock_gap_at_start state=ok; then
  wait_until 60 logged "$worker_log" clock_state_changed to=ok || fail "the worker did not catch up its mark"
fi
wait_until 120 logged_after "$coordinator_log" "$seen" node_clock_standing_changed node_id=mac-1 from=refused \
  to=ok || fail "the coordinator did not take the worker back"
job_succeeded step-ahead
logged "$worker_log" heartbeat_refused reason=stale_heartbeat ||
  fail "the coordinator did not refuse the worker's heartbeats signed before its last"

say "the worker's clock is set 30 s behind: the coordinator refuses it work, and it claims nothing"
stop "$worker_pid"
seen="$(lines_of "$coordinator_log")"
start_worker -30
wait_until 30 logged "$worker_log" clock_gap_at_start state=behind || fail "the worker did not start behind"
behind_since=$SECONDS
submit_job behind
wait_until 40 still_behind $((behind_since + 20)) || fail "the worker was not still behind 20 s on"
wait_until 90 logged "$worker_log" clock_state_changed from=behind || fail "the worker did not catch up its mark"
wait_until 30 logged "$worker_log" clock_state_changed to=ok || fail "the worker did not return to ok"
logged "$worker_log" heartbeat_refused reason=stale_heartbeat ||
  fail "the coordinator did not refuse the worker's heartbeats signed before its last"
# Behind a mark at or past its last heartbeat taken, each of them still counts toward its liveness.
logged_after "$coordinator_log" "$seen" node_heartbeat_credited node_id=mac-1 ||
  fail "the coordinator did not count the worker's heartbeats signed behind its mark toward its liveness"
wait_until 90 logged_after "$coordinator_log" "$seen" node_clock_standing_changed node_id=mac-1 to=refused ||
  fail "the coordinator did not refuse the worker"
wait_until 30 logged "$worker_log" clock_unmeasured || fail "the worker did not hold its claims for its clock"
logged "$worker_log" offer_admitted && fail "the worker was offered a job 30 s behind"
waiting || fail "the job (behind) ended while the worker was 30 s behind; see job-behind.txt"

say "the worker's clock is corrected: 30 s ahead of its mark, it agrees with the coordinator and settles once more"
stop "$worker_pid"
seen="$(lines_of "$coordinator_log")"
start_worker 0
wait_until 30 logged "$worker_log" clock_gap_at_start state=unconfirmed ||
  fail "the worker did not start unconfirmed"
wait_until $((settle + 60)) logged "$worker_log" clock_state_changed from=unconfirmed to=ok ||
  fail "the worker's correction did not settle"
logged "$worker_log" clock_step_vetoed && fail "the worker vetoed a step its estimate agreed with"
wait_until 120 logged_after "$coordinator_log" "$seen" node_clock_standing_changed node_id=mac-1 from=refused \
  to=ok || fail "the coordinator did not take the worker back"
job_succeeded behind
offered_after behind 0 || fail "the job (behind) was not offered to the corrected worker"

say "the coordinator's clock runs $ahead s ahead until its mark follows"
stop "$coordinator_pid"
start_coordinator "$ahead"
wait_until $((settle + 60)) logged "$coordinator_log" clock_state_changed to=ok ||
  fail "the coordinator's clock did not settle ahead"
stop "$coordinator_pid"

say "the coordinator's clock is corrected: it is behind its mark"
start_coordinator 0
wait_until 30 logged "$coordinator_log" clock_gap_at_start state=behind || fail "the coordinator did not start behind"
field_of high_water "$coordinator_log" clock_gap_at_start high_water
status="$(http -sS -o "$work/behind-answer.json" -w '%{http_code}' "$url/sessions/responder")"
[[ $status == 503 ]] && answered "$work/behind-answer.json" reason clock_behind ||
  fail "the coordinator answered $status, not 503 clock_behind"
scrape "$coordinator_state" "$coordinator_scrape" |
  grep -E '^cerebryte_clock_state\{.*state="behind".*\} 1' >/dev/null ||
  fail "the coordinator's scrape does not show it behind"
bounded 60 "$work/whoami-behind.txt" "$bin/cerebryte" whoami "${device[@]}" </dev/null &&
  fail "a session opened while the coordinator was behind"

say "a reset naming another mark is refused"
dev clock reset --dir "$fleet" --node coordinator-1 --replaces $((high_water - 1)) --reason "local clock reset check" \
  --output "$fleet/clock-reset-coordinator-wrong-mark.cbo" --send --coordinator "$url" \
  >"$work/reset-wrong-mark.txt" 2>&1 &&
  fail "the coordinator applied a reset naming another mark"
answered "$work/reset-wrong-mark.txt" reason mark_mismatch || fail "the coordinator did not refuse it as mark_mismatch"

say "a reset of the coordinator's mark, $high_water"
dev clock reset --dir "$fleet" --node coordinator-1 --replaces "$high_water" --reason "local clock reset check" \
  --output "$fleet/clock-reset-coordinator.cbo" --send --coordinator "$url" >"$work/reset-coordinator.txt" 2>&1 ||
  fail "the coordinator refused its reset; see reset-coordinator.txt"
answered "$work/reset-coordinator.txt" outcome applied || fail "the coordinator did not apply its reset"
wait_until 30 logged "$coordinator_log" clock_reset_applied "replaced_high_water=$high_water" ||
  fail "the coordinator logged no clock_reset_applied"
wait_until 30 logged "$coordinator_log" clock_state_changed from=quarantined to=ok ||
  fail "the coordinator did not complete its quarantine"
publish_checkpoint
job_succeeds after-coordinator-reset
grep -q '^info session_opened ' "$work/job-after-coordinator-reset.txt" || fail "the device opened no new session"

say "the worker's clock runs $worker_ahead s ahead, within a refuse limit of 60 s, until its mark follows"
stop "$worker_pid"
seen="$(lines_of "$coordinator_log")"
start_worker "$worker_ahead" --clock-offset-refuse-milliseconds 60000
wait_until $((settle + 60)) logged "$worker_log" clock_state_changed from=unconfirmed to=ok ||
  fail "the worker's clock did not settle ahead"
wait_until 90 logged_after "$coordinator_log" "$seen" node_clock_standing_changed node_id=mac-1 to=refused ||
  fail "the coordinator did not refuse the worker"
stop "$worker_pid"

say "the worker's clock is corrected: it is behind its mark"
start_worker 0
wait_until 30 logged "$worker_log" clock_gap_at_start state=behind || fail "the worker did not start behind"
field_of high_water "$worker_log" clock_gap_at_start high_water

say "a reset of the worker's mark, $high_water, relayed by the coordinator"
dev clock reset --dir "$fleet" --node mac-1 --replaces "$high_water" --reason "local clock reset check" \
  --output "$fleet/clock-reset-mac-1.cbo" --send --coordinator "$url" >"$work/reset-worker.txt" 2>&1 ||
  fail "the coordinator refused the worker's reset; see reset-worker.txt"
answered "$work/reset-worker.txt" outcome held || fail "the coordinator did not hold the worker's reset"
wait_until 60 logged "$worker_log" clock_state_changed from=quarantined to=ok ||
  fail "the worker did not apply its reset and complete its quarantine"
logged "$worker_log" clock_reset_applied "replaced_high_water=$high_water" ||
  fail "the worker logged no clock_reset_applied"
logged "$worker_log" prekey_deleted cause=clock_reset || fail "the worker's quarantine deleted no prekey"
wait_until 60 logged "$worker_log" prekey_published || fail "the worker did not publish a new prekey"
publish_checkpoint
wait_until 120 logged_after "$coordinator_log" "$seen" node_clock_standing_changed node_id=mac-1 from=refused \
  to=ok || fail "the coordinator did not take the worker back"
job_succeeds after-worker-reset

# The running worker's clock is stepped by the offset file, which it reads again once a second: every heartbeat it
# signs is refused for its time, expired when set back further than a heartbeat stays fresh, not_yet_valid when
# ahead past the tolerance. Each comes in a recent frame of its own session, so the coordinator counts it toward the
# node's liveness alone: the node is not lost past the lost window, and its attempt runs on.
offset_file="$work/clock-offset"
# Written whole, then moved into place, so the worker never reads half an offset.
set_offset() {
  printf '%s\n' "$1" >"$offset_file.new"
  mv "$offset_file.new" "$offset_file"
}

# Whether the coordinator's scrape shows the worker's node alive. The scrape is read whole first, so grep stopping
# early cannot fail it.
node_alive() {
  grep -qE '^cerebryte_nodes\{.*liveness="alive".*\} 1' <<<"$(scrape "$coordinator_state" "$coordinator_scrape")"
}

# Steps the running worker's clock by $1 milliseconds, its heartbeats refused for $2, and checks that the node
# stays alive past the lost window, raises node_liveness_credited, and is taken again once the clock is right.
step_running_worker() {
  local seen worker_seen
  seen="$(lines_of "$coordinator_log")"
  worker_seen="$(lines_of "$worker_log")"
  set_offset "$1"
  wait_until 30 logged_after "$worker_log" "$worker_seen" clock_offset_file_read "offset_milliseconds=$1" ||
    fail "the worker did not read its new offset"
  wait_until 60 logged_after "$coordinator_log" "$seen" node_heartbeat_credited node_id=mac-1 basis=session \
    "reason=$2" || fail "the coordinator did not count the worker's heartbeats refused $2 toward its liveness"
  # Past the 180 s lost window since the last heartbeat taken: the node would be lost but for the credits.
  wait_until 260 logged_after "$coordinator_log" "$seen" node_liveness_credited node_id=mac-1 alert=true ||
    fail "the coordinator raised no node_liveness_credited"
  node_alive || fail "the node is not alive on its credits"
  waiting || fail "the long job ended while the worker's clock was stepped; see job-long.txt"
  logged_after "$worker_log" "$worker_seen" clock_skew_suspected "reason=$2" alert=true ||
    fail "the worker raised no clock_skew_suspected"
  logged_after "$worker_log" "$worker_seen" coordinator_unreachable &&
    fail "the worker raised coordinator_unreachable while the coordinator answered"
  set_offset 0
  wait_until 90 logged_after "$coordinator_log" "$seen" node_liveness_credited_cleared node_id=mac-1 \
    reason=heartbeat_taken || fail "the coordinator did not take the worker's heartbeats again"
  node_alive || fail "the node is not alive once its clock is right"
}

say "a running worker's clock steps $((-step_back / 1000)) s back, then $((step_ahead / 1000)) s ahead"
stop "$worker_pid"
set_offset 0
start_worker 0 --clock-offset-file "$offset_file"
wait_until 30 logged "$worker_log" clock_offset_file_read offset_milliseconds=0 ||
  fail "the worker did not read its offset file"
submit_job long 600
wait_until 120 offered_after long 0 || fail "the long job was not offered to the worker"
step_running_worker "$step_back" expired
step_running_worker "$step_ahead" not_yet_valid
job_succeeded long 400
if [[ "$(grep -c '^attempt ' "$work/job-long.txt")" != 1 ]] ||
  ! grep -q '^attempt 1: mac-1 succeeded' "$work/job-long.txt"; then
  fail "the long job did not succeed in its first attempt; see job-long.txt"
fi

stop_all
say "passed; logs are in $work"
