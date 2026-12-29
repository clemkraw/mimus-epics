<div align="center">
  <h1 align="center">MIMUS-EPICS</h1>
  <p align="center">
    <strong>Mirrored IOC Model for Ultra-Scale Simulation of EPICS Control Systems</strong>
  </p>
  <p align="center">
    <em>A self-calibrating PVAccess traffic generator for testing EPICS 7 clients at facility scale.</em>
  </p>
  <p align="center">
    <a href="#why">Why</a> •
    <a href="#how-it-works">How it works</a> •
    <a href="#install">Install</a> •
    <a href="#quick-start">Quick start</a> •
    <a href="#usage">Usage</a> •
    <a href="#performance">Performance</a> •
    <a href="#fidelity">Fidelity</a> •
    <a href="#scope-and-limitations">Scope</a> •
    <a href="#how-to-cite">Cite</a>
  </p>
  <p align="center">
    <img src="https://img.shields.io/badge/language-Rust_2024-orange?style=flat-square&logo=rust&logoColor=white" alt="Rust">
    <img src="https://img.shields.io/badge/runtime-Tokio-blue?style=flat-square&logo=data:image/svg+xml;base64,PHN2ZyB4bWxucz0iaHR0cDovL3d3dy53My5vcmcvMjAwMC9zdmciIHdpZHRoPSIxMjAiIGhlaWdodD0iMTA4IiB2aWV3Qm94PSIwIDAgMTIwIDEwOCI%2BPHRpdGxlPk1hcmsgQ29weTwvdGl0bGU%2BPGcgZmlsbD0iI2ZmZiIgZmlsbC1ydWxlPSJldmVub2RkIj48cGF0aCBkPSJtMjkuODkzIDY4Ljc5NC0xLjY4Ny45NzQgMiAzLjQ2NCAxLjY4Ny0uOTc0IDEyLjIxNC03LjA1MiAxLjY4Ny0uOTc0LTItMy40NjQtMS42ODcuOTc0em01OC4yMTQgMy40NjQgMS42ODcuOTc0IDItMy40NjQtMS42ODctLjk3NC0xMi4yMTQtNy4wNTItMS42ODctLjk3NC0yIDMuNDY0IDEuNjg3Ljk3NHoiLz48cGF0aCBkPSJNODAgNTRjMC0xMS4wNDYtOC45NTQtMjAtMjAtMjBzLTIwIDguOTU0LTIwIDIwIDguOTU0IDIwIDIwIDIwIDIwLTguOTU0IDIwLTIwbS0zNS43NjcgMGMwLTguNzA4IDcuMDU5LTE1Ljc2NyAxNS43NjctMTUuNzY3Uzc1Ljc2NyA0NS4yOTIgNzUuNzY3IDU0IDY4LjcwOCA2OS43NjcgNjAgNjkuNzY3IDQ0LjIzMyA2Mi43MDggNDQuMjMzIDU0Ii8%2BPGNpcmNsZSBjeD0iMjQiIGN5PSI3NSIgcj0iMyIvPjxjaXJjbGUgY3g9IjYwIiBjeT0iOTYiIHI9IjMiLz48Y2lyY2xlIGN4PSI2MCIgY3k9IjEyIiByPSIzIi8%2BPGNpcmNsZSBjeD0iOTYiIGN5PSIzMyIgcj0iMyIvPjxjaXJjbGUgY3g9IjI0IiBjeT0iMzMiIHI9IjMiLz48Y2lyY2xlIGN4PSI5NiIgY3k9Ijc1IiByPSIzIi8%2BPGNpcmNsZSBjeD0iNjAiIGN5PSI1NCIgcj0iMyIvPjxwYXRoIGQ9Ik0yIDUySDB2NGg0MnYtNGgtMnptNzggMGgtMnY0aDQydi00aC0yem0tNy4xNyAxOC4zODktMS4wMDctMS43MjktMy40NTYgMi4wMTQgMS4wMDcgMS43MjggMTkuMTI4IDMyLjgzNSAxLjAwNyAxLjcyOCAzLjQ1Ni0yLjAxNC0xLjAwNy0xLjcyOHpNMzIuNTgxIDIuMTQgMzEuNTc1LjQxMmwtMy40NTcgMi4wMTMgMS4wMDcgMS43MjkgMTkuMTI4IDMyLjgzNCAxLjAwNyAxLjcyOCAzLjQ1Ni0yLjAxMy0xLjAwNi0xLjcyOHpNOTAuNzEgNC4xNTRsMS4wMDYtMS43MjlMODguMjYuNDEyIDg3LjI1MyAyLjE0IDY4LjEyNSAzNC45NzVsLTEuMDA3IDEuNzI4IDMuNDU3IDIuMDEzIDEuMDA2LTEuNzI4ek01MC44MjcgNzIuNTk3bDEuMDA2LTEuNzI4LTMuNDU2LTIuMDE0LTEuMDA3IDEuNzI4LTE5LjEyOCAzMi44MzUtMS4wMDcgMS43MjggMy40NTcgMi4wMTQgMS4wMDYtMS43Mjh6TTU4IDg3LjAxN1Y4OWg0VjcxaC00djEuOTgzem0wLTUxLjk2NVYzN2g0VjE5aC00djEuOTQ4ek00Mi4xMDcgNDYuMjU4bDEuNjg3Ljk3NCAyLTMuNDY0LTEuNjg3LS45NzQtMTIuMjE0LTcuMDUyLTEuNjg3LS45NzQtMiAzLjQ2NCAxLjY4Ny45NzR6bTMzLjc4Ni0zLjQ2NC0xLjY4Ny45NzQgMiAzLjQ2NCAxLjY4Ny0uOTc0IDEyLjIxNC03LjA1MiAxLjY4Ny0uOTc0LTItMy40NjQtMS42ODcuOTc0eiIvPjwvZz48L3N2Zz4%3D" alt="Tokio">
    <img src="https://img.shields.io/badge/protocol-PVAccess_(pvxs)-blueviolet?style=flat-square&logo=data:image/svg+xml;base64,PHN2ZyB4bWxucz0iaHR0cDovL3d3dy53My5vcmcvMjAwMC9zdmciIHZpZXdCb3g9IjAgMCAyNCAyNCIgZmlsbD0ibm9uZSIgc3Ryb2tlPSIjZmZmIiBzdHJva2Utd2lkdGg9IjIuMyIgc3Ryb2tlLWxpbmVjYXA9InJvdW5kIiBzdHJva2UtbGluZWpvaW49InJvdW5kIj48cGF0aCBkPSJNMS41IDEyaDRsMy03LjUgNCAxNSAzLTcuNWg0Ii8%2BPC9zdmc%2BCg%3D%3D" alt="PVAccess">
    <img src="https://img.shields.io/badge/license-MIT-lightgrey?style=flat-square&logo=opensourceinitiative&logoColor=white" alt="License">
    <a href="https://doi.org/10.5281/zenodo.25427189"><img src="https://zenodo.org/badge/DOI/10.5281/zenodo.25427189.svg" alt="DOI"></a>
  </p>
