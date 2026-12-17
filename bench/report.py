"""The benchmark's report, computed from the files a run leaves behind.

    python3 report.py RAW_CSV REJECTED_CSV RUN_DIR CPU_MODEL PHYSICAL_CORES
        [IOC_PER_PROC [DRIFT_RATE_HZ [CLK_TCK]]]

Prints every table and verdict of the run from raw.csv, rejected.csv and the
side files in RUN_DIR. bench.sh runs it at the end of a run and again for
--report, so a run never has to be repeated to correct how it is read.
"""

import csv, glob, json, os, re, statistics as st, sys, textwrap
from collections import defaultdict

rows = list(csv.DictReader(open(sys.argv[1])))
rej = list(csv.DictReader(open(sys.argv[2])))
out, model, nphys = sys.argv[3], sys.argv[4], int(sys.argv[5])
per_proc = sys.argv[6] if len(sys.argv) > 6 else "?"
drift_rate = float(sys.argv[7]) if len(sys.argv) > 7 else 40.0
clk_tck = float(sys.argv[8]) if len(sys.argv) > 8 else 100.0
if not rows:
    print("  nothing validated"); raise SystemExit(1)

def med(v):
    v = sorted(v)
    return st.median(v), ((v[-1]-v[0])/2 if len(v) > 1 else 0.0)

by = defaultdict(list)
for r in rows:
    by[(r["phase"], r["system"], r["template"], int(r["conns"]), int(r["pvs"]),
        float(r["rate_hz"]), int(r["cores"]))].append(r)

def agg(rs):
    w = st.median(float(r["window_s"]) for r in rs)
    pf = st.median(float(r["per_frame"]) for r in rs)
    cpu, sp = med([float(r["server_cpu"]) for r in rs])
    return dict(
        rss=st.median(int(r["rss_kb"]) for r in rs),
        cpu=cpu, spread=sp,
        cli=st.median(float(r["client_cpu"]) for r in rs),
        mb=st.median(int(r["bytes"]) for r in rs)/w/1e6,
        upd=st.median(int(r["bytes"]) for r in rs)/pf/w,
        offered=int(rs[0]["pvs"])*float(rs[0]["eff_hz"]),
        per_frame=pf, window=w,
        mode_share=st.median(float(r["mode_share"]) for r in rs),
        # The fraction of the window that carried data, over the seconds a
        # fully served window touches (41 for 40.0 s), as validate counts them.
        duty=(min(1.0, st.median(float(r["active_s"]) for r in rs)
                  / (int(w) + 1))
              if all(r.get("active_s") not in (None, "") for r in rs) and w
              else None),
        drained=sum(int(r["drained"]) for r in rs),
        conns=int(rs[0]["conns"]),
        subscribe=st.median(float(r["subscribe_s"]) for r in rs),
        startup=st.median(float(r["startup_s"]) for r in rs))

# The side files a run writes beside raw.csv, read by name from the run's own
# directory so that --report finds them too. A missing file is an empty list:
# a run that did not reach a phase has nothing to say about it.
def read_csv(name):
    path = os.path.join(out, name)
    try:
        return list(csv.DictReader(open(path)))
    except OSError:
        return []

def late_ticks(phase):
    # The late ticks MIMUS reports on interrupt. It prints the line only when
    # the count is not zero, so an account without it is zero; a log without
    # the account counts as nothing.
    tot = 0; n = 0
    for f in glob.glob(os.path.join(out, "srv-%s-*.log" % phase)):
        try:
            txt = open(f, errors="replace").read()
        except OSError:
            continue
        if not re.search(r"^emitted\s+\d", txt, re.M):
            continue
        m = re.findall(r"^late ticks\s+(\d+)", txt, re.M)
        tot += int(m[-1]) if m else 0
        n += 1
    return tot, n

# ---- memory
mem = sorted((k[4], agg(v)) for k, v in by.items() if k[0] == "mem")
if mem:
    print("\n  memory, every channel subscribed (proportional set size: a page")
    print("    shared between processes is split among them)")
    print("    %9s %9s %11s %11s" % ("channels", "mem MB", "B/channel", "subscribe s"))
    for pvs, a in mem:
        print("    %9d %9.0f %11.0f %11.1f"
              % (pvs, a["rss"]/1024, a["rss"]*1024/pvs, a["subscribe"]))
    marg = [( (mem[i][1]["rss"]-mem[i-1][1]["rss"])*1024 /
              (mem[i][0]-mem[i-1][0]) ) for i in range(1, len(mem))]
    if marg:
        lo, hi = min(marg), max(marg)
        # No verdict on linearity: the per-channel column is the measurement
        # and the slope a convenience, so its range is printed.
        print("    marginal %.0f B/channel between neighbouring points, ranging"
              % (sum(marg)/len(marg)))
        print("    %.0f to %.0f; the per-channel column above is the measurement."
              % (lo, hi))

# ---- capacity
# How much of a window must have carried data for a cost per update over it to
# mean anything. Whole seconds are counted, so a window served throughout comes
# back a bucket or two short; the rungs that really stopped sit far below 0.90.
SERVED_ENOUGH = 0.90


def capacity(prefix, label, ref_frame=None):
    keys = sorted((k for k in by if k[0].startswith(prefix)),
                  key=lambda k: (k[6], k[4]*k[5]))
    if not keys:
        return
    print("\n  sustained load, %s" % label)
    topped = []
    # Narrow enough that three stacked notes still fit a terminal.
    print("    %5s %5s %11s %9s %6s %8s %8s %8s"
          % ("cores", "conns", "offered/s", "delivrd", "served", "cpu",
             "MB/s", "ns/upd"))
    for k in keys:
        a = agg(by[k])
        share = a["upd"]/a["offered"] if a["offered"] else 0
        notes = [] if a["drained"] else ["client"]
        # A rung at its cpu ceiling reports the ceiling, not the cost. The
        # ceiling is the lesser of the cores and the connections, one session
        # thread each, and 0.88 because a saturated thread blocks on its socket
        # and never reaches 1.0.
        if a["cpu"] >= 0.88 * min(k[6], max(a["conns"], 1)):
            notes.append("cap")
        # A cost per update only while the system keeps up.
        d = a["duty"]
        # Repetitions that disagree are not one measurement.
        if a["cpu"] and a["spread"] / a["cpu"] > 0.15:
            notes.append("spread %.0f%%" % (a["spread"] / a["cpu"] * 100))
        if d is not None and d < SERVED_ENOUGH:
            # Served part of the window, then stopped: no cost per update.
            notes.append("stopped")
        if (share >= 0.90 and a["upd"] and "cap" not in notes
                and (d is None or d >= SERVED_ENOUGH)):
            ns = "%.0f" % (a["cpu"]/a["upd"]*1e9)
        else:
            # Withheld on a capped rung too: its cpu is the budget it was
            # given.
            ns = "-"
        print("    %5d %5d %11.0f %8.0f%% %6s %8.3f %8.1f %8s%s"
              % (k[6], a["conns"], a["offered"], share*100,
                 ("%.0f%%" % (d*100)) if d is not None else "-",
                 a["cpu"], a["mb"], ns.strip(),
                 ("  <- " + ", ".join(notes)) if notes else ""))
        topped.append((k[6], a["offered"], share, notes, a))
    print("    'served' is the fraction of the window in which any byte arrived.")
    print("    Notes: 'cap' the cpu reached its ceiling -- the lesser of the")
    print("    cores given and the connections, since one connection is one")
    print("    session thread -- so the figure is the ceiling, not the cost,")
    print("    and no cost per update is shown for it;")
    print("    'stopped' it served part of the window and then sent nothing;")
    print("    'spread N%' the repetitions disagree by N% of their median, so")
    print("    the median describes none of them; 'client' the consumer never")
    print("    emptied the socket, so the ceiling is the consumer's.")
    # A ladder delivered in full to its top has not found a ceiling: its top
    # rung is the most that was offered.
    best = {}
    for nc, off, share, notes, a in topped:
        if nc not in best or off > best[nc][0]:
            best[nc] = (off, share, notes, a)
    free = [(nc, v) for nc, v in sorted(best.items())
            if v[1] >= 0.99 and "cap" not in v[2] and "client" not in v[2]]
    if free:
        nc, v = free[-1]
        print("    At %s the top rung was delivered in full: %.0f%% of"
              % (" and ".join("%d cores" % n for n, _ in free), v[1]*100))
        print("    %.1f M updates/s for %.2f of %d cores. This ladder did not"
              % (v[0]/1e6, v[3]["cpu"], nc))
        print("    reach %s's ceiling -- %.1f M updates/s is the most that was"
              % (label, v[0]/1e6))
        print("    asked of it, not the most it can serve.")
    # What a saturated server delivered, window by window: every window of a
    # budget's capped rungs measures the same ceiling, and a median can fall
    # between two clusters. MIMUS only: what is said below of a server waiting
    # in its write for the consumer is said of MIMUS's session loop.
    ceil = defaultdict(list)
    for k in keys:
        if prefix != "cap":
            break
        a_ = agg(by[k])
        if (a_["offered"] and a_["upd"] / a_["offered"] < 0.90
                and (a_["duty"] is None or a_["duty"] >= SERVED_ENOUGH)
                and a_["cpu"] >= 0.88 * min(k[6], max(a_["conns"], 1))):
            for r in by[k]:
                w_ = float(r["window_s"]); pf_ = float(r["per_frame"])
                if w_ > 0 and pf_ > 0:
                    ceil[k[6]].append((int(r["bytes"]) / pf_ / w_,
                                       float(r["server_cpu"]),
                                       float(r["client_cpu"])))
    if ceil:
        print("    Where more was offered than the cores given could serve, what")
        print("    each window delivered:")
        for nc_ in sorted(ceil):
            v = sorted(ceil[nc_])
            rs_ = [x[0] for x in v]
            m_ = st.median(rs_)
            print("      %d core%s: %.1f M updates/s, median of %d windows; %.1f to %.1f"
                  % (nc_, "" if nc_ == 1 else "s", m_ / 1e6, len(v),
                     rs_[0] / 1e6, rs_[-1] / 1e6))
            # What the delivered rate moves with, window by window.
            if len(v) >= 5:
                def corr_(xs, ys):
                    mx, my = st.mean(xs), st.mean(ys)
                    sx = sum((x - mx) ** 2 for x in xs) ** 0.5
                    sy = sum((y - my) ** 2 for y in ys) ** 0.5
                    if sx == 0 or sy == 0:
                        return None
                    return sum((x - mx) * (y - my) for x, y in zip(xs, ys)) / (sx * sy)
                cc_ = corr_([x[0] for x in v], [x[2] for x in v])
                cs_ = corr_([x[0] for x in v], [x[1] for x in v])
                if cc_ is not None and cs_ is not None:
                    print("        delivered against cpu, window by window: correlation"
                          " %+.2f with the" % cc_)
                    print("        client's, %+.2f with the server's" % cs_)
            gaps = [(rs_[i + 1] - rs_[i], i) for i in range(len(rs_) - 1)]
            if gaps:
                g_, i_ = max(gaps)
                if g_ > 0.08 * m_ and min(i_ + 1, len(rs_) - i_ - 1) >= 2:
                    lo_, hi_ = v[:i_ + 1], v[i_ + 1:]
                    for lab_, grp_ in (("slow", lo_), ("fast", hi_)):
                        print("        %s group: %.1f-%.1f M/s in %d windows, server %.2f"
                              " cores, client %.2f"
                              % (lab_, grp_[0][0] / 1e6, grp_[-1][0] / 1e6, len(grp_),
                                 st.median(x[1] for x in grp_),
                                 st.median(x[2] for x in grp_)))
        print("    These are the ceiling of the server and its consumer together: a")
        print("    saturated server writes megabytes a tick and waits in that write")
        print("    for the consumer to make room, so the consumer's wake-ups, its")
        print("    receive buffer and the clock of the core it runs on all enter.")
        print("    A spread across windows means one of those changed between them.")
        print("    The cost per update on rungs delivered in full, the ns/upd")
        print("    column, does not depend on them and is the figure for the server")
        print("    alone.")
        cl = [r for r in read_csv("clients.csv") if r["phase"].startswith(prefix)
              and r["phase"] != prefix and r.get("rcvbuf")]
        if cl:
            rb = [int(r["rcvbuf"]) for r in cl if r["rcvbuf"].isdigit()]
            modes = sorted({r["rcv_mode"] for r in cl if r.get("rcv_mode")})
            if rb:
                print("    The consumer's receive buffer ended at %.1f to %.1f MB (%s)."
                      % (min(rb) / 2**20, max(rb) / 2**20, ", ".join(modes) or "?"))
    print("    Cost per update is shown only where the window was served")
    print("    throughout and at least nine tenths of the load was delivered.")
    print("    Below that the cpu is spread over a window the updates were not,")
    print("    and their ratio means nothing. The server's cpu is taken over")
    print("    exactly the span the client counted bytes over, not a slice of it.")
    # Rungs served for only part of the window: how long the server lasted, not
    # a rate it holds.
    part = [(k, agg(by[k])) for k in keys]
    part = [(k, a) for k, a in part
            if a["duty"] is not None and a["duty"] < SERVED_ENOUGH]
    if part:
        served = [a["duty"] * a["window"] for _, a in part]
        print("    On %d rungs the server stopped partway: it delivered for %.0f to"
              % (len(part), min(served)))
        print("    %.0f s of a %.0f s window and then sent nothing more. Those rows"
              % (max(served), st.median([a["window"] for _, a in part])))
        print("    measure how long it lasted, not a rate it can hold.")

