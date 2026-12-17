#!/usr/bin/env bash
# shellcheck disable=SC2015  # ok() always succeeds, so "check && ok || bad" never runs both
#
# bench-selftest.sh - check bench.sh's consumer, validator and report against
# inputs whose right answer is known.
#
# The consumer is the instrument: a fault in it publishes a wrong number with
# no sign of it. So it is pointed at a fake server whose frame count is
# arithmetic, in twelve shapes from a steady stream to a silent server; then
# validate reads crafted results, the cpu tracer follows a process of known
# cost, and the report reads a synthetic run carrying every phase. bench.sh
# runs this first and does not start if anything fails. About four minutes,
# python3 only.
#
# usage: bench/bench-selftest.sh [--quick] [path/to/bench.sh]

set -uo pipefail

# Numbers parse the same in every locale: mawk's strtod follows LC_NUMERIC, and
# in a French locale "26.7" reads as 26. LC_ALL would override it, so it is
# cleared rather than set to C, which leaves LANG's UTF-8 to the report.
unset LC_ALL
export LC_NUMERIC=C
QUICK=0
ARGS=()
for a in "$@"; do
    case "$a" in
        --quick) QUICK=1 ;;
        *) ARGS+=("$a") ;;
    esac
done
BENCH="${ARGS[0]:-$(dirname "$0")/bench.sh}"
[[ -r "$BENCH" ]] || { echo "cannot read $BENCH" >&2; exit 2; }
# The programs bench.sh runs, beside it.
BDIR="$(cd "$(dirname "$BENCH")" && pwd)"
command -v python3 >/dev/null || { echo "python3 is required" >&2; exit 2; }

WORK=$(mktemp -d /tmp/bench-selftest-XXXXXX)
PIDS=()
cleanup() {
    for p in ${PIDS+"${PIDS[@]}"}; do kill -9 "$p" 2>/dev/null; done
    rm -rf "$WORK"
}
trap cleanup EXIT

PASS=0; FAIL=0
ok()   { printf '  PASS  %s\n' "$1"; PASS=$((PASS+1)); }
bad()  { printf '  FAIL  %s\n' "$1"; FAIL=$((FAIL+1)); }

# ---------------------------------------------------------------- the programs

for f in consumer stdclient validate report; do
    if python3 -c "compile(open('$BDIR/$f.py').read(),'$f','exec')" 2>"$WORK/$f.err"; then
        ok "$f.py compiles"
    else
        bad "$f.py does not compile: $(head -1 "$WORK/$f.err")"
        exit 1
    fi
done

# ---------------------------------------------------------------- the server

cat > "$WORK/fake.py" <<'PY'
"""A PVAccess server just real enough for the drain client to talk to.

It answers the handshake, grants every channel, replies to every monitor
INIT, then pumps updates in the mode it is given: steady, in bursts, behind a
backlog, silent, or in the sizes of a real profile. In the refusing mode it
answers one monitor INIT in four with an error status, as softIocPVX does
when its INIT reply waits behind a full send buffer. It is not a server; it
is a known quantity to measure the consumer against.
"""
import socket, struct, sys, threading, time

MODE, PORT = sys.argv[1], int(sys.argv[2])
RATE = int(sys.argv[3]) if len(sys.argv) > 3 else 20000
BURST_MB = float(sys.argv[4]) if len(sys.argv) > 4 else 40.0
ON_S = float(sys.argv[5]) if len(sys.argv) > 5 else 2.0
OFF_S = float(sys.argv[6]) if len(sys.argv) > 6 else 12.0
if MODE == "bigbacklog":
    BURST_MB = max(BURST_MB, 400.0)
PAYLOAD = 33                      # 8 + 33 = 41 bytes on the wire


def fr(cmd, pl, ctrl=False):
    return bytes([0xCA, 2, 0x01 if ctrl else 0x00, cmd]) \
        + struct.pack("<i", 0 if ctrl else len(pl)) + (b"" if ctrl else pl)


