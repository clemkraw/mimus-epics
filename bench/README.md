# The benchmark

This directory measures MIMUS against `softIocPVX` on the same machine. The `softIocPVX` side runs `calc` records whose value changes, and so posts, on every scan, 25 000 to a process as the reference facility runs them. It needs Linux, `python3`, a PVXS build (`PVXS_BIN`, default `/opt/epics/pvxs/bin/linux-x86_64`), MIMUS (`MIMUS_BIN`, default `target/release/mimus`, so a release build or a released binary) and a calibrated profile.

| File | What it does |
|---|---|
| `bench.sh` | Every measurement behind the published figures, in one run: memory; capacity of MIMUS and of `softIocPVX`; every template; the whole profile on both sides; head to head; subscription; a soak; where `softIocPVX` stops serving (population against rate); records per IOC process; one channel up to ten million updates a second; the reference client (`pvxmonitor`) on both; timing accuracy; interoperability of every template with `pvxinfo`, `pvxget` and `pvxmonitor`; and a drift control run last |
| `consumer.py`, `stdclient.py`, `validate.py`, `report.py` | What `bench.sh` runs: the consumer that counts a window without decoding it, the same count taken through `pvxmonitor`, the check each point passes before it is kept, and the report, which `--report` rebuilds from a run's directory alone |
| `bench-selftest.sh` | Checks the benchmark's own consumer against a fake server whose true frame count is known, in twelve shapes from a steady stream to a silent server, then the validator, the cpu tracer and the report against inputs whose answer is known. `bench.sh` runs it first and refuses to start if it fails |
| `provision-bench-server.sh` | Prepares a blank machine for the benchmark of v1.0.0, the same way every time: see [A machine of its own](#a-machine-of-its-own) |
| `analysis/compare-runs.py`, `analysis/ioc-memory.py` | Read a finished run again: how far its repetitions, and other runs, agree with it cell by cell, and what `softIocPVX`'s memory is made of. See [Reading a run again](#reading-a-run-again) |

```bash
cargo build --release                         # or MIMUS_BIN=/path/to/mimus for a released binary
sudo cpupower frequency-set -g performance    # optional; the governor is recorded either way
bench/bench.sh --profile profile.json --reps 5     # about ten hours; --quick for a short check
bench/bench.sh --report bench-YYYYMMDD-HHMMSS      # print the report of a finished run again
```

Every measurement is validated, retried on failure, and excluded by name if it never validates. Started from the repository root, a run writes `bench-YYYYMMDD-HHMMSS/` with `run.json` (every parameter, the profile and its hash, the hashes of the scripts), the raw per-point data, the machine's clock and load through the run, and the soak trend, so any figure can be checked without rerunning it. A figure meant for publication comes from a committed tree, which `run.json` records with the commit, against a `softIocPVX` of the PVXS build the profile was calibrated against; the run warns when either is not so. A released `mimus`, given as `MIMUS_BIN`, is recorded by its version and its hash.

The run the published figures come from is archived on Zenodo, as it was written; [`results/`](../results/README.md) says where, and how to check it.

## A machine of its own

`provision-bench-server.sh` turns a blank Ubuntu 24.04 machine into one that runs the benchmark of v1.0.0 as the published runs did. It checks that the machine is bare metal with a single processor socket; builds EPICS base R7.0.8.1 and PVXS 1.5.3 from their tags, in `/opt/epics`; checks that a `softIocPVX` serves a PV that `pvxget` reads; clones this repository at v1.0.0 and checks the commit; installs the v1.0.0 release and the calibrated profile once their hashes match; and sets the governor and the socket buffers the published runs had. What it found and did goes to `~/mimus-bench-notes/machine-notes.txt`, outside the run directory, and it ends by printing the command that starts the run. Each step can be run again, and keeps what is already done and checked.

```bash
bash bench/provision-bench-server.sh --offer <what was rented> --zone <where> --profile profile.json
bash bench/provision-bench-server.sh --help        # every option
```

The profile the published run used is in its `run.json`, once the run is [downloaded into `results/`](../results/README.md#getting-the-run). Taken out byte for byte, it has the hash the script checks, `5cec5eb7d5a1c366`:

```bash
python3 -c 'import json, sys; sys.stdout.write(json.load(open(sys.argv[1]))["profile_contents"])' \
    results/bench-20261228-102744/run.json > profile.json
```

A virtual machine shares its cores with other tenants, and its figures are not comparable with those of bare metal; the script stops there unless given `--allow-vm`.

## Reading a run again

Both scripts read only `raw.csv`, need only `python3`, and work on any directory a run wrote, the published one included.

```bash
python3 bench/analysis/compare-runs.py RUN_DIR [RUN_DIR ...]
python3 bench/analysis/ioc-memory.py RUN_DIR [RATE_HZ]
```

`compare-runs.py` takes each cell of `raw.csv`, one configuration of phase, system, template, connections, channels, rate and cores, and its server's cpu per delivered update. It prints how far the repetitions of a cell scatter within each run, how far the medians of the same cell differ between each pair of runs, and the cells that differ most; given one run, only the first.

`ioc-memory.py` splits `softIocPVX`'s memory three ways, from two phases that each move one thing: 100 000 subscribed records spread over 1 to 20 processes gives what a process costs, and the same records scanning with no consumer what a record costs; what a subscribed record holds beyond both is its channel and its subscription. The fit is made at 1 Hz by default, where no queue holds updates back.