capacity("cap", "MIMUS")
capacity("ioccap", "softIocPVX")

# ---- the frontier: which cells softIocPVX serves, and what the limit is of
fr = {(k[4], k[5]): agg(v) for k, v in by.items() if k[0] == "front"}
if fr:
    pops = sorted({p for (p, _) in fr})
    rates = sorted({r for (_, r) in fr})
    print("\n  softIocPVX, share of the offered load delivered")
    print("    %9s" % "records" + "".join("%9s" % ("%g Hz" % r) for r in rates))
    for pv in pops:
        row = "    %9d" % pv
        for r in rates:
            a = fr.get((pv, r))
            if not a:
                row += "%9s" % "-"
            else:
                sh = a["upd"]/a["offered"] if a["offered"] else 0
                row += "%8.0f%%" % (sh * 100)
        print(row)
    over = sorted(((a["upd"] / a["offered"], r, a["window"]) for (_, r), a in fr.items()
                   if a["offered"] and a["upd"] / a["offered"] > 1.005), reverse=True)
    if over:
        _, r, w = over[0]
        print("    Above 100% is the resolution of the count, not more than was")
        print("    offered: softIocPVX posts a whole scan at once, and a %.0f s window"
              % w)
        print("    holds one scan more or less, %.0f%% at %g Hz. The update count is"
              % (100 / (r * w), r))
        print("    also bytes over a mean frame size.")
    # Two candidate limits: a throughput, the same number of updates a second
    # whatever the rate, or a rate per record. The grid of populations is
    # coarse, so each rate only brackets its limit: served at the largest
    # population that delivered, short at the next one up. A throughput fits
    # the data if one number falls inside every rate's bracket.
    SERVED = 0.95

    def share(pv, r):
        a = fr.get((pv, r))
        return a["upd"] / a["offered"] if a and a["offered"] else None

    top, short = {}, {}
    for r in rates:
        ok = [pv for pv in pops if (share(pv, r) or 0) >= SERVED]
        if ok:
            top[r] = max(ok)
        above = [pv for pv in pops if share(pv, r) is not None
                 and share(pv, r) < SERVED and pv > top.get(r, 0)]
        if above:
            short[r] = min(above)
    print("    largest population still delivering %d%% or more, and the next one:"
          % (SERVED * 100))
    for r in rates:
        served = ("%7d records = %8d updates/s" % (top[r], top[r] * r)
                  if r in top else "%7s" % "none")
        fell = ("short at %d records (%.0f%%)" % (short[r], share(short[r], r) * 100)
                if r in short else "short nowhere tried")
        print("      %5g Hz  %s, %s" % (r, served, fell))
    lo = max((top[r] * r for r in rates if r in top), default=0)
    hi = min((short[r] * r for r in rates if r in short), default=float("inf"))
    if len(rates) >= 2 and (top or short):
        if lo < hi:
            upper = ("%d" % hi) if hi != float("inf") else "an unmeasured bound"
            print("    One throughput fits every rate: between %d and %s updates/s"
                  % (lo, upper))
            print("    every rate tried is served below it and short above it. The")
            print("    grid shows no limit on the rate of one record.")
        else:
            r_lo = max((r for r in rates if r in top), key=lambda r: top[r] * r)
            r_hi = min((r for r in rates if r in short), key=lambda r: short[r] * r)
            print("    No single throughput fits: %g Hz was served at %d updates/s,"
                  % (r_lo, top[r_lo] * r_lo))
            print("    %g Hz fell short at %d. The limit depends on the rate of one"
                  % (r_hi, short[r_hi] * r_hi))
            print("    record, not only on the throughput.")

# ---- the split: is the ioc limit per process, or is it the machine
sp = {}
spop = []
for k, v in by.items():
    if k[0] == "split":
        a = agg(v)
        sp[(a["conns"], k[5])] = a       # conns holds the process count
        spop.append(k[4])