def serve(c):
    c.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
    c.sendall(fr(0x02, b"", ctrl=True))                       # byte order
    c.sendall(fr(0x01, struct.pack("<ih", 16384, 32767)
                 + b"\x01\x09anonymous"))                     # validation
    buf = b""

    def frames():
        nonlocal buf
        while True:
            if len(buf) >= 8:
                fl, cmd = buf[2], buf[3]
                n = struct.unpack("<i", buf[4:8])[0]
                if fl & 0x01:
                    buf = buf[8:]; yield cmd, b""; continue
                if len(buf) >= 8 + n:
                    pl, buf = buf[8:8 + n], buf[8 + n:]
                    yield cmd, pl; continue
            d = c.recv(1 << 20)
            if not d:
                return
            buf += d

    subs, started = [], threading.Event()

    def reader():
        for cmd, pl in frames():
            if cmd == 0x01:
                c.sendall(fr(0x09, b"\xff"))
            elif cmd == 0x07:
                cid = struct.unpack("<i", pl[2:6])[0]
                c.sendall(fr(0x07, struct.pack("<ii", cid, cid) + b"\xff"))
            elif cmd == 0x0D:
                _, rid, sub = struct.unpack("<iiB", pl[:9])
                if sub & 0x08 and MODE == "refusing" and rid % 4 == 3:
                    # Status ERROR, its message, an empty call stack.
                    c.sendall(fr(0x0D, struct.pack("<iB", rid, 0x08)
                                 + b"\x02\x07refused\x00"))
                elif sub & 0x08:
                    c.sendall(fr(0x0D, struct.pack("<iB", rid, 0x08) + b"\xff"))
                    subs.append(rid)
                elif sub == 0x44:
                    started.set()

    threading.Thread(target=reader, daemon=True).start()
    started.wait(60)
    if MODE == "silent":
        time.sleep(300); return

    rid = subs[0] if subs else 0
    one = fr(0x0D, struct.pack("<iB", rid, 0x00) + bytes(PAYLOAD - 5))
    assert len(one) == 41, len(one)
    # A full value is 187 bytes on the wire against 41 for a delta. One in
    # ten, so the true mean is 55.6 and the mode is 41: the exact case where
    # dividing bytes by one size reports 35% more updates than arrived.
    full = fr(0x0D, struct.pack("<iB", rid, 0x00) + bytes(187 - 8 - 5))
    assert len(full) == 187, len(full)
    if MODE == "mixed":
        one = one * 9 + full          # 10 frames, 556 bytes
    if MODE == "facility":
        # The 26 per-update sizes of the real profile, in blocks of 769
        # channels, as MIMUS lays templates out and the wheel emits them.
        SZ = [37, 41, 42, 34, 123, 37, 41, 114, 35, 107, 41, 37, 43, 72,
              111, 187, 339, 72, 111, 187, 342, 188, 88, 68, 302, 350]
        cycle = b"".join(
            fr(0x0D, struct.pack("<iB", rid, 0x00) + bytes(sz - 8 - 5)) * 769
            for sz in SZ)
        step = max(1, len(cycle) // 20)
        pieces = [cycle[i:i + step] for i in range(0, len(cycle), step)]
        # One cycle a second: 26 x 769 = 19 994 frames, so about 20 000/s.
        while True:
            for pc in pieces:
                try:
                    c.sendall(pc)
                except OSError:
                    return
                time.sleep(0.05)
    if MODE == "blocky":
        # A thousand deltas, then a thousand full values. True mean 114 B.
        # A single contiguous sample lands inside one block and reads 41 or
        # 187; only a sample spread across the chunk finds 114.
        one = one * 1000 + full * 1000

    if MODE in ("backlog", "bigbacklog"):
        block = one * 5000
        for _ in range(int(BURST_MB * 1048576 / len(block))):
            try:
                c.sendall(block)
            except OSError:
                return

    blob = one * max(1, RATE // 20)
    if MODE == "gappy":
        # Two seconds of traffic, twelve of silence: a server that serves in
        # bursts. The window must ride that out.
        while True:
            end = time.time() + ON_S
            while time.time() < end:
                try:
                    c.sendall(blob)
                except OSError:
                    return
                time.sleep(0.05)
            time.sleep(OFF_S)
    nxt = time.time()
    while True:
        nxt += 0.05
        try:
            c.sendall(blob)
        except OSError:
            return
        d = nxt - time.time()
        if d > 0:
            time.sleep(d)


srv = socket.socket()
srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
srv.bind(("127.0.0.1", PORT)); srv.listen(8)
print("ready", flush=True)
while True:
    conn, _ = srv.accept()
    threading.Thread(target=serve, args=(conn,), daemon=True).start()
PY

CHAN=200
# --quick shortens each window. The gap shape keeps a whole number of cycles
# either way, because a partial cycle would make its duty ratio a coin toss.
if [[ "$QUICK" -eq 1 ]]; then
    WIN=6;  GAPON=1; GAPOFF=5;  GAPW=18
else
    WIN=10; GAPON=2; GAPOFF=12; GAPW=30
fi
# Clear of 5860 and 5075, which the benchmark binds.
PORT=$(( 6200 + RANDOM % 300 ))

shape() {  # name, mode, frames/s, window, per-channel Hz
    local name=$1 mode=$2 rate=$3 win=$4
    PORT=$((PORT + 1))
    python3 "$WORK/fake.py" "$mode" "$PORT" "$rate" "${6:-40}" "${7:-2}" \
        "${8:-12}" > "$WORK/srv-$name.log" 2>&1 &
    PIDS+=("$!")
    disown %% 2>/dev/null || true   # no "Killed" chatter from the cleanup
    local n=0
    until grep -q ready "$WORK/srv-$name.log" 2>/dev/null; do
        sleep 0.2; n=$((n+1)); (( n > 50 )) && { echo "{}" > "$WORK/$name.json"; return; }
    done
    local t0 t1; t0=$(date +%s)
    # The client is told the offered rate, 200 channels at `hz`, to tell a
    # settled stream from a backlog.
    timeout 240 python3 "$BDIR/consumer.py" 127.0.0.1 "$PORT" "MIM:v:" 0 \
        "$CHAN" "$win" "$5" "${9:-0}" > "$WORK/$name.json" 2>&1
    t1=$(date +%s)
    echo $((t1 - t0)) > "$WORK/$name.elapsed"
}

echo
echo "shapes"
# Every shape, every time; --quick only shortens the windows.
shape steady     steady     20000 "$WIN"  100
shape backlog    backlog    20000 "$WIN"  100
shape bigbacklog bigbacklog 20000 "$WIN"  100
shape slow       steady       400 "$WIN"  2
shape starved    steady       400 "$WIN"  100
shape mixed      mixed       2000 "$WIN"  100
shape blocky     blocky     40000 "$WIN"  100
shape facility   facility   20000 "$WIN"  100
shape gappy      gappy      20000 "$GAPW" 100 40 "$GAPON" "$GAPOFF"
shape silent     silent     20000 4       100
# The same stream with the consumer echoing every second (--echo-s): two extra
# frames a second must not move the count.
shape echoing    steady     20000 "$WIN"  100 40 2 12 1
# A server that refuses a quarter of the subscriptions: they are not counted
# as subscribed, so the validator rejects the point instead of publishing it.
shape refusing   refusing   20000 "$WIN"  100

python3 - "$WORK" "$CHAN" "$GAPON" "$GAPOFF" "$GAPW" "$QUICK" <<'PY' > "$WORK/verdicts"
import json, os, sys
work, chan = sys.argv[1], int(sys.argv[2])
gapon, gapoff, gapw = (float(sys.argv[3]), float(sys.argv[4]),
                       float(sys.argv[5]))
quick = len(sys.argv) > 6 and sys.argv[6] == "1"


def load(n):
    if not os.path.exists("%s/%s.json" % (work, n)):
        return {"skipped": True}
    try:
        return json.load(open("%s/%s.json" % (work, n)))
    except Exception as e:
        return {"error": "harness could not read the output: %s" % e}


def el(n):
    try:
        return int(open("%s/%s.elapsed" % (work, n)).read())
    except Exception:
        return -1


s, b, w, q = load("steady"), load("backlog"), load("slow"), load("silent")
m = load("mixed"); big = load("bigbacklog"); st = load("starved")
bl = load("blocky"); gp = load("gappy"); fa = load("facility")
rf = load("refusing")
out = []


def check(good, msg):
    out.append(("PASS" if good else "FAIL", msg))


for name, d in (("steady", s), ("backlog", b), ("slow", w)):
    check("error" not in d, "%s: the drain client returned a result%s"
          % (name, "" if "error" not in d else " (got %s)" % d["error"]))
    if "error" in d:
        continue
    check(d.get("subscribed") == chan,
          "%s: all %d channels subscribed (got %s)"
          % (name, chan, d.get("subscribed")))
    check(d.get("per_frame") == 41.0,
          "%s: frame size measured as 41 B (got %s)" % (name, d.get("per_frame")))
    check(d.get("mode_share", 0) >= 0.99,
          "%s: one frame size dominates, so the mode is used" % name)
    check(d.get("drained") is True,
          "%s: the stream settled, so `drained` is true" % name)
    check("client_cores" in d,
          "%s: the client reports its own cpu, no /proc race" % name)

if "error" not in s and "error" not in b:
    # The whole point. A backlog must leave the measurement alone.
    sb, bb = s.get("bytes", 0), b.get("bytes", 0)
    drift = abs(bb - sb) / max(sb, 1)
    check(drift < 0.05,
          "backlog: window measures the production rate, not the backlog "
          "(%d B vs %d B steady, %.1f%% apart)" % (bb, sb, drift * 100))
    absorbed = (b.get("flushed", 0) + b.get("predrain", 0)
                + b.get("calib", 0))
    check(absorbed > 30 * 1048576,
          "backlog: the 40 MB burst was absorbed before the window "
          "(%.0f MB: %.0f starting, %.0f calibrating, %.0f settling)"
          % (absorbed / 1048576, b.get("predrain", 0) / 1048576,
             b.get("calib", 0) / 1048576, b.get("flushed", 0) / 1048576))
    # 20 000 frames a second is what the fake server emits.
    rate = sb / 41.0 / max(s.get("window_s", 1), 1e-9)
    check(abs(rate - 20000) / 20000 < 0.02,
          "steady: measured %.0f frames/s against 20000 offered" % rate)

check("error" not in rf and rf.get("mon_refused") == chan // 4
      and rf.get("subscribed") == chan - chan // 4,
      "refusing: a subscription answered with an error status is refused, not "
      "subscribed (%s refused, %s subscribed of %d)"
      % (rf.get("mon_refused"), rf.get("subscribed"), chan))

if "error" not in w:
    rate = w.get("bytes", 0) / 41.0 / max(w.get("window_s", 1), 1e-9)
    check(abs(rate - 400) / 400 < 0.05,
          "slow: measured %.0f frames/s against 400 emitted" % rate)

# The mixed stream is the whole point of counting rather than dividing.
# Nine frames of 41 bytes and one of 187, repeating: the mean is 55.6 and
# the mode is 41, so bytes/41 over-reports by 35.6%.
if "error" not in m:
    check(m.get("frames", 0) > 0, "mixed: the client counted frames at all")
    check(m.get("sampled", 0) >= 2000,
          "mixed: %s frames walked inside the window, enough to pin the mean"
          % m.get("sampled"))
    check(abs(m.get("frame_mean", 0) - 55.6) < 0.6,
          "mixed: mean measured inside the window as %.1f B against 55.6 true"
          % m.get("frame_mean", 0))
    groups = m.get("bytes", 0) / 556.0          # 9x41 + 187
    truth = groups * 10
    got_n = m.get("frames", 0)
    check(truth > 0 and abs(got_n - truth) / truth < 0.01,
          "mixed: counted %d frames against %.0f actually sent (%.2f%% out)"
          % (got_n, truth, abs(got_n - truth) / max(truth, 1) * 100))
    naive = m.get("bytes", 0) / 41.0
    check(naive / max(truth, 1) > 1.30,
          "mixed: dividing by the mode would have claimed %.0f frames, "
          "%.0f%% too many - which is the fault being fixed"
          % (naive, (naive / max(truth, 1) - 1) * 100))
    check(abs(m.get("bytes", 0) / max(got_n, 1) - 55.6) < 0.5,
          "mixed: bytes per frame works out at %.1f, the true mean"
          % (m.get("bytes", 0) / max(got_n, 1)))
else:
    check(False, "mixed: the drain client returned %s" % m["error"])

# A server that owes 400 MB drains it at a steady rate: the backlog must land
# in `flushed`, not in `bytes`.
if "error" not in big and "error" not in s:
    drift = abs(big.get("bytes", 0) - s.get("bytes", 0)) / max(s.get("bytes", 1), 1)
    check(drift < 0.05,
          "400 MB backlog: window measures production, not the backlog "
          "(%d B against %d B steady, %.1f%% apart)"
          % (big.get("bytes", 0), s.get("bytes", 0), drift * 100))
    absorbed = (big.get("flushed", 0) + big.get("predrain", 0)
                + big.get("calib", 0))
    check(absorbed > 300 * 1048576,
          "400 MB backlog: %.0f MB absorbed before the window opened "
          "(%.0f starting, %.0f calibrating, %.0f settling)"
          % (absorbed / 1048576, big.get("predrain", 0) / 1048576,
             big.get("calib", 0) / 1048576, big.get("flushed", 0) / 1048576))
    check(big.get("drained") is True,
          "400 MB backlog: reached the offered rate, so it settled")
else:
    check(False, "400 MB backlog: %s" % big.get("error", s.get("error")))

# 200 channels at 100 Hz were offered and 400 frames a second arrive: the
# server is two per cent of the load. It must still settle and report, or
# every server that falls short would be thrown away as an unsettled window.
if "error" not in st:
    check(st.get("drained") is True,
          "starved: a server at 2% of the offered load still settles")
    rate = st.get("frames", 0) / max(st.get("window_s", 1), 1e-9)
    check(abs(rate - 400) / 400 < 0.05,
          "starved: measured %.0f frames/s against 400 emitted" % rate)
else:
    check(False, "starved: %s" % st["error"])

# A stream in blocks of one size: a contiguous sample reads 41 or 187, the true
# mean is 114.
if "error" not in bl:
    fm = bl.get("frame_mean", 0)
    # Twenty per cent: alternating blocks are the hardest case for a
    # byte-budget sampler, unbiased but noisy, about 8% across runs. A
    # length-biased sampler reads 45% high and is still caught by a wide
    # margin.
    check(abs(fm - 114) / 114 < 0.20,
          "blocky: mean measured as %.1f B against 114 true (%.0f%% out)"
          % (fm, abs(fm - 114) / 114 * 100))
else:
    check(False, "blocky: %s" % bl["error"])

# Traffic, then silence, repeatedly: the window must run its full length and
# average the silence in.
if "error" not in gp:
    check(gp.get("window_s", 0) >= gapw - 1.0,
          "gappy: the window ran its full %.1f s through %.0f-second silences"
          % (gp.get("window_s", 0), gapoff))
    # The offered average: full rate for gapon seconds in every gapon+gapoff.
    expect = 20000 * gapon / (gapon + gapoff)
    got = gp.get("frames", 0) / max(gp.get("window_s", 1), 1e-9)
    check(abs(got - expect) / expect < 0.25,
          "gappy: measured %.0f frames/s against %.0f offered on average "
          "(a %.0f%% duty cycle)"
          % (got, expect, 100.0 * gapon / (gapon + gapoff)))
else:
    check(False, "gappy: %s" % gp["error"])

# 20 000 channels at 1 Hz in the profile's 26 templates, laid out in blocks.
SZ = [37, 41, 42, 34, 123, 37, 41, 114, 35, 107, 41, 37, 43, 72,
      111, 187, 339, 72, 111, 187, 342, 188, 88, 68, 302, 350]
truth = sum(SZ) / len(SZ)
if "error" not in fa:
    fm = fa.get("frame_mean", 0)
    # Eight per cent on a full window, within 3% on every run so far; twenty on
    # --quick, which walks fewer frames. A length-biased sample reads 45% out.
    tol = 0.20 if quick else 0.08
    check(abs(fm - truth) / truth < tol,
          "facility: mean measured as %.1f B against %.1f true (%.0f%% out); "
          "one contiguous run would have read anything from 34 to 350"
          % (fm, truth, abs(fm - truth) / truth * 100))
    # What validate would compute as delivered.
    rate = fa.get("frames", 0) / max(fa.get("window_s", 1), 1e-9)
    check(0.90 <= rate / 20000 <= 1.10,
          "facility: delivered reads %.0f%% -- inside the 110%% that refused "
          "every repetition of phase 5" % (rate / 20000 * 100))
    check(fa.get("sampled", 0) >= 2000,
          "facility: %s frames walked, enough to pin a 26-way mix"
          % fa.get("sampled"))
else:
    check(False, "facility: %s" % fa["error"])

ec = load("echoing")
if "error" not in ec and not ec.get("skipped"):
    n = ec.get("frames", 0); w_ = ec.get("window_s", 1) or 1
    check(abs(n / w_ / 20000 - 1) < 0.03,
          "echoing: the consumer answered every second and still counted "
          "%.0f frames/s against 20000 offered (%.1f%% out)"
          % (n / w_, abs(n / w_ / 20000 - 1) * 100))
    check(ec.get("active_s", 0) >= int(w_) - 1,
          "echoing: sending on a socket it is reading did not interrupt the "
          "stream (%s active seconds of %d)" % (ec.get("active_s"), int(w_) + 1))
else:
    check(False, "echoing: %s" % ec.get("error", "did not run"))

check("error" in q, "silent: refused with a reason, not a row (%s)"
      % q.get("error", "IT RETURNED A ROW"))
check(0 <= el("silent") <= 30,
      "silent: refused in %ds, no hang" % el("silent"))

for verdict, msg in out:
    print("%s\t%s" % (verdict, msg))
PY

echo
echo "verdicts"
while IFS=$'\t' read -r v m; do
    [[ "$v" == PASS ]] && ok "$m" || bad "$m"
done < "$WORK/verdicts"

# ------------------------------------------------- validate, on real output

echo
echo "validate, against those outputs and three it must refuse"
mkdir -p "$WORK/cases"
cp "$WORK/steady.json"  "$WORK/cases/healthy-0.json"
cp "$WORK/backlog.json" "$WORK/cases/backlog-0.json"
cp "$WORK/slow.json"    "$WORK/cases/collapse-0.json"
python3 - "$WORK/cases" <<'PY'
import json, sys
d = sys.argv[1]
# A server delivering half a gigabyte a second for three thousandths of a
# core: a quarter of a nanosecond per update, under one clock cycle.
json.dump({"subscribed": 200, "bytes": 15000000000, "per_frame": 41.0,
           "mode_share": 1.0, "drained": True, "subscribe_s": 0.01,
           "window_s": 30.0}, open(d + "/impossible-0.json", "w"))
# Almost nothing delivered and the consumer never settled: mtu 1500.
json.dump({"subscribed": 200, "bytes": 41000, "per_frame": 41.0,
           "mode_share": 1.0, "drained": False, "subscribe_s": 0.01,
           "window_s": 10.0}, open(d + "/broken-0.json", "w"))
# The server's cpu taken over the client's own window instead of a fixed
# slice of it. The window is 1000.0 to 1010.0; the bracketing samples are the
# last at or before it opened (1000.0, 10 ticks) and the first at or after it
# closed (1010.5, 500), so 490 ticks over 10.5 s is 0.4667 cores. The fallback
# sample would say 50 jiffies over 10 s = 0.05. They differ by a factor of
# nine, so which one lands in raw.csv is not a matter of opinion.
json.dump({"subscribed": 200, "bytes": 8200000, "per_frame": 41.0,
           "mode_share": 1.0, "drained": True, "subscribe_s": 0.01,
           "window_s": 10.0, "frames": 200000, "sampled": 200000,
           "client_cores": 0.02, "active_s": 10,
           "win_start": 1000.0, "win_end": 1010.0},
          open(d + "/traced-0.json", "w"))
open(d + "/trace-ok.txt", "w").write(
    "999.5 0\n1000.0 10\n1005.0 250\n1010.5 500\n")
# A trace whose tick column collapses must not be used, and the row must say
# so.
json.dump(json.load(open(d + "/traced-0.json")),
          open(d + "/tracedbad-0.json", "w"))
open(d + "/trace-bad.txt", "w").write(
    "999.5 0\n1000.0 10\n1005.0 250\n1010.5 0\n")
# Served for three seconds of ten, then stopped: kept, with its three active
# seconds, so the report withholds a cost per update.
json.dump({"subscribed": 200, "bytes": 2460000, "per_frame": 41.0,
           "mode_share": 1.0, "drained": True, "subscribe_s": 0.01,
           "window_s": 10.0, "frames": 60000, "sampled": 60000,
           "client_cores": 0.01, "active_s": 3,
           "win_start": 1000.0, "win_end": 1010.0},
          open(d + "/stopped-0.json", "w"))
# A window cut to half its length that never settled: refused.
json.dump({"subscribed": 200, "bytes": 3952000, "per_frame": 64.0,
           "mode_share": 0.64, "drained": False, "subscribe_s": 0.01,
           "window_s": 19.3, "frames": 61750, "sampled": 61750,
           "client_cores": 0.3, "active_s": 19,
           "win_start": 1000.0, "win_end": 1019.3},
          open(d + "/cutshort-0.json", "w"))
# The same lack of settling over a window that ran its full course is not the
# same thing, and must still be published.
json.dump({"subscribed": 200, "bytes": 8200000, "per_frame": 41.0,
           "mode_share": 1.0, "drained": False, "subscribe_s": 0.01,
           "window_s": 40.0, "frames": 200000, "sampled": 200000,
           "client_cores": 0.02, "active_s": 40,
           "win_start": 1000.0, "win_end": 1040.0},
          open(d + "/unsettled-0.json", "w"))

# Two clients of the same point, one of whose streams the server closed at
# half time. Each carried the same bytes, so the true aggregate is
# 4.1 MB/40 s + 4.1 MB/20 s = 307 500 B/s, which at 41 B is 7 500 frames a
# second. Dividing the summed bytes by the longer window gives 5 000 -- a
# third low, wherever a server closes one stream before the others.
for n_, w_ in ((0, 40.0), (1, 20.0)):
    json.dump({"subscribed": 100, "bytes": 4100000, "per_frame": 41.0,
               "mode_share": 1.0, "drained": True, "subscribe_s": 0.01,
               "window_s": w_, "frames": 100000, "sampled": 100000,
               "client_cores": 0.01},
              open(d + "/split-%d.json" % n_, "w"))

# Up, fully subscribed and silent, from a consumer with nothing to do: a
# measurement of zero, published.
json.dump({"subscribed": 200, "bytes": 0, "per_frame": 41.0,
           "mode_share": 1.0, "drained": True, "subscribe_s": 0.01,
           "window_s": 10.0, "frames": 0, "sampled": 0,
           "client_cores": 0.001}, open(d + "/silentsrv-0.json", "w"))
# The same emptiness from a consumer that never settled: that is a broken
# transport, not a result, and it is what mtu 1500 looked like.
json.dump({"subscribed": 200, "bytes": 0, "per_frame": 41.0,
           "mode_share": 1.0, "drained": False, "subscribe_s": 0.01,
           "window_s": 10.0, "frames": 0, "sampled": 0,
           "client_cores": 0.001}, open(d + "/deadlink-0.json", "w"))
# A window that received 4.9x the offered load, counted exactly: the
# server was still working off what it owed while the client subscribed.
# No rate from such a window means anything.
nonsteady = {"subscribed": 200, "bytes": 401800000, "per_frame": 41.0,
             "mode_share": 0.39, "drained": True, "subscribe_s": 0.01,
             "window_s": 10.0, "frames": 9800000, "sampled": 200000,
             "frame_mean": 41.0, "mix_spread": 0.6, "client_cores": 0.5}
json.dump(nonsteady, open(d + "/nonsteady-0.json", "w"))
json.dump(nonsteady, open(d + "/nonsteadymem-0.json", "w"))
# Counted frames that do not add up to the bytes: a size the client
# never calibrated. The count is not exact, so the old division is used
# and the row still lands rather than being thrown away.
json.dump({"subscribed": 200, "bytes": 8241000, "per_frame": 41.0,
           "mode_share": 1.0, "drained": True, "subscribe_s": 0.01,
           "window_s": 10.05, "frames": 100000, "sampled": 12,
           "frame_mean": 82.4, "mix_spread": 0.9,
           "client_cores": 0.004}, open(d + "/inexact-0.json", "w"))
PY

# The header validate writes; a drift would read every later column under the
# wrong name.
echo "phase,system,template,conns,pvs,rate_hz,eff_hz,cores,rep,rss_kb,server_cpu,client_cpu,window_s,bytes,per_frame,mode_share,drained,subscribed,subscribe_s,startup_s,active_s,srv_span_s" > "$WORK/raw.csv"
echo "phase,system,template,conns,pvs,rate_hz,cores,attempt,reason" > "$WORK/rej.csv"

vrun() {  # label, stem, server jiffies, window, [srvlog], [trace], [conns]
    # The consumer count matters: validate reads the results it expects by
    # name rather than globbing, so a case with two consumers has to say so.
    python3 "$BDIR/validate.py" "$1" mimus ntscalar_f64 "${7:-1}" "$CHAN" \
        100 100 6 1 1 \
        34000 0 "$3" 0 0 100 0.21 1 "$WORK/cases/$2" "${5:-}" "${6:-}" "$4" \
        "$WORK/raw.csv" "$WORK/rej.csv" > "$WORK/vrun.out" 2>&1
}
expect() {  # label, stem, jiffies, window, keep|refuse, why, [log], [trace], [conns]
    if vrun "$1" "$2" "$3" "$4" "${7:-}" "${8:-}" "${9:-1}"; then got=keep; else got=refuse; fi
    if [[ "$got" == "$5" ]]; then ok "$6"; else
        # Say whether it crashed or refused.
        why=$(grep -E "Error|Traceback" -m1 "$WORK/vrun.out" 2>/dev/null | cut -c1-90)
        bad "$6 (it chose to $got${why:+; $why})"
    fi
}
expect healthy    healthy    50   10 keep   "a healthy point is kept"
expect backlog    backlog    50   10 keep   "a point that had a backlog is kept"
expect collapse   collapse   1000 10 keep   "2% delivered but settled is kept - the ioc collapse is the result, not a fault"
expect impossible impossible 9    30 refuse "a cost below one clock cycle is refused"
expect broken     broken     100  10 refuse "low delivery with no settling is refused as a broken transport"
expect traced     traced     50   10 keep   "a point with a tick trace is kept" "" \
    "$WORK/cases/trace-ok.txt"
TRCPU=$(python3 - "$WORK/raw.csv" <<'PY'
import csv, sys
for r in csv.DictReader(open(sys.argv[1])):
    if r["phase"] == "traced":
        print("%s %s" % (r["server_cpu"], r["srv_span_s"])); break
PY
)
# shellcheck disable=SC2086  # split into the positional parameters on purpose
set -- $TRCPU
if [[ -z "${1:-}" ]]; then
    bad "the traced point produced no row"
elif python3 -c "import sys; sys.exit(0 if abs(float(sys.argv[1])-0.4667)<0.005 else 1)" "$1"; then
    ok "the server's cpu comes from the trace over the client's own window: $1 cores over $2 s, not the 0.05 the fixed slice would have said"
else
    bad "the server's cpu reads $1 cores; the trace brackets the window at 0.4667 and the fixed 15 s slice says 0.05 -- the fixed slice is what produces a factor-of-twelve contradiction"
fi
expect traced     tracedbad  50   10 keep   "a trace whose ticks collapse is not used" "" \
    "$WORK/cases/trace-bad.txt"
BADSPAN=$(python3 - "$WORK/raw.csv" <<'PY'
import csv, sys
rows = [r for r in csv.DictReader(open(sys.argv[1])) if r["phase"] == "traced"]
print(rows[-1]["srv_span_s"] if rows else "")
PY
)
if python3 -c "import sys; sys.exit(0 if float(sys.argv[1]) < 0 else 1)" "${BADSPAN:-1}"; then
    ok "an unusable trace falls back and marks the row (srv_span_s $BADSPAN), so the fallback cannot pass unnoticed"
else
    bad "an unusable trace fell back to the fixed sample with srv_span_s $BADSPAN -- indistinguishable from a good measurement"
fi
expect stopped    stopped    50   10 keep   "a server that stopped partway keeps its row -- how long it lasted is the result"
expect cutshort   cutshort   50   15 refuse "a window cut to half its length that never settled is refused; nothing about it was steady"
expect unsettled  unsettled  50   15 keep   "the same lack of settling over a full-length window is still published"
expect split      split      50   40 keep   "a point whose clients stopped at different times is kept" "" "" 2
expect silentsrv  silentsrv  50   10 keep   "a server that is up, subscribed and silent is published as zero -- it is the collapse, not a fault"
expect deadlink   deadlink   50   10 refuse "the same silence from a consumer that never settled is refused as a broken transport"
expect inexact    inexact    50   10 keep   "a sample too thin to trust falls back to the histogram, and the row survives"

# The server's own count of what it sent, as MIMUS prints it on interrupt: one
# label per line, the number a padded column away. A window counting more is
# impossible. A line that merely mentions the word must not count.
printf 'startup ok\n\nsessions                        1\nemitted                   1000000\nlate ticks                      3\n' \
    > "$WORK/cases/srv-plenty.log"
printf 'startup ok\n\nsessions                        1\nemitted                      1000\n' \
    > "$WORK/cases/srv-few.log"
printf 'startup ok\nno counter of any kind here\nwhat was emitted 12 times is not a count\n' \
    > "$WORK/cases/srv-quiet.log"
expect healthy healthy 50 10 keep   "a count within what the server says it emitted is kept" \
    "$WORK/cases/srv-plenty.log"
expect healthy healthy 50 10 refuse "a count larger than the server ever emitted is refused as impossible" \
    "$WORK/cases/srv-few.log"
expect healthy healthy 50 10 keep   "a log with no such counter changes nothing: the check is soft, not a new way to fail" \
    "$WORK/cases/srv-quiet.log"
expect healthy healthy 50 10 keep   "a log that is not there at all changes nothing" \
    "$WORK/cases/srv-missing.log"

# The same row under two phase names: refused where a rate is published,
# kept where only memory and subscription time are.
if vrun cap6 nonsteady 500 10; then
    bad "4.9x the offered load was published as a rate"
else ok "4.9x the offered load is refused where a rate is published"; fi
if vrun mem nonsteadymem 500 10; then
    ok "the same row is kept under phase mem, which publishes memory, not a rate"
else bad "phase mem lost its row over a rate it does not publish"; fi

rejs=$(( $(wc -l < "$WORK/rej.csv") - 1 ))
if [[ "$rejs" -gt 0 ]] && ! grep -q '^[a-z]*,[^,]*,.*,.*,.*,.*,.*,.*,.\+$' "$WORK/rej.csv"; then
    bad "rejected.csv has rows but no reasons in them"
else
    ok "rejected.csv carries a reason for each refusal ($rejs of them)"
fi

echo
echo "  raw.csv, as the report will read it"
python3 - "$WORK/raw.csv" <<'PY'
import csv, sys
rows = list(csv.DictReader(open(sys.argv[1], newline="")))
if not rows:
    print("    (empty)")
else:
    keep = ["phase", "pvs", "server_cpu", "client_cpu", "window_s",
            "bytes", "per_frame", "drained", "subscribed"]
    print("    " + "  ".join("%-11s" % k for k in keep))
    for r in rows:
        print("    " + "  ".join("%-11s" % r[k] for k in keep))
PY

# ------------------------------------------------------- the server cpu tracer
#
# cpu_trace follows a process of known cost, a tight python loop of one core,
# and the trace is read back the way validate reads it: an empty trace would
# fall back to the fixed sample in silence.
echo
echo "the server cpu tracer, against a process of known cost"
python3 - "$BENCH" "$WORK" <<'PY'
import re, sys
B = open(sys.argv[1]).read()
out = ["set -uo pipefail"]
for name in ("ticks_of", "ticks_tree", "cpu_trace"):
    m = re.search(r"^%s\(\).*?\n\}" % name, B, re.S | re.M) or \
        re.search(r"^%s\(\) *\{[^\n]*\n" % name, B, re.M)
    if not m:
        print("MISSING %s" % name); raise SystemExit(1)
    out.append(m.group(0))
open(sys.argv[2] + "/tracer.sh", "w").write("\n".join(out) + "\n")
PY
if [[ ! -s "$WORK/tracer.sh" ]]; then
    bad "cpu_trace could not be extracted from $BENCH"
else
cat >> "$WORK/tracer.sh" <<'EOF'
python3 -c "
while True: pass
" & SPIN=$!
cpu_trace "$1" "$SPIN"; T=$TRACER_PID
sleep 3
kill "$T" 2>/dev/null
if wait "$T" 2>/dev/null || [[ $? -gt 0 ]]; then :; fi
kill -9 "$SPIN" 2>/dev/null; wait 2>/dev/null
if kill -0 "$T" 2>/dev/null; then echo ZOMBIE >&2; fi
EOF
    rm -f "$WORK/trace-live.txt"
    bash "$WORK/tracer.sh" "$WORK/trace-live.txt" >/dev/null 2>"$WORK/tracer.err"
    VERD=$(python3 - "$WORK/trace-live.txt" <<'PY'
import os, sys
f = sys.argv[1]
if not os.path.exists(f) or os.path.getsize(f) == 0:
    print("EMPTY the tracer wrote nothing, so every cpu figure would silently "
          "fall back to the fixed sample"); raise SystemExit
tr = []
for l in open(f):
    p = l.split()
    if len(p) == 2:
        tr.append((float(p[0]), int(p[1])))
if len(tr) < 3:
    print("THIN only %d samples in 3 s" % len(tr)); raise SystemExit
if any(tr[i][1] < tr[i-1][1] for i in range(1, len(tr))):
    print("BACKWARDS the tick column goes down"); raise SystemExit
span = tr[-1][0] - tr[0][0]
cores = (tr[-1][1] - tr[0][1]) / 100.0 / span
if not 0.8 < cores < 1.2:
    print("WRONG a tight loop measured %.3f cores, not one" % cores); raise SystemExit
print("OK %d samples over %.1f s, %.1f/s, a tight loop measured as %.3f cores"
      % (len(tr), span, len(tr)/span, cores))
PY
)
    case "$VERD" in
        OK*) ok "the tracer samples the server and its figures are right (${VERD#OK })" ;;
        *)   bad "the tracer is not usable: $VERD" ;;
    esac
    if grep -q ZOMBIE "$WORK/tracer.err" 2>/dev/null; then
        bad "the tracer survives being killed; three hundred points would leave three hundred of them"
    else
        ok "the tracer is killed and reaped, leaving nothing behind"
    fi
