# Benchmark runs

The figures in the [README](../README.md#results) come from one complete run of [`bench/bench.sh`](../bench/README.md). The run is archived on Zenodo as a dataset of its own, apart from the code, as the run wrote it: the raw data of every measurement, the report that data produces, and `SHA256SUMS` over every file. Nothing in it has been edited. The run's own `README-data.md` says what each file holds, and its `run.json` records every parameter, the machine, the hashes of the binaries and the scripts, and the calibrated profile itself.

| Run | Dataset | Started | Measurements |
|---|---|---|---|
| `bench-20261228-102744` | [doi:10.5281/zenodo.25758261](https://doi.org/10.5281/zenodo.25758261) | 28 December 2026, 10:31 CET, for 9 h 56 | 658 validated, 0 rejected |

It ran:

- **MIMUS** 1.0.0, the x86_64 binary of the [v1.0.0 release](https://github.com/clemkraw/mimus-epics/releases/tag/v1.0.0) (sha256 `eac05352bffa8b99…`), and the benchmark of the same commit, `db6a1e0`.
- **The reference**: `softIocPVX` of PVXS 1.5.3, built against EPICS base 7.0.8.1 and libevent 2.1.12, with the profile calibrated against it (sha256 `5cec5eb7d5a1c366…`).
- **The machine**: an AMD Ryzen 5 5600G, 6 cores and 12 threads, under Ubuntu 24.04 with kernel 7.0.0-44, the governor at `performance`, boost and SMT on, and the socket buffers `run.json` gives. Server and consumers talk over the loopback.

The profile was calibrated on 10 December 2026, before the release, so its manifest gives MIMUS 0.1.0. Nothing under `src/` or `crates/` changed between the last commit before that calibration, `e66efcc`, and v1.0.0.

Every point validated at its full count of repetitions: five, except for the phases that set their own, which the end of `report.txt` lists.

## Getting the run

From the repository root, download the archive, check it, and unpack it here, where `git` ignores it:

```bash
curl -L -o bench-20261228-102744.zip \
    'https://zenodo.org/records/25758261/files/bench-20261228-102744.zip?download=1'
echo 'bab15a6188b86e0c08ce449077ce1f5fd53f5276068b5436d1ac6b0170bee170  bench-20261228-102744.zip' \
    | sha256sum -c
unzip -q bench-20261228-102744.zip -d results
```

## Checking the run

Every file is as the run wrote it:

```bash
cd results/bench-20261228-102744 && sha256sum --quiet -c SHA256SUMS
```

The report is what the data produces. `bench.sh --report` rebuilds it from the directory alone, without EPICS, and `report.txt` is that output with its colours removed:

```bash
git worktree add /tmp/mimus-v1.0.0 v1.0.0          # the benchmark the run used
/tmp/mimus-v1.0.0/bench/bench.sh --report results/bench-20261228-102744 2>&1 \
    | sed 's/\x1b\[[0-9;]*m//g' | cmp - results/bench-20261228-102744/report.txt
```

It rebuilds byte for byte, and `--report` changes nothing in the directory it reads.

## How far its repetitions agree

[`bench/analysis/compare-runs.py`](../bench/analysis/compare-runs.py) takes each cell of the run, one configuration of phase, system, template, connections, channels, rate and cores, on the server's cpu per delivered update:

```bash
python3 bench/analysis/compare-runs.py results/bench-20261228-102744
```

The repetitions of a cell scatter by 1.3 % of their mean in the median for MIMUS, 3.1 % at the 90th percentile, and by 0.6 % and 1.1 % for `softIocPVX`. Given a run from another machine, or a later run on this one, the same script compares the two cell by cell.

## What softIocPVX's memory is made of

[`bench/analysis/ioc-memory.py`](../bench/analysis/ioc-memory.py) splits `softIocPVX`'s memory three ways, from two phases of the run that each move one thing: 100 000 subscribed records spread over 1 to 20 processes, and 100 000 records scanning with no consumer attached.

```bash
python3 bench/analysis/ioc-memory.py results/bench-20261228-102744
```

At 1 Hz: 4.8 MB a process (3.5 MB leaving out the one-process point), 3.3 kB a record, and 25.1 kB a subscribed channel beyond its record, the channel and its subscription together.
