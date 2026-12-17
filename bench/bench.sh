#!/usr/bin/env bash
#
# bench.sh - every measurement behind the published figures, in one run.
#
# MIMUS against softIocPVX on one machine. Every measurement is validated,
# retried on failure, and excluded by name if it never validates; nothing is
# averaged in silently. The run starts only once bench-selftest.sh has found
# the consumer counting right against a server whose output is known.
#
# Cores are physical, and outside the timing phase the consumer does not decode
# what it counts, so it cannot become the bottleneck it measures. Each row says
# how much of its window carried data (active_s) and the span the server's cpu
# was taken over (srv_span_s, negative if the fixed-sample fallback was used):
# a server that stopped partway gets no cost per update.
#
# Phases
#    1  memory against population           9  where softIocPVX stops serving
#    2  MIMUS capacity                      10  records per ioc process
#    3  softIocPVX capacity, and its scan   12  one channel, to 10 M updates/s
#    4  every template                      13  the frontier with pvxmonitor
#    5  the whole profile, both sides       14  timing of every update
#    6  head to head                        15  pvxinfo, pvxget, pvxmonitor
#    7  subscription at scale               11  the control, a phase 2 rung run
#    8  soak                                    again last, to bound drift
#
# Output, in bench-YYYYMMDD-HHMMSS/: raw.csv (one row per validated point),
# rejected.csv, run.json (parameters, machine, builds, hashes), report.txt,
# README-data.md, and machine.csv, soak-trend.csv, mixed-db.csv, clients.csv,
# stdclient.csv, timing.csv, interop.csv.
#
# Run from the repository root, where it finds target/release/mimus, or the
# mimus given as MIMUS_BIN, and writes the run directory. The consumer, the reference client, the validator
# and the report are the python files beside this script.
#
# About seven and a half hours at the defaults, eleven at --reps 5, which is
# what a published figure should be taken at. For the saturated rungs, set the
# performance governor if the machine allows it:
#     sudo cpupower frequency-set -g performance
#
#   bench/bench.sh --profile profile.json [--reps 5] [--quick]
#   bench/bench.sh --profile profile.json --phases 2,11
#   bench/bench.sh --profile profile.json --window 15 --soak-min 30
#   bench/bench.sh --profile profile.json --ioc-per-proc 50000
#   bench/bench.sh --profile profile.json --echo-s 0     # no consumer echo
#   bench/bench.sh --profile profile.json --no-selftest  # consumer unchecked
#   bench/bench.sh --report bench-20261114-065733        # rebuild a report
#
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"

# Numbers parse the same in every locale: mawk's strtod follows LC_NUMERIC, and
# in a French locale "26.7" reads as 26. LC_ALL would override it, so it is
# cleared rather than set to C, which leaves LANG's UTF-8 to the report.
unset LC_ALL
export LC_NUMERIC=C

PROFILE="${PROFILE:-profile.json}"
P="${PVXS_BIN:-/opt/epics/pvxs/bin/linux-x86_64}"
M="${MIMUS_BIN:-./target/release/mimus}"
REPS="${REPS:-3}"
WINDOW="${WINDOW:-15}"
SOAK_MIN="${SOAK_MIN:-30}"
MAX_RETRIES=3
# Records per ioc process. It decides how many processes, and so how many cpus,
# softIocPVX may use; phase 10 sweeps it. 25 000 is what the reference facility
# runs.
IOC_PER_PROC="${IOC_PER_PROC:-25000}"
OUT="bench-$(date +%Y%m%d-%H%M%S)"
PHASES="1,2,3,4,5,6,7,8,9,10,12,13,14,15,11"
# The phase 2 rung that phase 11 repeats: far enough below saturation that its
# cost tracks the machine's speed.
DRIFT_RATE=40
QUICK=0
SELFTEST=1
# Seconds between the consumer's echo requests, 0 for none. A client that never
# answers is closed by softIocPVX, which cut its windows short.
ECHO_S=5
# How the consumer reads: "count" everywhere, "timing" only in the timing
# phase, where every update of every channel is timed (see the client).
DRAIN_MODE=count
# The monitor queue phase 13 asks softIocPVX for, against the default of 4.
STD_QUEUE=100

while [[ $# -gt 0 ]]; do
    case "$1" in
        --profile)  PROFILE="$2"; shift 2 ;;
        --reps)     REPS="$2"; shift 2 ;;
        --window)   WINDOW="$2"; shift 2 ;;
        --soak-min) SOAK_MIN="$2"; shift 2 ;;
        --phases)   PHASES="$2"; shift 2 ;;
        --quick)    QUICK=1; REPS=2; WINDOW=8; SOAK_MIN=5; shift ;;
        --no-selftest) SELFTEST=0; shift ;;
        --echo-s)   ECHO_S="$2"; shift 2 ;;
        --ioc-per-proc) IOC_PER_PROC="$2"; shift 2 ;;
        --report)   REPORT_DIR="$2"; shift 2 ;;
        -h|--help)  sed -n '2,/^set -uo pipefail$/p' "$0" | sed '$d'; exit 0 ;;
        *) echo "unknown argument: $1" >&2; exit 2 ;;
    esac
done
want() { [[ ",$PHASES," == *",$1,"* ]]; }

say()  { printf '%s\n' "$*"; }
sect() { printf '\n\033[1m%s\033[0m\n' "$*"; }
note() { printf '  \033[36m%s\033[0m\n' "$*"; }
warn() { printf '  \033[33m%s\033[0m\n' "$*"; }
die()  { printf '\n\033[31m%s\033[0m\n' "$*"; exit 1; }

# --report: the report of a finished run, rebuilt from its directory alone,
# with the machine described by the run's own run.json.
REPORT_DIR="${REPORT_DIR:-}"
if [[ -n "$REPORT_DIR" ]]; then
    [[ -r "$REPORT_DIR/raw.csv" ]] || die "$REPORT_DIR/raw.csv not found -- give the directory a run wrote"
    OUT="$REPORT_DIR"
    RAW="$OUT/raw.csv"
    REJ="$OUT/rejected.csv"
    [[ -r "$REJ" ]] || REJ=/dev/null
    eval "$(python3 - "$OUT/run.json" <<'PYMETA'
import json, shlex, sys
try:
    m = json.load(open(sys.argv[1]))
except (OSError, ValueError):
    m = {}
mach, par = m.get("machine", {}), m.get("parameters", {})
for k, v in (("CPUMODEL", mach.get("cpu", "unknown cpu")),
             ("NPHYS", mach.get("cores_phys", 0)),
             ("CLK", mach.get("clk_tck", 100)),
             ("IOC_PER_PROC", par.get("ioc_per_proc", 25000)),
             ("DRIFT_RATE", par.get("drift_rate_hz", 40))):
    print("%s=%s" % (k, shlex.quote(str(v))))
print("HAVE_META=%d" % (1 if m else 0))
PYMETA
)"
    [[ "$HAVE_META" -eq 1 ]] || say "  (no run.json in $OUT: the cpu model, core count and split are unknown)"
else
CLK=$(getconf CLK_TCK)

mkdir -p "$OUT"
RAW="$OUT/raw.csv"
REJ="$OUT/rejected.csv"
echo "phase,system,template,conns,pvs,rate_hz,eff_hz,cores,rep,rss_kb,server_cpu,client_cpu,window_s,bytes,per_frame,mode_share,drained,subscribed,subscribe_s,startup_s,active_s,srv_span_s" > "$RAW"
echo "phase,system,template,conns,pvs,rate_hz,cores,attempt,reason" > "$REJ"
DBS="$OUT/mixed-db.csv"
echo "pvs,rate_hz,records,scanned" > "$DBS"

cleanup() {
    pkill -f "mimus serve" 2>/dev/null
    pkill -f softIocPVX 2>/dev/null
    # No bare wait: a background job that outlives the kill would hold the
    # script open.
    sleep 0.5
    pkill -9 -f "mimus serve" 2>/dev/null
    pkill -9 -f softIocPVX 2>/dev/null
    rm -f /tmp/bench-ioc-*.db 2>/dev/null
}
trap cleanup EXIT INT TERM

# ======================================================== preflight

sect "0. the machine, and what could make every figure below wrong"

[[ -x "$M" ]] || die "$M missing - cargo build --release, or set MIMUS_BIN"
[[ -f "$PROFILE" ]] || die "$PROFILE missing - calibrate against a real ioc first"
HAVE_IOC=0; [[ -x "$P/softIocPVX" ]] && HAVE_IOC=1
# The reference client, from the same PVXS build as the reference server.
# Phases 13 and 15 need it; without it they say so and are skipped.
HAVE_PVXMON=0
[[ -x "$P/pvxmonitor" && -x "$P/pvxget" && -x "$P/pvxinfo" ]] && HAVE_PVXMON=1

CPUMODEL=$(grep -m1 '^model name' /proc/cpuinfo | cut -d: -f2- | sed 's/^ *//')
NPROC=$(nproc)

# One logical cpu per physical core: two SMT threads of one core are not two
# cores.
PHYSICAL=$(lscpu -e=CPU,CORE 2>/dev/null \
    | awk 'NR>1 {if (!(($2) in seen)) {seen[$2]=1; print $1}}' | tr '\n' ' ')
PHYSICAL=$(echo "$PHYSICAL" | xargs)
if [[ -z "$PHYSICAL" ]]; then
    PHYSICAL=$(seq 0 $((NPROC-1)) | tr '\n' ' ' | xargs)
    warn "cannot read the cpu topology; treating every logical cpu as a core"