fi

# ---------------------------------------------------------------- the report
#
# A synthetic raw.csv shaped like a real run -- every phase, the cells that
# broke, a rung at its core budget, a point that delivered nothing -- and the
# report is made to read it.
echo
echo "the report, against a run it has not seen"
# How many arguments bench.sh hands the report, so the checker passes as many:
# one short and the report would fall back on an untested default.
python3 - "$BENCH" "$WORK" <<'PY'
import re, sys
B = open(sys.argv[1]).read()
m = re.search(r'python3 "\$HERE/report\.py" ((?:[^\n]*\\\n)*[^\n]*)', B)
if m:
    open(sys.argv[2] + "/report.argc", "w").write(
        str(len(re.findall(r'"\$[A-Za-z_(][^"]*"', m.group(1)))))
PY
if [[ ! -s "$WORK/report.argc" ]]; then
    bad "bench.sh does not run report.py"
else
python3 - "$WORK/rep" <<'PY'
import csv, os, sys
H = ("phase,system,template,conns,pvs,rate_hz,eff_hz,cores,rep,rss_kb,server_cpu,"
     "client_cpu,window_s,bytes,per_frame,mode_share,drained,subscribed,"
     "subscribe_s,startup_s,active_s,srv_span_s").split(",")
out = sys.argv[1]; os.makedirs(out, exist_ok=True)
w = csv.writer(open(out + "/raw.csv", "w", newline="")); w.writerow(H)
def row(**k):
    d = dict(template="ntscalar_f64", conns=1, rep=1, rss_kb=34000,
             server_cpu=.05, client_cpu=.05, window_s=40.0, per_frame=41.0,
             mode_share=1.0, drained=1, subscribe_s=1.8, startup_s=.21,
             # 41, not 40: a 40.0 s window touches second buckets 0 to 40.
             active_s=41, srv_span_s=40.5)
    d.update(k); d.setdefault("eff_hz", d["rate_hz"]); d.setdefault("cores", 6)
    d.setdefault("subscribed", d["pvs"]); w.writerow([d[c] for c in H])
