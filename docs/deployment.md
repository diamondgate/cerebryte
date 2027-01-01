# Deployment

How to go from nothing to a working Cerebryte fleet. This guide grows with each milestone; sections marked *to be written* are not possible yet because the engine parts they depend on are not built.

Status: M0 in progress. A fleet cannot be deployed yet.

## Overview

A Cerebryte installation has three parts:

1. **This repository** (public): the engine you build or download.
2. **Your Macs**: one or more Apple silicon Macs, each prepared as [section 3](#3-prepare-each-mac) describes. One Mac may be coordinator, vault and worker at once.
3. **Your private ops repository**: the configuration your fleet is deployed from. It holds no secrets in plain text.

Optional parts: a relay for reaching the fleet from outside your network, and a cloud-hosted coordinator. Both are later work and documented separately when they exist. The mobile app is distributed by its maintainers; building it from source is possible but not covered here.

## 1. Plan the fleet

*To be written (M0–M2).* Choosing roles per Mac, which Mac holds the vault, Touch ID keyboards, network layout. See [Architecture](architecture.md) and [Operations](operations.md) for the design.

## 2. Create your private ops repository

Your fleet's configuration lives in a **private** git repository that you own. Deployment reads from it; the engine repository stays generic.

*Structure to be written as M0–M2 define the configuration formats.* What it will hold, per the design:

- Node inventory: names, roles, labels, capacity caps. Each node needs `capacity_caps` with at least memory and CPU, or the roster is refused, and a `worker` binding, without which the coordinator offers it no work ([roster.md](spec/roster.md#identities)).
- Job classes, the secret-tier and network-policy matrix, templates and session types.
- Scheduling bounds, if operators are to tune the queue from a workstation ([roster.md](spec/roster.md#scheduling-bounds)). Raise the roster's `minimum_engine_version` to this release when you first add them.
- Service definitions (launchd property lists) for each node.
- Runner policy for GitHub repositories.
- Encrypted-only material, such as the break-glass export. Secret values never appear in plain text in any repository.
- Your own runbooks and operating notes.

Recommended repository settings: private visibility, a ruleset requiring pull requests and code-owner review on the default branch, secret scanning and push protection, and the same gitleaks pre-commit hook this repository uses.

## 3. Prepare each Mac

Take these steps on every Mac that will be a node. The System Settings steps need an administrator of that Mac. Steps for parts not built yet are marked *to be written*.

### Install macOS

Every node is an Apple silicon Mac on macOS 26 or later. Install macOS, or update it from System Settings, General, Software Update ([Apple's guide](https://support.apple.com/en-us/102662)). To see which version a Mac runs, choose About This Mac from the Apple menu, or run `sw_vers -productVersion` in Terminal. `preflight` checks it too ([below](#check-the-mac-with-preflight)).

### Name the Mac and connect it

A Mac has three names: ComputerName, LocalHostName (its Bonjour name, `<name>.local`) and HostName. They are separate settings, so set all three to the same name:

```sh
sudo scutil --set ComputerName <name>
sudo scutil --set LocalHostName <name>
sudo scutil --set HostName <name>
```

Connect each node to the network by Ethernet, and by one path only. If the Mac is also on the same network through Wi-Fi, it can hear its own Bonjour announcements come back from the other interface, for example through a wireless network that relays Bonjour between networks. It takes them for another Mac and renames itself by adding or raising a number at the end of its name, which can take another node's name. Wi-Fi may stay on, for AirDrop, as long as it is not joined to any network: in System Settings, Wi-Fi, turn off "Automatically join" for each network, and disconnect. Turn off Thunderbolt Bridge in System Settings, Network, unless the Macs are cabled for cluster mode.

Give each node an address that does not change, so you can reach it: reserve one on your network's DHCP server, or set one in System Settings, Network, under the interface's Details, TCP/IP. The coordinator needs one ([below](#the-coordinators-address)).

At the end of setup, check `scutil --get LocalHostName` again. If it has a number added, something on the network still answers for the name: a relay or a sleep proxy can keep an old announcement after the Mac that made it has changed its name or left. Reset the name once that record is gone, or macOS renames the Mac again. Connect to nodes by address, not by `.local` name, so a rename does not break anything.

### Time sync

Keep network time on for every node: in System Settings, General, Date & Time, turn on "Set time and date automatically". To choose the time server it uses, click Set, enter the server, then click Done ([Apple's guide](https://support.apple.com/guide/mac-help/mchlp2996/26/mac/26)). Every signed object is judged against the verifier's clock within 120 s either way. The coordinator also gives no new work to a node whose clock is certainly more than `clock_offset_refuse_milliseconds` (5 s by default) off its own, and a worker takes none while its own estimate is that far off. So a node with network time off works until it drifts, and then sits idle until its clock is corrected.

Where your time service offers authenticated time, Network Time Security ([RFC 8915](https://www.rfc-editor.org/rfc/rfc8915)), use it: it stops someone on the network from moving a node's clock. Cerebryte runs without it, because its own clock checks bound how far a moved clock can mislead a node.

How the engine judges time, and what each clock state means, is in [Time sync](operations.md#time-sync) and [Clock offset limits](operations.md#clock-offset-limits). `preflight` checks that network time is on and that the clock agrees with a time server ([below](#check-the-mac-with-preflight)).

### Harden the Mac

- **FileVault.** In System Settings, Privacy & Security, FileVault, click Turn on FileVault, then choose how the disk is unlocked if the password is forgotten ([Apple's guide](https://support.apple.com/guide/mac-help/mh11785/26/mac/26)). FileVault protects a Mac that is powered off ([vault.md](vault.md)). A recovery key, if you make one, belongs off the Mac and out of every repository. `fdesetup status` shows whether it is on. `sudo fdesetup list` shows which accounts can unlock the disk at startup: an account an administrator adds can, by default. Remove any that should not, such as an account reached over SSH, with `sudo fdesetup remove -user <account>`.
- **Firewall.** In System Settings, Network, Firewall, turn on Firewall ([Apple's guide](https://support.apple.com/guide/mac-help/mh34041/26/mac/26)). Only a coordinator that listens beyond loopback needs incoming connections allowed: on its Mac alone, click Options, add `cerebryte-coordinator` and allow it incoming connections, or allow it when macOS asks ([The coordinator's address](#the-coordinators-address)). No other node needs any: workers and operator devices only connect out, and the scrape listeners are on loopback only.
- **Automatic security updates.** In System Settings, General, Software Update, click the Info button next to Automatic Updates, turn on "Download new updates when available" and "Install Security Responses and system files", then click Done ([Apple's guide](https://support.apple.com/guide/mac-help/mchlpx1065/26/mac/26)). Leave "Install macOS updates" off and install those yourself, so you choose when each node is updated.
- **A Touch ID keyboard of its own** on any Mac that may hold the deploy tier or be promoted to vault primary: connected to that Mac, not shared through a KVM, since Touch ID proves presence at the sensor only ([vault.md](vault.md#touch-id-rules)). Add a fingerprint in System Settings, Touch ID & Password, Add Fingerprint ([Apple's guide](https://support.apple.com/guide/mac-help/mchl16fbf90a/26/mac/26)). The setup assistant adds only one; add any others there. macOS allows three per account and five per Mac, so leave room for accounts still to come. `bioutil -c` counts the fingerprints of the current account.
- **Remote Login off**, unless you need it. If you do, allow only named accounts, by key only. macOS reads `/etc/ssh/sshd_config.d/` before its own settings, files in name order, and the first value read wins, so put the policy in a file whose name sorts first (check with `ls /etc/ssh/sshd_config.d`):

  ```sh
  sudo tee /etc/ssh/sshd_config.d/050-node-policy.conf >/dev/null <<'EOF'
  AllowUsers <account>
  PermitRootLogin no
  PasswordAuthentication no
  KbdInteractiveAuthentication no
  EOF
  sudo ssh-keygen -A
  sudo sshd -t
  ```

  `sshd -t` prints nothing when the file is valid. On a Mac where Remote Login has never been on, the host keys do not exist yet (macOS makes them at the first connection), and `sshd -t` stops with `no hostkeys available` before it checks the file. `ssh-keygen -A` makes only the missing host keys. Then, in System Settings, General, Sharing, click the Info button next to Remote Login: turn off "Allow full disk access for remote users", set "Allow access for" to only the named accounts, and turn Remote Login on ([Apple's guide](https://support.apple.com/guide/mac-help/mchlp1066/26/mac/26)). On your first connection, compare the host key fingerprint SSH shows with `ssh-keygen -lf /etc/ssh/ssh_host_ed25519_key.pub`, read at the Mac's console. With Remote Login on, FileVault can also be unlocked over SSH after a restart ([Apple Platform Security](https://support.apple.com/guide/security/sec8447f5049/web)); there is no setting that separates the two.
- **Sharing off.** In System Settings, General, Sharing, turn off every service the node does not need.

*The full guides for vault nodes and for the environment: to be written* ([Vault-node hardening](operations.md#vault-node-hardening), [Environment hardening](operations.md#environment-hardening)). For cluster mode, also turn on RDMA over Thunderbolt, as the [node bootstrap outline](operations.md#node-bootstrap-outline) describes.

### Keep the Mac on

A node is always on. In System Settings, Energy, turn on "Prevent automatic sleeping when the display is off". Where it is offered, set "Start up when power is connected" to Always: it also starts the Mac when power returns after a failure ([Apple's guide](https://support.apple.com/125517)). The display may sleep. `pmset -g` shows `sleep 0` when sleep is prevented and `autorestartatconnect 1` when the Mac starts on power.

With FileVault on, a Mac that starts after a power failure stops at the unlock screen. It runs nothing until someone unlocks it, at its console or over SSH if Remote Login is on. Plan for that: the node rejoins the fleet only once it is unlocked and the engine started.

### Copy the engine to the Mac

Build the engine on one Mac and copy it to the others, as [section 4](#4-install-the-engine) describes.

### Check the Mac with preflight

Before enrolling a Mac, check it with `preflight`, run as an administrator. This step is required: `enroll` runs the same checks, but it runs as the node's own user, so it cannot read the network time setting, and only this check can.

```sh
sudo <directory>/cerebryte-worker preflight
```

`sudo` runs the executable as root, so run it only from a copy that only root can change: the file, and every directory above it, owned by root and writable by no one else. A copy the node's user can write lets that user run anything as root. If you have no such copy, read the setting with Apple's own tool, `sudo /usr/sbin/systemsetup -getusingnetworktime`, and run `preflight` without `sudo` for the other checks.

`cerebryte-coordinator preflight` runs the same checks. Each prints one line per check, `<check>: <status>: <what it found>`, and then `preflight: <status>`, the most severe of them:

| Check | Passes | Warns | Fails |
|---|---|---|---|
| `macos_version` | macOS 26 or later | | older |
| `network_time` | network time is on | | network time is off |
| `clock_offset` | the clock certainly within `clock_offset_warn_milliseconds` (1 s by default) of a time server | not certainly within it, or no answer from the server | certainly beyond `clock_offset_refuse_milliseconds` (5 s), or too uncertain to show within it |

Only an administrator can read the network time setting. Run as any other user, `preflight` does not read it: `network_time` is `unknown`, neither passed nor failed, and the other checks run all the same. The clock is measured with the system's `sntp` against the server the Mac is set to use, which also only an administrator can read, and otherwise against `time.apple.com`; `--time-server <host>` names another. The limits are the coordinator's defaults: a coordinator started with others judges by those. `preflight` exits 1 when a check fails, and 0 otherwise. It only reads: it changes no setting and never sets the clock. `--json` prints the report as JSON ([cli.md](cli.md#node-preflight)).

Run only `preflight` with `sudo`. Start, enroll and run each node as its own user, never as root: `enroll` refuses a state directory its user does not own.

### Run the engine

Start the engine as the node's own user, before enrolling it: `enroll` hands its bundle to the running service, which, not yet enrolled, waits for one. Run `cerebryte-coordinator serve --state-dir <dir>` on the coordinator's Mac, and `cerebryte-worker run --state-dir <dir> --coordinator http://<ip>:<port>` for each worker, on the coordinator's Mac or on another ([below](#the-coordinators-address)). Each runs in the foreground until stopped ([Getting started](getting-started.md#run-the-coordinator)).

### The coordinator's address

The coordinator listens on a loopback address unless told otherwise, so only its own Mac reaches it. For workers and operator devices on other Macs, give it one address of the coordinator's Mac to listen on ([The direct listener](architecture.md#the-direct-listener)):

1. Give the coordinator's Mac an address that does not change: reserve one for it on your network's DHCP server, or set one in System Settings, Network, under the interface's Details, TCP/IP. The coordinator binds exactly the address it is given, so if the Mac's address changes, the coordinator does not start. Do not give it an address that the network or macOS may take away, such as a DHCP address that is not reserved or a temporary IPv6 address: a running coordinator whose address goes away receives nothing. It logs the alert `listener_address_lost` ([A listener's address](operations.md#a-listeners-address)). Once the address is back, check that `listener_address_held` is 1; if remote clients still cannot connect, restart the coordinator.
2. Start the coordinator on it: `cerebryte-coordinator serve --state-dir <dir> --host <address>`. Once it listens it logs `listener_started` with `scope` `direct` ([Operations](operations.md#coordinator-settings)). A name, a wildcard such as `0.0.0.0`, a zone id, a network's broadcast address and an address no interface of the Mac holds are refused, each with its own reason.
3. On the coordinator's Mac, let the connections in through the firewall ([above](#harden-the-mac)).
4. From another Mac, check that it answers: `curl http://<address>:23732/health`.
5. Name that address everywhere else. Issue each enrollment token with `--coordinator http://<address>:23732`, so that the bundle names it and the device's `enroll` sends there. Start each worker with `--coordinator http://<address>:23732`, and give `cerebryte` the same `--coordinator`. Carry each bundle to its device's Mac yourself, as the secret it is, within its 10 minutes, and hand it to `enroll` there on standard input ([enrollment.md](spec/enrollment.md#bundle)).

The development tooling, `cerebryte-dev`, sends only to a coordinator on its own Mac, so run it on the coordinator's Mac, with `--coordinator http://<address>:23732`.

Anyone who can reach that address or watch its traffic can read what travels outside a session and deny service, but cannot read a session or forge anything ([What someone on the network can and cannot do](architecture.md#what-someone-on-the-network-can-and-cannot-do)).

### Enroll the node

With the engine running on it, enroll each node as [section 5](#5-initialize-the-vault-and-enroll-nodes) describes, as the node's own user. `cerebryte-worker enroll` and `cerebryte-coordinator enroll` run `preflight` first and write its report on standard error. A check that fails stops the enrollment before the bundle is read or anything is created. Run as the node's user, `enroll` cannot read the network time setting: it reports `network_time` as `unknown` and says to check it with `preflight` under `sudo`, as above, so network time off never stops it. With `--accept-clock-risk`, a failure of the clock checks alone does not stop it: the enrollment goes on, logs `preflight_overridden` and says so. The coordinator still gives no work to a node whose clock is past its refuse limit, so fix the clock before relying on the node. A Mac below macOS 26 is never enrolled. `enroll` takes `--time-server <host>` too.

*Initializing the vault: to be written (M2).*

*Service definitions that start the engine at boot, launchd property lists kept in your private ops repository ([section 2](#2-create-your-private-ops-repository)): to be written.* Until they exist, start the engine by hand after each restart.

*GitHub JIT runners: to be written* ([Architecture](architecture.md#ci-runners)).

## 4. Install the engine

*To be written (M0).* Until signed and notarized releases arrive in M2, you build the engine yourself on one Mac and copy it to the others. Nodes that only run the engine do not need Xcode.

Build requirements, detailed in [Getting started](getting-started.md):

- An Apple silicon Mac on macOS 26 or later.
- Xcode 26 or later, from the App Store (recommended). After installing, open it once, then select it for command-line builds and accept its license:

  ```sh
  sudo xcode-select -s /Applications/Xcode.app/Contents/Developer
  sudo xcodebuild -license accept
  ```

  The Command Line Tools alone (`xcode-select --install`) can build the engine, but running its tests needs an extra flag, and the macOS app (from M1) needs full Xcode.
- Git, and the setup in Getting started (clone, build, test).

The coordinator Mac needs a state directory for the queue: an existing directory owned by the account the coordinator runs as, mode 0700, with no symbolic links in its path, used by this one coordinator only. Pass it with `--state-dir`. Do not edit its database directly, and back it up only while the coordinator is stopped. Snapshots and restoring them are described in [Operations](operations.md#coordinator-state).

The state directory must hold the fleet's trust file, `fleet-trust.json`, before the coordinator starts: the fleet id and the anchor the first roster is checked against, public keys only, mode 0600 ([roster.md](spec/roster.md#the-fleet-trust-file)). Until the vault exists (M2), only a development fleet can be set up, with `cerebryte-dev` ([Getting started](getting-started.md#run-the-coordinator)). Once the coordinator runs, publish the first roster and its checkpoint to it (`PUT /roster`, then `PUT /roster/checkpoint`); until then it answers every signed request `roster_unavailable`. From M2 the vault publishes both itself.

A worker needs its own state directory, under the same rules, given to `cerebryte-worker` with `--state-dir`. Created empty, it enrolls ([section 5](#5-initialize-the-vault-and-enroll-nodes)). The worker keeps its private prekeys, which open the jobs sealed to it, as owner-only files in `prekeys/` in that directory; never copy them to another node. Back the directory up only while the worker is stopped, and leave `prekeys/` out: a backup that holds it can open every job sealed to those prekeys for as long as it exists ([Operations](operations.md#worker-state)). A worker names its coordinator by an IP address with `--coordinator`, never a name: a loopback address on the coordinator's own Mac, where root can read the worker's prekey files ([What sealing protects](operations.md#what-sealing-protects)), or, on another Mac, the address the coordinator listens on ([The coordinator's address](#the-coordinators-address)).

Every job is sealed by its submitter to the nodes that may run it, so a submitter needs `roster.read` and the nodes need published prekeys before anything can be submitted. A development fleet's built-in roles hold `roster.read`, and a worker publishes its prekey once it holds a roster that lists it. Jobs are submitted from an enrolled operator device with `cerebryte`, which keeps its own state directory, by default `~/Library/Application Support/cerebryte`, under the same rules ([Operations](operations.md#client-state)). `cerebryte` names its coordinator by an IP address too ([cli.md](cli.md#options-every-command-takes)): on the coordinator's Mac, or on another Mac the address the coordinator listens on ([Getting started](getting-started.md#use-the-fleet-from-an-operator-device)). `cerebryte-dev`'s `--send` reaches only a coordinator on its own Mac, always: at a loopback address, or at an address of one of that Mac's own interfaces.

## 5. Initialize the vault and enroll nodes

*The vault: to be written (M2).*

A worker joins the fleet by enrollment ([worker.md](spec/worker.md#enrollment)). Start `cerebryte-worker run` on its new, empty state directory; it waits for a bundle. The authority issues a single-use token for the node's id, roles, labels and capacity caps, and announces it to the coordinator. Give the node a random id, drawn with `cerebryte-dev enrollment random-id` and given both to the token's `--id` and to `enroll`'s `--node-id`, so that the bundle can be piped from the authority to the worker. A roster id is readable by others: session hellos show it to a relay, and rosters, which travel in the clear outside a session, show it to anyone who can see a direct connection's traffic, with each identity's owner, device class and labels ([session.md](spec/session.md)). An id that describes the node is for local development only ([enrollment.md](spec/enrollment.md#token)). `cerebryte-worker enroll --bundle - --node-id <id>`, run as the worker's user on its Mac, hands the bundle to the worker and prints 12 words. The worker makes its node key in the Secure Enclave (`node-hardware-key`), or a software key with `--software-key`, and sends its request through the coordinator. The authority shows the request and the first six words; approve it only when they match, by typing the last six. The worker then writes `fleet-trust.json`, adopts the roster that lists it and starts. Until the vault exists, the authority is the development key: `cerebryte-dev enrollment` ([Getting started](getting-started.md#run-a-worker)). A worker's state directory is never moved to another id: to replace a node's key, enroll a new directory under a new id that supersedes the old ([Operations](operations.md#worker-state)).

The coordinator enrolls the same way, with `cerebryte-coordinator enroll`, bound to the `coordinator` role ([Operations](operations.md#the-coordinators-identity)). Clients need it: until it is enrolled, no session opens. An operator device enrolls with `cerebryte enroll --bundle - --id <id>`, given the id the token was issued for, run as the operator on their Mac, from a token for an `operator-device`, bound to the `operator-submit` role unless told otherwise ([cli.md](cli.md#enrollment)). Without `--coordinator` it sends to the coordinator address the bundle names, an IP address checked as `--coordinator` is, and says on standard error where it sends before it sends anything. Resumed without `--bundle`, it sends to the address it saved with its request, so it needs no `--coordinator`; a saved-address file that is not owner-only, or is a symbolic link, stops it as `state_directory_unusable` (exit code 4). Issue the token with the address the device reaches the coordinator at. Its key is made in the Secure Enclave unless given `--software-key`. A software key or words compared remotely keep the approval under the ceiling, so such a device's binding must be held to tiers whose ceremony is `auto` ([enrollment.md](spec/enrollment.md#ceiling)).

## 6. Verify the fleet

*Health checks and the dashboard: to be written (M1).*

The coordinator's and the workers' metrics can be read already ([Operations](operations.md#scraping-the-metrics), [Worker metrics](operations.md#worker-metrics)). From an operator device whose roster binding holds `metrics.read`, `cerebryte metrics` prints them inside an encrypted session, as Prometheus text or, with `--json`, as JSON. A scraper on the coordinator's Mac reads them from the scrape listener, which `serve` starts only when given `--metrics-listen` with a loopback address and port: it presents the token the coordinator writes to `metrics-scrape-token` in its state directory, mode 0600. Give a scraper that runs as another user its own owner-only copy of the token, and keep the token out of your ops repository like every other secret.
