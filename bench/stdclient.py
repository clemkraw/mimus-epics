"""The reference client of phase 13: pvxmonitor, from the same PVXS build as
softIocPVX, counted from outside.

    python3 stdclient.py PVXS_BIN PORT PREFIX FIRST COUNT SECONDS RATE REQUEST PIDS

Runs pvxmonitor on COUNT channels through the name server on PORT, with the
pvRequest REQUEST if one is given, waits for the stream to settle as
consumer.py does, then counts the updates pvxmonitor prints over SECONDS
along with the cpu of the server processes PIDS (comma separated) and of
pvxmonitor. Prints one JSON object.

A subscription the server answers with an error is printed by pvxmonitor as
"<channel> Error <type> : <message>" and delivers nothing after that. Such
channels are counted apart (failed) with the messages (error_kinds), so that
a server refusing subscriptions is not read as a client falling behind.
"""

import json, os, resource, select, signal, subprocess, sys, time

pvx, port, prefix = sys.argv[1], int(sys.argv[2]), sys.argv[3]
first, count, seconds = int(sys.argv[4]), int(sys.argv[5]), float(sys.argv[6])
eff, req = float(sys.argv[7]), sys.argv[8]
srv = [int(x) for x in sys.argv[9].split(",") if x]

env = dict(os.environ)
env.update(EPICS_PVA_NAME_SERVERS="127.0.0.1:%d" % port,
           EPICS_PVA_AUTO_ADDR_LIST="NO", EPICS_PVA_ADDR_LIST="")
cmd = [os.path.join(pvx, "pvxmonitor")] + (["-r", req] if req else [])
cmd += [prefix + str(first + i) for i in range(count)]
try:
    p = subprocess.Popen(cmd, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                         env=env)
except OSError as e:
    print(json.dumps({"error": "cannot start pvxmonitor: %s" % e}))
    sys.exit(1)
# A timeout that stops this script must not leave pvxmonitor running on its
# own, still subscribed and still printing into a pipe nobody reads.
def _stop(*_):
    p.kill()
    sys.exit(1)
signal.signal(signal.SIGTERM, _stop)
out, err = p.stdout.fileno(), p.stderr.fileno()
PFX = b"\n" + prefix.encode()
carry = b""; ecarry = b""
connected = 0; disconnected = 0; errors = 0; eof = False
failed = set(); kinds = {}
watch = [out, err]


def ticks(pid):
    # utime + stime: fields 14 and 15, counted after the ')' that closes the
    # command name, which may itself contain spaces.
    try:
        f = open("/proc/%d/stat" % pid).read().rsplit(")", 1)[1].split()
        return int(f[11]) + int(f[12])
    except (OSError, IndexError, ValueError):
        return None


def pump(timeout):
    """One read of whatever is ready. Returns the updates it completed."""
    global carry, ecarry, connected, disconnected, errors, eof
    r, _, _ = select.select(watch, [], [], timeout)
    n = 0
    if err in r:
        c = os.read(err, 1 << 16)
        if not c:
            watch.remove(err)
        else:
            blob = ecarry + c
            cut = blob.rfind(b"\n")
            done, ecarry = blob[:cut + 1], blob[cut + 1:]
            connected += done.count(b" Connected to ")
            disconnected += done.count(b" Disconnected")
            errors += done.count(b" Error ")
            for line in done.split(b"\n"):
                name, sep, what = line.partition(b" Error ")
                if sep:
                    failed.add(name)
                    k = what.decode("utf-8", "replace").strip()[:160]
                    kinds[k] = kinds.get(k, 0) + 1
    if out in r:
        c = os.read(out, 1 << 20)
        if not c:
            eof = True
        else:
            blob = carry + c
            cut = blob.rfind(b"\n")
            if cut >= 0:
                # Lines start where the carry started, so a leading newline
                # makes the first name line findable like the others.
                n = (b"\n" + blob[:cut + 1]).count(PFX)
                carry = blob[cut + 1:]
            else:
                carry = blob
    return n


hz = os.sysconf("SC_CLK_TCK")
t0 = time.time()
# Subscribing: until every channel has said it connected, or two minutes.
while connected < count and time.time() - t0 < 120 and not eof:
    pump(0.5)
subscribe_s = time.time() - t0
if connected == 0:
    p.kill()
    print(json.dumps({"error": "pvxmonitor connected to no channel",
                      "connected": 0, "subscribe_s": round(subscribe_s, 2)}))
    sys.exit(1)

# Settling, as the other client does.
target = count * eff
prev = None; settled = False; settle_end = time.time() + 20.0
while time.time() < settle_end and not eof:
    s0 = time.time(); got = 0
    while time.time() - s0 < 1.0 and not eof:
        got += pump(0.2)
    rate = got / max(time.time() - s0, 1e-9)
    if got == 0:
        settled = True
        break
    if rate <= target * 1.15 and prev is not None and \
            abs(rate - prev) / max(rate, prev) < 0.10:
        settled = True
        break
    prev = rate

# The window: updates, the seconds that carried any, and the cpu of the
# server and of this client over exactly this span.
k0 = [ticks(x) for x in srv]; c0 = ticks(p.pid)
ru0 = resource.getrusage(resource.RUSAGE_SELF)
begin = time.time(); upd = 0; active = set(); last = None
while time.time() - begin < seconds and not eof:
    n = pump(0.5)
    if n:
        t = time.time() - begin
        upd += n; active.add(int(t)); last = t
span = time.time() - begin
k1 = [ticks(x) for x in srv]; c1 = ticks(p.pid)
ru1 = resource.getrusage(resource.RUSAGE_SELF)
alive = p.poll() is None
p.kill()
try:
    p.wait(5)
except subprocess.TimeoutExpired:
    pass

srv_cpu = None
if all(a is not None for a in k0 + k1) and srv:
    srv_cpu = sum(b - a for a, b in zip(k0, k1)) / hz / span
cli_cpu = None
if c0 is not None and c1 is not None:
    own = (ru1.ru_utime - ru0.ru_utime) + (ru1.ru_stime - ru0.ru_stime)
    cli_cpu = (c1 - c0) / hz / span + own / span
print(json.dumps({
    "connected": connected, "disconnected": disconnected, "errors": errors,
    "failed": len(failed),
    "error_kinds": dict(sorted(kinds.items(), key=lambda kv: -kv[1])[:3]),
    "subscribe_s": round(subscribe_s, 2), "settled": settled,
    "updates": upd, "window_s": round(span, 3), "active_s": len(active),
    "last_update_s": round(last, 2) if last is not None else None,
    "server_cpu": round(srv_cpu, 4) if srv_cpu is not None else None,
    "client_cpu": round(cli_cpu, 4) if cli_cpu is not None else None,
    "alive": alive}))