for pvs, rss in [(10000, 8300), (100000, 34300), (1000000, 368400)]:
    for r in (1, 2, 3):
        row(phase="mem", system="mimus", pvs=pvs, rate_hz=1, rss_kb=rss, rep=r,
            bytes=int(pvs*41*40), subscribe_s=round(pvs*1.8e-5, 2))
# A ladder with one rung pinned at its core budget, which must be marked.
for nc in (1, 4):
    for rate in (1, 10, 320):
        eff = 333.3333 if rate == 320 else float(rate)
        frac = .39 if (nc == 1 and rate == 320) else 1.0
        cpu = {1: {1: .032, 10: .127, 320: 1.0007},
               4: {1: .095, 10: .206, 320: 2.699}}[nc][rate]
        for r in (1, 2, 3):
            # One rung whose repetitions disagree two to one.
            if nc == 4 and rate == 320 and r == 1:
                row(phase="cap%d" % nc, system="mimus", conns=nc, pvs=100000,
                    rate_hz=rate, eff_hz=eff, cores=nc, rep=r, server_cpu=1.08,
                    bytes=int(100000*eff*40*frac*41*0.59))
                continue
            row(phase="cap%d" % nc, system="mimus", conns=nc, pvs=100000,
                rate_hz=rate, eff_hz=eff, cores=nc, rep=r, server_cpu=cpu,
                bytes=int(100000*eff*40*frac*41))
# An ioc ladder that serves to 2 Hz and above that serves part of each window
# and stops, its cpu then its database scan alone. The report has to say so.
for nc, pts in {1: [(1, .7060, .97), (2, 1.0120, .83), (5, .1713, .04)],
                2: [(1, 1.1593, .98), (2, 2.0247, .98), (5, .1713, .14),
                    (10, .3407, .004)],
                4: [(1, 1.1667, .99), (2, 2.3047, .99), (5, .1720, .33),
                    (10, .3447, .04)],
                6: [(1, 1.1913, .99), (2, 2.3267, .99), (5, .1773, .33),
                    (10, .3433, .06)]}.items():
    for (rate, cpu, frac) in pts:
        for r in (1, 2, 3):
            # Above 2 Hz it serves part of the window and stops, so its active
            # seconds are the fraction it served -- the row the report must
            # refuse to turn into a cost per update.
            row(phase="ioccap%d" % nc, system="softiocpvx", conns=4, pvs=100000,
                rate_hz=rate, cores=nc, rep=r, server_cpu=cpu, window_s=37.6,
                rss_kb=2828000, bytes=int(100000*rate*37.6*frac*41),
                subscribe_s=2.5, startup_s=1.01,
                active_s=int(round((int(37.6) + 1) * min(frac, 1.0))),
                srv_span_s=38.1)
# Two sides, unlike payloads, and the ioc short of the offered load.
for r in (1, 2, 3):
    row(phase="mixed", system="mimus", template="all", pvs=20000, rate_hz=10,
        rep=r, server_cpu=.0573, bytes=968839745, per_frame=120.38,
        mode_share=.116, rss_kb=12100)
    row(phase="mixed", system="softiocpvx", template="mixed/x.db", pvs=20000,
        rate_hz=10, rep=r, server_cpu=1.7073, bytes=330744504, per_frame=66.38,
        mode_share=.638, rss_kb=467500, window_s=32.4)
# Head to head where the ioc delivered nothing: its memory figure must survive
# the cpu ratio being undefined.
for r in (1, 2, 3):
    row(phase="h2h_one", system="mimus", pvs=200000, rate_hz=10, rep=r,
        rss_kb=63912, server_cpu=.2827, bytes=3280164000)
    row(phase="h2h_many", system="mimus", conns=8, pvs=200000, rate_hz=10, rep=r,
        rss_kb=64676, server_cpu=.4640, bytes=3280061500)
    # The ioc at 10 Hz delivered for four seconds of a 37 s window: its cost
    # per update must be withheld.
    row(phase="h2h_ioc", system="softiocpvx", conns=8, pvs=200000, rate_hz=10,
        rep=r, rss_kb=5660772, server_cpu=.9770, bytes=19366211, window_s=37.5,
        active_s=4, srv_span_s=38.3)
# The grid, with one cell that delivered nothing at all.
for pvs in (20000, 50000, 100000, 200000):
    for rate in (1, 2, 5, 10):
        frac = {1: .99, 2: .98, 5: .20, 10: .05}[rate]
        if pvs == 200000 and rate == 10:
            frac = 0.0
        for r in (1, 2):
            row(phase="front", system="softiocpvx", conns=4, pvs=pvs,
                rate_hz=rate, rep=r, window_s=37.6, rss_kb=2828000,
                server_cpu=round(pvs*rate*343e-9, 4) if frac < .5 else 1.2,
                bytes=int(pvs*rate*37.6*frac*41), subscribe_s=2.5,
                startup_s=1.01)
# Phase 10. A process delivers about 88 000 updates a second for about a core,
# on six cores: one process is held by its own ceiling, four by the box, and
# the low rates are simply served. The report must tell the three apart.
CEIL, US, NPH = 88000.0, 11.35e-6, 6
for per, procs in ((12500, 8), (25000, 4), (50000, 2), (100000, 1)):
    for rate in (1, 2, 10):
        deliv = min(100000*rate, procs*CEIL, NPH/US)
        for r in (1, 2):
            row(phase="split", system="softiocpvx", conns=procs, pvs=100000,
                rate_hz=rate, rep=r, window_s=15.0, rss_kb=450000,
                server_cpu=round(deliv*US, 4), client_cpu=round(deliv*1e-6, 4),
                bytes=int(deliv*41*15.0), subscribe_s=11.0, startup_s=20.0,
                active_s=16)
# A mixed-profile MIMUS rung with no modal frame size, reading 1% over: its
# update count is an estimate, so the certification must set it aside.
for r in (1, 2, 3):
    row(phase="mixed", system="mimus", template="all", conns=1, pvs=20000,
        rate_hz=10, eff_hz=10, cores=6, rep=r, window_s=40.0, rss_kb=70000,
        server_cpu=0.0580, bytes=int(20000*10*40.0*119.72*1.01),
        per_frame=119.72, mode_share=0.116, active_s=41, subscribe_s=1.2,
        startup_s=0.3)

# Rows the two-cost fit needs: a server scanning with nobody listening, and
# fully served rows on a cheap and an expensive core budget, the monitor cost
# not being one constant across them. Three unequal values, so a mean taken in
# place of a median would show.
for r, cpu in ((1, 0.3391), (2, 0.3466), (3, 0.3393)):
    row(phase="ioccap1", system="softiocpvx", conns=4, pvs=100000, rate_hz=10,
        eff_hz=10, cores=1, rep=r, window_s=37.6, rss_kb=2828000,
        server_cpu=cpu, bytes=0, active_s=0, subscribe_s=2.5, startup_s=1.01)
for nc, us in ((1, 7.50), (6, 11.50)):
    for r in (1, 2, 3):
        upd = 100000 * 1.0
        row(phase="ioccap%d" % nc, system="softiocpvx", conns=4, pvs=100000,
            rate_hz=1, eff_hz=1, cores=nc, rep=r, window_s=37.6,
            rss_kb=2828000,
            server_cpu=round(upd*us/1e6 + 100000*1.0*350e-9, 4),
            bytes=int(upd*37.6*41), active_s=38, subscribe_s=2.5, startup_s=1.01)

# A mixed ioc repetition that read 99% delivered: the report must leave it out
# of the cost of a single-type update, as its row count shows.
row(phase="mixed", system="softiocpvx", template="mixed", conns=1, pvs=20000,
    rate_hz=2, eff_hz=2, cores=6, rep=9, window_s=40.0, rss_kb=457000,
    server_cpu=0.6100, bytes=int(20000*2*0.99*65.0*40.0), per_frame=65.0,
    mode_share=0.60, active_s=41, subscribe_s=1.1, startup_s=3.0)

# Phase 11, the control: the same rung run again at the end of the run. The
# synthetic machine slowed by 6%, which is more than noise and less than a
# catastrophe -- the report has to place it in the middle band and say which
# comparison still holds.
for tag, cpu in (("cap1", 0.3350), ("drift", 0.3551)):
    for r in (1, 2, 3):
        row(phase=tag, system="mimus", conns=1, pvs=100000, rate_hz=40,
            eff_hz=40, cores=1, rep=r, window_s=15.0, rss_kb=12000,
            server_cpu=cpu, client_cpu=0.3, bytes=int(100000*40*15.0*41),
            subscribe_s=9.0, startup_s=0.2, active_s=16)
# The clock, shaped like a real trace: a third of the samples idle at the
# governor's floor, a third light work, a third heavy. khz_min stays at the
# floor under load and only khz_max boosts, and light work is a small share of
# twelve cpus. The report must count busy samples in cores, read khz_max, and
# not call the governor a drift.
with open(out + "/machine.csv", "w") as f:
    f.write("t,khz_min,khz_max,milli_c,busy_pct\n")
    for i in range(360):
        if i % 3 == 2:
            f.write("%d,2200000,2200100,%d,%d\n"
                    % (1791369000 + i*10, 58000 + i % 7*100, i % 4))
        elif i % 3 == 1:
            f.write("%d,2200000,3800000,%d,%d\n"
                    % (1791369000 + i*10, 58000 + i % 7*100, 8 + i % 13))
        else:
            f.write("%d,2200000,3800000,%d,%d\n"
                    % (1791369000 + i*10, 58000 + i % 7*100, 55 + i % 40))
with open(out + "/mixed-db.csv", "w") as f:
    f.write("pvs,rate_hz,records,scanned\n2000,2,2664,2330\n")

# The phases the rest of this run lacks, so that every section of the report
# runs here before it runs at the end of a long run.
for nc in (2, 6):
    for rate, eff in ((1, 1.0), (320, 333.333)):
        off = 100000*eff
        deliv = min(off, nc*12.0e6)
        for r in (1, 2, 3):
            row(phase="cap%d" % nc, system="mimus", conns=nc, cores=nc,
                pvs=100000,
                rate_hz=rate, eff_hz=eff, rep=r, rss_kb=12000+nc*2000,
                server_cpu=round(deliv*85e-9, 4), bytes=int(deliv*41.0*40.0))
