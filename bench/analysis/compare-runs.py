"""How far the repetitions of a bench run, and bench runs between them, agree,
cell by cell.

    python3 compare-runs.py RUN_DIR [RUN_DIR ...]

A cell is one configuration of raw.csv: phase, system, template, connections,
channels, rate and cores. Its figure is the server's cpu per delivered update,
in nanoseconds, where updates = bytes / per_frame over the window. Points that
used less than 0.05 cores are left out: a few scheduler ticks would move them
by per cents.

For each system the script prints how far a cell's repetitions scatter within
each run (standard deviation over mean), how far the median of the same cell
differs between each pair of runs, and the cells that differ most. Only cells
present in both runs of a pair are compared. Given one run, only the first is
printed.
"""

import collections, csv, itertools, os, statistics as st, sys

if len(sys.argv) < 2:
    sys.exit(__doc__)
runs = sys.argv[1:]


def load(run):
    cells = collections.defaultdict(list)
    for r in csv.DictReader(open(os.path.join(run, "raw.csv"))):
        key = (r["phase"], r["system"], r["template"], r["conns"], r["pvs"], r["rate_hz"], r["cores"])
        try:
            ups = float(r["bytes"]) / float(r["per_frame"]) / float(r["window_s"])
            cpu = float(r["server_cpu"])
        except (ValueError, ZeroDivisionError):
            continue
        if ups > 0 and cpu >= 0.05:
            cells[key].append(cpu / ups * 1e9)
    return cells


def pct(sorted_values, q):
    return sorted_values[min(len(sorted_values) - 1, int(q * len(sorted_values)))]


def name(run):
    return os.path.basename(os.path.normpath(run))


def label(key):
    phase, system, template, conns, pvs, rate, cores = key
    return "%s %s, %s conn, %s ch, %s Hz, %s cores" % (phase, template[:24], conns, pvs, rate, cores)


data = {run: load(run) for run in runs}
systems = sorted({k[1] for cells in data.values() for k in cells})

for system in systems:
    print("%s, cpu per delivered update" % system)
    print("  within a run: scatter of the repetitions (sd / mean), cells of 3 or more")
    for run in runs:
        cv = sorted(100 * st.stdev(v) / st.mean(v)
                    for k, v in data[run].items() if k[1] == system and len(v) >= 3)
        if cv:
            print("    %-24s %3d cells  median %.1f%%  p90 %.1f%%  max %.1f%%"
                  % (name(run), len(cv), st.median(cv), pct(cv, 0.9), cv[-1]))
    if len(runs) > 1:
        print("  between runs: difference of the medians of the same cell")
    for a, b in itertools.combinations(runs, 2):
        common = [k for k in data[a] if k in data[b] and k[1] == system]
        if not common:
            continue
        diff = {k: 100 * (st.median(data[a][k]) / st.median(data[b][k]) - 1) for k in common}
        size = sorted(abs(d) for d in diff.values())
        print("    %s against %s: %d cells, |difference| median %.1f%%  p90 %.1f%%  max %.1f%%,"
              " signed median %+.1f%%"
              % (name(a), name(b), len(size), st.median(size), pct(size, 0.9), size[-1],
                 st.median(diff.values())))
        for k in sorted(common, key=lambda k: -abs(diff[k]))[:5]:
            print("      %+6.1f%%  %6.0f against %6.0f ns  %s"
                  % (diff[k], st.median(data[a][k]), st.median(data[b][k]), label(k)))
    print()