if sp:
    procs = sorted({c for (c, _) in sp})
    rates = sorted({r for (_, r) in sp})
    tot = max(spop)
    # A cell says something about softIocPVX only if softIocPVX is what
    # stopped it. A cell that delivered everything offered was never pushed;
    # one that used every core it was given measures this machine; one whose
    # consumer fell behind measures the consumer. Only what is left bounds
    # the server, and only those cells may be divided by the process count.
    FULL = 0.95
    why = {}
    for key, a in sp.items():
        c = key[0]
        sh = a["upd"]/a["offered"] if a["offered"] else 0.0
        if sh >= FULL:
            why[key] = ("offered load", sh)
        elif not a["drained"]:
            why[key] = ("the consumer", sh)
        elif a["cpu"] >= 0.88 * nphys:
            # Every core on the box is gone. Nothing about the server can be
            # read from this cell; a bigger machine would deliver more.
            why[key] = ("this machine", sh)
        elif a["cpu"] >= 0.88 * max(c, 1):
            # The processes used a core each while the machine still had cores
            # free: the limit is per process, so the cell bounds the server and
            # divides by the process count.
            why[key] = ("a core per proc", sh)
        else:
            why[key] = ("the server", sh)
    print("\n  softIocPVX, %d records held fixed, only the split moving" % tot)
    print("    %4s %9s %5s %10s %11s %7s  %s"
          % ("proc", "per proc", "Hz", "offered/s", "delivered/s", "cores",
             "what stopped it"))
    for r in rates:
        for c in procs:
            a = sp.get((c, r))
            if not a:
                continue
            k, sh = why[(c, r)]
            print("    %4d %9d %5g %10d %11d %7.2f  %s (%.0f%%)"
                  % (c, (tot + c - 1) // c, r, a["offered"], a["upd"],
                     a["cpu"], k, sh*100))
    # Is softIocPVX's limit per process? Read only off the cells the server
    # itself stopped, which come in two kinds:
    #
    #   a core per proc -- each process used about a core: the delivered load
    #       divided by the process count is a per-process ceiling.
    #   the server      -- the processes used far less and still fell short:
    #       the limit is inside the server, and dividing a plateau by a growing
    #       process count would invent a decline.
    core_cells = {}
    flat_cells = {}
    for (c, r), (k, _) in why.items():
        if k == "a core per proc":
            core_cells.setdefault(r, []).append((c, sp[(c, r)]))
        elif k == "the server":
            flat_cells.setdefault(r, []).append((c, sp[(c, r)]))
    nsrv = sum(len(v) for v in core_cells.values()) + \
           sum(len(v) for v in flat_cells.values())
    if nsrv:
        print("    Of %d cells, %d were stopped by the server itself -- it ran out"
              % (len(sp), nsrv))
        print("    of its own capacity while this machine still had cores free.")
    verdicts = []
    for r in rates:
        cc = sorted(core_cells.get(r, []))
        if len(cc) >= 2:
            pp = [(c, a["upd"]/c) for c, a in cc]
            lo = min(v for _, v in pp); hi = max(v for _, v in pp)
            print("    %5g Hz, a core each from %d to %d processes: %d to %d"
                  % (r, pp[0][0], pp[-1][0], lo, hi))
            print("            updates/s per process")
            verdicts.append(hi/lo if lo else None)
        elif len(cc) == 1:
            print("    %5g Hz, one cell had a core per process (%d process%s, %d"
                  % (r, cc[0][0], "" if cc[0][0] == 1 else "es",
                     cc[0][1]["upd"]/cc[0][0]))
            print("            updates/s per process), too few to compare")
        fc = sorted(flat_cells.get(r, []))
        if len(fc) >= 2:
            totals = [a["upd"] for _, a in fc]
            cpus = [a["cpu"] for _, a in fc]
            if min(totals) and max(totals)/min(totals) < 1.25:
                print("    %5g Hz, %d to %d processes: the delivered total stopped"
                      % (r, fc[0][0], fc[-1][0]))
                print("            growing at about %d updates/s for %.1f of %d"
                      % (sum(totals)/len(totals), max(cpus), nphys))
                print("            cores. Adding processes bought nothing there, so")
                print("            the limit is inside the server and not the split;")
                print("            dividing that total by the process count would")
                print("            only measure the divisor.")
            else:
                print("    %5g Hz, %d to %d processes: the server was the limit and"
                      % (r, fc[0][0], fc[-1][0]))
                print("            the delivered total still moved, %d to %d"
                      % (min(totals), max(totals)))
                print("            updates/s, without each process reaching a core.")
    good = [v for v in verdicts if v]
    ncore = sum(len(v) for v in core_cells.values())
    nflat = sum(len(v) for v in flat_cells.values())
    if good and max(good) < 1.25:
        # Stated for the cells it was read from, not as a law.
        print("    Where each process did fill a core (%d cell%s), the per-process"
              % (ncore, "" if ncore == 1 else "s"))
        print("    figure is flat within %.0f%%: in that range the ceiling is per"
              % ((max(good) - 1)*100))
        print("    process, and splitting further buys capacity.")
        if nflat:
            print("    It stops being true where the total stops growing (%d cell%s"
                  % (nflat, "" if nflat == 1 else "s"))
            print("    above): from there a limit inside the server takes over, and")
            print("    more processes buy nothing.")
        print("    Either way no softIocPVX figure in this report means anything")
        print("    without the records-per-process it was taken at.")
    elif good:
        print("    Even where each process filled a core the per-process figure")
        print("    varies by a factor of %.1f, so it is not one ceiling."
              % max(good))
    elif not nsrv:
        print("    No cell was stopped by the server: every one was held by the")
        print("    offered load, by every core on this machine, or by the")
        print("    consumer. This grid bounds the harness, not softIocPVX.")
        print("    Raise the rate, or run it on a machine with more cores.")
    else:
        print("    No rate had two cells in which each process filled a core, so")
        print("    no per-process ceiling can be read off this grid.")

    # What splitting actually bought, stated against what it could buy.
    for r in rates:
        have = [(c, sp[(c, r)]) for c in procs if (c, r) in sp]
        if len(have) < 2:
            continue
        lo_c, lo = have[0]; hi_c, hi = have[-1]
        if not lo["offered"]:
            continue
        # Below a tenth of a per cent of the offered load the smaller split
        # delivered nothing that a ratio can be taken against: a few late
        # initial values in forty seconds. Say what each end delivered.
        if lo["upd"] < 0.001 * lo["offered"]:
            print("    %5g Hz  %d process%s delivered nothing; %d delivered %d updates/s"
                  % (r, lo_c, "" if lo_c == 1 else "es", hi_c, hi["upd"]))
            print("            (%.0f%% of the offered load). No multiple can be taken"
                  % (hi["upd"] / hi["offered"] * 100 if hi["offered"] else 0))
            print("            from nothing.")
            continue
        room = min(hi_c / lo_c, lo["offered"] / lo["upd"])
        print("    %5g Hz  %d to %d processes multiplied the delivered load by %.1f;"
              % (r, lo_c, hi_c, hi["upd"]/lo["upd"]))
        print("            %.1f was all the offered load left room for."  % room)
    full = [(c, r) for (c, r), (k, _) in why.items() if k == "offered load"]
    if full:
        least = min(full, key=lambda cr: (cr[1], cr[0]))
        print("    The cheapest split that served everything offered: %d process%s"
              % (least[0], "" if least[0] == 1 else "es"))
        print("    at %g Hz, %d records each." % (least[1], (tot + least[0] - 1)//least[0]))

# ---- per template
types = sorted((k[2], agg(v)) for k, v in by.items() if k[0] == "types")
if types:
    print("\n  per template, 20k channels at 10 Hz")
    print("    %-24s %9s %9s %10s %s" % ("template", "cpu", "MB/s", "B/update",
                                         "frames"))
    for name, a in types:
        # Where one frame size dominates, B/update and the update count are
        # exact; elsewhere they are means, which is why some rows read just
        # above 100%.
        mark = "uniform" if a["mode_share"] >= 0.9 else "mixed, mean"
        print("    %-24s %9.3f %9.1f %10.0f %s"
              % (name, a["cpu"], a["mb"], a["per_frame"], mark))
    nm = [n for n, a in types if a["mode_share"] < 0.9]
    if nm:
        print("    %d of %d templates send no single dominant frame size, so"
              % (len(nm), len(types)))
        print("    their B/update is a measured mean and their share of the")
        print("    offered load is an estimate to within a few per cent. The")
        print("    uniform rows are exact.")

# ---- mixed
mixed = [(k, agg(v)) for k, v in by.items() if k[0] == "mixed"]
if mixed:
    print("\n  the whole profile, both sides")
    print("    %-12s %8s %5s %9s %9s %9s %10s %10s"
          % ("system", "PV", "Hz", "mem MB", "cpu", "MB/s", "B/update",
             "delivered"))
    for k, a in sorted(mixed, key=lambda kv: (kv[0][4], kv[0][5], kv[0][1])):
        sh = a["upd"]/a["offered"] if a["offered"] else 0
        print("    %-12s %8d %5g %9.0f %9.3f %9.1f %10.0f %9.0f%%"
              % (k[1], k[4], k[5], a["rss"]/1024, a["cpu"], a["mb"],
                 a["per_frame"], sh*100))
    # The offered load above is channels x rate. On the mixed database that
    # is a floor, not the truth: driving an enum takes a calcout and
    # compressing an array takes a source record, and those scan too. The
    # generator counted them, so the gap is printed instead of hidden.
    try:
        dbs = list(csv.DictReader(open(out + "/mixed-db.csv")))
    except OSError:
        dbs = []
    seen = set()
    for d in dbs:
        key = (d["pvs"], d["records"], d["scanned"])
        if key in seen:
            continue
        seen.add(key)
        nch, nrec, nsc = int(d["pvs"]), int(d["records"]), int(d["scanned"])
        print("    (%d channels is %d records of which %d are scanned: the"
              % (nch, nrec, nsc))
        print("     string, enum and array kinds need a second record each. Delivered is")
        print("     measured against %d x the rate, the channels a client can"
              % nch)
        print("     subscribe to; the server's own work covers %d scans," % nsc)
        print("     %.0f%% more, so cpu per delivered update is an upper bound"
              % ((nsc/nch - 1)*100 if nch else 0))
        print("     here: some of that cpu produced records no client asked for.)")
    for k, a in sorted(mixed, key=lambda kv: (kv[0][4], kv[0][5], kv[0][1])):
        if a.get("mode_share", 1.0) and a["mode_share"] < 0.5:
            print("    (%s: no single frame size dominates, so B/update is the"
                  " measured mean)" % k[1])
            break
    over = [a for _, a in mixed
            if a["offered"] and a["upd"]/a["offered"] > 1.005]
    if over:
        print("    %d of these rows read above 100%% delivered. A stream whose"
              % len(over))
        print("    frame sizes vary has no exact update count: dividing its bytes")
        print("    by a measured mean carries that mean's error, a few per cent")
        print("    either way. It is the divisor, not a server sending more than")
        print("    it was asked for -- which is why these rows are set aside from")
        print("    the rate certification below.")
    print("    The ioc runs real records of five kinds; MIMUS replays what they")
    print("    produced. This compares the cost of producing that traffic with")
    print("    the cost of reproducing it, not two implementations of one thing.")
    # The attempts this point cost, refused ones included.
    nmix = sum(1 for r in rej if r["phase"] == "mixed")
    if nmix:
        print("    %s at this comparison %s refused and left out; see"
              % ("1 attempt" if nmix == 1 else "%d attempts" % nmix,
                 "was" if nmix == 1 else "were"))
        print("    rejected.csv.")
    # Bytes, cpu and memory are counted; the delivered share is bytes over a
    # mean frame size, and the ioc sends this profile's frames grouped by
    # record kind, so that mean swings with the window.
    io_mix = defaultdict(list)
    for r in rows:
        if r["phase"] == "mixed" and r["system"] == "softiocpvx":
            try:
                io_mix[float(r["rate_hz"])].append(
                    int(r["bytes"]) / float(r["window_s"]))
            except (ValueError, ZeroDivisionError):
                pass
    high = sum(1 for r in rej if r["phase"] == "mixed"
               and re.search(r"delivered (\d+)% of the offered", r["reason"])
               and int(re.search(r"delivered (\d+)%", r["reason"]).group(1)) > 110)
    if io_mix:
        stab = []
        for hz, bv in sorted(io_mix.items()):
            if len(bv) > 1:
                m_ = sorted(bv)[len(bv)//2]
                stab.append((hz, len(bv), (max(bv) - min(bv)) / m_ * 100 if m_ else 0))
        print("    softiocpvx's delivered share on this profile is an estimate, not")
        print("    a count: its frames vary in size and arrive grouped by record")
        print("    kind, so the mean frame size a window sees swings with the kind")
        print("    it lands on.%s"
              % ("" if not high else
                 " %d refused attempt%s read above 110%% on the same"
                 % (high, "" if high == 1 else "s")))
        if high:
            print("    stream the kept ones read below 100% on.")
        if stab:
            print("    Its bytes per second agreed within %s across"
                  % " and ".join("%.2f%% at %g Hz" % (pc, hz) for hz, n_, pc in stab))
            print("    %d repetitions each: the traffic is measured, the frame count"
                  % max(n_ for _, n_, _ in stab))
            print("    is not.")
        print("    Quote its cpu, memory and MB/s here, and take delivered shares")
        print("    from the head to head, where every frame is the same size.")
    # B/update differing between the two sides is the point, and it is also
    # why MB/s must not be read as a like-for-like figure here.
    bs = {k[1]: a["per_frame"] for k, a in mixed}
    if len(bs) > 1 and max(bs.values()) / min(bs.values()) > 1.25:
        print("    The payloads differ here (%s),"
              % ", ".join("%s %.0f B/update" % (n, v)
                          for n, v in sorted(bs.items(), key=lambda x: -x[1])))
        print("    so MB/s is not like for like, and a cost per update would need")
        print("    an update count neither side has exactly on a mixed stream.")
        print("    What compares is the cpu and memory each needs to serve the same")
        print("    channels at the same rate. The strict comparison is the head to")
        print("    head below: same payload both sides, every frame counted.")

# ---- head to head
h = {k: v for k, v in by.items() if k[0].startswith("h2h")}
if h:
    lbl = {"h2h_one": "mimus", "h2h_many": "mimus", "h2h_ioc": "softiocpvx"}
    print("\n  head to head")
    print("    %8s %5s %-12s %6s %9s %9s %9s %10s"
          % ("PV", "Hz", "system", "conns", "mem MB", "cpu", "MB/s", "delivered"))
    for k in sorted(h, key=lambda k: (k[4], k[5], k[0])):
        a = agg(h[k])
        share = a["upd"]/a["offered"] if a["offered"] else 0
        print("    %8d %5g %-12s %6d %9.0f %9.3f %9.1f %9.0f%%"
              % (k[4], k[5], lbl[k[0]], a["conns"], a["rss"]/1024, a["cpu"],
                 a["mb"], min(share, 1.0)*100))
    print("\n    ratios, at matched process counts")
    for pvs, rate in sorted({(k[4], k[5]) for k in h}):
        m = [agg(h[k]) for k in h if k[0] == "h2h_many" and k[4] == pvs and k[5] == rate]
        i = [agg(h[k]) for k in h if k[0] == "h2h_ioc" and k[4] == pvs and k[5] == rate]
        o = [agg(h[k]) for k in h if k[0] == "h2h_one" and k[4] == pvs and k[5] == rate]
        # A point where the ioc delivered nothing still has a memory figure;
        # only the cpu ratio is withheld.
        if m and i and m[0]["upd"] and m[0]["cpu"]:
            mm, ii = m[0], i[0]
            share = ii["upd"]/ii["offered"]*100 if ii["offered"] else 0
            # As in the capacity table: a cost per update only where the window
            # was served throughout.
            i_duty = ii.get("duty")
            if ii["upd"] and (i_duty is None or i_duty >= SERVED_ENOUGH):
                cpu_x = "x%-5.0f" % ((ii["cpu"]/ii["upd"])/(mm["cpu"]/mm["upd"]))
            else:
                cpu_x = "n/a   "
            print("      %6d PV %2g Hz  memory x%-5.0f cpu per update %s"
                  "  ioc delivered %.0f%%%s"
                  % (pvs, rate, ii["rss"]/mm["rss"], cpu_x, share,
                     "" if cpu_x.startswith("x") else " (it stopped partway)"))
        if m and o and o[0]["cpu"]:
            print("                        extra connections cost mimus %+.0f%% cpu"
                  % ((m[0]["cpu"]/o[0]["cpu"] - 1)*100))

# ---- subscription
subs = sorted((k[4], agg(v)) for k, v in by.items() if k[0] == "subs")
if subs:
    print("\n  subscription at scale")
    print("    %9s %13s %10s %10s" % ("channels", "subscribe s", "per 10k", "mem MB"))
    for pvs, a in subs:
        print("    %9d %13.1f %10.2f %10.0f"
              % (pvs, a["subscribe"], a["subscribe"]/pvs*10000, a["rss"]/1024))
    per = [a["subscribe"]/p*10000 for p, a in subs]
    if len(per) >= 2 and min(per) > 0:
        print("    %s" % ("linear in the population - no knee up to %d" % subs[-1][0]
                          if max(per)/min(per) < 1.5 else
                          "NOT linear: %.2f s per 10k at %d, %.2f at %d"
                          % (per[0], subs[0][0], per[-1], subs[-1][0])))

# ---- soak
soak = [(k, agg(v)) for k, v in by.items() if k[0] == "soak"]
if soak:
    k, a = soak[0]
    print("\n  soak")
    print("    %.0f min at %d PV %g Hz: %.0f MB, %.3f cores, %.1f MB/s"
          % (a["window"]/60, k[4], k[5], a["rss"]/1024, a["cpu"], a["mb"]))
    # The soak claims stability over time, so a soak that cannot show its trend
    # says so.
    pts, why_not = [], None
    try:
        pts = [(float(r["t_s"]), int(r["rss_kb"]), float(r["cpu_s"]))
               for r in csv.DictReader(open(out + "/soak-trend.csv"))
               if int(r["rss_kb"]) > 0]
    except OSError:
        why_not = "soak-trend.csv was not written"
    except (ValueError, KeyError) as e:
        why_not = "soak-trend.csv could not be read (%s)" % e
    # Inside the client's window only: a sample after it finds the server with
    # every subscription released.
    soak_rows = [r for r in rows if r["phase"] == "soak"]
    end_t = None
    if soak_rows:
        try:
            sr = soak_rows[0]
            end_t = (float(sr["startup_s"]) + float(sr["subscribe_s"])
                     + float(sr["window_s"]))
        except (ValueError, KeyError):
            end_t = None
    after = [p for p in pts if end_t is not None and p[0] > end_t]
    settled = [p for p in pts if p[0] >= 120 and (end_t is None or p[0] <= end_t)]
    if why_not:
        print("    but its trend cannot be shown: %s, so these are averages"
              % why_not)
        print("    over the window and say nothing about drift within it.")
    elif len(settled) < 4:
        print("    but only %d sample(s) past the two-minute mark survived, of"
              % len(settled))
        print("    %d in the file, which is too few to show drift. These are"
              % len(pts))
        print("    averages over the window; the stability claim is not made.")
    if len(settled) >= 4:
            q = max(1, len(settled)//4)
            early = (settled[q][2]-settled[0][2])/max(settled[q][0]-settled[0][0], 1)
            late = (settled[-1][2]-settled[-1-q][2])/max(settled[-1][0]-settled[-1-q][0], 1)
            r0, r1 = settled[0][1], settled[-1][1]
            print("    ignoring the first two minutes, which contain the subscription")
            print("    cpu %.4f to %.4f cores (%+.1f%%), memory %.0f to %.0f MB (%+.1f%%)"
                  % (early, late, (late/early-1)*100 if early else 0,
                     r0/1024, r1/1024, (r1/r0-1)*100 if r0 else 0))
            # One-sided on memory: growth is what a soak catches; a fall is the
            # allocator returning what the subscription burst borrowed.
            grew = (r1 - r0) / max(r0, 1)
            steady = abs(late/max(early, 1e-9)-1) < 0.05 and grew < 0.02
            print("    %s, over %d samples spanning %.0f min"
                  % ("steady - the short-window figures stand" if steady
                     else "not steady - quote the long-run figure",
                     len(settled), (settled[-1][0]-settled[0][0])/60))
            if steady and grew < -0.02:
                print("    Memory fell %.0f%% within the window. A fall is not a leak;"
                      % (-grew*100))
                print("    the cpu is what had to hold, and did.")
            if after:
                print("    (%d sample(s) after the window was over were left out: by"
                      % len(after))
                print("    then the client had gone and its subscriptions with it.)")

# ---- phase 12: one channel
iop_rows = read_csv("interop.csv")
one = sorted(((k[5], agg(v)) for k, v in by.items() if k[0] == "onechan"),
             key=lambda x: x[0])
if one:
    print("\n  one channel, one connection, one core")
    print("    %12s %12s %8s %8s %8s %8s"
          % ("offered/s", "delivered/s", "delivrd", "cpu", "MB/s", "ns/upd"))
    best_ns = None
    for rate, a in one:
        share = a["upd"] / a["offered"] if a["offered"] else 0
        capped = a["cpu"] >= 0.88
        rung_ok = share >= 0.90 and not capped and (a["duty"] is None
                                                     or a["duty"] >= SERVED_ENOUGH)
        ns = a["cpu"] / a["upd"] * 1e9 if (rung_ok and a["upd"]) else None
        if ns is not None:
            best_ns = (a["offered"], ns)
        print("    %12.0f %12.0f %7.1f%% %8.3f %8.1f %8s%s"
              % (a["offered"], a["upd"], share * 100, a["cpu"], a["mb"],
                 "%.0f" % ns if ns is not None else "-",
                 "  <- cap" if capped else ""))
    top_rate, top = one[-1]
    print("    The top rung put %.1f M updates/s on a single channel, %.1f%% of"
          % (top["upd"] / 1e6, top["upd"] / top["offered"] * 100))
    print("    what was offered, for %.2f of one core." % top["cpu"])
    # One channel against a hundred thousand on one core, at the same load and
    # both served in full: at different loads a tick's fixed cost weighs
    # differently.
    def full_ns(a_):
        if (a_["offered"] and a_["upd"] / a_["offered"] >= 0.90 and a_["cpu"] < 0.88
                and (a_["duty"] is None or a_["duty"] >= SERVED_ENOUGH) and a_["upd"]):
            return a_["cpu"] / a_["upd"] * 1e9
        return None
    ones = {round(a_["offered"]): full_ns(a_) for _, a_ in one}
    refs = {round(agg(v)["offered"]): full_ns(agg(v)) for k, v in by.items()
            if k[0] == "cap1"}
    same = sorted(x for x in ones if ones[x] is not None
                  and any(abs(x - y) <= 0.01 * x and refs[y] is not None for y in refs))
    if same:
        o_load = same[-1]
        r_load = min((x for x in refs if refs[x] is not None),
                     key=lambda x: abs(x - o_load))
        print("    At %.1f M updates/s on one core, one channel cost %.0f ns per"
              % (o_load / 1e6, ones[o_load]))
        print("    update and 100 000 channels %.0f ns (phase 2, same load)."
              % refs[r_load])
    elif best_ns and any(v is not None for v in refs.values()):
        print("    No rung here matches a phase 2 rung's load, so the cost of one")
        print("    channel is not set against that of many.")
    lt, nl = late_ticks("onechan")
    if nl:
        print("    MIMUS counted %d late tick(s) over the %d server run(s) of this phase."
              % (lt, nl))
    burst = [r for r in iop_rows if r["check"] == "burst"]
    if burst:
        b = burst[-1]
        if b["verdict"] == "distinct":
            print("    Read by pvxmonitor, the updates of a 10 MHz burst carry distinct")
            print("    timestamps (%s)." % b["detail"].replace(";", ","))
        elif b["verdict"] == "repeated":
            print("    Read by pvxmonitor, the updates of a 10 MHz burst SHARE their")
            print("    timestamps (%s). This MIMUS build spaces a burst in whole"
                  % b["detail"].replace(";", ","))
            print("    microseconds; the rates above 1 MHz here are right and their")
            print("    timestamps are not, so quote them as throughput only.")
        else:
            print("    The burst timestamps could not be checked: %s." % b["detail"])
    else:
        print("    (Phase 15 did not run, so whether the updates of a burst carry")
        print("    distinct timestamps was not checked.)")

# ---- phase 13: the frontier with the reference client
srows = read_csv("stdclient.csv")
# A run older than the failed column: pvxmonitor's json still holds its error
# count, one line per refused channel. The json of a row is the attempt of its
# point whose update count is the row's.
for r in srows:
    if r.get("failed") not in (None, ""):
        continue
    q = "".join(re.findall(r"queueSize=(\d+)", r["request"])[:1])
    pat = "std-%s-q%s-%s-%s-%s-a*.json" % ("mimus" if r["server"] == "mimus" else "ioc",
                                          q, r["pvs"], r["rate_hz"], r["rep"])
    for f in glob.glob(os.path.join(out, pat)):
        try:
            d = json.load(open(f))
        except (OSError, ValueError):
            continue
        if d.get("updates") == int(r["updates"]):
            r["failed"] = str(d.get("failed", d.get("errors", 0)))
            k = d.get("error_kinds") or {}
            r["error_kind"] = max(k, key=k.get) if k else ""
            break
xc = {k[5]: agg(v) for k, v in by.items() if k[0] == "xcheck"}
if srows or xc:
    def s_share(rs):
        v = []
        for r in rs:
            off = int(r["pvs"]) * float(r["eff_hz"]) * float(r["window_s"])
            if off:
                v.append(int(r["updates"]) / off)
        return st.median(v) if v else None
    def s_failed(rs):
        return [int(r.get("failed") or 0) for r in rs]
    def s_share_ok(rs):
        # The share on the subscriptions the server accepted: a refused one
        # delivers nothing, whatever the client.
        v = []
        for r in rs:
            off = ((int(r["pvs"]) - int(r.get("failed") or 0))
                   * float(r["eff_hz"]) * float(r["window_s"]))
            if off:
                v.append(int(r["updates"]) / off)
        return st.median(v) if v else None
    def s_kind(rs):
        k = [r.get("error_kind") or "" for r in rs if int(r.get("failed") or 0)]
        k = [x for x in k if x]
        return max(set(k), key=k.count) if k else ""
    def span_(v):
        return ("%d" % v[0]) if min(v) == max(v) else ("%d to %d" % (min(v), max(v)))
    def s_served(rs):
        v = [min(1.0, int(r["active_s"]) / (int(float(r["window_s"])) + 1))
             for r in rs if float(r["window_s"]) > 0]
        return st.median(v) if v else None
    grp = defaultdict(list)
    for r in srows:
        grp[(r["server"], "q" if r["request"] else "", float(r["rate_hz"]))].append(r)
    rates = sorted({float(r["rate_hz"]) for r in srows} | set(xc))
    pops = sorted({int(r["pvs"]) for r in srows}
                  | {k[4] for k in by if k[0] == "xcheck"})
    qn = re.findall(r"queueSize=(\d+)", " ".join(r["request"] for r in srows))
    qsize = qn[0] if qn else "?"
    print("\n  the frontier with the reference client, %s channels, one connection"
          % "/".join("%d" % p for p in pops))
    print("    delivered share of the offered load, and in brackets the share of")
    print("    the window in which anything arrived")
    print("    %6s %15s %15s %15s %15s" % ("rate", "MIMUS", "softIocPVX", "softIocPVX",
                                          "softIocPVX"))
    print("    %6s %15s %15s %15s %15s" % ("", "by pvxmonitor", "by this client",
                                          "by pvxmonitor", "pvxmon, q %s" % qsize))
    def cell(sh, sv):
        if sh is None:
            return "-"
        return "%.0f%% (%s)" % (sh * 100, "%.0f%%" % (sv * 100) if sv is not None else "-")
    def s_rate(rs):
        v = [int(r["updates"]) / float(r["window_s"]) for r in rs
             if float(r["window_s"]) > 0]
        return st.median(v) if v else None
    verdicts = []
    for rt in rates:
        m = grp.get(("mimus", "", rt), [])
        i0 = grp.get(("softiocpvx", "", rt), [])
        iq = grp.get(("softiocpvx", "q", rt), [])
        a = xc.get(rt)
        ours = (a["upd"] / a["offered"]) if (a and a["offered"]) else None
        print("    %4g Hz %15s %15s %15s %15s"
              % (rt, cell(s_share(m), s_served(m)),
                 cell(ours, a["duty"] if a else None),
                 cell(s_share(i0), s_served(i0)), cell(s_share(iq), s_served(iq))))
        verdicts.append((rt, s_share(m), s_rate(m), ours, s_share(i0), s_rate(i0),
                         s_served(i0), s_share(iq), i0, iq))
    # pvxmonitor can judge the ioc at a rate if it absorbed more from MIMUS
    # there than the ioc sent it.
    judged = 0; refusals = []
    for rt, mm, mrate, ours, ip, irate, isv, iq, i0, iqr in verdicts:
        if ip is None:
            continue
        if mm is None:
            # pvxmonitor's own capacity was not measured. What the two
            # clients saw can still be compared, but not who limited whom.
            judged += 1
            print("    At %g Hz (pvxmonitor's own capacity was not measured):" % rt)
        elif mm >= 0.95:
            judged += 1
            print("    At %g Hz pvxmonitor keeps up with MIMUS (%.0f%%)." % (rt, mm * 100))
        elif irate is not None and mrate and irate <= 0.5 * mrate:
            judged += 1
            print("    At %g Hz pvxmonitor took %.0f%% of MIMUS's load, %.0f updates/s, %.0f"
                  % (rt, mm * 100, mrate, mrate / max(irate, 1.0)))
            print("    times what softIocPVX sent it, so the shortfall is the server's.")
        else:
            print("    At %g Hz pvxmonitor took %.0f%% of MIMUS's load and softIocPVX sent"
                  % (rt, mm * 100))
            print("    it nearly as much, so this rate cannot tell the server's limit")
            print("    from pvxmonitor's.")
            continue
        # Refused subscriptions first: they take their channels out of the
        # comparison, which is then made on the subscriptions accepted.
        f0, fq = s_failed(i0), s_failed(iqr)
        ipx, iqx = ip, iq
        if any(f0) or any(fq):
            kind = s_kind(i0 + iqr)
            pvs_ = int(i0[0]["pvs"]) if i0 else int(iqr[0]["pvs"])
            if any(f0):
                ipx = s_share_ok(i0)
                print("    softIocPVX answered %s of the %d subscriptions with an error,"
                      % (span_(f0), pvs_))
                print("      and those channels sent nothing; on the subscriptions it")
                print("      accepted, pvxmonitor read %.0f%%." % (ipx * 100))
                refusals.append(ipx)
            if any(fq) and iqr:
                iqx = s_share_ok(iqr)
                print("      With a monitor queue of %s: %s refused, %.0f%% read on the others."
                      % (qsize, span_(fq), iqx * 100))
                refusals.append(iqx)
            if kind:
                print("      The error: %s" % kind)
            else:
                print("      This run counted the error messages without keeping them.")
        if ours is not None:
            agree = abs(ours - ipx) <= max(0.05, 0.10 * max(ours, ipx))
            if ipx != ip:
                print("    The two clients see softIocPVX %s on the subscriptions it accepted:"
                      % ("alike" if agree else "DIFFERENTLY"))
                print("    %.0f%% by this client, %.0f%% by pvxmonitor." % (ours * 100, ipx * 100))
            else:
                print("    The two clients see softIocPVX %s: %.0f%% by this client, %.0f%%"
                      % ("alike" if agree else "DIFFERENTLY", ours * 100, ipx * 100))
                print("    by pvxmonitor.")
        else:
            print("    pvxmonitor sees softIocPVX deliver %.0f%%; this client's point"
                  % (ip * 100))
            print("    did not validate.")
        if ip < 0.50 and isv is not None and isv < SERVED_ENOUGH:
            last = [float(r["last_update_s"]) for r in i0
                    if r["last_update_s"] not in ("", None)]
            dis = sum(int(r["disconnected"]) for r in i0)
            print("      Under pvxmonitor it sent for %s of the window and then"
                  % ("%.0f s" % st.median(last) if last else "part"))
            print("      nothing, %s."
                  % ("with every connection still open" if dis == 0
                     else "after %d disconnection(s)" % dis))
        # Only where the ioc fell short: at a rate it serves, a bigger queue
        # changing nothing says nothing about what limits it.
        if iqx is not None and ipx < 0.90:
            moved = abs(iqx - ipx) > max(0.05, 0.10 * max(iqx, ipx))
            print("      With a monitor queue of %s it delivered %.0f%%%s"
                  % (qsize, iqx * 100, ", so that queue moves the limit."
                     if moved else ": that queue is not what limits it."))
    if verdicts and not judged:
        print("    At no rate here could pvxmonitor be shown not to be the limit, so")
        print("    this phase cannot tell the ioc's limit from the reference client's.")
    if refusals:
        if min(refusals) >= 0.95:
            print("    Every shortfall of softIocPVX by pvxmonitor above is its refused")
            print("    subscriptions: on the ones it accepted, pvxmonitor read it all. A")
            print("    refusal is an error the server sent, not a client falling behind.")
        else:
            print("    Refused subscriptions explain part of the shortfall only: on the")
            print("    ones accepted, pvxmonitor still read less than was sent.")

# ---- phase 14: timing
trows = read_csv("timing.csv")
if trows:
    tg = defaultdict(list)
    for r in trows:
        tg[(r["system"], float(r["rate_hz"]))].append(r)
    print("\n  timing: each interval between two updates of a channel, as a fraction")
    print("    of the period asked for (1.000 is exactly on time)")
    print("    %-11s %5s %10s %7s %7s %7s %7s %7s %9s"
          % ("", "rate", "intervals", "P0.1", "P1", "median", "P99", "P99.9", "in ±10%"))
    res = 0; summary = {}
    for (sysname, rt), rs in sorted(tg.items()):
        def m(k):
            return st.median(float(r[k]) for r in rs)
        n = sum(int(r["intervals"]) for r in rs)
        res += sum(int(r["resyncs"]) for r in rs)
        print("    %-11s %4gHz %10d %7.3f %7.3f %7.3f %7.3f %7.3f %8.2f%%"
              % (sysname, rt, n, m("p001"), m("p01"), m("p50"), m("p99"),
                 m("p999"), m("within10") * 100))
        summary.setdefault(sysname, []).append((rt, m("p01"), m("p99")))
    # Rate by rate: the two servers are not timed at the same rates.
    spread_ = {(sn, rt): max(1 - lo, hi - 1)
               for sn, v in summary.items() for rt, lo, hi in v}
    names_ = {"mimus": "MIMUS", "softiocpvx": "softIocPVX"}
    print("    98% of intervals fall within this share of the period:")
    for rt in sorted({rt for _, rt in spread_}):
        cells = []
        for sn in ("mimus", "softiocpvx"):
            if (sn, rt) in spread_:
                cells.append("%s %.1f%%" % (names_[sn], spread_[(sn, rt)] * 100))
            elif sn in summary:
                cells.append("%s not timed" % names_[sn])
        print("      %4g Hz   %s" % (rt, "   ".join(cells)))
    print("    Arrival is timed per read, so its resolution is how often the")
    print("    server writes: every millisecond for MIMUS, every scan pass for the")
    print("    ioc. A millisecond is a fifth of a per cent of a 2 Hz period and one")
    print("    per cent of a 10 Hz one.")
    # Where MIMUS's spread is no wider than twice that resolution, the figure
    # is the instrument's and not the server's: say so rather than let a
    # reader take 1.2% at 10 Hz for a measured jitter.
    mv = sorted(summary.get("mimus", []))
    at_res = [rt for rt, lo, hi in mv if max(1 - lo, hi - 1) <= 2 * rt / 1000.0]
    if at_res:
        print("    %s MIMUS's spread is within twice that resolution: an upper"
              % ("At every rate here" if len(at_res) == len(mv) else
                 "At " + ", ".join("%g" % x for x in at_res) + " Hz"))
        print("    bound on its jitter, not a measurement of it.")
    if res:
        print("    WARNING: the client lost the frame boundaries %d time(s); the" % res)
        print("    intervals around each loss were dropped, not trusted.")
    lt, nl = late_ticks("timing")
    if nl:
        print("    MIMUS counted %d late tick(s) over the %d server run(s) of this phase."
              % (lt, nl))

# ---- phase 15: the reference tools against MIMUS
if iop_rows:
    tpl = [r for r in iop_rows if r["check"] == "template"]
    tools = ["pvxinfo", "pvxget", "pvxmonitor"]
    names = sorted({r["template"] for r in tpl})
    print("\n  the reference tools against MIMUS, every template served alone")
    if tpl:
        for tool in tools:
            n_ok = sum(1 for r in tpl if r["tool"] == tool and r["verdict"] == "ok")
            print("    %-11s %d of %d templates" % (tool, n_ok, len(names)))
        bad = [r for r in tpl if r["verdict"] != "ok"]
        for r in bad[:10]:
            print("      %s, %s: %s" % (r["template"], r["tool"], r["detail"].replace(";", ",")))
        if len(bad) > 10:
            print("      and %d more in interop.csv" % (len(bad) - 10))
        if not bad:
            print("    Every template was described, read and monitored by the PVXS tools.")
    intro = [r for r in iop_rows if r["check"] == "introspection"]
    if intro:
        r = intro[-1]
        print("    The type description of %s, from softIocPVX and from MIMUS:"
              % r["template"])
        print("    %s (%s)." % (r["verdict"], r["detail"].replace(";", ",")))
    print("    Phoebus, the Archiver Appliance and a PVA gateway are not tested here.")

# ---- integrity
print("\n  data integrity")
print("    %d measurements validated, %d rejected" % (len(rows), len(rej)))

# Does MIMUS deliver what it offers? Over the rungs where it was free to: not
# pinned at its core budget, and drained by the consumer.
acc, nomode = [], 0
for k, v in by.items():
    if k[1] != "mimus":
        continue
    a_ = agg(v)
    if not a_["drained"] or not a_["offered"]:
        continue
    if a_["cpu"] >= 0.88 * min(k[6], max(a_["conns"], 1)):
        continue                      # saturated: it was not free to comply
    if a_["duty"] is not None and a_["duty"] < SERVED_ENOUGH:
        continue
    # Rungs with no dominant frame size count updates as an estimate, which
    # cannot certify a rate either way: set aside and counted.
    if a_["mode_share"] and a_["mode_share"] < 0.9:
        nomode += 1
        continue
    acc.append(a_["upd"] / a_["offered"] * 100)
if acc:
    acc.sort()
    worst = max(acc, key=lambda x: abs(x - 100))
    print("    MIMUS delivered %.4f%% of what it offered across %d rungs it was"
          % (acc[len(acc)//2], len(acc)))
    print("    free to comply with (%.4f to %.4f, worst miss %s%.4f%%)."
          % (acc[0], acc[-1],
             "+" if worst >= 100 or abs(worst - 100) < 5e-5 else "-",
             abs(worst - 100)))
    if abs(worst - 100) < 0.5:
        print("    Every one inside half a per cent, so the offered rate is the")
        print("    delivered rate and the byte accounting needs no correction.")
    else:
        print("    One or more rungs missed by more than half a per cent, so the")
        print("    offered rate is not the delivered rate everywhere; use the")
        print("    delivered column, not the requested one.")
    if nomode:
        print("    %d further rung(s) set aside: on a mixed stream no frame size"
              % nomode)
        print("    dominates, so counting updates as bytes over the modal size is")
        print("    an estimate and cannot certify a rate in either direction.")
else:
    print("    No MIMUS rung was both unsaturated and fully drained, so this run")
    print("    does not certify that the offered rate was the delivered rate.")
if rej:
    seen = defaultdict(int)
    for r in rej: seen[r["reason"]] += 1
    for reason, n in sorted(seen.items(), key=lambda kv: -kv[1])[:8]:
        # Wrapped: a validator's reason can be longer than the report is wide.
        head = "      %3d x " % n
        line = head
        for word in reason.split():
            if len(line) + len(word) + 1 > 96 and line.strip() != head.strip():
                print(line); line = " " * len(head) + word
            else:
                line += ("" if line.endswith(" ") else " ") + word
        print(line.rstrip())
    print("    Rejected points were retried and, where they never validated,")
    print("    left out entirely rather than averaged in.")
noisy = [(k, agg(v)) for k, v in by.items()
         if len(v) > 1 and agg(v)["cpu"] and agg(v)["spread"]/agg(v)["cpu"] > 0.15]
if noisy:
    print("\n    spread above 15% of the median - indicative only:")
    for k, a in noisy[:6]:
        print("      %s %s %d PV %g Hz: %.3f +/- %.3f"
              % (k[1], k[2], k[4], k[5], a["cpu"], a["spread"]))
else:
    print("    every repeated point agreed within 15% of its median")

modes = [float(r["mode_share"]) for r in rows if float(r["mode_share"]) > 0]
if modes:
    print("    frame size was uniform in %.0f%% of frames on the least uniform run"
          % (min(modes)*100))

# ---- the two costs inside softIocPVX, fitted rather than asserted.
#
# A fully served single-type row spends its cpu evaluating records and
# delivering monitors:
#
#     cpu  =  scan x (channels x rate)  +  monitor x (updates delivered)
#
# Rows with no consumer give the scan term alone; subtracting it from a fully
# served row gives the monitor term.
io = [r for r in rows if r["system"] == "softiocpvx"]
# Phase 3's rows, with no consumer, are the authority; a collapsed rung that
# delivered nothing stands in only without them.
def scan_rows(rs):
    out_ = []
    for r in rs:
        try:
            n = int(r["pvs"]) * float(r["eff_hz"])
            if int(r["bytes"]) == 0 and int(r["active_s"] or 0) == 0 and n:
                out_.append((n, float(r["server_cpu"]), int(r["cores"]),
                             int(r["pvs"]), float(r["rate_hz"])))
        except (ValueError, KeyError):
            pass
    return out_
scan_pts = scan_rows([r for r in io if r["phase"] == "scan"])
scan_src = "measured with no consumer attached"
if not scan_pts:
    scan_pts = scan_rows([r for r in io if r["phase"] != "scan"])
    scan_src = "taken from rungs that delivered nothing, for want of phase 3"
scan_ns = [(c_ / n_ * 1e9, nc_, pv_, rt_) for n_, c_, nc_, pv_, rt_ in scan_pts]
if scan_ns:
    v = sorted(x[0] for x in scan_ns)
    scan_med = v[len(v)//2]
    print("\n  the cost of scanning the database, where nothing is delivered")
    print("    (%s)" % scan_src)
    confs = sorted({(x[2], x[3], x[1]) for x in scan_ns})
    for c in confs[:4]:
        print("      %d records at %g Hz on %d core(s)" % c)
    # With two evaluation rates the cost is a line: the slope is the cost of an
    # evaluation, the intercept the floor a server spends doing nothing.
    evals = sorted({round(x[0]) for x in scan_pts})
    if len(evals) >= 2:
        xs_ = [p_[0] for p_ in scan_pts]; ys_ = [p_[1] for p_ in scan_pts]
        mx_ = sum(xs_) / len(xs_); my_ = sum(ys_) / len(ys_)
        sxx_ = sum((x - mx_) ** 2 for x in xs_)
        slope_ = sum((x - mx_) * (y - my_) for x, y in zip(xs_, ys_)) / sxx_
        base_ = my_ - slope_ * mx_
        per_rate = {}
        for n_, c_, nc_, pv_, rt_ in scan_pts:
            per_rate.setdefault(rt_, []).append((c_ - base_) / n_ * 1e9)
        meds_r = {r_: sorted(w_)[len(w_)//2] for r_, w_ in per_rate.items()}
        lo_ = min(meds_r.values()); hi_ = max(meds_r.values())
        print("    %.0f ns per record evaluation, above a floor of %.4f cores that"
              % (slope_ * 1e9, base_))
        print("    the server spends doing nothing (%d rows, least squares)."
              % len(scan_pts))
        print("    Net of that floor, %s:"
              % ", ".join("%.0f ns at %g Hz" % (meds_r[r_], r_) for r_ in sorted(meds_r)))
        if lo_ > 0 and hi_ / lo_ < 1.10:
            print("    the same cost per evaluation at every rate, within %.0f%%,"
                  % ((hi_ / lo_ - 1) * 100))
            print("    which is what the subtraction below assumes.")
        else:
            print("    not the same at every rate (%.0f%% apart), so the line does"
                  % ((hi_ / lo_ - 1) * 100 if lo_ > 0 else 0))
            print("    not describe this server and the subtraction below is only")
            print("    valid near the rates it was measured at.")
        scan_med = slope_ * 1e9
    else:
        print("    %.0f ns per record evaluation (%d rows, %.0f to %.0f)"
              % (scan_med, len(v), v[0], v[-1]))
        print("    One rate only, so this is a measurement and not yet a law: the")
        print("    floor a server spends doing nothing is charged to every")
        print("    evaluation here, and whether the cost depends on the rate is")
        print("    untested. An error in it moves every figure below by the same")
        print("    amount, about %.2f us." % (scan_med / 1e3))
else:
    scan_med = None
    print("\n  the cost of scanning the database could not be separated: no row")
    print("  had the server evaluating records and delivering nothing, which is")
    print("  the only place that term is alone. Phase 3 measures it on purpose;")
    print("  if that step was skipped, the cost per update below carries one")
    print("  record evaluation per update.")

# The monitor term, by the core budget the server was given, which it depends
# on. Single-type rows only: the mixed profile is not one evaluation per
# update. Phases 13 and 14 are left out: they repeat frontier points, or read
# them with a client timing every frame.
mon = defaultdict(list)
for r in io:
    if r["phase"] in ("mixed", "scan", "xcheck", "timing"):
        continue
    try:
        w = float(r["window_s"]); pf = float(r["per_frame"]); b = int(r["bytes"])
        if not (w and pf and b):
            continue
        upd = b / pf / w
        off = int(r["pvs"]) * float(r["eff_hz"])
        act = int(r["active_s"] or 0)
        if not off or upd / off < 0.95:
            continue
        if act / (int(w) + 1) < SERVED_ENOUGH:
            continue
        us = float(r["server_cpu"]) / upd * 1e6
        # One evaluation per delivered update, whatever the rate.
        if scan_med is not None:
            us -= scan_med / 1e3
        mon[int(r["cores"])].append(us)
    except (ValueError, KeyError):
        pass
if mon:
    print("\n  the cost of delivering one update, net of the scan above")
    print("    %8s %6s %10s %10s %10s" % ("cores", "rows", "us/update",
                                          "lowest", "highest"))
    meds = {}
    for nc in sorted(mon):
        v = sorted(mon[nc]); meds[nc] = v[len(v)//2]
        print("    %8d %6d %10.2f %10.2f %10.2f"
              % (nc, len(v), meds[nc], v[0], v[-1]))
    if len(meds) >= 2:
        klo, khi = min(meds, key=meds.get), max(meds, key=meds.get)
        ratio = meds[khi] / meds[klo] if meds[klo] else 0
        if ratio > 1.15:
            print("    This is not one constant. The same delivered update costs")
            print("    %.2f us on %d core(s) and %.2f us on %d -- %.0f%% more --"
                  % (meds[klo], klo, meds[khi], khi, (ratio-1)*100))
            print("    so quoting a single figure means naming the core budget it")
            print("    was taken at. Processes spread over more cores pay for")
            print("    something processes sharing one core do not.")
            # Not `top`: that name is the frontier section's.
            top_budgets = sorted(k for k in meds if k >= 4)
            if len(top_budgets) >= 2:
                tv = [meds[k] for k in top_budgets]
                if min(tv) and max(tv)/min(tv) < 1.08:
                    print("    Above four cores it settles: %.2f to %.2f us across"
                          % (min(tv), max(tv)))
                    print("    %s cores, which is the figure a facility would see."
                          % " and ".join(str(k) for k in top_budgets))
        else:
            print("    Flat within %.0f%% across %d core budgets, so this is one"
                  % ((ratio-1)*100, len(meds)))
            print("    constant and may be quoted as such.")
    all_v = sorted(x for v in mon.values() for x in v)
    print("    Over every fully served row: %.2f us (%d rows, %.2f to %.2f)"
          % (all_v[len(all_v)//2], len(all_v), all_v[0], all_v[-1]))

# ---- the control. A repeated rung, hours later, is what turns the thermal
# question from a caveat into a number.
drift_said = None          # what the control concluded, for the clock below
dr = [agg(v) for k, v in by.items() if k[0] == "drift"]
base = [agg(v) for k, v in by.items()
        if k[0] == "cap1" and float(k[5]) == float(drift_rate)]
if dr:
    d0 = dr[0]
    print("\n  the control: one core at %g Hz, run again at the end" % drift_rate)
    if base and base[0]["cpu"]:
        b0 = base[0]
        ch = (d0["cpu"] - b0["cpu"]) / b0["cpu"] * 100
        print("    %.4f cores at the start of the run, %.4f at the end: %+.1f%%"
              % (b0["cpu"], d0["cpu"], ch))
        # One scheduler tick over the window is the finest difference this rung
        # can show.
        res = (100.0 / (clk_tck * b0["window"] * b0["cpu"])
               if b0["window"] and b0["cpu"] else 0.0)
        # The other floor, usually the larger: the rung's own repetitions.
        rep = max(b0["spread"]/b0["cpu"], d0["spread"]/d0["cpu"]) * 100 \
              if b0["cpu"] and d0["cpu"] else 0.0
        floor = max(3.0, 2*res, 2*rep)
        if res > 10:
            drift_said = "unresolved"
            print("    But one scheduler tick is %.0f%% of that figure, so this rung"
                  % res)
            print("    is too cheap to bound drift at all: it cost %.4f cores where"
                  % b0["cpu"])
            print("    the smallest difference it can express is %.4f. Run the"
                  % (1.0/(clk_tck*b0["window"])))
            print("    control at a higher rate or a longer window before reading")
            print("    anything into the %+.1f%%." % ch)
        elif abs(ch) <= floor:
            drift_said = "flat"
            print("    The same work cost the same within %.1f%%, against a floor of"
                  % abs(ch))
            print("    %.1f%%: one scheduler tick over the window is %.2f%% and the"
                  % (floor, res))
            print("    rung's own repetitions scatter %.1f%% about their median."
                  % rep)
            print("    This machine did not drift over the run, so the two capacity")
            print("    ladders, hours apart, are comparable with each other.")
        elif abs(ch) <= max(10.0, floor):
            drift_said = "some"
            print("    That is more than this rung's noise floor of %.1f%% (one tick"
                  % floor)
            print("    is %.2f%%, the repetitions scatter %.1f%%), so treat any"
                  % (res, rep))
            print("    difference smaller than %.0f%% between the two capacity ladders"
                  % abs(ch))
            print("    as unresolved. The head-to-head phase is unaffected: it runs")
            print("    both systems within two minutes of each other at every point.")
        else:
            drift_said = "drifted"
            print("    The machine changed by %.0f%% during the run, far outside this"
                  % abs(ch))
            print("    rung's %.1f%% noise floor. Do not compare the two capacity"
                  % floor)
            print("    ladders with each other -- quote only the head-to-head phase,")
            print("    which is time-paired at every point.")
            print("    Check the clock line below, then rerun on an idle machine.")
    else:
        print("    %.4f cores, but phase 2 has no matching rung at %g Hz to"
              % (d0["cpu"], drift_rate))
        print("    compare it with, so this run cannot bound its own drift.")
elif any(k[0].startswith("cap") for k in by) and any(
        k[0].startswith("ioccap") for k in by):
    print("\n  the control was not run, so the two capacity ladders -- taken")
    print("  hours apart, in cores of cpu time -- cannot be shown to have been")
    print("  taken on a machine of unchanged speed. Compare them only as far as")
    print("  the clock line below allows; the head-to-head phase is unaffected.")

# ---- the clock. Context for the control above, not a second verdict.
#
# Only samples with at least half a core busy count, and the frequency is
# khz_max: the core doing the work is the fastest, the idle ones sit at the
# governor's floor.
try:
    mt = list(csv.DictReader(open(out + "/machine.csv")))
except OSError:
    mt = []
mt = [r for r in mt if r.get("khz_max")]
try:
    ncpu = int(json.load(open(out + "/run.json"))["machine"]["cpus_logical"])
    ncpu_said = ""
except (OSError, ValueError, KeyError, TypeError):
    ncpu = 2 * nphys if nphys else 0
    ncpu_said = " (taken as twice the physical cores; run.json does not say)"
if len(mt) >= 2:
    span = (int(mt[-1]["t"]) - int(mt[0]["t"])) / 60.0
    has_busy = any(r.get("busy_pct") not in (None, "") for r in mt) and ncpu
    print("\n  the clock, %d samples over %.0f minutes" % (len(mt), span))
    def pct(v, q):
        v = sorted(v)
        return v[min(len(v) - 1, int(q * len(v)))]
    work = []
    if has_busy:
        work = [int(r["khz_max"]) / 1e6 for r in mt
                if r.get("busy_pct") not in (None, "")
                and int(r["busy_pct"]) / 100.0 * ncpu >= 0.5]
    if not has_busy:
        allf = [int(r["khz_max"]) / 1e6 for r in mt]
        print("    the fastest core ran %.2f to %.2f GHz over the whole run. This"
              % (min(allf), max(allf)))
        print("    trace does not say which samples were taken while a measurement")
        print("    was running, so it cannot separate drift from the governor")
        print("    idling between phases. The control above is the bound on drift.")
    elif len(work) >= 10:
        lo5, med_, hi95 = pct(work, 0.05), pct(work, 0.50), pct(work, 0.95)
        sp = (hi95 - lo5) / hi95 * 100 if hi95 else 0
        print("    while a measurement was running (%d samples with at least half"
              % len(work))
        print("    a core busy of %d cpus), the working core ran at %.2f GHz," % (ncpu, med_))
        print("    %.2f to %.2f GHz between the 5th and 95th percentiles (%.0f%%)."
              % (lo5, hi95, sp))
        if ncpu_said:
            print("    (%s)" % ncpu_said.strip(" ()"))
        if sp <= 5:
            print("    The clock held under load for the whole run.")
        elif drift_said is None:
            print("    That spread is wide and no control rung was run, so nothing")
            print("    bounds it: compare systems inside the head-to-head phase,")
            print("    which is time-paired at every point.")
        else:
            print("    That is a range over many different kinds of work, light and")
            print("    heavy; the control rung above is the same work on the same")
            print("    configuration at both ends of the run, and it decides.")
    else:
        print("    fewer than ten samples had half a core busy, so the trace says")
        print("    nothing about the clock a measurement ran at. The control above")
        print("    is the bound on drift.")
    # The temperature only where a sensor reads like a processor: hwmon
    # numbering is not stable, and temp1 may be the board.
    temps = [int(r["milli_c"]) / 1000.0 for r in mt if r.get("milli_c")]
    plaus = [t for t in temps if 20.0 <= t <= 110.0]
    if plaus and len(plaus) >= 0.5 * len(temps):
        print("    package temperature %.0f to %.0f C" % (min(plaus), max(plaus)))
    elif temps:
        print("    a temperature sensor was readable but reported %.0f to %.0f C,"
              % (min(temps), max(temps)))
        print("    which is not a processor under load; no usable sensor here.")
else:
    print("\n  the clock was not readable on this machine. The control above is")
    print("  the only bound on drift; without it, compare systems inside the")
    print("  head-to-head phase, which is time-paired by construction.")

# The model on its own line: a real one runs to forty characters and
# pushed this past the width every other line keeps to.
print("\n  %s, %d physical cores." % (model, nphys))
print("  Loopback, calc-based records on the ioc side.")
print("  softIocPVX at %s records per process." % per_proc)
# What the two servers were built from, so a figure can be traced to a build
# and not only to this script. Older runs did not record it.
try:
    sw = json.load(open(out + "/run.json")).get("software", {})
    if sw.get("pvxs_epics_versions"):
        print("  Built with %s." % sw["pvxs_epics_versions"].replace(";", ", ")[:80])
    if sw.get("mimus_sha256"):
        print("  MIMUS binary %s, source %s; softIocPVX binary %s."
              % (sw["mimus_sha256"], sw.get("mimus_source", "?"),
                 sw.get("softiocpvx_sha256", "?")))
except (OSError, ValueError):
    pass
# The two parameters that change every number.
try:
    meta = json.load(open(out + "/run.json"))["parameters"]
    print("  %s repetitions per point, %s s windows, consumer echo %s."
          % (meta["reps"], meta["window_s"],
             ("every %gs" % meta["echo_s"]) if meta["echo_s"] else "OFF"))
    # The phases that set their own count, as the points kept show it, in the
    # order they ran: the count above is not theirs.
    most = {}
    for r in rows:
        try:
            most[r["phase"]] = max(most.get(r["phase"], 0), int(r["rep"]))
        except (KeyError, ValueError):
            pass
    own = {}
    for ph, n in most.items():
        if n != int(meta["reps"]):
            own.setdefault(n, []).append(ph)
    if own:
        def and_(v):
            return v[0] if len(v) == 1 else ", ".join(v[:-1]) + " and " + v[-1]
        text = ("Phases that set their own count: "
                + "; ".join("%s %d" % (and_(v), n)
                            for n, v in sorted(own.items(), reverse=True)) + ".")
        for line in textwrap.wrap(text, 74):
            print("  " + line)
    print("  Every parameter of the run is in run.json beside the csv.")
except (OSError, ValueError, KeyError):
    print("  (run.json was not written, so the csv does not carry its own")
    print("  parameters; the echo setting and the repetition count are lost.)")
print("  Those choices bound what these numbers mean.")