# The database scanning with nobody listening, at two rates, the 1 Hz rows
# carrying the floor a real server spends doing nothing: only a line through
# both rates separates the cost of an evaluation from that floor.
for rate_, cpus_ in ((10, (0.3421, 0.3496, 0.3423)),
                     (1, (0.0369, 0.0377, 0.0370))):
    for r, cpu in enumerate(cpus_, 1):
        row(phase="scan", system="softiocpvx", conns=4, pvs=100000,
            rate_hz=rate_, eff_hz=rate_, rep=r, rss_kb=2828000,
            server_cpu=cpu, bytes=0, active_s=0, subscribed=0,
            subscribe_s=0, startup_s=0)
# Every template, two of them with no modal frame size so the table has to
# mark which of its B/update figures are means.
for name, pf, ms in (("ntscalar_f64", 41.0, 1.0), ("nttable_f64", 88.0, 1.0),
                     ("ntscalararray_f64a", 340.3, 0.128)):
    for r in (1, 2, 3):
        row(phase="types", system="mimus", template=name, pvs=20000,
            rate_hz=10, eff_hz=10,
            rep=r, per_frame=pf, mode_share=ms, server_cpu=0.04+pf/10000,
            bytes=int(20000*10*pf*40.0*(1.0 if ms > 0.9 else 1.015)),
            rss_kb=12000)
# Subscription at scale, and the soak.
for pvs, sub_s in ((100000, 1.7), (1000000, 17.6)):
    for r in (1, 2, 3):
        row(phase="subs", system="mimus", pvs=pvs, rate_hz=1, eff_hz=1, rep=r,
            rss_kb=int(pvs*0.36), bytes=0, active_s=0, server_cpu=0.01,
            subscribe_s=sub_s)
row(phase="soak", system="mimus", pvs=100000, rate_hz=10, eff_hz=10, rep=1,
    window_s=1800.0,
    rss_kb=34000, server_cpu=0.1279, bytes=int(100000*10*41.0*1800.0),
    active_s=1801, srv_span_s=1800.4)

# ---- phases 12 to 15, and the files written beside raw.csv.
#
# A saturated one-core rung whose windows fall in two groups, the client's cpu
# differing between them: the report must show the gap rather than a median
# between two clusters.
for r, (mups, scpu, ccpu) in enumerate(((10.4, .94, .17), (12.7, .99, .08),
                                        (10.9, .94, .17), (11.0, .94, .17),
                                        (13.1, 1.0, .08)), 1):
    row(phase="cap1", system="mimus", conns=1, cores=1, pvs=100000,
        rate_hz=160, eff_hz=166.6667, rep=r, server_cpu=scpu, client_cpu=ccpu,
        bytes=int(mups*1e6*41*40), rss_kb=12000)
with open(out + "/clients.csv", "w") as f:
    f.write("phase,system,conns,pvs,rate_hz,cores,rep,client,rcvbuf,rcv_mode,"
            "reads,bytes,window_s,client_cores\n")
    for r in range(1, 6):
        f.write("cap1,mimus,1,100000,160,1,%d,0,%d,auto,%d,1,40,0.1\n"
                % (r, 6291456 if r % 2 else 4194304, 90000 + r))
# One channel: two rungs served in full, the top one pinned at its core.
for rate, frac, cpu in ((10000, 1.0, .021), (1000000, 1.0, .098),
                        (4000000, 1.0, .264), (10000000, .93, .99)):
    for r in (1, 2, 3):
        row(phase="onechan", system="mimus", conns=1, cores=1, pvs=1,
            rate_hz=rate, eff_hz=float(rate), rep=r, server_cpu=cpu,
            bytes=int(rate*frac*41*40), rss_kb=9000)
for r in (1, 2, 3):
    open(out + "/srv-onechan-ntscalar_f64-1-1-10000000-1-%d-a1.log" % r,
         "w").write("emitted            400000000\nlate ticks                  %d\n"
                    % (4 * r))
# Phase 13. pvxmonitor keeps up with MIMUS to 5 Hz and not at 10; the ioc,
# read by either client, serves to 2 Hz and at 5 Hz sends for 7 s and then
# nothing with the connection open; a queue of 100 changes nothing.
for rate, ours, act in ((1, .99, 41), (2, .98, 41), (5, .20, 8), (10, .05, 3)):
    for r in (1, 2):
        row(phase="xcheck", system="softiocpvx", conns=1, cores=6, pvs=20000,
            rate_hz=rate, eff_hz=rate, rep=r, window_s=40.0, rss_kb=560000,
            server_cpu=1.1 if ours < .5 else .25,
            bytes=int(20000*rate*40.0*ours*41), active_s=act, startup_s=1.0)
with open(out + "/stdclient.csv", "w") as f:
    f.write("server,request,pvs,rate_hz,eff_hz,rep,connected,disconnected,"
            "updates,window_s,active_s,last_update_s,server_cpu,client_cpu,"
            "settled\n")
    for rate, m, i0, iq, act, last in ((1, 1.0, .99, .99, 41, 39.6),
                                       (2, 1.0, .97, .98, 41, 39.8),
                                       (5, 1.0, .21, .23, 8, 7.1),
                                       (10, .60, .04, .05, 3, 2.2)):
        for r in (1, 2):
            f.write("mimus,,20000,%d,%d,%d,20000,0,%d,40.0,41,39.9,0.02,0.4,1\n"
                    % (rate, rate, r, int(20000*rate*40*m)))
            f.write("softiocpvx,,20000,%d,%d,%d,20000,0,%d,40.0,%d,%s,1.0,0.1,1\n"
                    % (rate, rate, r, int(20000*rate*40*i0), act, last))
            f.write("softiocpvx,record[queueSize=100],20000,%d,%d,%d,20000,0,%d,"
                    "40.0,%d,%s,1.0,0.1,1\n"
                    % (rate, rate, r, int(20000*rate*40*iq), act, last))
# Phase 14: the quantiles the sandbox run measured on both servers.
with open(out + "/timing.csv", "w") as f:
    f.write("system,pvs,rate_hz,eff_hz,rep,client,intervals,updates,resyncs,"
            "p001,p01,p50,p99,p999,min,max,within10\n")
    for sysn, rate, q in (("mimus", 1, (.993, .999, 1.0, 1.001, 1.007)),
                          ("mimus", 2, (.995, .998, 1.0, 1.002, 1.005)),
                          ("mimus", 10, (.960, .988, 1.0, 1.012, 1.036)),
                          ("softiocpvx", 1, (.814, .872, .998, 1.144, 1.183)),
                          ("softiocpvx", 2, (.635, .717, 1.002, 1.248, 1.338))):
        for r in (1, 2):
            n = 20000 * rate * 32
            f.write("%s,20000,%d,%d,%d,0,%d,%d,0,%s,%s,%s,%s,%s,%s,%s,%s\n"
                    % (sysn, rate, rate, r, n, n + 20000, q[0], q[1], q[2], q[3],
                       q[4], q[0] - .05, q[4] + .05,
                       1.0 if sysn == "mimus" else .80))
# Phase 15: three templates, one tool failing on one of them.
with open(out + "/interop.csv", "w") as f:
    f.write("check,template,tool,verdict,detail\n")
    for t in ("ntscalar_f64", "nttable_f64", "ntenum_struct"):
        for tool in ("pvxinfo", "pvxget", "pvxmonitor"):
            bad_ = t == "nttable_f64" and tool == "pvxmonitor"
            f.write("template,%s,%s,%s,%s\n"
                    % (t, tool, "fail" if bad_ else "ok",
                       "1 updates in 3.5 s at 2 Hz" if bad_ else ""))
    f.write("introspection,ntscalar_f64,pvxinfo,identical,41 lines\n")
    f.write("burst,ntscalar_f64,pvxmonitor,distinct,173226 updates read; "
            "0 of 173225 consecutive pairs share a timestamp\n")

rj = csv.writer(open(out + "/rejected.csv", "w", newline=""))
rj.writerow("phase,system,template,conns,pvs,rate_hz,cores,attempt,reason".split(","))
# A refused attempt at the mixed comparison, in the real wording, which is
# longer than the report is wide.
rj.writerow(["mixed", "softiocpvx", "mixed/x.db", 1, 20000, 10, 6, 1,
             "the window ran 19.3 s of 40 and never settled; no steady state "
             "was observed at this point"])
open(out + "/soak-trend.csv", "w").write("t_s,rss_kb,cpu_s\n0,34000,0\n")
PY
# A real model name, forty characters long, for the width check.
RARGS=("$WORK/rep/raw.csv" "$WORK/rep/rejected.csv" "$WORK/rep" \
       "AMD Ryzen 5 5600G with Radeon Graphics" 6 \
       25000 40 100)
if python3 "$BDIR/report.py" "${RARGS[@]}" \
        > "$WORK/rep/out.txt" 2>"$WORK/rep/err.txt"; then
    ok "the report reads a finished run without failing"
else
    bad "the report failed on a finished run: $(head -3 "$WORK/rep/err.txt" | tr '\n' ' ')"
fi
# The checker must hand the report as many arguments as the run does. One
# short and the report falls back on a default, the section still passes, and
# whatever that argument controls is never tested again.
WANT=$(cat "$WORK/report.argc" 2>/dev/null || echo 0)
[[ "$WANT" -eq "${#RARGS[@]}" ]] \
    && ok "the report is checked with every argument the run passes it ($WANT), so none of them falls back on a default here" \
    || bad "the run passes the report $WANT arguments, this checker passes ${#RARGS[@]}; whatever the difference controls is untested"
R="$WORK/rep/out.txt"
grep -qE '<- (cap|[^|]*, cap)' "$R" \
    && ok "a rung pinned at its core budget is marked as the ceiling" \
    || bad "a saturated rung is printed as though its cpu were the cost"
OVER=$(python3 - "$R" <<'PY'
import re, sys
# The served column of the capacity tables: cores, conns, offered, delivered,
# served. A fraction of a window cannot exceed one; 100 is legal, 101 is not.
bad = []
for l in open(sys.argv[1]):
    m = re.match(r" +\d+ +\d+ +\d+ +\d+% +(\d+)%", l)
    if m and int(m.group(1)) > 100:
        bad.append(m.group(1))
print(" ".join(bad))
PY
)
if [[ -z "$OVER" ]]; then
    ok "the served column never exceeds 100%, which a fraction of a window cannot"
else
    bad "the served column prints $OVER% -- a fraction of a window cannot exceed one; the second buckets are being divided by the span instead of by their own count"
fi
grep -qE 'spread [0-9]+%' "$R" \
    && ok "a rung whose repetitions disagree is marked where its number is printed ($(grep -oE 'spread [0-9]+%' "$R" | head -1))" \
    || bad "a bimodal rung is printed as a median with no warning in the table"
grep -qE 'cpu per update n/a.*stopped partway' "$R" \
    && ok "the head-to-head ratios withhold a cost per update where the ioc stopped partway, and say why" \
    || bad "the ratios block still divides a window-wide ioc cpu by updates that stopped early -- the x332 fault"
grep -qE 'attempts? at this comparison (was|were) refused' "$R" \
    && ok "the mixed table says how many attempts were refused instead of showing only the survivors" \
    || bad "the mixed table hides the attempts it cost"
grep -qE 'stopped partway' "$R" \
    && ok "a rung that served only part of its window is marked, and its cost per update withheld" \
    || bad "a rung that stopped partway is printed as though its cpu and its updates covered the same period"
grep -qE 's of a [0-9]+ s window and then sent nothing' "$R" \
    && ok "the report says how long the server lasted instead of inferring why its cpu fell ($(grep -oE 'stopped partway: it delivered for [0-9]+ to' "$R" | head -1) $(grep -oE '[0-9]+ s of a [0-9]+ s window' "$R" | head -1))" \
    || bad "the report does not report the service duration it now measures"
awk '/sustained load, softIocPVX/,/^$/' "$R" | grep -qE '^ +6 +4 +1000000 +[0-9]+% +[0-9]+% +[0-9.]+ +[0-9.]+ +-' \
    && ok "no cost per update survives on a rung that stopped partway" \
    || bad "a cost per update was printed for a rung the server abandoned"
grep -q 'share of the offered load delivered' "$R" \
    && grep -q 'The limit depends on the rate of one' "$R" \
    && ok "the grid is printed and names the limit it found" \
    || bad "the population-against-rate grid is missing or draws no conclusion"
grep -q '0%' "$R" \
    && ok "a cell that delivered nothing appears as 0%, not as a gap" \
    || bad "a zero-delivery cell vanished from the grid"
grep -q 'delivered' "$R" && awk '/the whole profile/,/payloads differ/' "$R" \
    | grep -q '77%' \
    && ok "phase 5 states what each side delivered" \
    || bad "phase 5 compares cpu without saying the ioc fell short"
# In python: float() does not depend on the locale. The band is one per cent;
# raw.csv rounds the span to a tenth of a second.
SPLIT=$(python3 - "$WORK/raw.csv" <<'PY'
import csv, sys
for r in csv.DictReader(open(sys.argv[1])):
    if r["phase"] == "split":
        rate = float(r["bytes"]) / float(r["per_frame"]) / float(r["window_s"])
        print("%.0f %s %.2f" % (rate, r["window_s"], abs(rate/7500.0 - 1) * 100))
        break
PY
)
if [[ -z "$SPLIT" ]]; then
    bad "the split-window point produced no row at all"