</div>

> **A standalone PVAccess traffic generator. EPICS base is not required to build or run MIMUS** - it is a single Rust binary, not an EPICS module. A reference `softIocPVX` is needed once, during the calibration phase, to teach MIMUS what to emit.

---

## Why

Testing an EPICS 7 client (an archiver, a gateway, a forwarder, a control-room display) at facility scale means generating a facility-scale PVAccess stream. Today that usually means running the real thing: a fleet of `softIocPVX` processes.

That approach breaks down well below the scale that matters. A soft IOC carries records, scan threads and a server-side value structure for every PV, and processes every record on every scan. A facility-scale population needs many such processes, and on a single measurement host they compete with the system under test for the same cores: the number you measure is no longer the number you wanted.

But a client does not observe an IOC. It observes **bytes on a socket**. For a scalar monitor update in steady state, the PVAccess message is a fixed-shape frame in which only the value and the timestamp change from one update to the next.

MIMUS exploits exactly that. It watches a real `softIocPVX`, learns the byte-level shape of the messages it emits, verifies that it can reproduce them exactly, then replays them at arbitrary scale without any EPICS code in memory.

## How it works

MIMUS runs in three phases. The reference IOC and the client under test need never run together: the IOC is stopped once the profile is written, before the client connects.

```
  ┌─────────────────────────────┐
  │  softIocPVX (reference)     │   1 · calibrate
  │  catalogue/, every type     │
  └──────────────┬──────────────┘
                 │  real PVAccess traffic
                 ▼
  ┌─────────────────────────────┐
  │  mimus calibrate            │   observe · diff · verify
  │  learns message templates   │
  └──────────────┬──────────────┘
                 ▼
  ┌─────────────────────────────┐
  │  profile.json               │   templates + session rules
  └──────────────┬──────────────┘
                 ▼
  ┌─────────────────────────────┐
  │  reference IOC stopped      │   2 · teardown
  └──────────────┬──────────────┘
                 ▼
  ┌─────────────────────────────┐
  │  mimus serve                │   3 · generate
  │  N ports = N virtual IOCs   │
  └──────────────┬──────────────┘
                 ▼
  ┌─────────────────────────────┐
  │  client under test          │
  │  archiver · gateway · UI    │
  └─────────────────────────────┘
```

