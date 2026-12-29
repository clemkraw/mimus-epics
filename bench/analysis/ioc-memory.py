"""What softIocPVX's memory is made of, from one bench run.

    python3 ioc-memory.py RUN_DIR [RATE_HZ]

raw.csv gives the memory of the IOC processes at the end of each window, as
their proportional set size summed. Two phases of a run hold everything else
still and move one thing:

  split  100 000 records, every one subscribed, in 1 to 20 processes: the
         slope against the number of processes is what a process costs
         before any record is loaded;
  scan   100 000 records in 4 processes, with no consumer attached: net of
         the processes, what a record costs.

What a subscribed record holds beyond those two is the cost of its channel
and its subscription, together. The fit is made at RATE_HZ, 1 Hz by default,
where every update is delivered and no queue holds updates back; it is given
with and without the one-process point. 1 MB is 10^6 bytes.
"""

import collections, csv, os, statistics as st, sys

if len(sys.argv) not in (2, 3):
    sys.exit(__doc__)
run = sys.argv[1]
rate = sys.argv[2] if len(sys.argv) == 3 else "1"

cells = collections.defaultdict(list)
for r in csv.DictReader(open(os.path.join(run, "raw.csv"))):
    if r["system"] != "softiocpvx" or r["phase"] not in ("split", "scan") or r["rate_hz"] != rate:
        continue
    try:
        cells[(r["phase"], int(r["conns"]), int(r["pvs"]), int(r["subscribed"]))].append(float(r["rss_kb"]) * 1024)
    except ValueError:
        pass
mean = {k: st.mean(v) for k, v in cells.items()}

split = sorted((k[1], v) for k, v in mean.items() if k[0] == "split" and k[2] == k[3])
scan = [(k, v) for k, v in mean.items() if k[0] == "scan" and k[3] == 0]
if len(split) < 3 or len(scan) != 1:
    sys.exit("%s: needs the split phase at %s Hz (three process counts at least) and one"
             " scan cell at %s Hz" % (run, rate, rate))
records = {k[2] for k, _ in mean.items() if k[0] == "split"}
if len(records) != 1:
    sys.exit("%s: the split phase holds more than one population" % run)
records = records.pop()
(_, scan_procs, scan_records, _), scan_mem = scan[0]

print("%s, softIocPVX at %s Hz" % (os.path.basename(os.path.normpath(run)), rate))
print("  split, %d records, all subscribed: %s"
      % (records, ", ".join("%d proc %.1f MB" % (p, v / 1e6) for p, v in split)))
print("  scan, %d records in %d processes, none subscribed: %.1f MB" % (scan_records, scan_procs, scan_mem / 1e6))


def fit(points):
    xs = [p for p, _ in points]
    ys = [v for _, v in points]
    mx, my = st.mean(xs), st.mean(ys)
    slope = sum((x - mx) * (y - my) for x, y in zip(xs, ys)) / sum((x - mx) ** 2 for x in xs)
    return slope, my - slope * mx


for name, points in (("every point", split), ("without 1 proc", split[1:])):
    per_proc, at_zero = fit(points)
    per_record = (scan_mem - scan_procs * per_proc) / scan_records
    per_subscribed = at_zero / records
    print("  %-15s per process %.2f MB, per record %.0f B, per channel and subscription %.0f B"
          " (a subscribed record %.0f B)"
          % (name, per_proc / 1e6, per_record, per_subscribed - per_record, per_subscribed))