else
    # shellcheck disable=SC2086  # split into the positional parameters on purpose
    set -- $SPLIT
    if python3 -c "import sys; sys.exit(0 if float(sys.argv[1]) < 1.0 else 1)" "$3"; then
        ok "two clients stopped at different times: $1 frames/s against 7500 true, $3% out (span $2 s, not the longer client's 40)"
    else
        bad "two clients stopped at different times and the rate read $1 frames/s against 7500 true, $3% out -- the longest window is being charged for the short client's idle time"
    fi
fi

grep -qE 'memory x[0-9]+ +cpu per update n/a' "$R" \
    && ok "a head-to-head point where the ioc delivered nothing keeps its memory ratio, with the undefined one named" \
    || bad "a zero-delivery head-to-head point lost its memory ratio -- published by validate, then dropped by the report"
# The report must still read a raw.csv written before its last two columns.
python3 - "$WORK/rep/raw.csv" "$WORK/rep/old.csv" <<'PY'
import csv, sys
rows = list(csv.DictReader(open(sys.argv[1])))
H = [h for h in rows[0] if h not in ("active_s", "srv_span_s")]
w = csv.DictWriter(open(sys.argv[2], "w", newline=""), H, extrasaction="ignore")
w.writeheader()
for r in rows:
    w.writerow(r)
PY
if python3 "$BDIR/report.py" "$WORK/rep/old.csv" "${RARGS[@]:1}" \
        > "$WORK/rep/old.txt" 2>&1; then
    ok "the report still reads a raw.csv written before the two new columns existed"
else
    bad "the report cannot read an older raw.csv: $(head -2 "$WORK/rep/old.txt" | tr '\n' ' ')"
fi

WIDE=$(awk 'length>98 {c++} END {print c+0}' "$R")
[[ "$WIDE" -eq 0 ]] \
    && ok "every line of the report fits the terminal it is read in" \
    || bad "$WIDE line(s) of the report are wider than 98 columns"
# The synthetic run carries every phase the benchmark writes, so every section
# of the report must appear: a section no test reaches can crash at the end of
# a long run and take the later ones with it.
MISS=""
for want in "memory, every channel subscribed" \
            "sustained load, MIMUS" \
            "the cost of scanning the database" \
            "sustained load, softIocPVX" \
            "share of the offered load delivered" \
            "only the split moving" \
            "per template" \
            "the whole profile, both sides" \
            "head to head" \
            "ratios, at matched process counts" \
            "subscription at scale" \
            "soak" \
            "data integrity" \
            "MIMUS delivered" \
            "the cost of delivering one update" \
            "the control: one core" \
            "the clock," \
            "one channel, one connection, one core" \
            "the frontier with the reference client" \
            "timing: each interval between two updates" \
            "the reference tools against MIMUS" \
            "Loopback, calc-based records on the ioc side"; do
    grep -qF "$want" "$R" || MISS="$MISS; $want"
done
[[ -z "$MISS" ]] \
    && ok "every one of the report's twenty-two sections was printed, from a synthetic run carrying every phase name the benchmark can write and every file it writes beside raw.csv" \
    || bad "the report dropped a section it had data for$MISS"
# And it has to have finished. A crash in a late section leaves the earlier
# ones on screen and looks like a shorter report rather than a broken one.
[[ ! -s "$WORK/rep/err.txt" ]] \
    && ok "and it wrote nothing to stderr: the report ran to its last line rather than stopping part way with the earlier sections already printed" \
    || bad "the report wrote to stderr: $(head -3 "$WORK/rep/err.txt" | tr '\n' ' ' | cut -c1-120)"

# ---- what phases 12 to 15 and the saturated rungs must say, against a run
# whose answer is known.
need() {   # text, what it proves
    grep -qF -- "$1" "$R" && ok "$2" || bad "$2 -- expected: $1"
}
need "slow group: 10.4-11.0 M/s in 3 windows, server 0.94 cores, client 0.17" \
     "a saturated budget whose windows fall in two groups is shown as two groups, each with its server and client cpu"
need "fast group: 12.7-13.1 M/s in 5 windows" \
     "and the fast group gathers every capped rung of that budget, 160 and 320 Hz alike"
need "1 core: 12.8 M updates/s, median of 8 windows; 10.4 to 13.1" \
     "the one-core ceiling is the median of all eight capped windows, with its full range"
IOCCAP=$(sed -n '/sustained load, softIocPVX/,/^$/p' "$R")
grep -qF "Where more was offered than the cores given" <<< "$IOCCAP" \
    && bad "the saturation account, which is about MIMUS's session loop, is printed for softIocPVX too" \
    || ok "the saturation account is printed for MIMUS only; softIocPVX stops rather than saturates"
# The slow windows are those with the client at 0.17 core: delivery must fall
# with the client's cpu and rise with the server's.
CAPB=$(sed -n '/1 core: 12.8 M updates\/s/,/2 cores\|These are the ceiling/p' "$R")
grep -qE "correlation -0\.[0-9]+ with the" <<< "$CAPB" && grep -qE "client's, \+0\.[0-9]+ with the server's" <<< "$CAPB" \
    && ok "the saturated windows' delivery is correlated with both cpus, with the signs the fixture holds" \
    || bad "the correlation of delivery with client and server cpu is missing or has the wrong sign"
need "The consumer's receive buffer ended at 4.0 to 6.0 MB (auto)." \
     "the consumer's receive buffer, read from clients.csv, is printed beside the ceiling it bears on"
ONE=$(sed -n '/one channel, one connection, one core/,/^$/p' "$R")
grep -q "<- cap" <<< "$ONE" \
    && ok "the one-channel rung pinned at its core is marked, and no cost per update is taken from it" \
    || bad "the one-channel rung at its core budget is not marked"
need "At 4.0 M updates/s on one core, one channel cost 66 ns per" \
     "one channel's cost per update is taken from the rung whose load matches a phase 2 rung"
need "update and 100 000 channels 84 ns (phase 2, same load)." \
     "and set beside phase 2's rung at that same load, never one at another"
need "MIMUS counted 24 late tick(s) over the 3 server run(s) of this phase." \
     "late ticks are read back from MIMUS's own logs and summed"
need "the updates of a 10 MHz burst carry distinct" \
     "the burst-timestamp check from phase 15 is reported where the burst is"
need "The two clients see softIocPVX alike: 99% by this client, 99%" \
     "where pvxmonitor keeps up, the two clients' view of the ioc is compared"
need "The two clients see softIocPVX alike: 20% by this client, 21%" \
     "including where the ioc collapses"
need "nothing, with every connection still open." \
     "a collapse with the connection open is said to be one"
need "Under pvxmonitor it sent for 7 s of the window and then" \
     "and when in the window it stopped"
need "With a monitor queue of 100 it delivered 23%: that queue is not what limits it." \
     "the larger monitor queue is judged against the default one where the ioc fell short"
grep -qF "With a monitor queue of 100 it delivered 99%" "$R" \
    && bad "the queue verdict is printed at a rate the ioc served, where it means nothing" \
    || ok "and not at a rate the ioc served in full, where a queue changing nothing says nothing"
need "At 10 Hz pvxmonitor took 60% of MIMUS's load, 120000 updates/s, 15" \
     "where pvxmonitor fell behind MIMUS but absorbed far more than the ioc sent, it still judges the ioc"
need "times what softIocPVX sent it, so the shortfall is the server's." \
     "and says why it may"
need "         1 Hz   MIMUS 0.1%   softIocPVX 14.4%" \
     "the timing summary sets the two servers side by side rate by rate, each the worse of P1 and P99"
need "         2 Hz   MIMUS 0.2%   softIocPVX 28.3%" \
     "at every rate both were timed at"
need "        10 Hz   MIMUS 1.2%   softIocPVX not timed" \
     "and says where only one of them was timed, rather than folding that rate into a worst case"
grep -qF "of the period at every rate" "$R" \
    && bad "the timing summary still gives one figure per server over different rates" \
    || ok "no single per-server figure taken over rates the other server was not timed at"
grep -q "lost the frame boundaries" "$R" \
    && bad "the timing section warns of lost frame boundaries where there were none" \
    || ok "no false warning of lost frame boundaries"
need "pvxmonitor  2 of 3 templates" "each reference tool is counted per template"
need "nttable_f64, pvxmonitor: 1 updates in 3.5 s at 2 Hz" "and a failure is named with its detail"
need "    identical (41 lines)." "the type-description comparison is reported"
need "At every rate here MIMUS's spread is within twice that resolution: an upper" \
     "a timing spread no wider than the instrument's resolution is called an upper bound, not a jitter"
grep -qF "softiocpvx's spread" "$R" \
    && bad "the ioc's spread, many times the resolution, was called an upper bound too" \
    || ok "and only MIMUS's: the ioc's spread is many times the resolution and stands as measured"
# The disagreement path. Both clients agreeing is what the fixture holds; a
# report that printed "alike" whatever the numbers would pass every check
# above, so the same run is read again with pvxmonitor seeing half as much.
mkdir -p "$WORK/rep2"
cp "$WORK/rep/"*.csv "$WORK/rep2/" 2>/dev/null
cp "$WORK/rep/"srv-*.log "$WORK/rep2/" 2>/dev/null
python3 - "$WORK/rep2/stdclient.csv" <<'PY'
import sys
p = sys.argv[1]; L = open(p).read().splitlines()
out = [L[0]]
for l in L[1:]:
    f = l.split(",")
    if f[0] == "softiocpvx" and f[1] == "" and f[3] == "2":
        f[8] = str(int(int(f[8]) * 0.5))
    # And at 10 Hz an ioc sending pvxmonitor 100 000 updates/s, which is
    # most of the 120 000 pvxmonitor took from MIMUS: there the two limits
    # cannot be told apart and the report must decline to judge.
    if f[0] == "softiocpvx" and f[1] == "" and f[3] == "10":
        f[8] = "4000000"
    out.append(",".join(f))
open(p, "w").write("\n".join(out) + "\n")
PY
R2ARGS=("${RARGS[@]}"); R2ARGS[0]="$WORK/rep2/raw.csv"; R2ARGS[1]="$WORK/rep2/rejected.csv"; R2ARGS[2]="$WORK/rep2"
python3 "$BDIR/report.py" "${R2ARGS[@]}" > "$WORK/rep2/out.txt" 2>&1
grep -qF "see softIocPVX DIFFERENTLY: 98% by this client, 48%" "$WORK/rep2/out.txt" \
    && ok "and when the two clients disagree about the ioc, the report says so" \
    || bad "two clients disagreeing about the ioc (98% against 48%) was not reported as a disagreement"
grep -qF "At 10 Hz pvxmonitor took 60% of MIMUS's load and softIocPVX sent" "$WORK/rep2/out.txt" \
    && ok "and where the ioc sent nearly what pvxmonitor can take, it declines to judge" \
    || bad "the report judged the ioc at a rate where pvxmonitor's own limit was as close as the ioc's"
# And with no MIMUS column at all -- a MIMUS build pvxget cannot reach through
# a name server, which the run detects and skips. The ioc's two readings are
# still the point of the phase and must still be compared.
mkdir -p "$WORK/rep3"
cp "$WORK/rep/"*.csv "$WORK/rep3/" 2>/dev/null
grep -v '^mimus,' "$WORK/rep/stdclient.csv" > "$WORK/rep3/stdclient.csv"
R3ARGS=("${RARGS[@]}"); R3ARGS[0]="$WORK/rep3/raw.csv"; R3ARGS[1]="$WORK/rep3/rejected.csv"; R3ARGS[2]="$WORK/rep3"
python3 "$BDIR/report.py" "${R3ARGS[@]}" > "$WORK/rep3/out.txt" 2>&1
grep -qF "At 5 Hz (pvxmonitor's own capacity was not measured):" "$WORK/rep3/out.txt" \
    && grep -qF "The two clients see softIocPVX alike: 20% by this client, 21%" "$WORK/rep3/out.txt" \
    && ok "without the MIMUS column the two readings of the ioc are still compared, and the report says what it cannot know" \
    || bad "without the MIMUS column the comparison of the ioc's two readings was lost"
grep -q "Traceback" "$WORK/rep3/out.txt" \
    && bad "the report crashed on a run whose phase 13 had no MIMUS column" \
    || ok "and it does not crash there"
# Refused subscriptions. At 2 Hz softIocPVX refuses half the subscriptions to
# pvxmonitor and serves the other half in full: half the offered load arrives,
# and that is a server refusing, not a client falling behind. rep4 has the
# failed column; rep5 is an older run without it, whose pvxmonitor json
# still holds the count.
for v in 4 5; do
    mkdir -p "$WORK/rep$v"
    cp "$WORK/rep/"*.csv "$WORK/rep$v/" 2>/dev/null
    cp "$WORK/rep/"srv-*.log "$WORK/rep$v/" 2>/dev/null
