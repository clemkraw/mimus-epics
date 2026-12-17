"""The benchmark's consumer: subscribes to channels over PVAccess and counts
what one measurement window delivers, without decoding it.

    python3 consumer.py HOST PORT PREFIX FIRST COUNT SECONDS [RATE [ECHO_S [timing]]]

Subscribes to PREFIX<FIRST> .. PREFIX<FIRST+COUNT-1>, waits for the stream to
settle at RATE updates a second per channel, then counts the bytes and frames
of a window of SECONDS and prints one JSON object: what arrived, over what
span, in which seconds, at what cpu cost to this process. bench.sh runs one
per connection; bench-selftest.sh checks it against a server whose output is
known.
"""

import json, socket, struct, sys, time

host, port, prefix, first = sys.argv[1], int(sys.argv[2]), sys.argv[3], int(sys.argv[4])
count, seconds = int(sys.argv[5]), float(sys.argv[6])
# The rate each channel is served at, to tell a settled stream from a backlog
# being worked off. Zero if unknown.
eff = float(sys.argv[7]) if len(sys.argv) > 7 else 0.0
# Seconds between echo requests, 0 for none: a real PVAccess client answers,
# and softIocPVX closes one that only reads.
echo_s = float(sys.argv[8]) if len(sys.argv) > 8 else 0.0
# Time every update of every channel. The timing phase only: its rates are low
# enough for a python parse per frame.
timing = len(sys.argv) > 9 and sys.argv[9] == "timing"
BATCH = 500     # each init reply carries the whole 446-byte descriptor
CHUNK = 1000     # starts, so opening messages cannot fill the socket first

try:
    s = socket.create_connection((host, port), timeout=600)
except Exception as e:
    print(json.dumps({"error": "connect: %s" % e})); sys.exit(1)
s.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
# The handshake and the subscriptions get two minutes; a million channels take
# eighteen seconds.
s.settimeout(120)
# The receive buffer is only ever raised. Setting it at all turns autotuning
# off, and at a saturated rung its size is part of the measured ceiling, so it
# is asked for only where the request would be honoured, and what was in force
# is reported.
try:
    _rmem_max = int(open("/proc/sys/net/core/rmem_max").read())
except (OSError, ValueError):
    _rmem_max = 0
rcv_mode = "auto"
if _rmem_max >= (16 << 20):
    try:
        s.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, 16 << 20)
        rcv_mode = "fixed"
    except OSError:
        pass
# One buffer, reused for every read of the window.
RBUF = bytearray(1 << 22)
RVIEW = memoryview(RBUF)
def rd():
    n = s.recv_into(RBUF)
    return RVIEW[:n]
buf = b""

def send(cmd, pl):
    s.sendall(bytes([0xCA, 2, 0x00, cmd]) + struct.pack("<i", len(pl)) + pl)


# CMD_ECHO, command 0x02, empty payload: eight bytes that say the client is
# alive. The server answers with the same payload, so this adds two frames
# every echo_s seconds against millions -- below the noise of any rate here.
def echo():
    try:
        send(0x02, b"")
    except OSError:
        pass

def pv(t):
    b = t.encode()
    return (bytes([len(b)]) if len(b) < 254 else b"\xfe" + struct.pack("<i", len(b))) + b

def frames():
    global buf
    while True:
        if len(buf) >= 8:
            fl, cmd = buf[2], buf[3]
            n = struct.unpack(">i" if fl & 0x80 else "<i", buf[4:8])[0]
            if fl & 0x01:
                buf = buf[8:]; yield True, cmd, b""; continue
            if len(buf) >= 8 + n:
                pl, buf = buf[8:8+n], buf[8+n:]; yield False, cmd, pl; continue
        c = s.recv(1 << 22)
        if not c:
            return
        buf += c

