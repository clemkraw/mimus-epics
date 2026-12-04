"""Validates one measurement point: appends it to raw.csv, or records in
rejected.csv why it was refused and exits 1.

    python3 validate.py PHASE SYSTEM TEMPLATE CONNS PVS RATE EFF_RATE CORES
        REP ATTEMPT RSS_KB TICKS_BEFORE TICKS_AFTER CLIENT_TICKS_BEFORE
        CLIENT_TICKS_AFTER CLK_TCK STARTUP_S ALIVE RESULT_STEM SERVER_LOG
        TRACE WINDOW RAW_CSV REJECTED_CSV

Called by validate() in bench.sh, which passes the point's parameters, the
server's memory and cpu ticks, where the consumers wrote their results, the
server log and its tick trace.
"""

import glob, json, os, re, sys
(ph, system, tm, conns, pvs, rate, eff, nc, rep, att, rss, b, a, cb, ca, hz,
 startup, alive, stem, srvlog, trace, window, raw, rej) = sys.argv[1:25]

def reject(reason):
    open(rej, "a").write("%s,%s,%s,%s,%s,%s,%s,%s,%s\n"
        % (ph, system, tm, conns, pvs, rate, nc, att, str(reason).replace(",", ";")))
    raise SystemExit(1)

if alive != "1":
    reject("server died during the window")
# Read by name, not globbed: the set of files is known, and an unexpected one
# must be refused, not summed in.
want = ["%s-%d.json" % (stem, i) for i in range(int(conns))]
missing = [f for f in want if not os.path.exists(f)]
extra = [f for f in glob.glob(stem + "-*.json") if f not in want]
if missing and len(missing) == len(want):
    reject("no drain output at all")
if missing:
    reject("%d of %s consumers wrote no result" % (len(missing), conns))
if extra:
    reject("%d unexpected consumer result(s) under this point's name; a "
           "previous point reused it" % len(extra))
files = want

got = subs = 0; per = []; wins = []; shares = []; drained = 0; sub_s = 0.0
spans = []; bounds = []; actives = []
active_union = set(); have_union = 0
own = []
nf = acc = 0; mix = 0.0
for f in files:
    try:
        d = json.load(open(f))
    except Exception as e:
        reject("drain output unreadable: %s" % e)
    if "error" in d:
        reject("drain: %s" % d["error"])
    got += d.get("bytes", 0); subs += d.get("subscribed", 0)
    spans.append((d.get("bytes", 0), d.get("window_s", 0.0)))
    if d.get("win_start") and d.get("win_end"):
        bounds.append((d["win_start"], d["win_end"]))
    if d.get("active_s") is not None:
        actives.append(d["active_s"])
    if isinstance(d.get("active"), list):
        active_union.update(d["active"])
        have_union += 1
    if d.get("per_frame"): per.append(d["per_frame"])
    if d.get("window_s"): wins.append(d["window_s"])
    if d.get("mode_share"): shares.append(d["mode_share"])
    if d.get("drained"): drained += 1
    sub_s = max(sub_s, d.get("subscribe_s", 0.0))
    if "client_cores" in d:
        own.append(d["client_cores"])
    nf += d.get("frames", 0); acc += d.get("sampled", 0)
    if d.get("mix_spread") is not None:
        mix = max(mix, d["mix_spread"])

# Each check has caught a real error at least once.
if subs != int(pvs):
    reject("only %d of %s channels subscribed" % (subs, pvs))
# Up, fully subscribed and silent. If the consumer drained its socket the
# server simply sent nothing, and that zero is published: it is the collapse
# the comparison exists to show. Silence from a consumer that never drained is
# a broken transport and is refused.
if got == 0 and drained == 0:
    reject("nothing delivered and the consumer never drained; the transport "
           "is broken")
if not per or min(per) <= 0:
    reject("no frame size could be measured")

# The update count: from the mix measured inside the window once two thousand
# frames were walked, from the histogram otherwise.
exact = nf > 0 and acc >= 2000
if exact:
    upd = float(nf)
    per_used = got / nf
else:
    upd = got / max(per)
    per_used = max(per)

# The server's cost, over exactly the span the bytes were counted over; the
# fixed sample is a fallback only.
srv = (int(a) - int(b)) / int(hz) / float(window)
srv_span = float(window)
if bounds and trace:
    try:
        tr = []
        for line in open(trace):
            parts = line.split()
            if len(parts) == 2:
                tr.append((float(parts[0]), int(parts[1])))
        tr.sort()
        lo_t, hi_t = min(b_ for b_, _ in bounds), max(e_ for _, e_ in bounds)
        # The last sample at or before the window opened, and the first at or
        # after it closed: the tick delta between them covers the window and
        # no more than half a second either side.
        before = [x for x in tr if x[0] <= lo_t]
        after = [x for x in tr if x[0] >= hi_t]
        if before and after:
            t0_, k0_ = before[-1]; t1_, k1_ = after[0]
            if t1_ > t0_ and k1_ >= k0_:
                srv = (k1_ - k0_) / int(hz) / (t1_ - t0_)
                srv_span = t1_ - t0_
            else:
                # Keep the fallback, but make it visible: srv_span_s then
                # differs from window_s, which is the signature to look for.
                srv_span = -abs(float(window))
    except (OSError, ValueError):
        pass