fi
read -r -a PHYS_ARR <<< "$PHYSICAL"; NPHYS=${#PHYS_ARR[@]}

say "  cpu        $CPUMODEL"
say "  cores      $NPHYS physical of $NPROC logical (cpus $PHYSICAL)"
say "  memory     $(awk '/^MemAvailable:/ {print int($2/1024) " MB"}' /proc/meminfo)"
say "  kernel     $(uname -r)"
say "  mimus      $($M --version 2>/dev/null || echo unknown)"
say "  reference  $([[ $HAVE_IOC -eq 1 ]] && echo present || echo 'ABSENT')"

GOV=$(cat /sys/devices/system/cpu/cpu0/cpufreq/scaling_governor 2>/dev/null || echo '?')
say "  governor   $GOV$([[ "$GOV" == "performance" ]] && echo "" || echo \
    "  (not 'performance': the clock may move during the run)")"
# The socket buffers are part of what a saturated rung measures. Recorded, not
# changed: that needs root.
RMEM_MAX=$(cat /proc/sys/net/core/rmem_max 2>/dev/null || echo '?')
TCP_RMEM=$(cat /proc/sys/net/ipv4/tcp_rmem 2>/dev/null | xargs || echo '?')
TCP_WMEM=$(cat /proc/sys/net/ipv4/tcp_wmem 2>/dev/null | xargs || echo '?')
say "  sockets    rmem_max $RMEM_MAX, tcp_rmem $TCP_RMEM, tcp_wmem $TCP_WMEM"
# What the server and the reference were built from, so a figure can be traced
# to a version and not only to a script.
PVXS_VER=$("$P/pvxget" -V 2>/dev/null | tr '\n' ';' | sed 's/;*$//' || true)
[[ -n "$PVXS_VER" ]] || PVXS_VER=unknown
IOC_SHA=$([[ -x "$P/softIocPVX" ]] && sha256sum "$P/softIocPVX" | cut -c1-16 || echo none)
M_DIR=$(cd "$(dirname "$M")" 2>/dev/null && pwd)
M_GIT=$(git -C "$M_DIR" rev-parse --short=12 HEAD 2>/dev/null || echo none)
if [[ "$M_GIT" != none ]] && [[ -n "$(git -C "$M_DIR" status --porcelain --untracked-files=no 2>/dev/null)" ]]; then
    M_GIT="$M_GIT+modified"
fi
M_SHA=$(sha256sum "$M" 2>/dev/null | cut -c1-16 || echo none)
# The tree these scripts come from. A released mimus has no tree of its own,
# and is known by its version and its hash.
T_GIT=$(git -C "$HERE" rev-parse --short=12 HEAD 2>/dev/null || echo none)
if [[ "$T_GIT" != none ]] && [[ -n "$(git -C "$HERE" status --porcelain --untracked-files=no 2>/dev/null)" ]]; then
    T_GIT="$T_GIT+modified"
fi
say "  versions   ${PVXS_VER//;/, }"
# The profile's manifest against the PVXS beside it: MIMUS replays what the
# PVXS it was calibrated against sent, and the comparison is like for like only
# if softIocPVX here is that PVXS.
PROFILE_ENV=$(python3 - "$PROFILE" "$PVXS_VER" <<'PY'
import json, re, sys
try:
    m = json.load(open(sys.argv[1])).get("manifest", {})
except (OSError, ValueError):
    m = {}
here = sys.argv[2]
want = {"PVXS": m.get("pvxs_version", "unknown"),
        "EPICS": m.get("epics_base_version", "unknown")}
got = {k: (re.search(k + r" ([^\s;]+)", here) or [None, "unknown"])[1] for k in want}
same = all(want[k] == got[k] for k in want)
print("%s %s %s" % ("same" if same else "differ", want["PVXS"], want["EPICS"]))
PY
)
read -r PROFILE_MATCH PROFILE_PVXS PROFILE_EPICS <<< "$PROFILE_ENV"
say "  profile    calibrated against PVXS $PROFILE_PVXS, EPICS $PROFILE_EPICS"
if [[ "$PROFILE_MATCH" != same ]]; then
    warn "the profile comes from another PVXS or EPICS base than the one here:"
    warn "MIMUS replays what that softIocPVX sent, so the two sides do not serve"
    warn "the same bytes. Calibrate against this one before a published run."
fi
say "  builds     mimus $M_SHA (source $M_GIT), softIocPVX $IOC_SHA"
say "  tree       $T_GIT"
if [[ "$T_GIT" == none || "$T_GIT" == *+modified || "$M_GIT" == *+modified ]]; then
    warn "the bench or mimus does not come from a committed tree: run.json cannot"
    warn "trace its figures to a commit. Commit before a published run."
fi
LO=$(cat /sys/class/net/lo/mtu 2>/dev/null || echo '?')
say "  lo mtu     $LO"
# Turbo and SMT change what a core does in a second, so they are recorded.
BOOST='?'
if [[ -r /sys/devices/system/cpu/cpufreq/boost ]]; then
    BOOST=$([[ "$(cat /sys/devices/system/cpu/cpufreq/boost)" == 1 ]] && echo on || echo off)
elif [[ -r /sys/devices/system/cpu/intel_pstate/no_turbo ]]; then
    BOOST=$([[ "$(cat /sys/devices/system/cpu/intel_pstate/no_turbo)" == 0 ]] && echo on || echo off)
fi
SMT=$(cat /sys/devices/system/cpu/smt/control 2>/dev/null || echo '?')
say "  boost      $BOOST, smt $SMT"
[[ "$LO" == "65536" || "$LO" == "?" ]] || die \
"loopback is at mtu $LO, not the default 65536. At 1500 the same point
  delivered two per cent of its throughput and subscribing twenty thousand
  channels took over a minute.
    sudo ip link set lo mtu 65536"

pgrep -f "mimus serve" > /dev/null && die "a mimus server is already running"
pgrep -f softIocPVX > /dev/null && die "a softIocPVX is already running"
# Phase 10 binds up to twenty ioc ports from 5075.
for port in 5860 $(seq 5075 5094); do
    if (exec 3<>"/dev/tcp/127.0.0.1/$port") 2>/dev/null; then
        exec 3<&- 2>/dev/null
        die "port $port is in use:  pkill -f 'mimus serve'; pkill -f softIocPVX"
    fi
done
say "  ports      free"

# ---- the consumer, checked against a server whose output is known. A
# miscounting consumer publishes a wrong number without any sign of it; the
# check takes minutes and the run hours.
VD="$HERE/bench-selftest.sh"
if [[ "$SELFTEST" -eq 1 && -r "$VD" ]]; then
    # Full windows: a check that gates a run of hours must not be marginal.
    printf '  consumer   against a known server (four minutes) ... '
    if bash "$VD" "$0" > "$OUT/selftest.log" 2>&1; then
        printf 'counts, mix and gaps all correct\n'
    else
        printf 'WRONG\n\n'
        grep -E '^  (FAIL|bad)|FAILED|[0-9]+ passed' "$OUT/selftest.log" \
            | head -20 | sed 's/^/    /'
        die "The consumer miscounted a stream whose true content is known, so
  every rate this run would produce is wrong by whatever that is. Full log:
    $OUT/selftest.log
  Reproduce on its own, every shape:
    bench/bench-selftest.sh
  To start anyway, knowing the numbers are unverified:  --no-selftest"
    fi
elif [[ "$SELFTEST" -eq 1 ]]; then
    warn "bench-selftest.sh is not beside this script; the consumer is unchecked"
else
    warn "the consumer self-check was skipped; its counts are unverified"
fi

cores_n() { local o="" i; for ((i=0;i<$1&&i<NPHYS;i++)); do o="${o}${o:+,}${PHYS_ARR[$i]}"; done; echo "$o"; }
rest_n()  { local o="" i; for ((i=$1;i<NPHYS;i++)); do o="${o}${o:+,}${PHYS_ARR[$i]}"; done
            [[ -z "$o" ]] && o="${PHYSICAL// /,}"; echo "$o"; }
for n in 1 2 "$NPHYS"; do
    (( n > NPHYS )) && continue
    a=$(cores_n "$n"); b=$(rest_n "$n")
    [[ -n "$a" && -n "$b" ]] || die "cannot build core lists for $n"
    taskset -c "$a" true 2>/dev/null || die "taskset rejects server list '$a'"
    taskset -c "$b" true 2>/dev/null || die "taskset rejects consumer list '$b'"
done
say "  pinning    verified, server and consumer"
[[ "$(rest_n "$NPHYS")" == "${PHYSICAL// /,}" ]] && \
    warn "at $NPHYS cores the consumer shares every core; those points are a lower bound"

# The clock and the temperature, for as long as the run lasts. A cpu figure is
# a time, so a processor that slows down makes the same work cost more, and the
# two capacity ladders run hours apart.
machine_trace() {   # outfile  -> MACHINE_PID
    local out=$1
    # busy_pct marks the samples taken while something ran: between phases the
    # governor sits at its floor, which is not a drift.
    echo "t,khz_min,khz_max,milli_c,busy_pct" > "$out"
    ( prev_tot=0; prev_idle=0
      while :; do
        local lo="" hi="" f t=""
        for f in /sys/devices/system/cpu/cpu*/cpufreq/scaling_cur_freq; do
            [[ -r "$f" ]] || continue
            local v; v=$(cat "$f" 2>/dev/null) || continue
            [[ "$v" =~ ^[0-9]+$ ]] || continue
            [[ -z "$lo" || "$v" -lt "$lo" ]] && lo=$v
            [[ -z "$hi" || "$v" -gt "$hi" ]] && hi=$v
        done
        if [[ -z "$lo" ]]; then
            # amd-pstate and some kernels expose no per-cpu file; /proc/cpuinfo
            # still carries a MHz column.
            lo=$(awk '/^cpu MHz/ {printf "%d\n", $4*1000}' /proc/cpuinfo \
                 | sort -n | head -1)
            hi=$(awk '/^cpu MHz/ {printf "%d\n", $4*1000}' /proc/cpuinfo \
                 | sort -n | tail -1)
        fi
        for f in /sys/class/hwmon/hwmon*/temp1_input \
                 /sys/class/thermal/thermal_zone*/temp; do
            [[ -r "$f" ]] || continue
            t=$(cat "$f" 2>/dev/null); break
        done
        local busy=""
        local st; st=$(awk '/^cpu /{print $2+$3+$4+$5+$6+$7+$8+$9, $5+$6; exit}' \
                       /proc/stat 2>/dev/null)
        if [[ -n "$st" ]]; then
            local tot idl
            tot=${st% *}; idl=${st#* }
            if [[ "$prev_tot" -gt 0 && "$tot" -gt "$prev_tot" ]]; then
                busy=$(( 100 * ((tot - prev_tot) - (idl - prev_idle)) \
                         / (tot - prev_tot) ))
            fi
            prev_tot=$tot; prev_idle=$idl
        fi
        printf '%s,%s,%s,%s,%s\n' "$(date +%s)" "${lo:-}" "${hi:-}" "${t:-}" \
            "${busy:-}" >> "$out"
        sleep 10
      done ) > /dev/null 2>&1 &
    MACHINE_PID=$!
}

machine_busy() {
    awk '/^cpu / {i=$5+$6; t=0; for (k=2;k<=NF;k++) t+=$k; print t-i}' /proc/stat
}
# Memory as the proportional set size: a page several processes share, such
# as a library every softIocPVX maps, is split among them rather than counted
# whole in each. VmRSS where the kernel gives no PSS.
rss_of()   { awk '/^Pss:/ {print $2; f=1} END {exit !f}' "/proc/$1/smaps_rollup" 2>/dev/null \
                 || awk '/^VmRSS:/ {print $2}' "/proc/$1/status" 2>/dev/null || echo 0; }
ticks_of() { awk '{print $14 + $15}' "/proc/$1/stat" 2>/dev/null || echo 0; }
# A process and everything under it: the consumers run beneath `timeout`, whose
# own pid only waits.
ticks_tree() {
    local pid=$1 total kid
    total=$(ticks_of "$pid")
    for kid in $(pgrep -P "$pid" 2>/dev/null); do
        total=$((total + $(ticks_tree "$kid")))
    done
    echo "$total"
}
# A tick trace of the server, twice a second for as long as the point runs, so
# its cpu is taken over exactly the span the consumer counted bytes over: a
# server that stops partway must not be charged from a slice of the window it
# was not serving in.
#
# Sets TRACER_PID rather than echoing it: called inside $( ), the loop would be
# a grandchild the shell cannot wait for, left as a zombie.
cpu_trace() {   # outfile, pids...  -> TRACER_PID
    local out=$1; shift
    local pids=("$@")
    ( last=-1
      while :; do
        tot=0
        # ticks_of, not ticks_tree: the same processes as the fixed-sample
        # fallback, and no pgrep twice a second. It stops once a server is gone
        # rather than write a collapsed tick count, which would void the trace.
        for p in "${pids[@]}"; do
            [[ -r "/proc/$p/stat" ]] || exit 0
            one=$(ticks_of "$p")
            [[ "$one" =~ ^[0-9]+$ ]] || exit 0
            tot=$((tot + one))
        done
        # The total must not go down; zero is legitimate at start-up.
        if [[ "$last" -ge 0 ]] && (( tot < last )); then exit 0; fi
        last=$tot
        printf '%s %s\n' "$(date +%s.%N)" "$tot" >> "$out"
        sleep 0.5
      done ) > /dev/null 2>&1 &
    TRACER_PID=$!
}
rss_all()   { local s=0 p; for p in "$@"; do s=$((s+$(rss_of "$p"))); done; echo "$s"; }
ticks_all() { local s=0 p; for p in "$@"; do s=$((s+$(ticks_of "$p"))); done; echo "$s"; }
wait_port() {
    local s; s=$(date +%s)
    while ! (exec 3<>"/dev/tcp/127.0.0.1/$1") 2>/dev/null; do
        [[ $(( $(date +%s) - s )) -gt ${2:-180} ]] && return 1
        sleep 0.2
    done
    exec 3<&- 2>/dev/null; return 0
}
# What the wheel really emits. The period is a whole number of ticks (320 Hz on
# a 1 ms tick is 333 Hz), and above one update per tick a channel repeats
# within the tick. Halves round away from zero, as in Rust: floor(x + 0.5).
effective_rate() {
    python3 -c "
import math
r=float('$1'); t=1000.0
p=1e6/r
if p >= t:
    k=max(1, math.floor(p/t + 0.5))
    print('%.4f' % (1e6/(k*t)))
else:
    n=max(1, math.floor(t/p + 0.5))
    print('%.4f' % (n*1e6/t))"
}

# How busy the machine is with nothing of ours running. Without a
# baseline, "total cpu" reports whatever the desktop happened to be doing.
measure_idle() {
    local hz b a
    hz=$(getconf CLK_TCK)
    b=$(machine_busy); sleep "$1"; a=$(machine_busy)
    python3 -c "print('%.4f' % ((($a - $b) / $hz) / $1))"
}
IDLE=$(measure_idle 5)
say "  idle       $IDLE cores busy before we start"

# The clock, from here to the end of the run: after the idle check, so its own
# wakeups are not counted as idle load.
MACHINE="$OUT/machine.csv"
machine_trace "$MACHINE"
trap 'kill "${MACHINE_PID:-}" 2>/dev/null' EXIT
say "  clock      sampling every 10 s for the whole run"
python3 -c "raise SystemExit(1 if float('$IDLE') > 0.20 else 0)" \
    || die "the machine is too busy to measure anything; close what you can"

TMPL=$(python3 -c "
import json,sys
p=json.load(open('$PROFILE'))
for t in p['templates']:
    if t['name']=='ntscalar_f64': print(t['name']); sys.exit()
print(p['templates'][0]['name'])")
mapfile -t ALL_T < <(python3 -c "
import json
for t in json.load(open('$PROFILE'))['templates']: print(t['name'])")
say "  templates  ${#ALL_T[@]} in the profile; single-type work uses $TMPL"

# Whether pvxmonitor reaches MIMUS through a TCP name server, MIMUS's UDP
# search being off here. Without it phase 15 and MIMUS's column of phase 13
# would only collect rejections.
PVX_MIMUS=0
if [[ $HAVE_PVXMON -eq 1 ]]; then
    pkill -f "mimus serve" 2>/dev/null; sleep 0.5
    "$M" serve --profile "$PROFILE" --iocs 1 --pvs 1 --rate-hz 1 --mix "$TMPL" \
        --backpressure block --search-port 0 --bind 127.0.0.1 --base-port 5860 \
        > /tmp/bench-pvxcheck.log 2>&1 &
    PCK=$!
    for _ in $(seq 1 60); do
        (exec 3<>/dev/tcp/127.0.0.1/5860) 2>/dev/null && break
        sleep 0.25
    done
    if timeout 10 env EPICS_PVA_NAME_SERVERS=127.0.0.1:5860 EPICS_PVA_AUTO_ADDR_LIST=NO \
            EPICS_PVA_ADDR_LIST= "$P/pvxget" "MIM:$TMPL:0" > /dev/null 2>&1; then
        PVX_MIMUS=1
        say "  reference  pvxget reaches MIMUS through a name server"
    else
        warn "pvxget cannot reach MIMUS through a TCP name server: phase 15 and the"
        warn "MIMUS column of phase 13 will be skipped (log: /tmp/bench-pvxcheck.log)"
    fi
    kill -INT "$PCK" 2>/dev/null
    for _ in 1 2 3 4 5; do kill -0 "$PCK" 2>/dev/null || break; sleep 0.4; done
    kill -9 "$PCK" 2>/dev/null; wait "$PCK" 2>/dev/null
fi
say "  results    $OUT"

# What raw.csv does not say -- the consumer's echo, the split, the profile, the
# hash of this script -- in run.json beside it.
python3 - "$OUT/run.json" > /dev/null <<PYMETA
import json, hashlib, os, platform, time
def sha(path):
    try:
        with open(path, "rb") as f:
            return hashlib.sha256(f.read()).hexdigest()[:16]
    except OSError:
        return None
try:
    profile_text = open("$PROFILE").read()
except OSError:
    profile_text = None
meta = {
  "started":        time.strftime("%Y-%m-%dT%H:%M:%S%z"),
  "machine": {
    "cpu":          "$CPUMODEL",
    "cores_phys":   $NPHYS,
    "cpus_logical": $NPROC,
    "kernel":       platform.release(),
    "governor":     "$GOV",
    "clk_tck":      $(getconf CLK_TCK),
    "idle_cores":   "$IDLE",
    "rmem_max":     "$RMEM_MAX",
    "tcp_rmem":     "$TCP_RMEM",
    "tcp_wmem":     "$TCP_WMEM",
    "lo_mtu":       "$LO",
    "boost":        "$BOOST",
    "smt":          "$SMT",
    "python":       platform.python_version(),
  },
  "software": {
    "mimus":        "$($M --version 2>/dev/null || echo unknown)",
    "mimus_sha256": "$M_SHA",
    "mimus_source": "$M_GIT",
    "bench_tree":   "$T_GIT",
    "pvxs_dir":     "$P",
    "pvxs_epics_versions": "$PVXS_VER",
    "softiocpvx_sha256": "$IOC_SHA",
    "have_ioc":     $HAVE_IOC,
    "have_pvxmonitor": $HAVE_PVXMON,
    "bench_sha256": sha("$0"),
    "bench_files_sha256": {f: sha(os.path.join("$HERE", f)) for f in
                           ("consumer.py", "stdclient.py", "validate.py", "report.py")},
    "verify_sha256": sha(os.path.join(os.path.dirname(os.path.abspath("$0")),
                                      "bench-selftest.sh")),
  },
  # How each server is started, but for the per-point values in angle brackets.
  # Nothing about softIocPVX is tuned.
  "commands": {
    "mimus": "taskset -c <cores> $M serve --profile <profile> --iocs <connections> "
             "--pvs <channels> --rate-hz <rate> --mix <template> --backpressure block "
             "--search-port 0 --bind 127.0.0.1 --base-port 5860",
    "softiocpvx": "EPICS_PVAS_SERVER_PORT=<5075+i> EPICS_PVA_SERVER_PORT=<5075+i> "
                  "EPICS_PVAS_BROADCAST_PORT=<5940+2i> EPICS_PVAS_INTF_ADDR_LIST=127.0.0.1 "
                  "taskset -c <cores> $P/softIocPVX -S -d <database>",
    "softiocpvx_record": "record(calc, \\"MIM:<template>:<k>\\") { SCAN <menu choice>; "
                         "INPA \\"MIM:<template>:<k>.VAL NPP\\"; CALC \\"A+1\\"; "
                         "PREC 4; EGU mm }",
    "reference_client": "$P/pvxmonitor [-r record[queueSize=$STD_QUEUE]] <channels...>",
  },
  "parameters": {
    "profile":      "$PROFILE",
    "profile_sha256": sha("$PROFILE"),
    "profile_pvxs_version": "$PROFILE_PVXS",
    "profile_epics_version": "$PROFILE_EPICS",
    "profile_matches_pvxs": "$PROFILE_MATCH" == "same",
    "template":     "$TMPL",
    "phases":       "$PHASES",
    "reps":         $REPS,
    "window_s":     $WINDOW,
    "soak_min":     $SOAK_MIN,
    "echo_s":       $ECHO_S,
    "ioc_per_proc": $IOC_PER_PROC,
    "drift_rate_hz": $DRIFT_RATE,
    "quick":        bool($QUICK),
    "selftest":     bool($SELFTEST),
  },
  "profile_contents": profile_text,
}
json.dump(meta, open("$OUT/run.json", "w"), indent=2, sort_keys=True)
print("ok")
PYMETA
say "  metadata   $OUT/run.json"

# ======================================================== the client

DRAIN="$HERE/consumer.py"
python3 -c "compile(open('$DRAIN').read(),'d','exec')" || die "the drain client does not compile"

# ======================================================== the reference client
#
# Phase 13 repeats the frontier's key points with pvxmonitor, from the same
# PVXS build as the server, so the result does not rest on a client this script
# wrote. Updates are counted as the name lines pvxmonitor prints, by a byte
# scan, and the window settles as the other client's does.
STDC="$HERE/stdclient.py"
python3 -c "compile(open('$STDC').read(),'s','exec')" || die "the reference-client counter does not compile"

# ======================================================== measurement

mimus_once() {  # phase, template, conns, pvs, rate, cores, rep, attempt, [mix], [names]
    local ph=$1 tm=$2 conns=$3 pvs=$4 rate=$5 nc=$6 rep=$7 att=$8
    local mix=${9:-$tm} names=${10:-}
    # The attempt number is in the name, so a retry keeps the log of the
    # attempt that failed.
    local port=5860 tag="$ph-$tm-$conns-$pvs-$rate-$nc-$rep-a$att"
    tag=${tag//,/_}
    local sc cc; sc=$(cores_n "$nc"); cc=$(rest_n "$nc")

    # Wait for the port to be free: a kill landing while the next server binds
    # reads as a crash.
    pkill -f "mimus serve" 2>/dev/null
    for _ in $(seq 1 40); do
        (exec 3<>"/dev/tcp/127.0.0.1/$port") 2>/dev/null || break
        exec 3<&- 2>/dev/null
        sleep 0.25
    done
    local nameopt=(); [[ -n "$names" ]] && nameopt=(--name-template "$names")
    local t0 t1; t0=$(date +%s.%N)
    # Search off: both servers bind the search port, and a client must never be
    # sent to the wrong one. The benchmark connects to known ports.
    taskset -c "$sc" "$M" serve --profile "$PROFILE" --iocs "$conns" --pvs "$pvs" \
        --rate-hz "$rate" --mix "$mix" "${nameopt[@]}" --backpressure block \
        --search-port 0 --bind 127.0.0.1 --base-port "$port" \
        > "$OUT/srv-$tag.log" 2>&1 &
    local pid=$!
    # Written down for the soak's sampler, which would otherwise guess the
    # server from its command line.
    echo "$pid" > "$OUT/server.pid"
    if ! wait_port "$port" $(( 90 + pvs / 12000 )); then
        local why; why=$(head -3 "$OUT/srv-$tag.log" 2>/dev/null | tr '\n,' '; ' | cut -c1-100)
        echo "$ph,mimus,$tm,$conns,$pvs,$rate,$nc,$att,never listened: ${why:-silent}" >> "$REJ"
        kill "$pid" 2>/dev/null; return 1
    fi
    t1=$(date +%s.%N)
    local startup; startup=$(python3 -c "print('%.2f' % ($t1-$t0))")

    local per=$(( (pvs + conns - 1) / conns )) i drains=()
    local prefix="MIM:$tm:"; [[ -n "$names" ]] && prefix="${names%\{i\}}"
    for ((i=0;i<conns;i++)); do
        local lo=$((i*per)) n=$per
        (( lo+n > pvs )) && n=$((pvs-lo))
        (( n <= 0 )) && continue
        # The client outlives the cpu sample, and its ceiling the window,
        # however long: an hour's soak included.
        timeout $(( 300 + pvs/2500 + WINDOW )) taskset -c "$cc" python3 "$DRAIN" \
            127.0.0.1 $((port+i)) "$prefix" "$lo" "$n" $((WINDOW+25)) \
            "$(effective_rate "$rate")" "$ECHO_S" "$DRAIN_MODE" \
            > "$OUT/drain-$tag-$i.json" 2>&1 &
        drains+=("$!")
    done
    # Late enough that the client has settled before the cpu sample starts.
    local trace="$OUT/trace-$tag.txt" tracer
    cpu_trace "$trace" "$pid"; tracer=$TRACER_PID
    sleep 26

    local hz b a cb ca rss alive=1
    hz=$(getconf CLK_TCK)
    b=$(ticks_of "$pid"); cb=0
    for d in "${drains[@]}"; do cb=$((cb + $(ticks_tree "$d"))); done
    sleep "$WINDOW"
    rss=$(rss_of "$pid"); a=$(ticks_of "$pid"); ca=0
    for d in "${drains[@]}"; do ca=$((ca + $(ticks_tree "$d"))); done
    kill -0 "$pid" 2>/dev/null || alive=0
    for d in "${drains[@]}"; do wait "$d" 2>/dev/null; done
    # The trace needs one sample past the end of the client's window, and it
    # has to be taken while the server is still alive. So: wait a beat, stop
    # the tracer, and only then kill the server.
    sleep 1
    kill "$tracer" 2>/dev/null; wait "$tracer" 2>/dev/null
    # SIGINT: MIMUS then prints its own account (emitted, late ticks), which
    # validate and the report read back.
    kill -INT "$pid" 2>/dev/null
    for _ in 1 2 3 4 5; do kill -0 "$pid" 2>/dev/null || break; sleep 0.4; done
    kill -9 "$pid" 2>/dev/null; wait "$pid" 2>/dev/null

    validate "$ph" mimus "$tm" "$conns" "$pvs" "$rate" "$(effective_rate "$rate")" \
        "$nc" "$rep" "$att" "$rss" "$b" "$a" "$cb" "$ca" "$hz" "$startup" \
        "$alive" "$OUT/drain-$tag" "$OUT/srv-$tag.log" "$trace"
}

ioc_once() {  # phase, pvs, rate, cores, rep, attempt, [dbfile]
    local ph=$1 pvs=$2 rate=$3 nc=$4 rep=$5 att=$6 db=${7:-}
    local procs=$(( (pvs + IOC_PER_PROC - 1) / IOC_PER_PROC ))
    local per=$(( (pvs + procs - 1) / procs ))
    # The split is in the name: phase 10 runs five of them, and shared names
    # mixed one split's results into another's.
    local tag="$ph-ioc-$pvs-$rate-$nc-$rep-p$IOC_PER_PROC-a$att"
    local sc cc; sc=$(cores_n "$nc"); cc=$(rest_n "$nc")
    local prefix="MIM:$TMPL:"
    [[ -n "$db" ]] && { procs=1; per=$pvs; prefix="MIM:all:"; }

    local scan
    if ! scan=$(scan_menu "$rate"); then
        echo "$ph,softiocpvx,$TMPL,$procs,$pvs,$rate,$nc,$att,$rate Hz is not a SCAN menu choice" >> "$REJ"
        return 1
    fi

    pkill -f softIocPVX 2>/dev/null; sleep 1
    local pids=() i
    for ((i=0;i<procs;i++)); do
        if [[ -n "$db" ]]; then
            cp "$db" "/tmp/bench-ioc-$i.db"
        else
            local base=$((i*per)) n=$per
            (( base+n > pvs )) && n=$((pvs-base))
            ioc_db "$base" "$n" "$scan" "$TMPL" > "/tmp/bench-ioc-$i.db"
        fi
        # Each process gets its own port; they all default to 5075 and
        # every one after the first simply fails to bind.
        EPICS_PVAS_SERVER_PORT=$((5075+i)) EPICS_PVA_SERVER_PORT=$((5075+i)) \
        EPICS_PVAS_BROADCAST_PORT=$((5940+i*2)) EPICS_PVAS_INTF_ADDR_LIST=127.0.0.1 \
            taskset -c "$sc" "$P/softIocPVX" -S -d "/tmp/bench-ioc-$i.db" \
            > "$OUT/ioc-$tag-$i.log" 2>&1 &
        pids+=("$!")
    done

    # Counted file by file over the processes this run started: a glob would
    # also match stale logs.
    local t0 t1 ready=0
    t0=$(date +%s.%N)
    for ((i=0;i<1200;i++)); do
        ready=0
        for ((j=0;j<procs;j++)); do
            grep -q "All initialization complete" "$OUT/ioc-$tag-$j.log" 2>/dev/null \
                && ready=$((ready+1))
        done
        [[ "$ready" -eq "$procs" ]] && break
        sleep 0.5
    done
    t1=$(date +%s.%N)
    if [[ "$ready" -ne "$procs" ]]; then
        local why; why=$(grep -ihoE "error.{0,60}" "$OUT/ioc-$tag-0.log" 2>/dev/null | head -1)
        echo "$ph,softiocpvx,$TMPL,$procs,$pvs,$rate,$nc,$att,only $ready/$procs started: ${why//,/;}" >> "$REJ"
        for p in "${pids[@]}"; do kill "$p" 2>/dev/null; done
        return 1
    fi
    local startup; startup=$(python3 -c "print('%.2f' % ($t1-$t0))")

    local drains=()
    for ((i=0;i<procs;i++)); do
        local base=$((i*per)) n=$per
        (( base+n > pvs )) && n=$((pvs-base))
        timeout $(( 300 + pvs/2500 + WINDOW )) taskset -c "$cc" python3 "$DRAIN" \
            127.0.0.1 $((5075+i)) "$prefix" "$base" "$n" $((WINDOW+25)) \
            "$rate" "$ECHO_S" "$DRAIN_MODE" \
            > "$OUT/drain-$tag-$i.json" 2>&1 &
        drains+=("$!")
    done
    # Same wait as the mimus side: both clients settle before either is
    # sampled, or the two systems are measured over different phases of
    # their own start-up.
    local trace="$OUT/trace-$tag.txt" tracer
    cpu_trace "$trace" "${pids[@]}"; tracer=$TRACER_PID
    sleep 26

    local hz b a cb ca rss alive=1
    hz=$(getconf CLK_TCK)
    b=$(ticks_all "${pids[@]}"); cb=0
    for d in "${drains[@]}"; do cb=$((cb + $(ticks_tree "$d"))); done
    sleep "$WINDOW"
    rss=$(rss_all "${pids[@]}"); a=$(ticks_all "${pids[@]}"); ca=0
    for d in "${drains[@]}"; do ca=$((ca + $(ticks_tree "$d"))); done
    for p in "${pids[@]}"; do kill -0 "$p" 2>/dev/null || alive=0; done
    for d in "${drains[@]}"; do wait "$d" 2>/dev/null; done
    # As on the mimus side: a sample past the window's end, taken while the
    # server is still running, then the tracer, then the server.
    sleep 1
    kill "$tracer" 2>/dev/null; wait "$tracer" 2>/dev/null
    for p in "${pids[@]}"; do kill "$p" 2>/dev/null; done
    sleep 1
    for p in "${pids[@]}"; do kill -9 "$p" 2>/dev/null; done
    for p in "${pids[@]}"; do wait "$p" 2>/dev/null; done

    validate "$ph" softiocpvx "${db:+mixed}${db:-$TMPL}" "$procs" "$pvs" "$rate" \
        "$rate" "$nc" "$rep" "$att" "$rss" "$b" "$a" "$cb" "$ca" "$hz" \
        "$startup" "$alive" "$OUT/drain-$tag" "" "$trace"
}

# SCAN is a menu field, not a number: an ioc accepts "1 second" and refuses
# "1.0000 second" by failing to load the database at all, so a rate has to be
# translated into one of the menu's choices or refused.
scan_menu() {   # rate -> SCAN value on stdout, non-zero if there is none
    local v
    v=$(python3 -c "
m={10:'.1 second',5:'.2 second',2:'.5 second',1:'1 second',
   0.5:'2 second',0.2:'5 second',0.1:'10 second'}
r=float('$1')
print(m.get(int(r) if r==int(r) else r, ''))")
    [[ -n "$v" ]] || return 1
    printf '%s\n' "$v"
}

# One calc record per channel, which is the lightest thing an ioc can be asked
# to scan and publish. Used for every single-type ioc measurement; the mixed
# profile has its own generator in phase 5.
#
# Its value counts up by one on every scan, so every scan posts an update. A
# calc posts only when its value moves, and one that converges stops posting:
# SIN(A+0.1) fed back into itself reaches a fixed point after 90 scans, nine
# seconds at 10 Hz, after which the ioc sends nothing while still scanning.
ioc_db() {      # base, count, scan, template -> database on stdout
    python3 - "$1" "$2" "$3" "$4" <<'PY'
import sys
base, count, scan, tmpl = int(sys.argv[1]), int(sys.argv[2]), sys.argv[3], sys.argv[4]
for k in range(count):
    name = "MIM:%s:%d" % (tmpl, base + k)
    print('record(calc, "%s") {' % name)
    print('  field(SCAN, "%s")' % scan)
    print('  field(INPA, "%s.VAL NPP")' % name)
    print('  field(CALC, "A+1")')
    print('  field(PREC, "4")')
    print('  field(EGU,  "mm")')
    print('}')
PY
}

# The database alone: what softIocPVX spends evaluating its records with nobody
# listening, the term netted out of the cost of delivering a monitor. The one
# row of raw.csv that does not go through validate, no consumer having written
# anything; its zeroes say so.
scan_once() {   # pvs, rate, cores, rep
    local pvs=$1 rate=$2 nc=$3 rep=$4
    local procs=$(( (pvs + IOC_PER_PROC - 1) / IOC_PER_PROC ))
    local per=$(( (pvs + procs - 1) / procs ))
    local tag="scan-ioc-$pvs-$rate-$nc-$rep-p$IOC_PER_PROC-a1"
    local sc; sc=$(cores_n "$nc")
    local scan; scan=$(scan_menu "$rate") || return 1

    pkill -f softIocPVX 2>/dev/null; sleep 1
    local pids=() i
    for ((i=0;i<procs;i++)); do
        local base=$((i*per)) n=$per
        (( base+n > pvs )) && n=$((pvs-base))
        ioc_db "$base" "$n" "$scan" "$TMPL" > "/tmp/bench-ioc-$i.db"
        EPICS_PVAS_SERVER_PORT=$((5075+i)) EPICS_PVA_SERVER_PORT=$((5075+i)) \
        EPICS_PVAS_BROADCAST_PORT=$((5940+i*2)) EPICS_PVAS_INTF_ADDR_LIST=127.0.0.1 \
            taskset -c "$sc" "$P/softIocPVX" -S -d "/tmp/bench-ioc-$i.db" \
            > "$OUT/ioc-$tag-$i.log" 2>&1 &
        pids+=("$!")
    done
    local ready=0
    for ((i=0;i<1200;i++)); do
        ready=0
        for ((j=0;j<procs;j++)); do
            grep -q "All initialization complete" "$OUT/ioc-$tag-$j.log" 2>/dev/null \
                && ready=$((ready+1))
        done
        [[ "$ready" -eq "$procs" ]] && break
        sleep 0.5
    done
    if [[ "$ready" -ne "$procs" ]]; then
        echo "scan,softiocpvx,$TMPL,$procs,$pvs,$rate,$nc,1,only $ready/$procs started" >> "$REJ"
        for p in "${pids[@]}"; do kill "$p" 2>/dev/null; done
        return 1
    fi

    # The same settling wait as every other point, so the sample covers the
    # same part of the server's life.
    sleep 26
    local hz b a rss
    hz=$(getconf CLK_TCK)
    b=$(ticks_all "${pids[@]}")
    sleep "$WINDOW"
    rss=$(rss_all "${pids[@]}"); a=$(ticks_all "${pids[@]}")
    local alive=1
    for p in "${pids[@]}"; do kill -0 "$p" 2>/dev/null || alive=0; done
    for p in "${pids[@]}"; do kill "$p" 2>/dev/null; done
    sleep 1
    for p in "${pids[@]}"; do kill -9 "$p" 2>/dev/null; done
    for p in "${pids[@]}"; do wait "$p" 2>/dev/null; done
    if [[ "$alive" -ne 1 ]]; then
        echo "scan,softiocpvx,$TMPL,$procs,$pvs,$rate,$nc,1,server died with no consumer attached" >> "$REJ"
        return 1
    fi
    local cpu; cpu=$(python3 -c "print('%.4f' % (($a-$b)/$hz/$WINDOW))")
    # The 22 columns, in order. bytes, active_s and subscribed are zero
    # because no consumer attached -- that is what makes this row the scan
    # term alone. per_frame is 41 only so the column is numeric; nothing
    # divides by it on a row with no bytes.
    printf '%s\n' "scan,softiocpvx,$TMPL,$procs,$pvs,$rate,$rate,$nc,$rep,$rss,$cpu,0,$WINDOW,0,41.0,1.0,1,0,0,0,0,$WINDOW" >> "$RAW"
    return 0
}

validate() {
    python3 "$HERE/validate.py" "$@" "$WINDOW" "$RAW" "$REJ"
}

# Whether a rung delivered what it was offered: "full" at nine tenths or more,
# by the median of its repetitions, "short" below. Read from what validate
# wrote, so it is the same arithmetic the report uses.
served_share() {   # phase, rate
    python3 - "$1" "$2" "$RAW" <<'PY'
import csv, statistics as st, sys
ph, rate, raw = sys.argv[1], float(sys.argv[2]), sys.argv[3]
v = []
for r in csv.DictReader(open(raw)):
    if r["phase"] == ph and float(r["rate_hz"]) == rate:
        w = float(r["window_s"]); pf = float(r["per_frame"])
        off = int(r["pvs"]) * float(r["eff_hz"])
        if w > 0 and pf > 0 and off > 0:
            v.append(int(r["bytes"]) / pf / w / off)
print("short" if v and st.median(v) < 0.90 else "full")
PY
}

repeat() {  # kind, phase, template, conns, pvs, rate, cores, [mix], [names], [db]
    local kind=$1 ph=$2 tm=$3 conns=$4 pvs=$5 rate=$6 nc=$7
    local mix=${8:-} names=${9:-} db=${10:-}
    local rep att ok

    # A point of a quarter of an hour or more is retried once, not three times.
    local tries="$MAX_RETRIES"
    if [[ "$WINDOW" -gt 900 ]]; then
        tries=1
    fi

    for rep in $(seq 1 "$REPS"); do
        ok=0
        for att in $(seq 1 "$tries"); do
            if [[ "$kind" == mimus ]]; then
                mimus_once "$ph" "$tm" "$conns" "$pvs" "$rate" "$nc" "$rep" "$att" \
                    "$mix" "$names" && { ok=1; break; }
            else
                ioc_once "$ph" "$pvs" "$rate" "$nc" "$rep" "$att" "$db" && { ok=1; break; }
            fi
            sleep 2
        done
        if [[ "$ok" -ne 1 ]]; then
            if [[ "$WINDOW" -gt 900 ]]; then
                printf '\n    abandoned after one attempt: a %d minute point is not\n' \
                    "$((WINDOW / 60))"
                printf '    worth repeating. See rejected.csv for why it failed.\n'
            fi
            return 1
        fi
        sleep 1
    done
    return 0
}

# ======================================================== phase 1

if want 1; then
sect "1. memory against population"
note "Sampled with every channel subscribed. Peak matters more than final:"
note "the allocator returns what the subscription burst borrowed, so a"
note "reading taken afterwards understates by up to a third."
POPS="10000 50000 100000 200000 500000 1000000"
[[ $QUICK -eq 1 ]] && POPS="10000 100000 500000"
for pvs in $POPS; do
    printf '  %9s channels  ' "$pvs"
    repeat mimus mem "$TMPL" 1 "$pvs" 1 "$NPHYS" && printf 'ok\n' || printf 'rejected\n'
done
fi

# ======================================================== phase 2

if want 2; then
sect "2. MIMUS capacity"
note "One connection per core given to the server, rate climbing. A single"
note "connection is served by a single session and caps at one core, so a"
note "ladder on one connection cannot show scaling whatever the result."
# Up to 1000 Hz, 100 M updates/s offered: 500 and 1000 Hz are the rates above
# 320 the wheel emits exactly. A budget stops climbing after two rungs in a row
# fall short: the ceiling, then the plateau.
LADDER="1 10 40 160 320 500 1000"
[[ $QUICK -eq 1 ]] && LADDER="1 40 320 1000"
for budget in 1 2 4 "$NPHYS"; do
    (( budget > NPHYS )) && continue
    printf '  %2d core(s):' "$budget"
    short=0
    for rate in $LADDER; do
        if repeat mimus "cap$budget" "$TMPL" "$budget" 100000 "$rate" "$budget"; then
            printf ' %sM/s' "$(python3 -c "print('%g' % (100000*$rate/1e6))")"
            if [[ "$(served_share "cap$budget" "$rate")" == short ]]; then
                short=$((short + 1))
            else
                short=0
            fi
            if (( short >= 2 )); then
                printf ' (plateau)'
                break
            fi
        else
            printf ' %sM/s:STOP' "$(python3 -c "print('%g' % (100000*$rate/1e6))")"
            break
        fi
    done
    printf '\n'
done
fi

# ======================================================== phase 3

if want 3; then
sect "3. softIocPVX capacity"
note "The first line is the database on its own: the same records scanning at"
note "the same rate with no consumer attached. That is the only configuration"
note "in which the cost of evaluating a record is not mixed with the cost of"
note "delivering a monitor, and it is what lets the two be separated below."
if [[ $HAVE_IOC -eq 0 ]]; then say "  skipped"; else
# Two rates, to check that evaluating a record costs the same however often it
# runs: the subtraction from the cost per update assumes it.
for SRATE in 10 1; do
    printf '  no consumer, %2s Hz:' "$SRATE"
    for rep in $(seq 1 "$REPS"); do
        scan_once 100000 "$SRATE" "$NPHYS" "$rep" \
            && printf ' ok' || printf ' x'
    done
    printf '\n'
done
for budget in 1 2 4 "$NPHYS"; do
    (( budget > NPHYS )) && continue
    printf '  %2d core(s):' "$budget"
    for rate in 1 2 5 10; do
        repeat ioc "ioccap$budget" "$TMPL" 1 100000 "$rate" "$budget" \
            && printf ' %sHz' "$rate" || printf ' %sHz:STOP' "$rate"
    done
    printf '\n'
done
fi
fi

# ======================================================== phase 4

if want 4; then
sect "4. every template"
note "Every other single-type figure uses the lightest of the ${#ALL_T[@]}."
for t in "${ALL_T[@]}"; do
    printf '  %-24s' "$t"
    repeat mimus types "$t" 1 20000 10 "$NPHYS" && printf 'ok\n' || printf 'rejected\n'
done
fi

# ======================================================== phase 5

if want 5; then
sect "5. the whole profile, both sides"
note "The comparison that stands for a facility. The ioc side runs five"
note "kinds of record in the profile's proportions."
MIX=$(IFS=,; echo "${ALL_T[*]/%/:1}")
for pvs in 20000 100000; do
    [[ $QUICK -eq 1 && $pvs -gt 20000 ]] && continue
    # 2 Hz is the like-for-like point, served throughout by one ioc process; 10
    # Hz stays, as the overload it is.
    for rate in 1 2 10; do
        printf '  %7s PV %3s Hz  mimus ' "$pvs" "$rate"
        repeat mimus mixed all 1 "$pvs" "$rate" "$NPHYS" "$MIX" "MIM:all:{i}" \
            && printf 'ok' || printf 'rejected'
        printf '\n'
    done
done

if [[ $HAVE_IOC -eq 1 ]]; then
    PVS=20000
    # SCAN is a menu field, so these are the two rates the comparison can ask
    # for either side of the ioc's own ceiling.
    for RATE in 2 10; do
    case "$RATE" in
        2)  SCANV=".5 second" ;;
        10) SCANV=".1 second" ;;
        *)  die "$RATE Hz is not a SCAN menu choice" ;;
    esac
    MIXDB="/tmp/bench-mixed-${RATE}hz.db"
    python3 - "$PVS" "$SCANV" > "$MIXDB" <<'PY'
import sys
n = int(sys.argv[1])
scan = sys.argv[2]
# Proportions from the calibrated profile: eight channels of double, eight
# of string, six enum, the rest over integer widths and arrays. Every record
# changes on every scan, so every scan posts (see ioc_db), and none is in
# alarm.
kinds = ["f64"]*8 + ["str"]*8 + ["enum"]*6 + ["int"]*8 + ["arr"]*6
for k in range(n):
    kind = kinds[k % len(kinds)]
    name = "MIM:all:%d" % k
    if kind == "f64":
        print('record(calc, "%s") {' % name)
        print('  field(SCAN, "%s")' % scan)
        print('  field(INPA, "%s.VAL NPP")' % name)
        print('  field(CALC, "A+1")')
        print('  field(PREC, "4")'); print('  field(EGU, "mm")'); print('}')
    elif kind == "str":
        print('record(calc, "%s:n") {' % name)
        print('  field(SCAN, "%s")' % scan)
        print('  field(INPA, "%s:n.VAL NPP")' % name)
        print('  field(CALC, "A+1")')
        print('  field(FLNK, "%s")' % name); print('}')
        print('record(printf, "%s") {' % name)
        print('  field(FMT, "pos=%d")')
        print('  field(INP0, "%s:n.VAL NPP")' % name); print('}')
    elif kind == "enum":
        print('record(calcout, "%s:d") {' % name)
        print('  field(SCAN, "%s")' % scan)
        print('  field(INPA, "%s:d.VAL NPP")' % name)
        print('  field(CALC, "A<1?1:0")')
        print('  field(OUT, "%s.VAL PP")' % name); print('}')
        print('record(bi, "%s") {' % name)
        print('  field(ZNAM, "OFF")'); print('  field(ONAM, "ON")'); print('}')
    elif kind == "int":
        print('record(calc, "%s") {' % name)
        print('  field(SCAN, "%s")' % scan)
        print('  field(INPA, "%s.VAL NPP")' % name)
        print('  field(CALC, "A<100?A+1:0")')
        print('  field(PREC, "0")'); print('}')
    else:
        print('record(calc, "%s:src") {' % name)
        print('  field(SCAN, "%s")' % scan)
        print('  field(INPA, "%s:src.VAL NPP")' % name)
        print('  field(CALC, "A+1")'); print('}')
        print('record(compress, "%s") {' % name)
        print('  field(SCAN, "%s")' % scan)
        print('  field(INP, "%s:src.VAL NPP")' % name)
        print('  field(ALG, "Circular Buffer")')
        print('  field(NSAM, "16")'); print('}')
PY
    # The mixed database is not one record per channel (an enum needs a
    # calcout, an array a source record), so its records are counted and the
    # report prints both numbers.
    MIXREC=$(grep -c '^record(' "$MIXDB")
    MIXSCAN=$(grep -c 'field(SCAN' "$MIXDB")
    echo "$PVS,$RATE,$MIXREC,$MIXSCAN" >> "$DBS"
    printf '  %7s PV %3s Hz  ioc   (%d records, %d scanned)  ' \
        "$PVS" "$RATE" "$MIXREC" "$MIXSCAN"
    repeat ioc mixed mixed 1 "$PVS" "$RATE" "$NPHYS" "" "" "$MIXDB" \
        && printf 'ok\n' || printf 'rejected\n'
    done
fi
fi

# ======================================================== phase 6

if want 6; then
sect "6. head to head"
note "MIMUS twice: with as many connections as softIocPVX needs processes,"
note "and with one. The gap is what the extra connections cost."
H2H="20000 50000 100000 200000"
[[ $QUICK -eq 1 ]] && H2H="20000 100000"
for pvs in $H2H; do
    procs=$(( (pvs + IOC_PER_PROC - 1) / IOC_PER_PROC ))
    for rate in 1 10; do
        printf '  %7s PV %3s Hz' "$pvs" "$rate"
        repeat mimus h2h_one "$TMPL" 1 "$pvs" "$rate" "$NPHYS" && printf ' m1' || printf ' m1:X'
        repeat mimus h2h_many "$TMPL" "$procs" "$pvs" "$rate" "$NPHYS" && printf ' mN' || printf ' mN:X'
        [[ $HAVE_IOC -eq 1 ]] && { repeat ioc h2h_ioc "$TMPL" "$procs" "$pvs" "$rate" "$NPHYS" \
            && printf ' ioc' || printf ' ioc:X'; }
        printf '\n'
    done
done
fi

# ======================================================== phase 7

if want 7; then
sect "7. subscription at scale"
for pvs in 100000 200000 500000 1000000; do
    [[ $QUICK -eq 1 && $pvs -gt 200000 ]] && continue
    printf '  %9s channels  ' "$pvs"
    repeat mimus subs "$TMPL" 1 "$pvs" 1 "$NPHYS" && printf 'ok\n' || printf 'rejected\n'
done
fi

# ======================================================== phase 8

if want 8; then
sect "8. does it hold"
note "$SOAK_MIN minutes, sampled throughout. The first two minutes are"
note "excluded from the verdict: they contain the subscription, and"
note "comparing them against a settled window reports a fall as drift."
TREND="$OUT/soak-trend.csv"; echo "t_s,rss_kb,cpu_s" > "$TREND"
( hz=$(getconf CLK_TCK); t=0
  # Stops before the client can finish: a sample after that finds the server
  # having released every subscription.
  while [[ $t -le $((SOAK_MIN*60 + 20)) ]]; do
      # The pid the server itself recorded, and only pgrep if that is not
      # there yet.
      pid=$(cat "$OUT/server.pid" 2>/dev/null)
      [[ -n "$pid" && -r "/proc/$pid/stat" ]] || pid=$(pgrep -f "mimus serve" | head -1)
      if [[ -n "$pid" && -r "/proc/$pid/stat" ]]; then
          r=$(rss_of "$pid"); k=$(ticks_of "$pid")
          if [[ "$r" != "0" && "$k" =~ ^[0-9]+$ ]]; then
              printf '%s,%s,%s\n' "$t" "$r" \
                  "$(python3 -c "print($k/$hz)")" >> "$TREND"
          fi
      fi
      sleep 30; t=$((t+30))
  done ) &
WATCH=$!
OLD_W=$WINDOW; OLD_R=$REPS; WINDOW=$((SOAK_MIN*60)); REPS=1
# Progress, because an hour of silence is indistinguishable from a hang
# and a run with no sign of life gets stopped by hand at exactly that point.
( while sleep 300; do
      last=$(tail -1 "$TREND" 2>/dev/null)
      [[ -z "$last" ]] && continue
      printf '\n    %s min in: %s MB resident\n' \
          "$(( $(echo "$last" | cut -d, -f1) / 60 ))" \
          "$(( $(echo "$last" | cut -d, -f2) / 1024 ))"
  done ) &
TICKER=$!

printf '  100000 PV 10 Hz for %s min  ' "$SOAK_MIN"
repeat mimus soak "$TMPL" 1 100000 10 "$NPHYS" && printf 'ok\n' || printf 'rejected\n'
kill "$TICKER" 2>/dev/null
kill "$WATCH" 2>/dev/null
WINDOW=$OLD_W; REPS=$OLD_R
fi

# ======================================================== phase 9

if want 9; then
sect "9. where softIocPVX stops serving"
note "Where softIocPVX stops delivering what it is offered, swept in both"
note "directions at once, population against rate, so that the report can"
note "tell a limit on throughput from a limit on the rate of one record."
note ""
note "Only four rates exist to sweep: SCAN is a menu field, and between"
note "2 Hz (.5 second) and 5 Hz (.2 second) there is nothing to ask for."
note "Population is the continuous axis, so it carries the sweep."
if [[ $HAVE_IOC -eq 0 ]]; then say "  skipped"; else
# Two repetitions: this phase publishes which cells are served, not costs.
OLD_R=$REPS; REPS=2
FRONT_POPS="20000 50000 100000 200000"
[[ $QUICK -eq 1 ]] && FRONT_POPS="20000 100000"
for pvs in $FRONT_POPS; do
    printf '  %7d PV ' "$pvs"
    for rate in 1 2 5 10; do
        if repeat ioc front "$TMPL" 1 "$pvs" "$rate" "$NPHYS"; then
            printf ' %2sHz' "$rate"
        else
            printf ' %2sHz:x' "$rate"
        fi
    done
    printf '\n'
done
REPS=$OLD_R
fi
fi

# ======================================================== phase 10

if want 10; then
sect "10. how much of the softIocPVX result is the split, not the server"
note "Every ioc figure above was taken at 25 000 records per process, the"
note "number the reference facility runs. That one choice decides how many"
note "processes carry a population and so how many cpus the server may use:"
note "quote any ioc ceiling without it and the number is not reproducible."
note ""
note "So the population is held at 100 000 records and only the split moves,"
note "from one process to twenty. If the limit is per process, the delivered"
note "load rises with the process count. If it is the machine, it stops when"
note "the cores run out. The two give different answers and the sweep"
note "separates them. Takes about fifty minutes."
if [[ $HAVE_IOC -eq 0 ]]; then say "  skipped"; else
SPLIT_TOTAL=100000
SPLIT_PER="5000 12500 25000 50000 100000"
SPLIT_RATES="1 2 10"
[[ $QUICK -eq 1 ]] && { SPLIT_PER="50000 100000"; SPLIT_RATES="2"; }
# Two repetitions: like the frontier, this phase publishes which splits
# deliver, and the cost figures come from phases 3 and 6.
OLD_R=$REPS; OLD_PP=$IOC_PER_PROC; REPS=2
for per in $SPLIT_PER; do
    IOC_PER_PROC=$per
    printf '  %6d per process, %2d proc ' "$per" \
        "$(( (SPLIT_TOTAL + per - 1) / per ))"
    for rate in $SPLIT_RATES; do
        if repeat ioc split "$TMPL" 1 "$SPLIT_TOTAL" "$rate" "$NPHYS"; then
            printf ' %2sHz' "$rate"
        else
            printf ' %2sHz:x' "$rate"
        fi
    done
    printf '\n'
done
REPS=$OLD_R; IOC_PER_PROC=$OLD_PP
fi
fi

# ======================================================== phases 12 to 15
#
# Run before phase 11, the control, which has to come last.

STD="$OUT/stdclient.csv"
IOP="$OUT/interop.csv"

# A server for the reference client, started as the measuring phases start
# theirs. Called directly, never inside $( ), so the pids it sets survive. The
# reason for a failure goes in STD_WHY.
std_up() {   # kind, pvs, rate, rate-for-mimus, tag  -> STD_PIDS, STD_PORT, STD_WHY
    local kind=$1 pvs=$2 rate=$3 mrate=$4 tag=$5 sc
    sc=$(cores_n "$NPHYS")
    STD_PIDS=(); STD_WHY=""
    pkill -f "mimus serve" 2>/dev/null; pkill -f softIocPVX 2>/dev/null
    if [[ $kind == mimus ]]; then
        STD_PORT=5860
        for _ in $(seq 1 40); do
            (exec 3<>"/dev/tcp/127.0.0.1/$STD_PORT") 2>/dev/null || break
            exec 3<&- 2>/dev/null; sleep 0.25
        done
        taskset -c "$sc" "$M" serve --profile "$PROFILE" --iocs 1 --pvs "$pvs" \
            --rate-hz "$mrate" --mix "${STD_MIX:-$TMPL}" --backpressure block \
            --search-port 0 --bind 127.0.0.1 --base-port "$STD_PORT" \
            > "$OUT/srv-$tag.log" 2>&1 &
        STD_PIDS=("$!")
        wait_port "$STD_PORT" $(( 90 + pvs / 12000 )) && return 0
        STD_WHY="never listened: $(head -2 "$OUT/srv-$tag.log" | tr '\n,' '; ' | cut -c1-80)"
        return 1
    fi
    STD_PORT=5075
    local scan
    scan=$(scan_menu "$rate") || { STD_WHY="$rate Hz is not a SCAN menu choice"; return 1; }
    sleep 1
    ioc_db 0 "$pvs" "$scan" "$TMPL" > /tmp/bench-ioc-0.db
    EPICS_PVAS_SERVER_PORT=5075 EPICS_PVA_SERVER_PORT=5075 \
    EPICS_PVAS_BROADCAST_PORT=5940 EPICS_PVAS_INTF_ADDR_LIST=127.0.0.1 \
        taskset -c "$sc" "$P/softIocPVX" -S -d /tmp/bench-ioc-0.db \
        > "$OUT/ioc-$tag.log" 2>&1 &
    STD_PIDS=("$!")
    local i
    for ((i=0;i<1200;i++)); do
        grep -q "All initialization complete" "$OUT/ioc-$tag.log" 2>/dev/null && return 0
        kill -0 "${STD_PIDS[0]}" 2>/dev/null || break
        sleep 0.5
    done
    STD_WHY="the ioc never finished starting"
    return 1
}

std_down() {
    local p
    for p in "${STD_PIDS[@]}"; do kill "$p" 2>/dev/null; done
    sleep 1
    for p in "${STD_PIDS[@]}"; do kill -9 "$p" 2>/dev/null; wait "$p" 2>/dev/null; done
    STD_PIDS=()
}

std_once() {   # kind, request, pvs, rate, rep, attempt
    local kind=$1 req=$2 pvs=$3 rate=$4 rep=$5 att=$6 eff why
    local tag="std-$kind-q${req:+$STD_QUEUE}-$pvs-$rate-$rep-a$att"
    eff=$rate; [[ $kind == mimus ]] && eff=$(effective_rate "$rate")
    if ! std_up "$kind" "$pvs" "$rate" "$rate" "$tag"; then
        echo "std,$kind,$TMPL,1,$pvs,$rate,$NPHYS,$att,${STD_WHY//,/;}" >> "$REJ"
        std_down; return 1
    fi
    timeout $(( 400 + WINDOW )) taskset -c "$(rest_n "$NPHYS")" python3 "$STDC" \
        "$P" "$STD_PORT" "MIM:$TMPL:" 0 "$pvs" $((WINDOW+25)) "$eff" "$req" \
        "$(IFS=,; echo "${STD_PIDS[*]}")" > "$OUT/$tag.json" 2>&1
    local alive=1 p
    for p in "${STD_PIDS[@]}"; do kill -0 "$p" 2>/dev/null || alive=0; done
    std_down
    python3 - "$OUT/$tag.json" "$STD" "$REJ" "$kind" "$req" "$pvs" "$rate" "$eff" \
        "$rep" "$att" "$alive" "$WINDOW" "$NPHYS" "$TMPL" <<'PY'
import json, os, sys
(path, std, rej, kind, req, pvs, rate, eff, rep, att, alive, window, nc,
 tmpl) = sys.argv[1:15]
def reject(why):
    open(rej, "a").write("std,%s,%s,1,%s,%s,%s,%s,%s\n"
        % (kind, tmpl, pvs, rate, nc, att, str(why).replace(",", ";")))
    raise SystemExit(1)
try:
    d = json.load(open(path))
except Exception as e:
    reject("reference client wrote nothing readable: %s" % e)
if "error" in d:
    reject("reference client: %s" % d["error"])
if alive != "1":
    reject("server died during the window")
if d["connected"] < int(pvs):
    reject("pvxmonitor connected %d of %s channels" % (d["connected"], pvs))
if d["window_s"] < 0.6 * (float(window) + 25):
    reject("the window ran %.1f s; pvxmonitor ended early" % d["window_s"])
new = not os.path.exists(std)
with open(std, "a") as f:
    if new:
        f.write("server,request,pvs,rate_hz,eff_hz,rep,connected,disconnected,"
                "updates,window_s,active_s,last_update_s,server_cpu,client_cpu,"
                "settled,failed,error_kind\n")
    kinds = d.get("error_kinds") or {}
    ekind = max(kinds, key=kinds.get) if kinds else ""
    f.write("%s,%s,%s,%s,%s,%s,%d,%d,%d,%.3f,%d,%s,%s,%s,%d,%d,%s\n" % (
        "mimus" if kind == "mimus" else "softiocpvx", req.replace(",", ";"),
        pvs, rate, eff, rep, d["connected"], d["disconnected"], d["updates"],
        d["window_s"], d["active_s"],
        "" if d["last_update_s"] is None else d["last_update_s"],
        "" if d["server_cpu"] is None else d["server_cpu"],
        "" if d["client_cpu"] is None else d["client_cpu"],
        1 if d["settled"] else 0, d.get("failed", d.get("errors", 0)),
        ekind.replace(",", ";").replace("\n", " ")))
PY
}

std_repeat() {   # kind, request, pvs, rate
    local rep att ok
    for rep in $(seq 1 "$REPS"); do
        ok=0
        for att in $(seq 1 "$MAX_RETRIES"); do
            std_once "$1" "$2" "$3" "$4" "$rep" "$att" && { ok=1; break; }
            sleep 2
        done
        [[ $ok -eq 1 ]] || return 1
        sleep 1
    done
    return 0
}

# ======================================================== phase 12

if want 12; then
sect "12. one channel, as fast as it will go"
note "Every other rung spreads its load over a hundred thousand channels."
note "Here all of it goes to one, on one connection and one core, up to ten"
note "million updates a second. Above a thousand a second a channel is"
note "repeated within the wheel's millisecond tick rather than spaced across"
note "ticks, so this is the path a burst takes, and it shows whether one"
note "channel costs what one update costs or carries a toll of its own."
note "No EPICS record updates this fast and no client decodes it; it is a"
note "property of the emitter, not a scenario."
# From 10 kHz: below one update per tick a read holds a single frame, and the
# client needs four in a row to trust a boundary. 4 MHz is phase 2's 40 Hz
# rung, so the two compare at the same load.
ONE_RATES="10000 100000 1000000 4000000 10000000"
[[ $QUICK -eq 1 ]] && ONE_RATES="10000 1000000 4000000 10000000"
OLD_R=$REPS; (( REPS > 3 )) && REPS=3
printf '  one channel, one core:'
for rate in $ONE_RATES; do
    lab=$(python3 -c "r=$rate; print('%gk' % (r/1e3) if r < 1e6 else '%gM' % (r/1e6))")
    if repeat mimus onechan "$TMPL" 1 1 "$rate" 1; then
        printf ' %s/s' "$lab"
    else
        printf ' %s/s:STOP' "$lab"; break
    fi
done
printf '\n'
REPS=$OLD_R
fi

# ======================================================== phase 13

if want 13; then
sect "13. the frontier again, with the reference client"
note "Phase 9's verdict on softIocPVX rests on a client this script wrote."
note "Here its key points are measured again with pvxmonitor, the monitor"
note "tool shipped with PVXS: the same build as the server, written by its"
note "authors. Four configurations per rate, 20 000 channels on one"
note "connection: MIMUS read by pvxmonitor, which shows how much pvxmonitor"
note "itself can absorb; softIocPVX read by this script's client;"
note "softIocPVX read by pvxmonitor; and the same with a monitor queue of"
note "$STD_QUEUE instead of 4, which is the one queue a client can enlarge."
if [[ $HAVE_IOC -eq 0 ]]; then
    say "  skipped: no softIocPVX"
elif [[ $HAVE_PVXMON -eq 0 ]]; then
    say "  skipped: pvxmonitor, pvxget or pvxinfo is missing from $P"
else
OLD_R=$REPS; REPS=2
STD_POP=20000
STD_RATES="1 2 5 10"
[[ $QUICK -eq 1 ]] && STD_RATES="1 10"
for rate in $STD_RATES; do
    printf '  %d PV %2s Hz ' "$STD_POP" "$rate"
    if [[ $PVX_MIMUS -eq 1 ]]; then
        std_repeat mimus "" "$STD_POP" "$rate" && printf ' mimus/pvx' || printf ' mimus/pvx:X'
    fi
    repeat ioc xcheck "$TMPL" 1 "$STD_POP" "$rate" "$NPHYS" \
        && printf ' ioc/ours' || printf ' ioc/ours:X'
    std_repeat ioc "" "$STD_POP" "$rate" && printf ' ioc/pvx' || printf ' ioc/pvx:X'
    std_repeat ioc "record[queueSize=$STD_QUEUE]" "$STD_POP" "$rate" \
        && printf ' ioc/pvx-q%d' "$STD_QUEUE" || printf ' ioc/pvx-q%d:X' "$STD_QUEUE"
    printf '\n'
done
REPS=$OLD_R
fi
fi

# ======================================================== phase 14

if want 14; then
sect "14. timing: does every channel arrive on time"
note "Throughput says how many updates arrived, not when. Here the client"
note "times every update of every channel and reports how far each interval"
note "between two updates of the same channel strays from the period asked"
note "for. 20 000 channels on one connection, at 1, 2 and 10 Hz on both"
note "sides."
OLD_R=$REPS; REPS=2; DRAIN_MODE=timing
for rate in 1 2 10; do
    printf '  20000 PV %2s Hz ' "$rate"
    repeat mimus timing "$TMPL" 1 20000 "$rate" "$NPHYS" && printf ' mimus' || printf ' mimus:X'
    if [[ $HAVE_IOC -eq 1 ]]; then
        repeat ioc timing "$TMPL" 1 20000 "$rate" "$NPHYS" && printf ' ioc' || printf ' ioc:X'
    fi
    printf '\n'
done
DRAIN_MODE=count; REPS=$OLD_R
fi

# ======================================================== phase 15

if want 15; then
sect "15. what the reference tools make of MIMUS"
note "Every template of the profile, served alone and read with pvxinfo,"
note "pvxget and pvxmonitor from the PVXS build beside softIocPVX. Then the"
note "type description of one channel, from softIocPVX and from MIMUS, side"
note "by side. Then one channel at ten million updates a second, read by"
note "pvxmonitor, to check that the updates of a burst carry distinct"
note "timestamps. Clients that are not part of PVXS -- Phoebus, the Archiver"
note "Appliance, a PVA gateway -- are not here and have to be run by hand."
if [[ $HAVE_PVXMON -eq 0 ]]; then
    say "  skipped: pvxmonitor, pvxget or pvxinfo is missing from $P"
elif [[ $PVX_MIMUS -eq 0 ]]; then
    say "  skipped: pvxget could not reach MIMUS through a name server (see the"
    say "  machine section at the top)"
else
echo "check,template,tool,verdict,detail" > "$IOP"
IOPENV=(env EPICS_PVA_NAME_SERVERS=127.0.0.1:5860 EPICS_PVA_AUTO_ADDR_LIST=NO EPICS_PVA_ADDR_LIST=)
iop_row() { printf '%s,%s,%s,%s,%s\n' "$1" "$2" "$3" "$4" "${5//,/;}" >> "$IOP"; }
# pvxmonitor buffers what it prints when the output is not a terminal, and
# only an interrupt makes it flush; a kill loses the tail.
iop_monitor() {   # env..., seconds, outfile, args...
    local secs=$1 outf=$2; shift 2
    "${IOPENV[@]}" "$P/pvxmonitor" "$@" > "$outf" 2>/dev/null &
    local mp=$!
    sleep "$secs"; kill -INT "$mp" 2>/dev/null
    for _ in 1 2 3 4 5 6 7 8 9 10; do kill -0 "$mp" 2>/dev/null || break; sleep 0.2; done
    kill -9 "$mp" 2>/dev/null; wait "$mp" 2>/dev/null
}
ok_all=0; n_all=0
for t in "${ALL_T[@]}"; do
    name="MIM:$t:0"
    printf '  %-24s' "$t"
    if ! STD_MIX="$t" std_up mimus 1 2 2 "iop-$t"; then
        iop_row template "$t" server fail "$STD_WHY"; std_down; printf 'server did not start\n'; continue
    fi
    res=""
    out=$(timeout 10 "${IOPENV[@]}" "$P/pvxinfo" "$name" 2>&1); rc=$?
    if [[ $rc -eq 0 ]] && grep -q "struct" <<< "$out"; then
        iop_row template "$t" pvxinfo ok ""; res+=" info"; ok_all=$((ok_all+1))
    else
        iop_row template "$t" pvxinfo fail "exit $rc: $(head -1 <<< "$out" | cut -c1-60)"; res+=" info:FAIL"
    fi
    out=$(timeout 10 "${IOPENV[@]}" "$P/pvxget" "$name" 2>&1); rc=$?
    if [[ $rc -eq 0 && $(wc -l <<< "$out") -ge 2 ]]; then
        iop_row template "$t" pvxget ok ""; res+=" get"; ok_all=$((ok_all+1))
    else
        iop_row template "$t" pvxget fail "exit $rc: $(head -1 <<< "$out" | cut -c1-60)"; res+=" get:FAIL"
    fi
    iop_monitor 3.5 "$OUT/iop-$t.txt" "$name"
    nup=$(grep -cxF "$name" "$OUT/iop-$t.txt" 2>/dev/null); nup=${nup:-0}
    if [[ $nup -ge 3 ]]; then
        iop_row template "$t" pvxmonitor ok "$nup updates in 3.5 s at 2 Hz"; res+=" monitor"; ok_all=$((ok_all+1))
    else
        iop_row template "$t" pvxmonitor fail "$nup updates in 3.5 s at 2 Hz"; res+=" monitor:FAIL"
    fi
    rm -f "$OUT/iop-$t.txt"
    n_all=$((n_all+3))
    std_down
    printf '%s\n' "$res"
done
printf '  %d of %d tool checks passed\n' "$ok_all" "$n_all"

# The same channel described by both servers. pvxinfo's first line names the
# server it came from, so it is left out of the comparison.
if [[ $HAVE_IOC -eq 1 ]]; then
    printf '  type description, softIocPVX against MIMUS: '
    if std_up ioc 1 1 1 iop-ioc-intro; then
        timeout 10 env EPICS_PVA_NAME_SERVERS=127.0.0.1:5075 EPICS_PVA_AUTO_ADDR_LIST=NO \
            EPICS_PVA_ADDR_LIST= "$P/pvxinfo" "MIM:$TMPL:0" 2>&1 | tail -n +2 > "$OUT/introspection-ioc.txt"
    fi
    std_down
    if std_up mimus 1 1 1 iop-mimus-intro; then
        timeout 10 "${IOPENV[@]}" "$P/pvxinfo" "MIM:$TMPL:0" 2>&1 | tail -n +2 > "$OUT/introspection-mimus.txt"
    fi
    std_down
    if [[ -s "$OUT/introspection-ioc.txt" && -s "$OUT/introspection-mimus.txt" ]]; then
        nd=$(diff "$OUT/introspection-ioc.txt" "$OUT/introspection-mimus.txt" | grep -c '^[<>]')
        if [[ $nd -eq 0 ]]; then
            iop_row introspection "$TMPL" pvxinfo identical "$(wc -l < "$OUT/introspection-ioc.txt") lines"
            printf 'identical, %d lines\n' "$(wc -l < "$OUT/introspection-ioc.txt")"
        else
            iop_row introspection "$TMPL" pvxinfo differs "$nd lines differ"
            printf 'DIFFERENT, %d lines differ (introspection-*.txt)\n' "$nd"
        fi
    else
        iop_row introspection "$TMPL" pvxinfo fail "one side gave no description"
        printf 'could not be read from both sides\n'
    fi
fi

# Ten million updates a second on one channel is ten thousand per millisecond
# tick. Their timestamps must still differ: a burst sharing one timestamp is
# something no IOC produces, and any consumer ordering or timing by that field
# would be misled.
printf '  burst timestamps at 10 MHz on one channel: '
if std_up mimus 1 10000000 10000000 iop-burst; then
    iop_monitor 2 "$OUT/iop-burst.txt" "MIM:$TMPL:0"
    res=$(python3 - "$OUT/iop-burst.txt" "MIM:$TMPL:0" <<'PY'
import sys
name = sys.argv[2]; sec = ns = None; stamps = []; cur = False
for line in open(sys.argv[1], errors="replace"):
    line = line.rstrip("\n")
    if line == name:
        if cur and sec is not None and ns is not None:
            stamps.append((sec, ns))
        cur = True
        continue
    s = line.strip()
    if s.startswith("timeStamp.secondsPastEpoch"):
        sec = s.rsplit("=", 1)[1].strip()
    elif s.startswith("timeStamp.nanoseconds"):
        ns = s.rsplit("=", 1)[1].strip()
if cur and sec is not None and ns is not None:
    stamps.append((sec, ns))
pairs = len(stamps) - 1
dup = sum(1 for a, b in zip(stamps, stamps[1:]) if a == b)
if pairs < 100:
    print("fail,only %d updates were read" % len(stamps))
elif dup <= 0.01 * pairs:
    print("distinct,%d updates read; %d of %d consecutive pairs share a timestamp"
          % (len(stamps), dup, pairs))
else:
    print("repeated,%d updates read; %d of %d consecutive pairs share a timestamp"
          % (len(stamps), dup, pairs))
PY
)
    iop_row burst "$TMPL" pvxmonitor "${res%%,*}" "${res#*,}"
    printf '%s (%s)\n' "${res%%,*}" "${res#*,}"
    rm -f "$OUT/iop-burst.txt"
else
    iop_row burst "$TMPL" pvxmonitor fail "$STD_WHY"
    printf 'server did not start\n'
fi
std_down
fi
fi

# ======================================================== phase 11

if want 11; then
sect "11. the control: was it the same machine at the end as at the start"
note "Every cpu figure in this report is a time, not a count of cycles, so a"
note "processor that slows down makes identical work cost more cores. The"
note "head-to-head phase is safe from that by construction -- it runs both"
note "systems within two minutes of each other at every point -- but the two"
note "capacity ladders are hours apart, and a drift between them would show"
note "up as a difference between the systems with nothing to distinguish it."
note ""
note "So one rung of phase 2 is run again now, last, hours later: one core at"
note "$DRIFT_RATE Hz, chosen because it is far from saturation and its cost is"
note "therefore proportional to how fast this machine is. If it comes back"
note "unchanged, nothing in between drifted. This bounds thermal throttling,"
note "frequency scaling and anything else that arrived during the run with a"
note "measurement instead of an assumption."
printf '  one core, %s Hz, again  ' "$DRIFT_RATE"
if repeat mimus drift "$TMPL" 1 100000 "$DRIFT_RATE" 1; then
    printf 'ok\n'
else
    printf 'rejected -- drift cannot be ruled out\n'
fi
fi

fi   # the end of the measuring half; --report starts below

# ======================================================== report

sect "results"
python3 "$HERE/report.py" "$RAW" "$REJ" "$OUT" "$CPUMODEL" "$NPHYS" \
    "$IOC_PER_PROC" "$DRIFT_RATE" "$CLK"

# A rebuilt report changes nothing on disk: the run's own metadata and its
# list of files stay as the run left them.
[[ -n "$REPORT_DIR" ]] && exit 0

# Close run.json: what the run actually produced, so the metadata file can
# be read on its own without counting csv lines.
python3 - "$OUT/run.json" "$RAW" "$REJ" > /dev/null <<'PYEND'
import csv, json, sys, time
try:
    meta = json.load(open(sys.argv[1]))
except (OSError, ValueError):
    raise SystemExit(0)
def n(path):
    try:
        return sum(1 for _ in csv.DictReader(open(path)))
    except OSError:
        return None
meta["finished"] = time.strftime("%Y-%m-%dT%H:%M:%S%z")
meta["outcome"] = {"validated": n(sys.argv[2]), "rejected": n(sys.argv[3])}
json.dump(meta, open(sys.argv[1], "w"), indent=2, sort_keys=True)
PYEND

# The report as a file beside the data, rebuilt by the same code that just
# printed it, so what is published is what was read on screen.
# The colour codes the terminal used are stripped: in a file they are noise.
bash "$0" --report "$OUT" 2>&1 | sed 's/\x1b\[[0-9;]*m//g' > "$OUT/report.txt"
[[ ${PIPESTATUS[0]} -eq 0 ]] \
    || warn "the report could not be written to $OUT/report.txt"

# What a reader of the data needs and cannot get from the files themselves.
cat > "$OUT/README-data.md" <<EOF
# MIMUS against softIocPVX: raw data of one run

Written by bench.sh (sha256 $(sha256sum "$0" | cut -c1-16)) on
$(date -u +%Y-%m-%dT%H:%MZ). Every parameter of the run -- machine, kernel,
socket buffers, governor, software versions and binary hashes, repetitions,
window, echo -- is in run.json. report.txt is the report this data produces;
\`bench/bench.sh --report <this directory>\` rebuilds it from these files
alone.

## raw.csv -- one row per validated measurement

| column | meaning |
|---|---|
| phase | the step that measured it: mem, cap<N> (MIMUS ladder at N cores), scan, ioccap<N>, types, mixed, h2h_one, h2h_many, h2h_ioc, subs, soak, front, split, onechan, xcheck, timing, drift (the control) |
| system | mimus or softiocpvx |
| template | MIMUS template, or what the ioc database held |
| conns | consumer connections; on the ioc side, processes |
| pvs | channels subscribed |
| rate_hz, eff_hz | rate asked per channel, and the rate the server actually runs it at (MIMUS's wheel works in whole 1 ms ticks) |
| cores | physical cores the server was pinned to |
| rep | repetition |
| rss_kb | server memory at the end of the window, all processes: the proportional set size, which splits a shared page among the processes sharing it (VmRSS on a kernel without it) |
| server_cpu, client_cpu | cores used by the server and by the consumers over the window |
| window_s | length of the measurement window |
| bytes | bytes received over the window, all consumers |
| per_frame | bytes per update, so updates = bytes / per_frame |
| mode_share | share of updates at the modal frame size; low on mixed streams, where per_frame is a mean |
| drained | consumers whose rate had settled before the window opened |
| subscribed, subscribe_s | channels subscribed and the time it took |
| startup_s | from launching the server until it was ready for a client: listening for MIMUS, initialized for the ioc |
| active_s | seconds of the window in which anything arrived |
| srv_span_s | span over which the server's cpu was traced |

## rejected.csv

Every attempt that did not validate, with the reason. A point is retried;
one that never validated is absent from raw.csv, not averaged in.

## clients.csv

For every validated point and every consumer: the receive buffer the socket
ended with (rcvbuf, bytes, and rcv_mode: auto = kernel autotuning, fixed =
set), the number of reads in the window, bytes and window, client cores.

## stdclient.csv -- phase 13

The same points read by pvxmonitor, the PVXS monitor tool: server, the
pvRequest used (empty = default), channels, rate, connected and disconnected
channels, updates counted, window, seconds with any update, time of the last
update in the window, server and client cores, whether the rate settled
before the window, the channels whose subscription the server answered with
an error (failed: they deliver nothing, so they are not a slow client), and
the commonest of those error messages.

## timing.csv -- phase 14

Every interval between two consecutive updates of a channel, divided by the
period asked for (1.0 = exactly on time): count, quantiles P0.1 P1 P50 P99
P99.9, extremes, share within +-10%, and resyncs (times the consumer lost the
frame boundaries; zero in a clean run). Arrival is timed per read.

## interop.csv -- phase 15

pvxinfo, pvxget and pvxmonitor against every MIMUS template (ok or fail,
with the reason), the comparison of one channel's type description from
both servers, and whether the updates of a 10 MHz burst carry distinct
timestamps.

## machine.csv, mixed-db.csv, soak-trend.csv

The clock and temperature sampled every 10 s, the record counts of the mixed
ioc database, and the soak's memory and cpu over time.

## Other files

drain-*.json are the consumers' own outputs, srv-*.log MIMUS's logs (with its
own count of what it emitted), ioc-*.log softIocPVX's, trace-*.txt the
server cpu traces. SHA256SUMS covers every file here.
EOF

# shellcheck disable=SC2094  # find leaves SHA256SUMS out, so it is never read while written
( cd "$OUT" && find . -maxdepth 1 -type f ! -name SHA256SUMS -printf '%f\n' \
      | LC_ALL=C sort | xargs -d '\n' sha256sum > SHA256SUMS ) \
    || warn "the checksums could not be written"

sect "written"
say "  $OUT/run.json"
say "  $RAW"
say "  $REJ"
say "  $OUT/report.txt, README-data.md, SHA256SUMS"