done
python3 - "$WORK/rep4/stdclient.csv" "$WORK/rep5" <<'PY'
import json, sys
p, old = sys.argv[1], sys.argv[2]
L = open(p).read().splitlines()
new = [L[0] + ",failed,error_kind"]; keep = [L[0]]
for l in L[1:]:
    f = l.split(",")
    if f[0] == "softiocpvx" and f[1] == "" and f[3] == "2":
        f[8] = str(10000 * 2 * 40 * 99 // 100)
        new.append(",".join(f) + ",10000,N4pvxs6client11RemoteErrorE : Monitor Create implied error")
        keep.append(",".join(f))
        json.dump({"errors": 10000, "updates": int(f[8])},
                  open("%s/std-ioc-q-20000-2-%s-a1.json" % (old, f[5]), "w"))
    else:
        new.append(l + ",0,"); keep.append(l)
open(p, "w").write("\n".join(new) + "\n")
open(old + "/stdclient.csv", "w").write("\n".join(keep) + "\n")
PY
for v in 4 5; do
    RVARGS=("${RARGS[@]}"); RVARGS[0]="$WORK/rep$v/raw.csv"; RVARGS[1]="$WORK/rep$v/rejected.csv"; RVARGS[2]="$WORK/rep$v"
    python3 "$BDIR/report.py" "${RVARGS[@]}" > "$WORK/rep$v/out.txt" 2>&1
done
grep -qF "softIocPVX answered 10000 of the 20000 subscriptions with an error," "$WORK/rep4/out.txt" \
    && grep -qF "accepted, pvxmonitor read 99%." "$WORK/rep4/out.txt" \
    && grep -qF "The error: N4pvxs6client11RemoteErrorE : Monitor Create implied error" "$WORK/rep4/out.txt" \
    && grep -qF "The two clients see softIocPVX alike on the subscriptions it accepted:" "$WORK/rep4/out.txt" \
    && ok "subscriptions the ioc refused are counted apart, with the error, and the two clients compared on the rest" \
    || bad "half the subscriptions refused at 2 Hz read as pvxmonitor seeing half as much"
grep -qF "Every shortfall of softIocPVX by pvxmonitor above is its refused" "$WORK/rep4/out.txt" \
    && ok "and the report says the shortfall is the refusals, not a slower reader" \
    || bad "the report did not say the shortfall was the refusals"
grep -qF "softIocPVX answered 10000 of the 20000 subscriptions with an error," "$WORK/rep5/out.txt" \
    && grep -qF "This run counted the error messages without keeping them." "$WORK/rep5/out.txt" \
    && ok "a run older than the failed column gets its refusals from pvxmonitor's json" \
    || bad "an older run's refusals, still in pvxmonitor's json, were missed"
grep -q "Traceback" "$WORK/rep4/out.txt" "$WORK/rep5/out.txt" \
    && bad "the report crashed on refused subscriptions" \
    || ok "and it does not crash there"

# ---- the split sweep. The whole point of phase 10 is to say which of three
# things stopped each cell, because dividing the wrong cell by its process
# count invents a per-process ceiling out of a server that was never pushed.
SPLIT=$(python3 - "$R" <<'PY'
import re, sys
txt = open(sys.argv[1]).read()
blk = txt.split("only the split moving", 1)[1].split("\n\n", 1)[0]
cells = {}
for line in blk.splitlines():
    m = re.match(r"\s+(\d+)\s+(\d+)\s+(\d+)\s+(\d+)\s+(\d+)\s+"
                 r"([\d.]+)\s+(.+?) \((\d+)%\)\s*$", line)
    if m:
        cells[(int(m.group(1)), int(m.group(3)))] = (m.group(7), float(m.group(6)),
                                                     int(m.group(5)))
bad = []
if len(cells) != 12:
    bad.append("12 cells were measured, %d printed" % len(cells))
# One process using one core of six is the server's own shape, not the box's.
for key, want in {(1, 2): "a core per proc", (1, 10): "a core per proc",
                  (2, 10): "a core per proc", (8, 10): "this machine",
                  (4, 1): "offered load", (8, 1): "offered load"}.items():
    got = cells.get(key, ("missing",))[0]
    if got != want:
        bad.append("%d proc at %d Hz blamed on '%s', not '%s'"
                   % (key[0], key[1], got, want))
# The ceiling, read only off the cells the server stopped, and within a rate:
# pooled across rates it spans a factor of twelve. Matched with line breaks
# collapsed, so rewording the report does not break the check.
flat = re.sub(r"\s+", " ", txt)
lines = re.findall(r"(\d+) Hz, a core each from (\d+) to (\d+) processes: "
                   r"(\d+) to (\d+) updates/s per process", flat)
if not lines:
    bad.append("no per-process figure was reported at any single rate")
else:
    for hz, p0, p1, lo, hi in lines:
        if not (86000 <= int(lo) <= 90000 and 86000 <= int(hi) <= 90000):
            bad.append("at %s Hz the per-process ceiling reads %s-%s, not "
                       "about 88000" % (hz, lo, hi))
    if "flat within" not in flat.lower():
        bad.append("a ceiling that is flat at every rate was not called flat")
    if "Per process those delivered" in flat:
        bad.append("the per-process figure is still pooled across rates")
    # And the plateau must be named for what it is rather than divided.
    if "the delivered total stopped growing" not in flat \
            and "8 to 20 processes" in flat:
        bad.append("a delivered total that stopped growing with the process "
                   "count was divided by it instead of being named a plateau")
if "no softiocpvx figure in this report means anything" not in flat.lower():
    bad.append("the report does not say the ioc figures need their split")
print("; ".join(bad) if bad else "OK")
PY
)
[[ "$SPLIT" == OK ]] \
    && ok "the split sweep tells the three limits apart -- a cell held by the offered load, one that used every core on the box, and one the server itself stopped -- and reads the per-process ceiling off only the last of those" \
    || bad "the split sweep is misread: $SPLIT"

# ---- the control. A run that cannot bound its own drift has to say so;
# a run that measured a drift has to say which comparison it spoils.
DRIFT=$(python3 - "$R" <<'PY'
import re, sys
txt = open(sys.argv[1]).read()
bad = []
m = re.search(r"([\d.]+) cores at the start of the run, ([\d.]+) at the end: "
              r"([+-][\d.]+)%", txt)
if not m:
    bad.append("the control was not compared against the rung it repeats")
else:
    if abs(float(m.group(3)) - 6.0) > 0.3:
        bad.append("a 6%% drift reported as %s%%" % m.group(3))
    # The middle band: more than noise, less than ruinous. It must neither
    # wave it through nor condemn the whole run.
    if "more than this rung's noise floor" not in txt:
        bad.append("a 6% drift was not called more than the noise floor")
    # And the floor has to be a measured thing, not a constant.
    if not re.search(r"one tick\s+is [\d.]+%, the repetitions scatter [\d.]+%", txt):
        bad.append("the noise floor is not broken into the tick and the scatter")
    if "did\n    not drift" in txt or "The machine changed by" in txt:
        bad.append("a 6% drift was placed in the wrong band")
    if "head-to-head phase is unaffected" not in txt:
        bad.append("the report does not say which comparison survives a drift")
print("; ".join(bad) if bad else "OK")
PY
)
[[ "$DRIFT" == OK ]] \
    && ok "the control rung is compared against the one it repeats, and a drift of a few per cent is placed between noise and ruin instead of being waved through or condemning the run" \
    || bad "the drift control is misread: $DRIFT"

# ---- the two costs inside softIocPVX. Checked by re-deriving them here,
# from the same csv, with code that shares nothing with the report: the point
# is not that the report prints a number but that the number is the right one.
COSTS=$(python3 - "$WORK/rep/raw.csv" "$R" <<'PY'
import csv, re, sys
rows = [r for r in csv.DictReader(open(sys.argv[1])) if r["system"] == "softiocpvx"]
txt = open(sys.argv[2]).read()
flat_c = re.sub(r"\s+", " ", txt)
bad = []
# The scan term: a least-squares line through the phase-3 rows, done here
# with nothing shared with the report.
sc = [(int(r["pvs"]) * float(r["eff_hz"]), float(r["server_cpu"]))
      for r in rows if r["phase"] == "scan"]
if len({round(x) for x, _ in sc}) < 2:
    bad.append("the synthetic run has no scan rows at two rates, so the fit is untested")
    slope = None
else:
    n = len(sc); mx = sum(x for x, _ in sc) / n; my = sum(y for _, y in sc) / n
    slope = sum((x - mx) * (y - my) for x, y in sc) / sum((x - mx) ** 2 for x, _ in sc)
    base = my - slope * mx
    m = re.search(r"(\d+) ns per record evaluation, above a floor of ([\d.]+) cores",
                  flat_c)
    if not m:
        bad.append("the scan term was not printed as a cost per evaluation above a floor")
    else:
        if abs(int(m.group(1)) - slope * 1e9) > 1:
            bad.append("scan cost printed as %s ns, re-derived as %.0f"
                       % (m.group(1), slope * 1e9))
        if abs(float(m.group(2)) - base) > 0.0005:
            bad.append("the floor printed as %s cores, re-derived as %.4f"
                       % (m.group(2), base))
    if "the same cost per evaluation at every rate" not in flat_c:
        bad.append("the rows sit on one line through both rates and the report "
                   "does not say the per-evaluation cost is rate-independent")
# The cost of an update: single-type rows only, served throughout, one
# evaluation subtracted per update whatever the rate.
by = {}
for r in rows:
    # The report leaves out phases 13 and 14 too: they repeat frontier
    # points or read them with a client timing every frame.
    if r["phase"] in ("mixed", "scan", "xcheck", "timing"):
        continue
    w, pf, b = float(r["window_s"]), float(r["per_frame"]), int(r["bytes"])
    if not (w and pf and b):
        continue
    upd = b / pf / w
    off = int(r["pvs"]) * float(r["eff_hz"])
    if not off or upd / off < 0.95 or int(r["active_s"] or 0) / (int(w) + 1) < 0.90:
        continue
    us = float(r["server_cpu"]) / upd * 1e6 - (slope * 1e6 if slope else 0)
    by.setdefault(int(r["cores"]), []).append(us)
printed = dict((int(a), (int(nr), float(c))) for a, nr, c in
               re.findall(r"^\s+(\d+)\s+(\d+)\s+([\d.]+)\s+[\d.]+\s+[\d.]+$", txt, re.M))
for nc, v in by.items():
    v = sorted(v); mid = v[len(v) // 2]
    if nc not in printed:
        bad.append("%d cores missing from the cost table" % nc)
        continue
    if printed[nc][0] != len(v):
        bad.append("%d cores built from %d rows, re-derived from %d -- a mixed-profile "
                   "or scan row is in, or a single-type one is out"
                   % (nc, printed[nc][0], len(v)))
    if abs(printed[nc][1] - mid) > 0.02:
        bad.append("%d cores printed as %.2f us, re-derived as %.2f -- the scan term "
                   "is subtracted once per update at every rate" % (nc, printed[nc][1], mid))
if len(by) >= 2:
    mids = {k: sorted(v)[len(v) // 2] for k, v in by.items()}
    if max(mids.values()) / min(mids.values()) > 1.15 and "This is not one constant" not in txt:
        bad.append("the cost per update moves with the core budget and the report "
                   "calls it one constant")
print("; ".join(bad) if bad else "OK")
PY
)
[[ "$COSTS" == OK ]] \
    && ok "the two costs inside softIocPVX are re-derived from the csv by independent code: the scan term as a line through two rates with the idle floor separated, the cost of an update from single-type rows only with one evaluation subtracted at every rate, row counts included" \
    || bad "the two-cost fit is wrong: $COSTS"

# ---- the run's own parameters, in run.json beside the csv.
META=$(python3 - "$BENCH" "$R" "$BDIR/report.py" <<'PY'
import sys
B = open(sys.argv[1]).read() + open(sys.argv[3]).read()
txt = open(sys.argv[2]).read()
bad = []
for want in ('"$OUT/run.json"', "profile_sha256", "bench_sha256",
             "bench_files_sha256", '"echo_s"',
             '"ioc_per_proc"', '"reps"', '"window_s"', '"drift_rate_hz"',
             "profile_contents", '"finished"', '"validated"'):
    if want not in B:
        bad.append("run.json carries no %s" % want.strip('"'))
if "(run.json was not written" not in B:
    bad.append("a missing run.json is not reported")
if "run.json was not written" not in txt:
    bad.append("this checker has no run.json, yet the report did not say so -- "
               "so the branch that admits it is untested")
print("; ".join(bad) if bad else "OK")
PY
)
[[ "$META" == OK ]] \
    && ok "every parameter that changes a number is written to run.json beside the csv -- the echo, the split, the repetitions, the window, the profile and its hash, and the hash of this script -- and the report admits it when the file is missing instead of printing nothing" \
    || bad "the run metadata is incomplete: $META"

# ---- what certifies the load generator: MIMUS delivered what it offered.
CERT=$(python3 - "$R" <<'PY'
import re, sys
txt = open(sys.argv[1]).read()
bad = []
m = re.search(r"MIMUS delivered ([\d.]+)% of what it offered across (\d+) rungs",
              txt)
if not m:
    bad.append("the report does not state what MIMUS delivered against what "
               "it offered")
else:
    if abs(float(m.group(1)) - 100.0) > 0.1:
        bad.append("the synthetic rungs deliver exactly what they offer, yet "
                   "the median reads %s%%" % m.group(1))
    if "Every one inside half a per cent" not in txt:
        bad.append("rungs that all complied were not called compliant")
# and the modeless rung must be set aside, by name, rather than averaged in
if "further rung(s) set aside" not in txt:
    bad.append("the mixed rung with no modal frame size was not set aside; a "
               "1% over-read from the divisor would be published as MIMUS "
               "sending more than it promised")
mm = re.search(r"(\d+) further rung\(s\) set aside", txt)
if mm and int(mm.group(1)) != 2:
    bad.append("%s rungs set aside; two of this run's rungs have no modal "
               "frame size -- the mixed profile and the array template"
               % mm.group(1))
print("; ".join(bad) if bad else "OK")
PY
)
[[ "$CERT" == OK ]] \
    && ok "the report certifies the load generator against itself -- what MIMUS delivered over what it offered, across every rung it was free to comply with -- and sets aside the mixed rungs whose update count is an estimate, which otherwise read as 1% over" \
    || bad "the load generator is not certified: $CERT"

# ---- the soak, which claims stability and must therefore show it or say it
SOAK=$(python3 - "$BENCH" "$BDIR/report.py" <<'PY'
import re, sys
B = open(sys.argv[1]).read() + open(sys.argv[2]).read()
bad = []
if "except Exception:\n        pass" in B:
    bad.append("the soak trend is still read inside a bare except: a trend "
               "that cannot be read prints nothing, which looks exactly like "
               "a soak that did not drift")
for want in ("but its trend cannot be shown",
             "sample(s) past the two-minute mark survived",
             "the stability claim is not made"):
    if want not in B:
        bad.append("a soak that cannot show its trend does not say so (%s)" % want)
if 'echo "$pid" > "$OUT/server.pid"' not in B:
    bad.append("the server does not record its pid")
if 'pid=$(cat "$OUT/server.pid" 2>/dev/null)' not in B:
    bad.append("the trend sampler still only guesses the server from its "
               "command line; when the guess misses it writes nothing at all")
if "over %d samples spanning %.0f min" not in B:
    bad.append("the steadiness verdict does not say how many samples it rests on")
print("; ".join(bad) if bad else "OK")
PY
)
[[ "$SOAK" == OK ]] \
    && ok "the soak reads the server by the pid the server wrote down, not by matching its command line, and a run whose trend is empty or too short says so instead of printing averages that read as stability" \
    || bad "the soak cannot support its own claim: $SOAK"

# ---- the clock, and the database that was counted rather than assumed
CLK=$(python3 - "$R" "$WORK/rep/machine.csv" <<'PY'
import csv, re, sys
txt = open(sys.argv[1]).read()
flat_k = re.sub(r"\s+", " ", txt)
bad = []
# Which samples count: half a core busy, of twelve cpus (no run.json here, so
# the report takes twice the physical cores, and says so).
mt = list(csv.DictReader(open(sys.argv[2])))
want_n = sum(1 for r in mt if int(r["busy_pct"]) / 100.0 * 12 >= 0.5)
m = re.search(r"\((\d+) samples with at least half a core busy of 12 cpus\)", flat_k)
if not m:
    bad.append("the samples taken under load were not counted in cores")
elif int(m.group(1)) != want_n:
    bad.append("%s samples counted as under load, %d had half a core or more busy "
               "-- a threshold set as a share of every cpu drops the light ones"
               % (m.group(1), want_n))
# Which frequency: the working core's, not the slowest idle one.
m = re.search(r"the working core ran at ([\d.]+) GHz, ([\d.]+) to ([\d.]+) GHz "
              r"between the 5th and 95th percentiles", flat_k)
if not m:
    bad.append("the working core's clock was not printed")
elif any(abs(float(g) - 3.80) > 0.02 for g in m.groups()):
    bad.append("the working core read %s GHz (%s-%s): khz_min is the idle cores' "
               "floor, khz_max is the core doing the work" % m.groups())
if "The clock held under load" not in flat_k:
    bad.append("a clock flat at 3.80 GHz under load was not called held")
# And the two must never contradict each other.
if "did not drift over the run" in txt and "It moved by" in txt:
    bad.append("the control says the machine did not drift and the clock says "
               "it moved; both are printed")
mt = re.search(r"package temperature (\d+) to (\d+) C", txt)
if not mt:
    bad.append("the temperature was not read from the trace")
elif not (57 <= int(mt.group(1)) <= 59 and 58 <= int(mt.group(2)) <= 59):
    bad.append("58.0-58.6 C printed as %s-%s" % (mt.group(1), mt.group(2)))
if "2000 channels is 2664 records of which 2330 are scanned" not in txt:
    bad.append("the mixed database's real record count was not printed")
if "17% more" not in txt:
    bad.append("the gap between channels and scans was not stated correctly "
               "(2330/2000 is 17% more, not 117%)")
print("; ".join(bad) if bad else "OK")
PY
)
[[ "$CLK" == OK ]] \
    && ok "the report states the clock it ran at and the records the mixed database really held, so neither the cost of a downclocked phase nor an assumed denominator can pass unnoticed" \
    || bad "the machine and database record is wrong: $CLK"

# ---- a finished run, rebuilt. --report must reproduce a run's report from its
# directory alone, change nothing in it, and describe the machine from the
# run's own run.json. The directory carries traps a real run left: a split cell
# that delivered nothing, a soak sample taken after the client had gone, and a
# single process to name.
RB="$WORK/rebuild"; rm -rf "$RB"; mkdir -p "$RB"
cp "$WORK/rep/raw.csv" "$WORK/rep/rejected.csv" "$WORK/rep/machine.csv" \
   "$WORK/rep/mixed-db.csv" "$RB/" 2>/dev/null
python3 - "$RB" <<'PY'
import csv, json, sys
d = sys.argv[1]
H = open(d + "/raw.csv").readline().strip().split(",")
add = []
def row(**k):
    base = dict(system="softiocpvx", template="ntscalar_f64", eff_hz=k["rate_hz"],
                cores=6, rss_kb=450000, client_cpu=0.05, window_s=40.0,
                per_frame=41.0, mode_share=0.55, drained=k["conns"],
                subscribed=k["pvs"], subscribe_s=11.0, startup_s=20.0,
                srv_span_s=40.3)
    base.update(k); add.append([base[c] for c in H])
# 5 Hz, 100 000 records: one process delivers a late initial value or two in
# forty seconds, four deliver some, sixteen a little more.
for procs, ups, cpu, act in ((1, 0.03, 0.17, 7), (4, 61000.0, 0.82, 22), (16, 75000.0, 0.97, 25)):
    for rep in (1, 2):
        row(phase="split", conns=procs, pvs=100000, rate_hz=5, rep=rep,
            server_cpu=cpu, bytes=int(ups * 41.0 * 40.0), active_s=act)
with open(d + "/raw.csv", "a", newline="") as f:
    w = csv.writer(f); [w.writerow(r) for r in add]
# The soak's window ends at startup + subscription + span; the last sample is
# five seconds past it and finds the server with nobody connected.
soak = [r for r in csv.DictReader(open(d + "/raw.csv")) if r["phase"] == "soak"][0]
end = float(soak["startup_s"]) + float(soak["subscribe_s"]) + float(soak["window_s"])
with open(d + "/soak-trend.csv", "w") as f:
    f.write("t_s,rss_kb,cpu_s\n")
    t, c = 0, 0.0
    while t <= end + 30:
        c += 0.1279 * 30
        f.write("%d,%d,%.2f\n" % (t, 34000 if t <= end else 25600, c)); t += 30
# A machine that is not this one: the rebuilt report must say it ran there.
json.dump({"machine": {"cpu": "Rebuilt Model 9000 Sixteen-Thread", "cores_phys": 6,
                       "cpus_logical": 16, "clk_tck": 100},
           "parameters": {"ioc_per_proc": 25000, "drift_rate_hz": 40, "reps": 3,
                          "window_s": 15, "echo_s": 5},
           "software": {"pvxs_epics_versions":
                        "PVXS 1.5.3 (1.5.3);EPICS 7.0.8.1;libevent 2.1.12-stable"}},
          open(d + "/run.json", "w"))
PY
( cd "$RB" && md5sum -- * > "$WORK/rebuild.md5" )
before=$(find . -maxdepth 1 -type d -name 'bench-*' | wc -l)
if bash "$BENCH" --report "$RB" > "$WORK/rebuild.txt" 2> "$WORK/rebuild.err"; then
    ok "--report rebuilds a finished run's report from its directory alone"
else
    bad "--report failed on a finished run: $(head -3 "$WORK/rebuild.err" | tr '\n' ' ')"
fi
after=$(find . -maxdepth 1 -type d -name 'bench-*' | wc -l)
( cd "$RB" && md5sum -c --quiet "$WORK/rebuild.md5" >/dev/null 2>&1 ) && [[ "$before" -eq "$after" ]] \
    && ok "and changes nothing: every file of the run is byte for byte as it was, and no new run directory is created" \
    || bad "--report touched the run it was rebuilding, or started a new one"
RBV=$(python3 - "$WORK/rebuild.txt" "$WORK/rebuild.err" "$RB/raw.csv" <<'PY'
import csv, re, sys
txt = re.sub(r"\x1b\[[0-9;]*m", "", open(sys.argv[1]).read())
flat = re.sub(r"\s+", " ", txt)
bad = []
if "Built with PVXS 1.5.3 (1.5.3), EPICS 7.0.8.1, libevent 2.1.12-stable." not in txt:
    bad.append("the versions line is not spaced as a list")
# The run asked for 3 repetitions; a phase whose points went to another count
# must be named with it, and no phase that ran 3.
most = {}
for r in csv.DictReader(open(sys.argv[3])):
    most[r["phase"]] = max(most.get(r["phase"], 0), int(r["rep"]))
m = re.search(r"Phases that set their own count: (.*?)\.(?: |$)", flat)
said = {}
if m:
    for part in m.group(1).split("; "):
        names, n = part.rsplit(" ", 1)
        for ph in re.split(r", | and ", names):
            said[ph] = int(n)
want = {ph: n for ph, n in most.items() if n != 3}
if want and said != want:
    bad.append("the phases with their own repetition count read %s, not %s" % (said, want))
if open(sys.argv[2]).read().strip():
    bad.append("it wrote to stderr")
for want in ("the cost of delivering one update", "the control: one core",
             "Loopback, calc-based records on the ioc side"):
    if want not in txt:
        bad.append("the rebuilt report stops before '%s'" % want)
if "Rebuilt Model 9000 Sixteen-Thread, 6 physical cores." not in txt:
    bad.append("the cpu model came from this machine, not from the run's run.json")
if "of 16 cpus" not in flat:
    bad.append("the cpu count came from this machine, not from the run's run.json")
for m in re.finditer(r"multiplied the delivered load by ([\d.]+)", flat):
    if float(m.group(1)) > 1000:
        bad.append("a ratio of %s was printed against a split that delivered "
                   "nothing" % m.group(1))
if "No multiple can be taken from nothing" not in flat:
    bad.append("a split that delivered nothing was not named as such")
if re.search(r"\b1 processes\b", flat):
    bad.append("'1 processes'")
m = re.search(r"memory (\d+) to (\d+) MB", flat)
if not m or m.group(1) != m.group(2):
    bad.append("the soak's memory trend read %s, off a sample taken after the "
               "client had gone" % ("nothing" if not m else "%s to %s MB" % m.groups()))
if "after the window was over were left out" not in flat:
    bad.append("the soak does not say it left out the sample after the window")
print("; ".join(bad) if bad else "OK")
PY
)
[[ "$RBV" == OK ]] \
    && ok "the rebuilt report names the machine the run was measured on, the repetitions each phase really ran and the versions it was built with, refuses a ratio against a split that delivered nothing, and reads the soak only inside its window" \
    || bad "the rebuilt report is wrong: $RBV"
fi

echo
echo "verdict"
printf '  %d passed, %d failed\n' "$PASS" "$FAIL"
if [[ "$FAIL" -gt 0 ]]; then
    echo
    echo "  Do not start the six-hour run. A consumer that reports the wrong"
    echo "  number reports it for every point, and the run will look fine."
    exit 1
fi
echo
echo "  The consumer measures what it is given, a backlog stays out of the"
echo "  window, a collapse survives to be published, and a dead server is"
echo "  refused with a reason. The instrument is sound; what it says about"
echo "  MIMUS is still bounded by loopback, one machine, and calc records."