# The client's own figure where it reported one; /proc otherwise. A
# consumer spread over several connections is several processes, so the
# per-client cores add.
if own:
    cli = sum(own)
else:
    cli = max(0.0, (int(ca) - int(cb)) / int(hz) / float(window))
if srv < 0:
    reject("cpu counter went backwards")

# The span the rates are taken over: the one that reproduces, from the summed
# bytes, the sum of each consumer's own rate. A server may close some streams
# early, and the longest window would charge their idle time as receiving.
_br = sum(b_ / w_ for (b_, w_) in spans if w_ > 0 and b_)
w = (got / _br) if _br > 0 else (max(wins) if wins else float(window))

if per and got and w and upd:
    # A cost per update below a clock cycle is a broken cpu sample, not a fast
    # server. Server cpu and updates are taken over the same span.
    implied_ns = srv / (upd / w) * 1e9 if upd else 0.0
    if 0 < implied_ns < 5.0:
        reject("implies %.2f ns per update, which is below one clock cycle; "
               "the cpu sample is wrong" % implied_ns)

# The seconds that carried bytes, unioned across consumers where each reported
# them: if any consumer received in a second, the server was working in it.
if have_union and have_union == len(files):
    act = len(active_union)
else:
    act = min(actives) if actives else None

# Against the seconds a fully served window touches: 40.0 s spans buckets 0 to
# 40, which is 41.
slots = int(w) + 1 if w else 0
duty = (min(1.0, act / slots)) if (act is not None and slots) else None

offered = int(pvs) * float(eff) * w
share = upd / offered if offered else 1.0
# A tiny share is a result where the consumer drained its socket (the server
# was overwhelmed), and a broken transport where it never did.
if share <= 0.05 and drained == 0:
    reject("delivered %.2f%% and the consumer never drained; the transport is broken"
           % (share * 100))

# A window cut short that never settled saw no steady state, and more than 110%
# of the offered load means it caught a backlog. Phases 1 and 7 publish memory
# and subscription time, not rates, and are exempt.
if (drained == 0 and w < 0.6 * (float(window) + 25.0)
        and ph not in ("mem", "subs")):
    reject("the window ran %.1f s of %.0f and never settled; no steady state "
           "was observed at this point" % (w, float(window) + 25.0))

if share > 1.10 and ph not in ("mem", "subs"):
    reject("delivered %.0f%% of the offered load; the window never reached "
           "steady state (frame mix varied by %.0f%% across samples)"
           % (share * 100, mix * 100))

# A ceiling the consumer had no part in: the server's own count of what it
# emitted. Nothing can arrive that was not sent. Skipped, never failed, when
# the log does not carry it.
if srvlog:
    try:
        txt = open(srvlog, errors="replace").read()
        # The label and the number are a padded column apart.
        hits = re.findall(r"^emitted\s+(\d[\d,_]*)\s*$", txt, re.M)
        if hits:
            emitted = int(re.sub(r"[,_ ]", "", hits[-1]))
            if emitted > 0 and upd > emitted * 1.05:
                reject("counted %.0f updates in the window but the server "
                       "reports emitting only %d in its whole life; the count "
                       "is impossible" % (upd, emitted))
    except OSError:
        pass

# The frame size written out is the one the update count came from, so
# anything downstream that divides bytes by it recovers that same count.
open(raw, "a").write(
    "%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%.4f,%.4f,%.1f,%d,%.2f,%.3f,%d,%d,%.2f,%s,"
    "%s,%.1f\n"
    % (ph, system, tm, conns, pvs, rate, eff, nc, rep, rss, srv, cli, w, got,
       per_used, sum(shares)/len(shares) if shares else 0.0,
       drained, subs, sub_s, startup,
       act if act is not None else "", srv_span))

# clients.csv, beside raw.csv: the receive buffer each consumer ended with and
# how many reads its window took.
outdir = os.path.dirname(raw)
cpath = os.path.join(outdir, "clients.csv")
new = not os.path.exists(cpath)
with open(cpath, "a") as f:
    if new:
        f.write("phase,system,conns,pvs,rate_hz,cores,rep,client,rcvbuf,rcv_mode,"
                "reads,bytes,window_s,client_cores\n")
    for i, fn in enumerate(files):
        d = json.load(open(fn))
        f.write("%s,%s,%s,%s,%s,%s,%s,%d,%s,%s,%s,%s,%s,%s\n" % (
            ph, system, conns, pvs, rate, nc, rep, i, d.get("rcvbuf", ""),
            d.get("rcv_mode", ""), d.get("reads", ""), d.get("bytes", ""),
            d.get("window_s", ""), d.get("client_cores", "")))

# The timing phase's own result: how far each channel's intervals strayed.
if ph == "timing":
    tpath = os.path.join(outdir, "timing.csv")
    new = not os.path.exists(tpath)
    keys = ("intervals", "updates", "resyncs", "p001", "p01", "p50", "p99",
            "p999", "min", "max", "within10")
    with open(tpath, "a") as f:
        if new:
            f.write("system,pvs,rate_hz,eff_hz,rep,client," + ",".join(keys) + "\n")
        for i, fn in enumerate(files):
            t = json.load(open(fn)).get("timing")
            if t and t.get("intervals"):
                f.write("%s,%s,%s,%s,%s,%d,%s\n" % (
                    system, pvs, rate, eff, rep, i,
                    ",".join(str(t.get(k, "")) for k in keys)))