# Walking frames from an arbitrary offset. A read boundary is not a frame
# boundary, so each walk resynchronises on CA 02 confirmed by four plausible
# headers, and gives up on the chunk rather than guess. Lengths are checked for
# plausibility only: a varying array width yields sizes no calibration saw, and
# dropping them would bias the mean low.
def walk(c, cap, at=0, end=None):
    # `end` keeps the samples of one chunk from overlapping.
    n = len(c) if end is None else min(len(c), end)
    start = -1; i = at
    while i < n - 8 and i < at + 4096:
        if c[i] == 0xCA and c[i + 1] == 0x02:
            j = i; good = True
            for _ in range(4):
                if j + 8 > n or c[j] != 0xCA or c[j + 1] != 0x02:
                    good = False; break
                fl = c[j + 2]
                if fl & 0x01:
                    j += 8; continue
                ln = (struct.unpack(">i", c[j+4:j+8])[0] if fl & 0x80
                      else struct.unpack("<i", c[j+4:j+8])[0])
                if not 0 <= ln <= (1 << 20):
                    good = False; break
                j += 8 + ln
            if good:
                start = i; break
        i += 1
    if start < 0:
        return 0, 0, {}
    cnt = 0; used = 0; hist = {}; i = start
    while i + 8 <= n and cnt < cap:
        if c[i] != 0xCA or c[i + 1] != 0x02:
            return 0, 0, {}
        fl = c[i + 2]
        if fl & 0x01:
            step = 8
        else:
            ln = (struct.unpack(">i", c[i+4:i+8])[0] if fl & 0x80
                  else struct.unpack("<i", c[i+4:i+8])[0])
            if not 0 <= ln <= (1 << 20):
                return 0, 0, {}
            step = 8 + ln
        if i + step > n:
            break
        hist[step] = hist.get(step, 0) + 1
        i += step; cnt += 1; used += step
    return cnt, used, hist


# The timing phase: every frame, in order. Alignment is found once, as walk()
# finds it, then followed frame by frame; a header out of place drops the
# channel history and counts a resync, which should stay zero. An update's time
# is its read's, so the resolution is how often the server writes.
tbuf = bytearray(); tsync = False; tresync = 0; tlast = []; tratios = None
tframes = 0

def find_start(b):
    n = len(b); i = 0
    while i < n - 8 and i < 65536:
        if b[i] == 0xCA and b[i + 1] == 0x02:
            j = i; good = True
            for _ in range(4):
                if j + 8 > n or b[j] != 0xCA or b[j + 1] != 0x02:
                    good = False; break
                fl = b[j + 2]
                if fl & 0x01:
                    j += 8; continue
                ln = struct.unpack_from(">i" if fl & 0x80 else "<i", b, j + 4)[0]
                if not 0 <= ln <= (1 << 24):
                    good = False; break
                j += 8 + ln
            if good:
                return i
        i += 1
    return -1

def tfeed(c, t):
    global tbuf, tsync, tresync, tlast, tframes
    tbuf += c
    if not tsync:
        st = find_start(tbuf)
        if st < 0:
            del tbuf[:max(0, len(tbuf) - 4096)]
            return
        del tbuf[:st]
        tsync = True
    b = tbuf; n = len(b); i = 0; nsub = len(tlast)
    while i + 8 <= n:
        if b[i] != 0xCA or b[i + 1] != 0x02:
            tsync = False; tresync += 1
            tlast = [None] * nsub
            del b[:i + 1]
            return
        fl = b[i + 2]
        if fl & 0x01:
            i += 8; continue
        big = ">i" if fl & 0x80 else "<i"
        ln = struct.unpack_from(big, b, i + 4)[0]
        if ln < 0:
            tsync = False; tresync += 1
            tlast = [None] * nsub
            del b[:i + 1]
            return
        if i + 8 + ln > n:
            break
        # A monitor update: command 13, sub-command 0, and not a middle or
        # last segment, which carry no request id.
        if b[i + 3] == 0x0D and ln >= 5 and (fl & 0x30) in (0x00, 0x10) \
                and b[i + 12] == 0x00:
            rid = struct.unpack_from(big, b, i + 8)[0]
            if 0 <= rid < nsub:
                tframes += 1
                p = tlast[rid]
                if p is not None:
                    tratios.append((t - p) * eff)
                tlast[rid] = t
        i += 8 + ln
    del b[:i]

