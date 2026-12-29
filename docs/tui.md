# The conversational client: `cerebryte tui`

Status: implemented at M0 for an enrolled operator device on a Mac, with one model provider, Anthropic.

`cerebryte tui` is a terminal chat for working with a fleet. You ask a question or for a change, a model picks the API operations that answer it, the client runs them under this device's enrolled identity, and the model answers in plain language. It is a client of the same control API as the [command-line client](cli.md), adds no endpoint and holds no authority: every change is a signed object that the verifiers check, exactly as for `submit` and `cancel`. How its parts fit together is in [architecture.md](architecture.md#clients-and-interfaces).

What it is not:

- It is not a way to do more than the CLI does. It reads fleet health, nodes, node metrics reports, this identity's jobs and the scheduling policy, submits a diagnostic job and cancels a job. It cannot submit any other kind of job, change the policy, the roster or an enrollment, act as a node, or read logs or secrets.
- It is not for scripts. It needs a terminal on both standard input and standard output, and takes no `--json`.
- Its answers are a model's account of what the tools returned. To check one, run the CLI command for it.

## Starting it

You need an enrolled operator device ([Getting started](getting-started.md#use-the-fleet-from-an-operator-device)) and a [credential](#credentials) for the provider.

```sh
cerebryte tui                # a new conversation
cerebryte tui --continue     # the conversation written to last
cerebryte tui --resume       # list the kept conversations, then /resume <n>
```

It takes `--state-directory`, `--coordinator`, `--verbose` and `--clock-offset-warning-seconds` ([cli.md](cli.md#options-every-command-takes)); `--continue` and `--resume` cannot be combined. Starting it opens no session with the coordinator. Each tool call opens the state directory and a session, and closes both after, so other `cerebryte` commands run beside it. When another command holds the directory, a read waits briefly and tries again before the model is told `state_directory_busy`; a change is tried once, and nothing is signed without the directory.

It reaches any coordinator the other commands can: one on this Mac, which is the default, or one on another Mac whose coordinator listens beyond loopback ([cli.md](cli.md#options-every-command-takes), [A listener's address](operations.md#a-listeners-address)). It opens the same encrypted session and makes the same roster checks as they do, so the address carries no authority.

It exits 0 when you quit, 2 when there is no terminal (or with `--continue` or `--resume` while transcripts are off), and 4 when the state directory or one of its [files](#files-in-the-state-directory) is not as it must be, or the directory stays busy while the client starts (`state_directory_busy`) ([cli.md](cli.md#exit-codes)). A failed tool call does not change the exit code.

Warnings, and with `--verbose` the info lines of the [client log](operations.md#client-log), are shown in the conversation, on lines starting with `!`. A status line under the input warns when the coordinator's clock is further from this one than `--clock-offset-warning-seconds`, and says when a route [fell back](#routes-and-models).

## Keys

| Key | Does |
|---|---|
| Enter | Sends the input |
| Alt+Enter (Option as Meta) | Starts a new line |
| Esc | Interrupts the running turn. At an approval card, it also declines the call |
| Ctrl-C | Clears the input. With the input empty, asks for a second Ctrl-C within 2 s, which quits. At a card, as Esc |
| Ctrl-D | With the input empty, quits; otherwise deletes forward |
| Ctrl-O | Shows the last tool call's arguments and how it ended |
| Up, Down | Walk what you sent in this run. It is not kept after you quit |
| Left, Right, Home, End, Ctrl-A, Ctrl-E | Move the cursor |
| Alt-B, Alt-F, Ctrl or Alt with Left or Right | Move by a word |
| Backspace, Delete, Ctrl-W, Ctrl-U, Ctrl-K | Delete a character, the word before, or to the start or end of the line |

While a turn runs you can type, and [slash commands](#slash-commands) still run, but a message is refused until the turn ends. A turn stops at 25 tool calls or 10 model requests, and says so.

**Interrupting** stops the turn. A change interrupted before its request left is not made. One interrupted after may have been carried out: the client says its outcome is unknown, and `cerebryte jobs` or `cerebryte status <job id>` shows what happened.

**Quitting** declines any call waiting for approval, interrupts the running turn and waits up to 15 s for it to end, so that a change in flight has its outcome on the screen and in the journal. If it does not end in time, the client says the outcome was not known.

## Slash commands

| Command | Does |
|---|---|
| `/help` | This list |
| `/permissions` | The rules in force, numbered, with where each comes from |
| `/permissions allow\|ask\|deny <tool>[(name=value,…)] [--session]` | Adds a rule to `tui-permissions.json`, or with `--session` to this conversation only |
| `/permissions remove <n>` | Removes rule `n` of the list. A built-in rule cannot be removed |
| `/model` | The routes, the conversation's marked `*` |
| `/model <route>` | Answers with that route from the next request |
| `/stats` | This run's route, the credential source that answered last, and its [metrics](#metrics) |
| `/clear` | Starts a new conversation. Session rules and a `/model` choice do not carry over; the old transcript stays |
| `/resume`, `/resume <n>` | Lists the kept conversations, newest first, then goes on with number `n` |
| `/quit` | Quits |

`/model <route>`, `/clear` and `/resume` are refused while a turn runs. Only lines you send are read as commands; nothing the model writes is.

## Tools

| Tool | API operations | Arguments | Changes state |
|---|---|---|---|
| `fleetHealth` | `getMetrics` | none | no |
| `listNodes` | `readDirectory`, `getMetrics` | none | no |
| `nodeReport` | `getNodeMetricsReport`, `readDirectory` | `node` | no |
| `listJobs` | `listJobs` | `state`, `band`, `limit`, `cursor`, all optional | no |
| `getJob` | `getJob`, `readDirectory` | `job_id` | no |
| `getPolicy` | `getSchedulingTuning` | none | no |
| `submitDiagnostic` | `readDirectory`, `submitJob` | `run_seconds`, `exit_code`, `max_runtime_seconds`, `memory_bytes`, `retry_safety`, `band`, all optional | yes |
| `cancelJob` | `cancelJob` | `job_id` | yes |

The arguments of `submitDiagnostic` mean what the options of [`submit`](cli.md#jobs) do, and have the same defaults. Node reports are shown only once their signature verifies, and job results are marked verified or not, as in the CLI. No tool calls an operation that happens only at the vault console, one the API marks with the `console` condition or the `vault-local` transport ([permissions.md](permissions.md#console-only-operations)).

## Permissions and approvals

These rules decide only whether the client asks you before it runs a tool. They add no authority: the fleet's [grants](permissions.md) are checked as for any command.

Without rules of yours, the six reads run without asking, and `submitDiagnostic` and `cancelJob` ask.

### Rules

A rule has an effect (`allow`, `ask` or `deny`), a tool and, optionally, argument values the call must have:

```text
/permissions deny submitDiagnostic(band=interactive)
/permissions allow cancelJob --session
```

A value is read as JSON where it parses as JSON (`exit_code=1` is a number), and as text otherwise (`band=interactive`). A value given this way cannot contain a comma. The same rules in `tui-permissions.json`:

```json
{"rules": [
  {"effect": "deny", "tool": "submitDiagnostic", "match": {"band": "interactive"}},
  {"effect": "ask", "tool": "getPolicy"}
]}
```

The client reads the file when it starts, and `/permissions` rewrites it. If something else changed it meanwhile, the client does not overwrite it: restart to pick up the change.

### Precedence

- When any rule of yours (file or session) matches a call, the built-in rules are ignored for it. So your `allow` lets `cancelJob` run without asking.
- Among your rules that match, `deny` beats `ask`, and `ask` beats `allow`. A file `ask` therefore still asks after you approve "for this session".
- A call that no rule matches runs if it is a read, and asks if it changes state.

### What rules are matched against

Rules see the call's own arguments as it would run, with defaults filled in, never anything looked up about the job or node they name. `submitDiagnostic` fills in all six of its arguments, so `deny submitDiagnostic(band=batch)` also covers a call that names no band.

Other tools fill in nothing. **A `deny` or `ask` rule on an optional argument does not match a call that leaves it out:** `deny listJobs(state=queued)` does not stop `listJobs` with no `state`, which returns queued jobs among the rest.

### What rules cannot change

- A tool whose authorization can require your presence (today `submitDiagnostic`) is never allowed without asking: an `allow` rule for it is refused, and its card offers no "for this session" choice.
- A rule must name a tool, its arguments and values that a call can have, and must not `allow` a tool that can require your presence. **A file holding a rule that breaks this is loaded, but none of its rules is in force, `deny` rules included,** and the client says so. The built-in rules then apply, with any session rules you add, so a change still goes to a prompt unless a session rule allows it. `/permissions remove` repairs the file.
- No tool reads or writes rules. Only you change them.
- An `allow` rule grants nothing. A change it lets run without asking is still refused when the roster does not grant it to this device, and the audit journal records the refusal.

### The approval card

A call that asks shows a card with the tool, its arguments (defaults marked), and for a change the operation it signs and the identity that signs it. It shows as many arguments as fit in its 12 rows of fields, then `… N more`; `s` shows all of them. Answer with one key:

| Key | Answer |
|---|---|
| `y` | Approve once |
| `a` | Approve for this session, with these arguments (not for `submitDiagnostic`) |
| `t` | Approve for this session, with any arguments (not for `submitDiagnostic`) |
| `n` | Decline; the model is told, and the turn goes on |
| `s` | Show the exact request, every argument in full, without answering |

Keys typed before the card appeared, or within 400 ms of it, are discarded. Enter, a paste, or several keys at once answer nothing. A card needs a terminal at least 40 columns wide; in a narrower one the call is declined. Session rules are kept in memory and end with the conversation.

## Routes and models

A route names a provider, a model and an effort, and optionally a `fallback` route. Without a routes file the client has:

| Route | Model | Effort | Fallback | Used for |
|---|---|---|---|---|
| `default` | `claude-opus-5-6` | `medium` | `quick` | the conversation |
| `quick` | `claude-haiku-5-5` | `low` | none | conversation titles (`summary`) |

`tui-models.json` in the state directory replaces both:

```json
{
  "routes": {
    "default": {"provider": "anthropic", "model": "claude-opus-5-6", "effort": "medium", "fallback": "quick"},
    "quick": {"provider": "anthropic", "model": "claude-haiku-5-5", "effort": "low"}
  },
  "use": {"conversation": "default", "summary": "quick"}
}
```

`use` must name a route for `conversation`; `summary` takes the conversation's when not named. The only provider is `anthropic`, names are 1 to 128 printable ASCII characters, and an unknown member, a missing route or a fallback loop is refused.

The fallback is tried when the provider is unreachable or overloaded, its rate limit is reached, or there is no credential, and only before any of the reply has arrived. The status line then says which route answered. A model that declines to answer is not such a failure.

## Credentials

The client takes the provider's credential from the first of these that has one:

1. The keychain item with service `cerebryte.provider.anthropic`, under your user name.
2. Your `ant` sign-in: the output of `ant auth print-credentials --access-token`.
3. `ANTHROPIC_API_KEY` in the environment.

A source that holds a credential but cannot give it ends the search, so a less preferred one is never used in its place. When the provider rejects a key or token, the client asks its sources once for another and resends the request. If the replacement is rejected too, the turn fails. A rejected value is never sent again while the client runs, whichever source gives it.

### The keychain

```sh
cerebryte tui credentials set anthropic     # reads the key from a prompt that does not echo
cerebryte tui credentials unset anthropic
```

The key is never taken as an argument, and an unexpected argument is refused without being repeated. `set` needs a terminal, and replaces a key already stored by removing it and adding the new one.

This is the file-based login keychain. The client names no keychain, so a new item goes to your default keychain (the login keychain unless you changed it), and reading and removing follow your keychain search list.

macOS ties an item's access list to the program that stored it. **After each rebuild of an unsigned build, its signature changes and macOS asks again** to allow access. If you refuse, the client moves on to the next source. Running `credentials set` again stores the item for the new build.

### `ant`

`ant` is the first executable of that name in an absolute directory of `PATH`. It runs with no standard input and its standard error discarded, in a process group of its own, with only these variables, when set: `PATH`, `HOME`, `XDG_CONFIG_HOME`, `ANTHROPIC_PROFILE`, `HTTPS_PROXY`, `HTTP_PROXY`, `NO_PROXY`, `https_proxy`, `http_proxy` and `no_proxy`. It has 10 s to answer. One that is signed out or does not answer in time is passed over; one that fails after printing something, or prints anything but a single token, ends the search. The token is kept in memory until the client discards it after a rejection.

`ant` does not get the terminal: if it tried to read it, change its settings, or write to it while the terminal's `TOSTOP` setting is on, it would be stopped until its 10 s were up. A closed terminal does not reach it directly: when a hangup, `SIGTERM` or `SIGINT` ends the client, as when you close the terminal window, the client kills `ant`'s process group first.

When `ant` is stopped for taking too long, or because you interrupted, its process group and the processes below it in the process tree are stopped (`SIGSTOP`) and killed (`SIGKILL`) with it, and the client stops reading its output at once. A process among them in the client's own process group, which one of them could have joined, is only killed, never stopped. The group's kill reaches a process that is no longer below `ant`, such as one whose parent had already exited, or one that a double fork started in the background. It is repeated a millisecond apart until, twice in a row, it reaches no process and nothing in the group is left running: for 500 ms at most, and once more after that. A process that was stopped, or that a kill reached, runs none of its own code again, but a fork it had under way still completes, and on macOS the new process joins the group after the kill went through it: a later kill reaches it. That makes it unlikely that anything started in the group outlives the kill, but does not rule it out, as the system lists a group's members before it signals them: a member forking as the group is listed, and gone by the time it would be signaled, leaves a kill that reaches nothing while its new process runs on. The second round in a row is there for that process, which is in the group by then. Once `ant` has exited, the client goes on killing its group in the background in the same way: for at least 300 ms, as a fork under way can add a process to the group well after the kill, and for up to 3 s while a kill still reaches a process or finds one left. When processes are still left in the group after that, such as one that cannot be signaled, as another user's, one started again each time a kill reaches it, or one killed but not yet exited on a Mac too busy to run it, the client logs `tui_ant_left_running` once, with how many are left ([operations.md](operations.md#the-conversational-client)), and kills the group again as it quits. All but the last run on. An interrupt waits for the kill, which takes up to about half a second once `ant`'s processes are found, and longer on a heavily loaded Mac. If `ant` cannot be killed (for example, stuck in a hung file system), an interrupt or a time-out gives up about 5 s after the kill and logs `tui_ant_not_exited` ([operations.md](operations.md#the-conversational-client)), so a lookup of an `ant` stuck from the start ends after about 15.5 s: its 10 s, the kill's half second and the 5 s. The client keeps `ant`'s process group, but does not kill it again until `ant` exits or the client quits; the quit still kills what it can. Once `ant` has exited, the next lookup hands the group to the kills in the background. Anything still left in `ant`'s group is then finished off in the background, for up to 3 s more, and the client logs `tui_ant_left_running` if it can't be.

Once a stopped `ant` has exited, and before the client collects its exit status, the kills of its process group are repeated in the background, as above: for at least 300 ms, and up to 3 s.

When `ant` exits on its own, what it left running in its process group is not stopped then, so that a process it left to finish something, such as saving a renewed sign-in, can finish. The client leaves `ant`'s exit status uncollected: `ant` stays a zombie, shown as `<defunct>`, which keeps its number, and so its group's, from being given to another process. The client kills the group as it ends: when you quit, or when a hangup, `SIGTERM` or `SIGINT` ends it. It kills all of `ant`'s groups together as an interrupt kills one, repeating the kill until, twice in a row, it reaches no process and nothing is left in any of them, so that a process still being started, or forked, as its group is killed is killed too. These kills run at the highest quality of service, so that a busy Mac runs them ahead of what they kill. A Ctrl-C, a hangup or `SIGTERM` during the quit is ignored: it ends within about 3 s. The kill is repeated until nothing is left, for up to 3 s in all, from the first time the client began to end, however many groups there are, plus up to two more rounds of kills after it, so quitting can take up to about 3 s when a group will not empty, and up to about 3.1 s when standard error has stopped reading too. It can reach about 3.2 to 3.3 s when two endings at once, such as a quit and a signal, both write the warning and the terminal's restore waits on the same stalled descriptor, as these writes go one at a time. What it leaves is written to standard error once the terminal is restored, without waiting on one that has stopped reading, as one warning, `tui_quit_left_running` with `members`, how many processes were left ([operations.md](operations.md#the-conversational-client)). An `ant` still being started as the client ends is killed by the lookup starting it, with the same repeats, at the same quality of service and within the same 3 s. When the client's kills come to that group while the lookup is killing it, they wait for the lookup's kills. When they passed it before the lookup held it, the client does not wait, so its exit can cut the lookup's kills short, or, rarely, come before the first, and that `ant` then runs on. Once nothing is left in the group, the next lookup collects `ant` and lets the group go. The same holds when you interrupt during the 250 ms the client reads on after `ant` has exited (described below): `ant` has exited on its own, so the interrupt stops nothing, and its group stays held as above. Until the client has collected `ant`'s exit status, no other process can take `ant`'s number, so these kills never reach another group.

The client holds at most 64 of `ant`'s groups at once: those of lookups under way, those still being finished off in the background after a lookup's kill, those of an `ant` that had not exited after its kill, and those still running something `ant` left. While all 64 are held, `ant` is not started, the search for a credential ends there, and the client logs `tui_ant_not_started` once ([operations.md](operations.md#the-conversational-client)). A client that is killed outright (`SIGKILL`), ended by `SIGQUIT`, or crashes kills none of these groups: what `ant` left runs on, and launchd collects the zombies. This is an accepted limit: a client that ends without running its exit handlers cannot kill anything. So is a group still reaching a process once the 3 s of repeated kills are over, as one forking without pause would, or one holding a member that cannot be signaled, such as another user's process.

If `ant` exits but a process it left holds its output open, the client reads on for at most 250 ms after the exit, and never past the 10 s, then takes what `ant` printed by the same rules as any other answer, and logs `tui_ant_output_held` ([operations.md](operations.md#the-conversational-client)). Everything `ant` printed is in the pipe once it has exited, and the client reads all that is there before it looks at the time, so a busy or stalled Mac does not cut the token short.

A process that leaves `ant`'s process group, and whose parent has exited, is not found and is left running: one in a group or session of its own (`setpgid` or `setsid`), including one a double fork detached with `setsid`, and one that joined another group of the session (`setpgid`), such as the client's own, which the client never signals as a group. This is an accepted limit. Finding it would take something it cannot leave, such as a launchd job or a watchdog process: running `ant` that way was considered and not taken. One that is still below `ant` when `ant` is stopped is killed with the tree. As the client ends, only `ant`'s groups are killed, not what left them.

## What leaves the Mac

The client sends requests to `https://api.anthropic.com` ([operations.md](operations.md#the-conversational-client)). A request holds:

- the system prompt, which names this device's id and kind, and the tool definitions;
- the whole conversation: what you typed, the model's replies and reasoning blocks, its tool calls, and the tool results.

A tool result is a selection of the answer, not the answer itself: ids, states, times, counts, metrics samples, the policy's settings, a job's exit code. Text that a node or the fleet wrote, such as node labels and a result's reason, is marked as untrusted data. Keys, signatures, sealed payloads and session material are never in a result. **What you type or paste is sent as it is,** so keep secrets out of it.

When [transcripts](#transcripts) are kept, after the first completed turn your first message and the first text of the reply are also sent, on the `summary` route, to make the conversation's title.

For a model that supports it, among them `claude-opus-5-6`, a request also asks for Anthropic's server-side refusal fallback, so that another model of Anthropic's may answer a request the first declines.

Claude Opus 5.6 requires 30-day data retention on your Anthropic account, unless your organization qualifies to use it with zero data retention.

## Transcripts

Each conversation is written as it happens to `transcripts/<id>.jsonl` in the state directory, starting with your first message. The files are not encrypted, and hold what you typed, the replies and the tool results. The client adds no credential, and no key or signature of the fleet's; a secret you type or paste is stored as part of your message. `--continue`, `--resume` and `/resume <n>` print the restored messages again, so anything you pasted earlier, secrets included, shows on the screen and in the terminal's scrollback again. Each line is JSON with its `kind` and `time`:

| Kind | Holds |
|---|---|
| `operator` | A message of yours |
| `assistant` | The model's message, as the provider returned it |
| `tool_result` | The results sent to the model |
| `tool_call` | A call that started to run, or that you answered at a card |
| `approval` | Your answer at a card |
| `route` | The route the conversation answers on from here |
| `title` | The conversation's title |
| `withdrawn` | How many of your unanswered messages a resume took back out |

### Resuming

`--continue` resumes the conversation written to last. `--resume` and `/resume` list up to 20, each with its title and when it was last written; `/resume <n>` picks one. A resumed conversation answers on the route it was last on, under the rules file and the built-in rules: session rules are not restored. The earlier messages are printed again, with a line for each tool call that ends in `done`, or in `error` when its result was one, such as a declined, refused or interrupted call or an unknown outcome.

One conversation cannot be open in two clients at once.

If your last messages got no answer, as after an interrupt, they are put back in the input. If together they are too long for it, the conversation is not resumed and its transcript is left as it is.

A transcript is refused when it is damaged, belongs to another user, has the wrong mode, is a link or has a second name (a hard link), is in use, or is longer than 64 MiB. The client says why and starts a new conversation, also when `/resume` was asked from another one.

A signal that ends the client (closing the terminal window, `SIGTERM`) while a tool call runs or waits for approval can leave a transcript whose calls have no results. A resume leaves out the message that asked for them and everything written after it, cuts the file to match, and says so. It names each tool among them that changes state, whose result is unknown: check with `cerebryte jobs` or `cerebryte status <job id>` before asking again. A change among those calls may have been carried out: the [audit journal](#the-audit-journal) records it.

### Retention

When it starts, the client deletes transcripts not written to for 30 days. `tui-settings.json` changes that, or turns transcripts off:

```json
{"transcripts": "keep", "retentionDays": 30}
```

Both members are optional. `transcripts` is `keep` or `off`, and `retentionDays` 1 to 3650. With `off` nothing new is written and nothing can be resumed; files already there are still deleted as they age.

If a transcript cannot be kept or written, the conversation goes on unkept and the client says so.

## The audit journal

`tui-audit.jsonl` records each tool call that changed state, or was refused, declined or denied, with its arguments, how it was decided and how it ended. It holds nothing the model said. A change does not run unless its line is written first. The client never prunes it. What gets a line, and what is only counted, is in [operations.md](operations.md#the-conversational-client).

## Files in the state directory

Each must be a regular file (`transcripts` a directory) owned by you, not a symbolic link. The three settings files are yours to edit, and are at most 64 KiB, with no key given twice and no unknown member.

| Path | Mode | If it is refused |
|---|---|---|
| `tui-models.json` | not writable by group or others | the client does not start: `tui_models_unusable`, exit code 4 |
| `tui-permissions.json` | 0600 | does not start: `tui_permissions_unusable`, exit code 4. A readable file with a [bad rule](#what-rules-cannot-change) starts with a notice instead |
| `tui-settings.json` | 0600 | does not start: `tui_settings_unusable`, exit code 4 |
| `tui-audit.jsonl` | 0600, no hard link | does not start: `tui_audit_unusable`, exit code 4 |
| `transcripts/` | 0700, its files 0600 with no hard link | starts, with a notice that the conversation is not kept or not resumed |

A missing settings or routes file means the defaults, and a missing permissions file means no rules of yours. The journal and `transcripts` are made when needed.

## Metrics

The client counts its model requests, tokens, tool calls, approvals, turns, provider errors, audit write failures and the warnings of `ant`'s runs, every one, in the `tui_*` series, and its alerts ([operations.md](operations.md#the-conversational-client)). `/stats` shows them. They are not exported, and end with the process.

## Terminal limits

- A paste of more than 65,536 bytes is refused whole (`paste too large`), as is input that would grow past that (`input too long`). Without bracketed paste in your terminal, a long multi-line paste can arrive in pieces and be sent early.
- `SIGTERM`, `SIGHUP` or `SIGINT` restores the terminal, kills the process group of an [`ant`](#ant) that is running, and ends the client without waiting. If the terminal had stopped taking output, bracketed paste can be left on and line wrap off; `printf '\e[?7h\e[?2004l'` puts them back.
- Color is off when `NO_COLOR` is set or `TERM` is `dumb`.