### 1 · Calibrate

`mimus calibrate` connects to a reference `softIocPVX` as an ordinary PVAccess client and subscribes to every channel in [`catalogue/channels.txt`](catalogue/channels.txt). It parses the PVAccess **framing** (message boundaries, request ids, monitor sub-commands) but treats each monitor payload as opaque bytes.

Variable regions are found by **differential analysis**: successive updates of the same channel are compared byte by byte. Bytes that never change become the fixed part of a template; bytes that change become slots. When serving, the timestamp slots get the current time, and every other slot, the value included, replays the bytes it took during calibration, in order and in a loop.

Observation ends on a **completeness criterion**, not a timer: every channel must show at least `--min-distinct` distinct bodies (30 by default) or settle, repeating one body for `--settled-after` seconds. A channel the IOC never answers is reported as a gap rather than holding up the run. Calibration then builds one template per type descriptor; [the catalogue README](catalogue/README.md#from-catalogue-to-profile) describes exactly which channel each template comes from.

### 2 · Verify, then teardown

Before anything is written, every template must reproduce exactly the bytes it was built from, and one of its messages is rendered through the emitter that will serve it. A type that falls short of an exact match is left out of the profile and reported by name; if nothing verifies, no profile is written. Once the profile exists, the reference IOC is no longer needed.

This is what makes fidelity a verified property rather than a claim - see [Fidelity](#fidelity).

### 3 · Generate

`mimus serve` loads the profile, replicates its templates across the requested number of channels and opens one listening socket per virtual IOC. Each socket behaves as an independent IOC: it validates the connection, answers searches, creates channels, serves `GET`, `GET_FIELD` and `MONITOR` (with pipelining), answers `PUT` and `RPC`, answers echoes, and then emits. A value a client writes is carried by the channel's later updates, as on an IOC (see [Writes and calls](docs/serving.md#writes-and-calls)).

Emission runs on a timing wheel. At each tick, the channels due in that bucket have their compiled template copied into the connection's write buffer with the value and timestamp slots written in place.

## Install

Each release has Linux binaries for x86_64 and aarch64. They run on any distribution with glibc 2.17 or later, from CentOS 7 on, and need nothing else:

```bash
v=1.0.0; arch=x86_64                 # or aarch64
url=https://github.com/clemkraw/mimus-epics/releases/download/v$v
curl -LO $url/mimus-$v-$arch-linux.tar.gz -LO $url/SHA256SUMS
sha256sum --ignore-missing -c SHA256SUMS
tar -xzf mimus-$v-$arch-linux.tar.gz
sudo install -m 755 mimus-$v-$arch-linux/mimus /usr/local/bin/   # or anywhere on your PATH
mimus --version
```

The archive also holds the catalogue and the example scenarios. `gh attestation verify mimus-$v-$arch-linux.tar.gz --repo clemkraw/mimus-epics` checks that the release workflow of this repository built it. On Windows, the Linux binary runs under WSL 2.

The same binaries come as a container image, for amd64 and arm64, with the catalogue and the scenarios under `/usr/share/mimus`:

```bash
docker run --rm --network host -v "$PWD:/work" --user "$(id -u):$(id -g)" \
    ghcr.io/clemkraw/mimus-epics:1.0.0 serve --profile profile.json --pvs 100000 --rate-hz 10
```

Host networking is the simple case: each virtual IOC listens on a port of its own, and UDP search answers on the host's interfaces. `--user` lets MIMUS write into the directory mounted on `/work`, a profile or a report.

From source, with the Rust pinned in [`rust-toolchain.toml`](rust-toolchain.toml): `cargo build --release` gives `target/release/mimus`, and `docker build -t mimus .` the image.

## Quick start

```bash
# 0 · install mimus (see Install), or build it: cargo build --release puts it
#     in target/release. No EPICS is needed for either.

# 1 · start the reference IOC with the catalogue, and let its arrays fill
softIocPVX -S -d catalogue/catalogue.db -d catalogue/catalogue-groups.db &
sleep 70

# 2 · calibrate; the versions go into the profile's manifest (pvxinfo -V prints them)
mimus calibrate --addr 127.0.0.1:5075 \
    --channels catalogue/channels.txt \
    --catalogue catalogue/catalogue.db --catalogue catalogue/catalogue-groups.db \
    --pvxs-version <PVXS version> --epics-version <EPICS base version> \
    --out profile.json
kill %1                     # the reference IOC is no longer needed

# 3 · see what was learned
mimus inspect profile.json

# 4 · serve 100 000 double channels at 10 Hz from 4 virtual IOCs
#     (without --mix, every template in the profile is served in equal shares)
mimus serve --profile profile.json \
    --iocs 4 --pvs 100000 --rate-hz 10 --mix ntscalar_f64 --search-port 0

# 5 · in another terminal, read and write them with the PVXS tools
export EPICS_PVA_NAME_SERVERS="127.0.0.1:5075 127.0.0.1:5076 127.0.0.1:5077 127.0.0.1:5078"
pvxget MIM:ntscalar_f64:0
pvxput MIM:ntscalar_f64:0 42.5
pvxmonitor MIM:ntscalar_f64:0     # every update now carries 42.5
```

Channel names follow `MIM:{template}:{index}` by default, with one index across the whole fleet, and `mimus serve` prints the address list to use with the name of a channel it serves. To try the server without a reference IOC, `mimus demo-profile` writes a hand-made profile; it is marked synthetic, and every command that loads it says so.

## Usage

```
mimus calibrate     extract templates by observing a reference softIocPVX
mimus inspect       print what a profile contains, without serving it
mimus serve         serve a fleet of virtual IOCs from a profile
mimus demo-profile  write a hand-made profile for trying the server out
```

`mimus <command> --help` gives the full description of every option. The rest of the documentation:

| Page | What it covers |
|---|---|
| [Usage](docs/usage.md) | Every option of the four commands, examples, and how a client finds the virtual IOCs |
| [Serving](docs/serving.md) | What MIMUS does with a client that cannot keep up or stops, irregular updates, alarm transitions, images and large arrays, writes and calls, and scenarios: restarts, bursts, freezes and ramps |
| [Accounting](docs/accounting.md) | What MIMUS counts, its report field by field, and the conservation check a consumer can close against it |
| [The catalogue](catalogue/README.md) | What calibration covers, type by type, and how to check it on a new build |
| [The benchmark](bench/README.md) | How MIMUS is measured against `softIocPVX`, and how to run it on a machine of your own |
| [The runs](results/README.md) | The benchmark run the figures below come from, where it is archived, and how to check it |

## Performance

### Cost model

The work MIMUS does per update is small and constant:

- **No encoding.** Each template is compiled once. Serving an update copies its fixed bytes and writes the slots in place. A steady-state `double` update is a 41-byte frame, of which 20 bytes are rewritten: the value (8), `secondsPastEpoch` (8) and `nanoseconds` (4).
- **No records.** There is no record processing, no scan thread and no value structure to update. Each channel is a small fixed-size record (its template, IOC, rate group, seed and update counter) plus its name and an entry in the name index that answers searches. The message itself exists once per template, not once per channel.
- **Few system calls.** A timing wheel finds the channels due on each tick, and each connection's updates for the tick go out in one write. `--coalesce-us` batches further, at the cost of latency.
- **A light startup.** Starting builds the channel table and opens the listeners; there is no record to initialize, process or scan.

### Measuring it

The [benchmark](bench/README.md) measures MIMUS against `softIocPVX` on the same machine, in one run of about ten hours. Every measurement is validated, retried on failure, and excluded by name if it never validates, and the run keeps the raw data of every point with the parameters, the machine, and the hashes of the binaries and the scripts, so any figure can be checked without rerunning it.

### Results

From the reference run, `bench-20261228-102744`, archived on Zenodo as a dataset ([doi:10.5281/zenodo.25758261](https://doi.org/10.5281/zenodo.25758261)): MIMUS 1.0.0, the released binary, against `softIocPVX` of PVXS 1.5.3 and EPICS base 7.0.8.1, on one AMD Ryzen 5 5600G (6 cores, 12 threads), over the loopback. Every figure is in the run's `report.txt`, which its data rebuilds byte for byte, and the repetitions of a measurement scatter by 1.3 % of their mean in the median for MIMUS, 0.6 % for `softIocPVX` ([how to check](results/README.md)).

The same channels at the same rate, with the same 41-byte update on both sides, MIMUS with as many connections as `softIocPVX` has processes, of 25 000 records at most:

| Channels | Rate | MIMUS memory | `softIocPVX` memory | MIMUS cpu | `softIocPVX` cpu | `softIocPVX` delivered |
|---:|---:|---:|---:|---:|---:|---:|
| 20 000 | 1 Hz | 12 MB | 552 MB | 0.019 cores | 0.219 cores | 99 % |
| 20 000 | 10 Hz | 12 MB | 553 MB | 0.036 cores | 1.997 cores | 100 % |
| 100 000 | 1 Hz | 39 MB | 2 737 MB | 0.086 cores | 1.108 cores | 99 % |
| 100 000 | 10 Hz | 39 MB | 2 789 MB | 0.211 cores | 5.321 cores | 89 % |
| 200 000 | 1 Hz | 72 MB | 5 472 MB | 0.165 cores | 2.191 cores | 99 % |
| 200 000 | 10 Hz | 73 MB | 5 592 MB | 0.464 cores | 5.784 cores | 32 % |

MIMUS delivered all of it. Over the eight such points, from 20 000 to 200 000 channels at 1 and 10 Hz, `softIocPVX` needed 47 to 76 times the memory and 11 to 55 times the cpu per delivered update.

- **MIMUS's ceiling.** 9.8 M updates/s from one core across 100 000 channels, 19.8 M from two and 38.1 M from four, with the consumer on the cores left: the ceiling of the server and its consumer together. Below its ceiling, an update cost 113 ns on four cores at 16.7 M updates/s. A single channel took 10 M updates/s for 0.66 of a core.
- **`softIocPVX`'s ceiling.** About 319 000 updates/s a process, holding 50 000 records or 100 000; split over 4 to 20 processes, this machine delivered between 857 000 and 926 000.
- **Scale.** 1 000 000 channels took 18 s to subscribe, at the same 0.18 s per 10 000 as 100 000 did, and MIMUS then held 423 MB. Thirty minutes at 100 000 channels and 10 Hz moved its cpu by 0.4 %, and its memory not at all.
- **What a subscription costs `softIocPVX`.** 3.3 kB a record and 25.1 kB a subscribed channel beyond it, plus 3.5 to 4.8 MB a process, split by [`bench/analysis/ioc-memory.py`](bench/analysis/ioc-memory.py).
- **Timing.** At 10 Hz, 98 % of the intervals between two updates of a channel were within 0.9 % of the period: less than the millisecond the measurement resolves, so an upper bound on MIMUS's jitter. No tick of MIMUS's was late.
- **The reference tools.** `pvxinfo`, `pvxget` and `pvxmonitor` described, read and monitored all 26 templates, and the type description of `ntscalar_f64` is identical from both servers.

These figures come from one run on one machine. They give the server's cost and its ceiling with this consumer on this hardware; a figure quoted elsewhere should name the run it comes from.

## Fidelity

The obvious objection to any synthetic load generator is: *how do you know it is not gentler than the real thing?* MIMUS answers mechanically rather than rhetorically.

- **The ground truth is the reference implementation, not the specification.** Templates are extracted from bytes actually emitted by `softIocPVX`, so implementation details the specification does not mandate - field ordering, structure composition, changed-set conventions - are reproduced rather than guessed.
- **No knowledge of EPICS records is compiled in.** MIMUS knows the PVAccess protocol and the PVData encoding, and of the normative types only the names of the fields it acts on: `timeStamp` and `dataTimeStamp`, which it fills with the current time, `value`, which a write replaces, and `alarm.severity`, which tells a channel in alarm. It knows no record semantics, and no normative-type definition outside the hand-written demo profile, which is marked synthetic. If PVXS changes what it puts on the wire, the observation changes and the templates follow.
- **Every calibration re-verifies.** The verification step is not an optional test; it is the gate every template passes to enter a profile.
- **Coverage is a number, not an adjective.** Calibration reports how many templates it built and which channels map to which: `82 PVs observed -> 26 distinct templates` is a statement a reviewer can check.
- **MIMUS refuses to synthesize what it has not learned.** A calibrated profile holds only templates built from what was observed: no built-in template is mixed in and there is no "close enough" fallback. A type absent from the catalogue is a type MIMUS cannot serve.

### What a profile reproduces

For every type it observed, a profile reproduces:

- the exact type descriptor;
- the **opening message** of a subscription or a `GET`, taken from the opening messages the reference IOC sent for that type, with its timestamp set to the channel's last processing time. Opening messages rotate across the served channels, so limits, units and enum choices vary as they did on the IOC. Those of channels in alarm, which the catalogue keeps to record alarm transitions, are left out when at least two others remain: the channels of a facility mostly open quiet;
- a stream of **steady-state updates** in the shape the IOC used most for that type, typically value and timestamp, at the rate chosen when serving. Length changes are reproduced: a string whose length moves between updates stays variable;
- the type's **other update shapes**, each seen in at least two bodies, as variants, among them the **alarm transitions**, which `--alarms` sends;
- **large arrays**, an image's pixels above all, whole: the updates that fit `--sample-budget`, sent in turn, each byte for byte, with the stamps beside them current.

What it does not reproduce: channels that stay static, and the update shapes seen only once. [The catalogue README](catalogue/README.md#from-catalogue-to-profile) gives the detail.

### Session rules

A profile is more than a bag of bytes. It also records what the reference server did at the session level: the buffer and introspection-registry sizes it proposed, the changed-sets it used and how often, and whether it ever sent a type descriptor as a reference to one it had sent before. PVAccess allows a server to send a full descriptor once per connection and only its identifier afterwards; PVXS sends the full descriptor every time. MIMUS does what the profile observed. The per-connection registry is implemented for servers that do use it, and `--always-full-descriptor` forces full descriptors whatever the profile says.

## Scope and limitations

- **The monitor path, plus `GET`, `GET_FIELD`, `PUT` and `RPC`.** The monitor path dominates a long-running client's workload; the other commands make `pvxget`, `pvxinfo`, `pvxput` and `pvxcall` work against MIMUS, which turns the standard PVXS tools into an independent conformance check. A write changes the value the channel carries, and nothing else: no record processes, no alarm is raised by it, no update is posted for it. An RPC returns the channel's value, not the result of a service. A `GET` or a subscription always carries the whole structure: the field selection of a pvRequest (`pvxget -r value`) is not applied, where a PVXS IOC sends only the fields asked for. MIMUS sends no beacons, which a client may use to find a restarted IOC sooner (see [Scenarios](docs/serving.md#scenarios)).
- **PVXS (QSRV2) only.** QSRV1 describes the same record with another type: with EPICS base 7.0.8.1, its `longin` carries its limits as `double` where QSRV2 carries `int32_t`, its `stringin` gains display limits and a `control` structure, and structure ids differ. A profile calibrated against one is wrong against the other. Calibration cannot reach a QSRV1 IOC anyway: it searches over TCP, as a client given `EPICS_PVA_NAME_SERVERS` does, and `softIocPVA` answers searches only by UDP.
- **Little-endian only.** MIMUS writes little-endian, and calibration refuses a reference IOC on a big-endian host, whose templates it would serve as garbage.
- **One ordinary update shape per type.** Every channel of a type replays the same recorded values in a loop, in the type's most frequent shape, a type of images the few frames its sample budget kept; the alarm variant replaces it only under `--alarms`, and the other variants are recorded but not sent. Static channels of a type that also has a moving channel update at the serving rate (`--rate-hz` must be positive); a type whose every channel was static gets a static template, whose channels send their opening message and nothing after it, as on the IOC. Without `--alarms`, a channel keeps the alarm state of its opening message. Values are replayed, not generated: every channel of a type cycles through the few dozen values calibration recorded, so what a consumer's compression achieves against MIMUS says nothing of what it achieves on a facility's signals.
- **Structure is replicated; IOC dynamics are not.** Scan jitter under host load is a property *of an IOC*, and MIMUS deliberately does not reproduce it: a measurement rig wants a deterministic, reproducible offered load. Where IOC behavior does affect the client, what it does with a client that falls behind, it is exposed as `--backpressure`: `ioc` follows the server of PVXS 1.5, and `ioc-1.4` that of PVXS 1.4.1.
- **A profile is bound to a version.** Its manifest records the PVXS and EPICS base versions, a checksum of each catalogue database, the host, the date and the MIMUS version. Comparing profiles across PVXS releases is, incidentally, a wire-behavior change detector.
- **Calibrate at small scale, generate at large scale.** The shipped catalogue has fewer than a hundred channels, enough to cover every type. Replication to millions happens afterwards, without the reference IOC.

## Repository layout

| Path | Contents |
|---|---|
| [`crates/mimus-wire`](crates/mimus-wire) | PVAccess framing, headers, segmentation reassembly, control messages, and a generic PVData walker, with which the tests decode MIMUS's messages and MIMUS reads what a client writes |
| [`crates/mimus-profile`](crates/mimus-profile) | Profile format: templates, slots, session rules, manifest, schema versioning |
| [`crates/mimus-emit`](crates/mimus-emit) | Template compilation and rendering, signals, timing wheel, counters |
| [`crates/mimus-calibrate`](crates/mimus-calibrate) | Client mode: observation, differential analysis, template building, shadow verification |
| [`crates/mimus-serve`](crates/mimus-serve) | Server mode: fleet and naming, listeners, sessions, the per-connection type registry, the values written, UDP search responder |
| [`src`](src) | The `mimus` command line |
| [`catalogue`](catalogue) | The reference database and channel list calibration runs against, and in [`catalogue/ndarray`](catalogue/ndarray) a reference server for images and large waveforms |
| [`scenarios`](scenarios) | Example scenarios for `--scenario` |
| [`docs`](docs) | Usage, serving and accounting in detail |
| [`bench`](bench) | The benchmark against `softIocPVX`, its self-test, the script that prepares a machine for it, and the analyses of a finished run |
| [`results`](results) | Where the benchmark runs behind the published figures are archived, and how to check them |

## Building and testing

```bash
cargo build --release
cargo test --workspace
```

No EPICS base, no PVXS, no C++ toolchain. The Rust version is pinned in [`rust-toolchain.toml`](rust-toolchain.toml). A tag `vX.Y.Z` makes [`release.yml`](.github/workflows/release.yml) test, build the binaries and the image of [Install](#install), check that the binaries run on CentOS 7 on both architectures, and publish them with their checksums and signed provenance. Continuous integration checks formatting, Clippy and the documentation with warnings denied, and runs the whole test suite, in a Debian 13 container. A `softIocPVX` is needed only for `mimus calibrate` and the benchmark, and a C++ compiler only for the reference server for images; see the [PVXS documentation](https://epics-base.github.io/pvxs/). Contributions are welcome: see [CONTRIBUTING.md](CONTRIBUTING.md).

## Related work

Synthetic PVAccess servers exist ([`p4p`](https://github.com/mdavidsaver/p4p) and libraries built on it can serve arbitrary PVs) but they are full protocol implementations, with the per-event cost that implies. Benchmarks of EPICS infrastructure generally drive load from real IOCs; see, for example, the ESS study [*An Archiver Appliance Performance and Resources Consumption Study*](https://doi.org/10.18429/JACoW-ICALEPCS2021-WEPV048) (ICALEPCS'21, WEPV048).

The underlying technique (learning message templates from observed traffic and replaying them at scale) is long established in network testing (tcpreplay, Ostinato, Cisco TRex). MIMUS applies it to PVAccess.

## How to cite

If MIMUS contributes to work you publish, please cite it. [`CITATION.cff`](CITATION.cff) holds the reference, which GitHub offers under "Cite this repository", and MIMUS is archived on Zenodo under [doi:10.5281/zenodo.25427189](https://doi.org/10.5281/zenodo.25427189), which stands for every version and resolves to the latest:

```bibtex
@software{krawiec_mimus,
  author  = {Krawiec, Clément},
  title   = {{MIMUS}: Mirrored {IOC} Model for Ultra-Scale Simulation of {EPICS} Control Systems},
  year    = {2026},
  doi     = {10.5281/zenodo.25427189},
  url     = {https://github.com/clemkraw/mimus-epics}
}
```

Each release also has a DOI of its own, for work that depends on one version: 1.0.0 is [doi:10.5281/zenodo.25427190](https://doi.org/10.5281/zenodo.25427190), the version the published benchmark ran. The benchmark run is archived apart from the code, as a dataset: [doi:10.5281/zenodo.25758261](https://doi.org/10.5281/zenodo.25758261). A figure from the benchmark is best cited with it.

## License

MIT. See [LICENSE](LICENSE).

## Author

Clément Krawiec.

MIMUS was developed with the help of Claude, Anthropic's AI assistant, used through the Claude app ([claude.ai](https://claude.ai)) rather than Claude Code.

MIMUS was written to benchmark [AURA-EPICS](https://github.com/clemkraw/aura-epics), a high-throughput PVAccess archiver, but has no dependency on it: any PVAccess client can be driven by it.