def tsummary():
    r = sorted(tratios)
    if not r:
        return {"intervals": 0, "resyncs": tresync, "updates": tframes}
    def q(p):
        return round(r[min(len(r) - 1, int(p * len(r)))], 4)
    near = sum(1 for x in r if abs(x - 1.0) <= 0.10)
    return {"intervals": len(r), "updates": tframes, "resyncs": tresync,
            "p001": q(0.001), "p01": q(0.01), "p50": q(0.50),
            "p99": q(0.99), "p999": q(0.999),
            "min": round(r[0], 4), "max": round(r[-1], 4),
            "within10": round(near / len(r), 5)}


try:
    g = frames(); next(g); next(g)
    # The trailing null type code stands for absent authentication data;
    # PVXS closes the connection without it.
    send(0x01, struct.pack("<ihh", 32768, 1024, 0) + pv("anonymous") + b"\xff")
    for ctrl, cmd, _ in g:
        if not ctrl and cmd == 0x09:
            break

    FIELD = b"\x80\x00\x01\x05field\x80\x00\x00"
    t0 = time.time(); subs = []; refused = 0
    # Subscriptions the server answered with an error status: granted
    # channels, but no subscription, so neither started nor counted.
    bad = set()
    # Requests and replies interleave. Sending every create first
    # deadlocks: the replies fill this side's receive buffer while it is
    # still writing, and both ends block in a write.
    for lo in range(0, count, BATCH):
        hi = min(lo + BATCH, count)
        for i in range(lo, hi):
            send(0x07, struct.pack("<h", 1) + struct.pack("<i", i)
                 + pv(prefix + str(first + i)))
        seen, granted = 0, []
        for ctrl, cmd, pl in g:
            if ctrl or cmd != 0x07:
                continue
            seen += 1
            # Byte 8 is the status. A refusal is counted, not waited on:
            # silence and refusal look the same until one never ends.
            if len(pl) > 8 and pl[8] == 0xFF:
                granted.append(struct.unpack("<i", pl[4:8])[0])
            else:
                refused += 1
            if seen == hi - lo:
                break
        for cid in granted:
            rid = len(subs); subs.append((rid, cid))
            send(0x0D, struct.pack("<iiB", cid, rid, 0x08) + FIELD)
        n = 0
        if granted:
            for ctrl, cmd, pl in g:
                if not ctrl and cmd == 0x0D and pl[4] & 0x08:
                    # Byte 5 is the status type: 0xFF plain OK, 0 OK and
                    # 1 warning with a message, 2 error and 3 fatal.
                    if len(pl) > 5 and pl[5] in (2, 3):
                        bad.add(struct.unpack_from("<i", pl, 0)[0])
                    n += 1
                    if n == len(granted):
                        break
    subscribe_s = time.time() - t0
    nsubs = len(subs) - len(bad)
    if not nsubs:
        print(json.dumps({"error": "no channels granted" if not subs
                          else "every subscription refused",
                          "refused": refused, "mon_refused": len(bad)}))
        sys.exit(1)

    # 0x44 starts a subscription; 0x04 alone is a stop.
    #
    # The subscriptions are drained raw, with no parsing and no timer: anything
    # slower lets the server build a backlog that the window then measures.
    # Frame alignment is given up here; walk() resynchronises.
    predrain = 0
    for lo in range(0, len(subs), CHUNK):
        for rid, cid in subs[lo:lo+CHUNK]:
            if rid not in bad:
                send(0x0D, struct.pack("<iiB", cid, rid, 0x44))
        # Bounded by time, like every socket loop here.
        s.setblocking(False)
        stop = time.time() + 5.0
        try:
            while time.time() < stop:
                d = s.recv(1 << 22)
                if not d:
                    break
                predrain += len(d)
        except (BlockingIOError, InterruptedError):
            pass
        except OSError:
            pass
        s.setblocking(True)
        s.settimeout(600)
    buf = b""

    # The size histogram, descriptive only: the update count comes from the mix
    # measured inside the window.
    sizes = {}; calib = 0
    cal_end = time.time() + 0.8
    s.settimeout(1.0)
    while time.time() < cal_end:
        try:
            c = s.recv(1 << 22)
        except socket.timeout:
            break
        if not c:
            break
        calib += len(c)
        seg = max(4096, min(8192, len(c)))
        off = 0
        while off < len(c) - 8 and off < 8 * seg:
            _, _, hist = walk(c, 1 << 20, off, off + seg)
            for k, v in hist.items():
                sizes[k] = sizes.get(k, 0) + v
            off += seg
    total_f = sum(sizes.values()) if sizes else 0
    if total_f:
        top = max(sizes, key=sizes.get)
        mode_share = sizes[top] / total_f
        if mode_share >= 0.5:
            per_frame = float(top)
        else:
            per_frame = sum(n * c for n, c in sizes.items()) / total_f
    else:
        per_frame = 0.0
        mode_share = 0.0

    if seconds < 0:
        time.sleep(-seconds)
        print(json.dumps({"subscribed": nsubs, "refused": refused,
                          "mon_refused": len(bad),
                          "bytes": 0, "per_frame": per_frame,
                          "mode_share": round(mode_share, 3), "drained": False,
                          "subscribe_s": round(subscribe_s, 3),
                          "window_s": 0.0, "mode": "stalled"}))
        sys.exit(0)

    # Open the window once the stream has settled, not when the socket first
    # reads empty: what MIMUS still owes from the subscription would be counted
    # as production. The rate is sampled in one-second slices until it no
    # longer exceeds what was offered and has stopped moving; whether it
    # settled is reported as `drained`. Nothing at all after START is refused
    # at once.
    if predrain == 0 and calib == 0 and not sizes:
        print(json.dumps({"error": "no data after START",
                          "subscribed": nsubs, "refused": refused,
                          "mon_refused": len(bad)}))
        sys.exit(1)

    target = count * eff
    flushed = len(buf); buf = b""; settled = False
    prev_rate = None
    settle_end = time.time() + 20.0
    s.settimeout(0.5)
    while time.time() < settle_end:
        slice_start = time.time(); slice_bytes = 0; sf = 0; sb = 0
        quiet = False
        while time.time() - slice_start < 1.0:
            try:
                c = rd()
            except socket.timeout:
                # Nothing arriving is itself settled: there is no backlog
                # left to give.
                quiet = True
                break
            if not c:
                break
            slice_bytes += len(c)
            if not sf:
                n_, b_, _ = walk(c, 5000)
                if n_:
                    sf, sb = n_, b_
        el = max(time.time() - slice_start, 1e-9)
        flushed += slice_bytes
        if quiet:
            settled = True
            break
        byte_rate = slice_bytes / el
        # Above the offered rate a backlog is still draining. Below it the
        # server cannot keep up, which is measured, not waited out.
        over = False
        if target and sf and slice_bytes:
            rate = byte_rate / (sb / sf)
            over = rate > target * 1.15
        # Flatness on the frame rate: a varying array width moves the byte rate
        # for ever.
        this_rate = (byte_rate / (sb / sf)) if sf else byte_rate
        if not over and prev_rate is not None and this_rate > 0:
            if abs(this_rate - prev_rate) / max(this_rate, prev_rate) < 0.10:
                settled = True
                break
        prev_rate = this_rate
    drained = settled
    buf = b""

    # The client times its own cpu over its own window; read from /proc by the
    # shell, it raced the client's exit. The shell's reading stays a fallback.
    #
    # The frame mix is measured inside the window: the update count is bytes
    # over the mean frame size, and a few per cent of full values move that
    # mean by several per cent. Counting every frame would cost cores at the
    # top rung, so reads are sampled (see below), each sample resynchronising
    # on a header.
    import resource
    ru0 = resource.getrusage(resource.RUSAGE_SELF)
    # A gap is data: seconds without bytes count as zero. Only a closed socket,
    # or a silence long enough to mean the server is gone, ends the window
    # early.
    #
    # Which seconds carried bytes is recorded too. A window served throughout
    # has as many active seconds as it lasted; one served for a third does not,
    # and no cost per update over the whole window describes it.
    if timing:
        from array import array
        tratios = array("d"); tlast = [None] * len(subs)
    s.settimeout(5.0)
    begin = time.time(); total = 0; quiet = 0.0
    sampled = 0; sampled_b = 0; means = []
    active = set(); first_data = None; last_data = None
    budget = 1 << 20; budget_at = begin + 1.0
    echo_at = begin + echo_s if echo_s else float("inf")
    nreads = 0
    while time.time() - begin < seconds:
        try:
            c = rd()
            if timing and c:
                tfeed(c, time.monotonic())
        except socket.timeout:
            quiet += 5.0
            if quiet > 60.0:
                break
            if echo_s and time.time() >= echo_at:
                echo(); echo_at = time.time() + echo_s
            continue
        if not c:
            break
        quiet = 0.0
        nreads += 1
        total += len(c)
        _t = time.time() - begin
        if echo_s and begin + _t >= echo_at:
            echo(); echo_at = begin + _t + echo_s
        active.add(int(_t))
        if first_data is None:
            first_data = _t
        last_data = _t
        # Sampled by a byte budget, a megabyte a second, from every read until
        # it is spent. A byte offset lands in long frames more often than in
        # short ones, so a fixed number of frames drawn from it is
        # length-biased; a fixed number of bytes is not. Many draws, because
        # the informative ones are the rarest.
        now = time.time()
        if now >= budget_at:
            budget_at = now + 1.0
            budget = 1 << 20
        if budget > 0:
            seg = max(4096, min(8192, len(c)))
            gn = gb = 0
            off = 0
            while off < len(c) - 8 and budget > 0 and off < 8 * seg:
                n_, b_, _ = walk(c, 1 << 20, off, off + seg)
                gn += n_; gb += b_
                budget -= seg
                off += seg
            if gn:
                sampled += gn; sampled_b += gb; means.append(gb / gn)
    span = time.time() - begin
    ru1 = resource.getrusage(resource.RUSAGE_SELF)
    own = ((ru1.ru_utime - ru0.ru_utime) + (ru1.ru_stime - ru0.ru_stime))

    # The mean over everything walked, and how far the per-sample means
    # spread. A wide spread says the mix moved during the window, which is
    # itself worth knowing: it is what a server still catching up looks like.
    if sampled:
        # Bytes walked over frames walked: the mean frame size, and the
        # reciprocal of the frames-per-byte the count is built from.
        fmean = sampled_b / sampled
        nframes = int(round(total / fmean))
        spread = ((max(means) - min(means)) / fmean) if len(means) > 1 else 0.0
    else:
        fmean = 0.0; nframes = 0; spread = 0.0

    # What the socket was in the end, after any autotuning: the kernel reports
    # the size it settled on, not the size asked for.
    try:
        rcvbuf = s.getsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF)
    except OSError:
        rcvbuf = 0
    extra = {"rcvbuf": rcvbuf, "rcv_mode": rcv_mode, "reads": nreads}
    if timing:
        extra["timing"] = tsummary()

    print(json.dumps(dict(extra, **{"subscribed": nsubs, "refused": refused,
                          "mon_refused": len(bad),
                      "bytes": total, "per_frame": per_frame,
                      "mode_share": round(mode_share, 3), "drained": drained,
                      "flushed": flushed, "predrain": predrain,
                      "calib": calib,
                      "frames": nframes, "sampled": sampled,
                      "frame_mean": round(fmean, 2),
                      "mix_spread": round(spread, 3),
                      "subscribe_s": round(subscribe_s, 3),
                      "client_cores": round(own / max(span, 1e-9), 4),
                      # Which seconds carried bytes, and the absolute bounds of
                      # the window, so the server's cpu can be taken over
                      # exactly this span instead of a fixed slice of it.
                      "active_s": len(active),
                      # Which seconds, so the consumers of one point can be
                      # unioned: the question is whether the server was
                      # working.
                      "active": sorted(active),
                      "first_data_s": round(first_data, 2) if first_data is not None else None,
                      "last_data_s": round(last_data, 2) if last_data is not None else None,
                      "win_start": round(begin, 3), "win_end": round(begin + span, 3),
                      "window_s": round(span, 3)})))
except Exception as e:
    print(json.dumps({"error": "%s: %s" % (type(e).__name__, e)}))
    sys.exit(1)
