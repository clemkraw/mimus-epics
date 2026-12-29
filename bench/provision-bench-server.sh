#!/usr/bin/env bash
# provision-bench-server.sh - prepares a blank Ubuntu 24.04 machine for the
# MIMUS v1.0.0 benchmark, the same way every time, and records what it did.
#
#   1. checks the machine: Ubuntu 24.04, x86_64, bare metal, one CPU socket,
#      IPv6, memory, disk
#   2. installs the packages the build and the bench need, from apt
#   3. builds EPICS base R7.0.8.1 and PVXS 1.5.3 from their git tags, against
#      the system libevent, in the paths the reference runs used
#   4. smoke test: a softIocPVX serves one PV that pvxget reads
#   5. clones mimus-epics at v1.0.0 and checks the commit
#   6. downloads the MIMUS v1.0.0 release, checks SHA256SUMS and the binary
#   7. installs the calibrated profile, checks its hash and that it was
#      calibrated against the PVXS and EPICS built here
#   8. sets the machine as the reference runs had it: governor performance,
#      boost and SMT on, the same socket buffers; pauses apt's timed jobs
#   9. writes machine-notes.txt: the machine, its software and every hash,
#      in a directory next to the repository, not inside the run directory
#  10. prints the command that starts the run
#
# Usage, from the machine's first login (a user with sudo, or root):
#   bash provision-bench-server.sh --offer EM-B130E-NVMe --zone fr-par-2 \
#        [--profile ~/profile.json] [--hwe] [--allow-vm]
#
#   --offer, --zone  what was rented and where, written in machine-notes.txt
#   --profile        the calibrated profile (default ~/profile.json)
#   --hwe            install the Ubuntu 24.04 hardware-enablement kernel (the
#                    7.0 series the reference runs used), then stop: reboot
#                    and run the script again
#   --allow-vm       go on in a virtual machine (its figures are not
#                    comparable with bare-metal ones)
#
# Every step can be run again: what is already done and checked is kept.
# A log of the whole run goes to ~/mimus-bench-notes/provision.log.
#
# PROVISION_TEST=1 is for testing this script on a machine that cannot run
# softIocPVX (no IPv6): it skips the IPv6 check and the smoke test, and only
# warns about too little memory.

# ok and warn always succeed, so "test && ok || warn" never runs both.
# shellcheck disable=SC2015,SC1091

set -euo pipefail

# ---- what the reference runs used ------------------------------------------
EPICS_TAG=R7.0.8.1
PVXS_TAG=1.5.3
BASE_DIR=/opt/epics/base-7.0.8.1
PVXS_DIR=/opt/epics/pvxs-1.5.3
PVXS_BIN=$PVXS_DIR/bin/linux-x86_64
MIMUS_REPO=https://github.com/clemkraw/mimus-epics.git
MIMUS_TAG=v1.0.0
MIMUS_COMMIT=db6a1e0b1d2ab60b6ecc7d5ab163e70402f1e22b
MIMUS_TARBALL=mimus-1.0.0-x86_64-linux.tar.gz
MIMUS_SHA256=eac05352bffa8b99c90f5ee68eb695633451527995b1d0eaf7f0a3608545b53e
MIMUS_DIR=/opt/mimus
MIMUS_BIN=$MIMUS_DIR/mimus-1.0.0-x86_64-linux/mimus
PROFILE_SHA16=5cec5eb7d5a1c366
REPO=$HOME/mimus-bench
NOTES=$HOME/mimus-bench-notes
# Socket buffers of the reference machine (Ubuntu's defaults are smaller).
RMEM_MAX=4194304
TCP_RMEM="4096 131072 33554432"
TCP_WMEM="4096 16384 4194304"

# ---- arguments ---------------------------------------------------------------
OFFER=""; ZONE=""; PROFILE_SRC=$HOME/profile.json; HWE=0; ALLOW_VM=0
while [[ $# -gt 0 ]]; do
    case $1 in
        --offer) OFFER=$2; shift 2 ;;
        --zone) ZONE=$2; shift 2 ;;
        --profile) PROFILE_SRC=$2; shift 2 ;;
        --hwe) HWE=1; shift ;;
        --allow-vm) ALLOW_VM=1; shift ;;
        -h|--help) awk 'NR > 1 && /^#/ {print; next} NR > 1 {exit}' "$0"; exit 0 ;;
        *) echo "unknown argument: $1 (see --help)" >&2; exit 2 ;;
    esac
done

mkdir -p "$NOTES"
exec > >(tee -a "$NOTES/provision.log") 2>&1
SUDO=""; [[ $EUID -ne 0 ]] && SUDO=sudo
T0=$(date +%s)
step() { printf '\n== %s\n' "$*"; }
ok()   { printf '   ok    %s\n' "$*"; }
warn() { printf '   WARN  %s\n' "$*"; }
die()  { printf '   FAIL  %s\n' "$*"; exit 1; }
# Any other command that fails stops the script, and says which one.
trap 'printf "   FAIL  line %s: %s\n" "$LINENO" "$BASH_COMMAND"' ERR
echo "provision-bench-server.sh, $(date -u '+%Y-%m-%d %H:%M:%S UTC')"

# ---- 1. the machine ------------------------------------------------------------
step "1. the machine"
. /etc/os-release
[[ "$ID" == ubuntu && "$VERSION_ID" == 24.04 ]] \
    || die "Ubuntu 24.04 is required (found $PRETTY_NAME): another release brings another python, gcc and libevent"
ok "$PRETTY_NAME"
[[ "$(uname -m)" == x86_64 ]] || die "x86_64 is required (found $(uname -m))"
VIRT=$(systemd-detect-virt 2>/dev/null || true); VIRT=${VIRT:-none}
if [[ "$VIRT" != none ]]; then
    [[ $ALLOW_VM -eq 1 ]] || die "this is a virtual machine ($VIRT): its figures are not comparable with bare-metal ones (--allow-vm to go on anyway)"
    warn "virtual machine ($VIRT), going on because of --allow-vm"
else
    ok "bare metal (systemd-detect-virt: none)"
fi
if [[ "${PROVISION_TEST:-0}" != 1 ]]; then
    [[ -e /proc/net/if_inet6 ]] || die "the kernel has no IPv6: softIocPVX cannot open its sockets"
    ok "IPv6 available"
fi
MEM_GB=$(awk '/^MemTotal:/ {printf "%d", $2/1048576}' /proc/meminfo)
if (( MEM_GB < 8 )); then
    [[ "${PROVISION_TEST:-0}" == 1 ]] && warn "${MEM_GB} GB of memory (PROVISION_TEST=1)" \
        || die "${MEM_GB} GB of memory: the bench needs about 6 GB for softIocPVX alone"
fi
(( MEM_GB >= 16 )) && ok "${MEM_GB} GB of memory" || warn "${MEM_GB} GB of memory: 16 GB or more is safer"
SOCKETS=$(lscpu -p=SOCKET | grep -v '^#' | sort -u | wc -l)
NODES=$(lscpu -p=NODE | grep -v '^#' | sort -u | wc -l)
# The bench places its processes by core, not by socket: on two sockets a
# server and its client can land on different ones and measure the link.
(( SOCKETS == 1 )) || die "$SOCKETS CPU sockets: the bench needs a single-socket machine"
(( NODES <= 1 )) && ok "one socket, one NUMA node" \
    || warn "$NODES NUMA nodes on one socket: memory latency differs between cores"
NPHYS=$(lscpu -p=CORE,SOCKET | grep -v '^#' | sort -u | wc -l)
NLOG=$(nproc --all)
ok "$(grep -m1 '^model name' /proc/cpuinfo | cut -d: -f2- | sed 's/^ *//'), $NPHYS cores, $NLOG threads"
[[ $NPHYS -eq 6 ]] || warn "$NPHYS physical cores: the bench's core rungs (1, 2, 4, all) will differ from the 6-core reference runs"
for d in "$HOME" /opt; do
    FREE=$(df -BG --output=avail "$d" | tail -1 | tr -dc 0-9)
    (( FREE >= 10 )) || die "only ${FREE} GB free on $d (10 GB needed)"
done
ok "disk space"
KREL=$(uname -r)
if [[ $HWE -eq 1 ]]; then
    step "installing the hardware-enablement kernel"
    $SUDO apt-get update -qq
    $SUDO env DEBIAN_FRONTEND=noninteractive apt-get install -y -q linux-generic-hwe-24.04
    echo
    echo "Installed. Reboot (sudo reboot), log in again and run the same command"
    echo "without --hwe; the kernel then in use is recorded."
    exit 0
fi
[[ "$KREL" == 7.0.* ]] && ok "kernel $KREL" \
    || warn "kernel $KREL: the reference runs used 7.0.0-44-generic (--hwe installs the 7.0 series)"

# ---- 2. packages -----------------------------------------------------------------
step "2. packages"
PKGS=(build-essential perl libreadline-dev libevent-dev git curl ca-certificates
      python3 zip unzip tmux util-linux procps dmidecode)
$SUDO apt-get update -qq
$SUDO env DEBIAN_FRONTEND=noninteractive apt-get install -y -q --no-install-recommends "${PKGS[@]}" > /dev/null
LIBEVENT=$(dpkg-query -W -f='${Version}' libevent-dev)
[[ "$LIBEVENT" == 2.1.12-stable* ]] || die "libevent-dev $LIBEVENT (2.1.12 expected)"
ok "${PKGS[*]}"
ok "libevent-dev $LIBEVENT, $(gcc --version | head -1), $(python3 --version)"

# ---- 3. EPICS base and PVXS ----------------------------------------------------
step "3. EPICS base $EPICS_TAG and PVXS $PVXS_TAG"
$SUDO mkdir -p /opt/epics "$MIMUS_DIR"
$SUDO chown "$(id -u):$(id -g)" /opt/epics "$MIMUS_DIR"
fetch_tag() {  # url tag dir
    if [[ ! -d "$3/.git" ]]; then
        git -c advice.detachedHead=false clone -q --depth 1 --branch "$2" "$1" "$3"
    fi
    [[ "$(git -C "$3" describe --tags --exact-match 2>/dev/null)" == "$2" ]] \
        || die "$3 is not at tag $2"
}
fetch_tag https://github.com/epics-base/epics-base.git "$EPICS_TAG" "$BASE_DIR"
if [[ ! -x "$BASE_DIR/bin/linux-x86_64/softIoc" ]]; then
    echo "   building EPICS base (a few minutes)"
    make -s -C "$BASE_DIR" -j"$NLOG" > "$NOTES/build-epics-base.log" 2>&1 \
        || { tail -20 "$NOTES/build-epics-base.log"; die "EPICS base did not build"; }
fi
ok "EPICS base $(git -C "$BASE_DIR" rev-parse --short HEAD)"
fetch_tag https://github.com/epics-base/pvxs.git "$PVXS_TAG" "$PVXS_DIR"
echo "EPICS_BASE=$BASE_DIR" > "$PVXS_DIR/configure/RELEASE.local"
if [[ ! -x "$PVXS_BIN/softIocPVX" ]]; then
    echo "   building PVXS (a few minutes)"
    make -s -C "$PVXS_DIR" -j"$NLOG" > "$NOTES/build-pvxs.log" 2>&1 \
        || { tail -20 "$NOTES/build-pvxs.log"; die "PVXS did not build"; }
fi
for b in softIocPVX pvxget pvxinfo pvxmonitor; do
    [[ -x "$PVXS_BIN/$b" ]] || die "$PVXS_BIN/$b is missing"
done
PVXS_V=$("$PVXS_BIN/pvxinfo" -V 2>&1 | tr '\n' ';' | sed 's/;$//')
ok "PVXS $(git -C "$PVXS_DIR" rev-parse --short HEAD): ${PVXS_V//;/, }"

# ---- 4. smoke test ---------------------------------------------------------------
step "4. smoke test"
if [[ "${PROVISION_TEST:-0}" == 1 ]]; then
    warn "skipped (PROVISION_TEST=1)"
else
    pgrep -x softIocPVX > /dev/null && die "a softIocPVX is already running; stop it first"
    SMK=$(mktemp -d)
    echo 'record(ao, "SMOKE:x") { field(VAL, "42") }' > "$SMK/smoke.db"
    EPICS_PVAS_INTF_ADDR_LIST=127.0.0.1 EPICS_PVAS_SERVER_PORT=5401 EPICS_PVAS_BROADCAST_PORT=5402 \
        "$PVXS_BIN/softIocPVX" -S -d "$SMK/smoke.db" > "$SMK/ioc.log" 2>&1 &
    SPID=$!
    sleep 3
    GOT=$(EPICS_PVA_NAME_SERVERS=127.0.0.1:5401 EPICS_PVA_AUTO_ADDR_LIST=NO EPICS_PVA_ADDR_LIST='' \
          timeout 10 "$PVXS_BIN/pvxget" -w 5 SMOKE:x 2>&1 || true)
    kill "$SPID" 2>/dev/null; wait "$SPID" 2>/dev/null || true
    echo "$GOT" | grep -qE 'value( double)? = 42' || { echo "$GOT"; cat "$SMK/ioc.log"; die "pvxget did not read SMOKE:x from softIocPVX"; }
    rm -rf "$SMK"
    ok "softIocPVX served SMOKE:x = 42 to pvxget"
fi

# ---- 5. the repository -----------------------------------------------------------
step "5. mimus-epics $MIMUS_TAG"
[[ -d "$REPO/.git" ]] || git clone -q "$MIMUS_REPO" "$REPO"
git -C "$REPO" fetch -q --tags
git -C "$REPO" -c advice.detachedHead=false checkout -q "$MIMUS_TAG"
[[ "$(git -C "$REPO" rev-parse HEAD)" == "$MIMUS_COMMIT" ]] \
    || die "$MIMUS_TAG is not $MIMUS_COMMIT here"
[[ -z "$(git -C "$REPO" status --porcelain --untracked-files=no)" ]] \
    || die "$REPO has local changes"
ok "$REPO at $MIMUS_TAG (${MIMUS_COMMIT:0:7}), clean"

# ---- 6. the MIMUS release --------------------------------------------------------
step "6. MIMUS release $MIMUS_TAG"
REL=https://github.com/clemkraw/mimus-epics/releases/download/$MIMUS_TAG
( cd "$MIMUS_DIR"
  [[ -f SHA256SUMS ]] || curl -fsSLO "$REL/SHA256SUMS"
  [[ -f "$MIMUS_TARBALL" ]] || curl -fsSLO "$REL/$MIMUS_TARBALL"
  sha256sum --ignore-missing --quiet -c SHA256SUMS || die "the archive does not match the release's SHA256SUMS"
  [[ -x "$MIMUS_BIN" ]] || tar xzf "$MIMUS_TARBALL" )
[[ "$(sha256sum "$MIMUS_BIN" | cut -d' ' -f1)" == "$MIMUS_SHA256" ]] \
    || die "$MIMUS_BIN is not the released binary"
ok "$("$MIMUS_BIN" --version), sha256 ${MIMUS_SHA256:0:16}"

# ---- 7. the profile ----------------------------------------------------------------
step "7. calibrated profile"
if [[ ! -f "$REPO/profile.json" ]]; then
    [[ -f "$PROFILE_SRC" ]] || die "no profile at $PROFILE_SRC: copy it there (scp profile.json ...) or give --profile"
    cp "$PROFILE_SRC" "$REPO/profile.json"
fi
P16=$(sha256sum "$REPO/profile.json" | cut -c1-16)
[[ "$P16" == "$PROFILE_SHA16" ]] || die "profile.json is $P16, not the reference profile $PROFILE_SHA16"
MATCH=$(python3 - "$REPO/profile.json" "$PVXS_V" <<'PY'
import json, re, sys
m = json.load(open(sys.argv[1])).get("manifest", {})
want = {"PVXS": m.get("pvxs_version", "?"), "EPICS": m.get("epics_base_version", "?")}
got = {k: (re.search(k + r" ([^\s;]+)", sys.argv[2]) or [None, "?"])[1] for k in want}
print(("same" if want == got else "differ") + " PVXS %(PVXS)s, EPICS %(EPICS)s" % want)
PY
)
[[ "$MATCH" == same* ]] || die "the profile was calibrated against ${MATCH#* }, not the PVXS and EPICS built here"
ok "$P16, calibrated against ${MATCH#same }, as built here"

# ---- 8. machine settings ------------------------------------------------------------
step "8. machine settings"
shopt -s nullglob
GOVS=(/sys/devices/system/cpu/cpu*/cpufreq/scaling_governor)
if [[ ${#GOVS[@]} -gt 0 ]]; then
    for g in "${GOVS[@]}"; do echo performance | $SUDO tee "$g" > /dev/null || true; done
    GOV=$(sort -u "${GOVS[@]}" | tr '\n' ' ' | sed 's/ $//')
    DRV=$(cat /sys/devices/system/cpu/cpu0/cpufreq/scaling_driver 2>/dev/null || echo '?')
    [[ "$GOV" == performance ]] && ok "governor performance (driver $DRV)" \
        || warn "governor reads '$GOV' (driver $DRV)"
else
    warn "no cpufreq interface: the governor cannot be set and is recorded as unknown"
fi
if [[ -e /sys/devices/system/cpu/cpufreq/boost ]]; then
    echo 1 | $SUDO tee /sys/devices/system/cpu/cpufreq/boost > /dev/null || true
fi
BOOSTS=(/sys/devices/system/cpu/cpufreq/policy*/boost)
for b in "${BOOSTS[@]}"; do echo 1 | $SUDO tee "$b" > /dev/null || true; done
BOOST=$(cat /sys/devices/system/cpu/cpufreq/boost 2>/dev/null || echo '?')
[[ "$BOOST" == 1 ]] && ok "boost on" || warn "boost reads '$BOOST' (the bench reads /sys/devices/system/cpu/cpufreq/boost)"
SMT=$(cat /sys/devices/system/cpu/smt/control 2>/dev/null || echo '?')
if [[ "$SMT" == off ]]; then echo on | $SUDO tee /sys/devices/system/cpu/smt/control > /dev/null || true; fi
SMT=$(cat /sys/devices/system/cpu/smt/control 2>/dev/null || echo '?')
[[ "$SMT" == on ]] && ok "SMT on" || warn "SMT reads '$SMT'"
printf 'net.core.rmem_max = %s\nnet.ipv4.tcp_rmem = %s\nnet.ipv4.tcp_wmem = %s\n' \
    "$RMEM_MAX" "$TCP_RMEM" "$TCP_WMEM" | $SUDO tee /etc/sysctl.d/90-mimus-bench.conf > /dev/null
$SUDO sysctl -q -p /etc/sysctl.d/90-mimus-bench.conf || warn "sysctl could not apply every value"
[[ "$(sysctl -n net.core.rmem_max)" == "$RMEM_MAX" ]] && ok "socket buffers as on the reference machine" \
    || warn "net.core.rmem_max reads $(sysctl -n net.core.rmem_max)"
for u in apt-daily.timer apt-daily-upgrade.timer unattended-upgrades.service; do
    $SUDO systemctl stop "$u" 2>/dev/null || true
done
command -v snap > /dev/null && { $SUDO snap refresh --hold=48h > /dev/null 2>&1 || true; }
ok "apt's timed jobs stopped until the next boot, snap refreshes held 48 h"
pgrep -x softIocPVX > /dev/null && warn "a softIocPVX is running" || ok "no softIocPVX running"

# ---- 9. machine-notes.txt -------------------------------------------------------
step "9. machine-notes.txt"
N=$NOTES/machine-notes.txt
{
    echo "# MIMUS benchmark machine, written by provision-bench-server.sh"
    echo "date:              $(date -u '+%Y-%m-%d %H:%M:%S UTC')"
    echo "offer:             ${OFFER:-not given}"
    echo "zone:              ${ZONE:-not given}"
    echo "os:                $PRETTY_NAME"
    echo "kernel:            $(uname -r)"
    echo "virtualization:    $VIRT"
    echo "cpu:               $(grep -m1 '^model name' /proc/cpuinfo | cut -d: -f2- | sed 's/^ *//')"
    echo "cores / threads:   $NPHYS / $NLOG"
    echo "memory:            $(awk '/^MemTotal:/ {print $2 " kB"}' /proc/meminfo)"
    echo "cpufreq driver:    $(cat /sys/devices/system/cpu/cpu0/cpufreq/scaling_driver 2>/dev/null || echo none)"
    echo "governor:          $( ((${#GOVS[@]})) && sort -u "${GOVS[@]}" | tr '\n' ' ' || echo unknown)"
    echo "boost / smt:       $BOOST / $SMT"
    echo "rmem_max:          $(sysctl -n net.core.rmem_max)"
    echo "tcp_rmem:          $(sysctl -n net.ipv4.tcp_rmem)"
    echo "tcp_wmem:          $(sysctl -n net.ipv4.tcp_wmem)"
    echo "lo mtu:            $(cat /sys/class/net/lo/mtu)"
    echo "open files:        $(ulimit -Sn) soft, $(ulimit -Hn) hard"
    echo "firewall rules:    $( ($SUDO nft list ruleset 2>/dev/null || true) | grep -c . || true) lines of nft ruleset"
    echo "gcc:               $(gcc --version | head -1)"
    echo "glibc:             $(ldd --version | head -1)"
    echo "python:            $(python3 --version)"
    echo "libevent-dev:      $LIBEVENT"
    echo "EPICS base:        $EPICS_TAG $(git -C "$BASE_DIR" rev-parse HEAD) in $BASE_DIR"
    echo "PVXS:              $PVXS_TAG $(git -C "$PVXS_DIR" rev-parse HEAD) in $PVXS_DIR"
    echo "pvxinfo -V:        ${PVXS_V//;/, }"
    echo "softIocPVX sha256: $(sha256sum "$PVXS_BIN/softIocPVX" | cut -d' ' -f1)"
    echo "mimus:             $("$MIMUS_BIN" --version), sha256 $MIMUS_SHA256"
    echo "mimus-epics:       $MIMUS_TAG $MIMUS_COMMIT in $REPO"
    echo "profile.json:      sha256 $(sha256sum "$REPO/profile.json" | cut -d' ' -f1)"
    echo
    echo "## lscpu"; lscpu
    echo; echo "## lscpu -e"; lscpu -e=CPU,CORE,SOCKET,NODE,ONLINE,MAXMHZ,MINMHZ 2>/dev/null || lscpu -e
    echo; echo "## free -m"; free -m
    echo; echo "## dmidecode (serial numbers and UUIDs removed)"
    $SUDO dmidecode -t bios -t system -t processor -t memory 2>/dev/null \
        | grep -v -i -E 'serial|uuid|asset tag|part number' || echo "dmidecode unavailable"
    echo; echo "## running services"
    { systemctl list-units --type=service --state=running --no-pager --no-legend 2>/dev/null || true; } | awk '{print $1}'
} > "$N"
ok "$N"

# ---- 10. the command --------------------------------------------------------------
step "10. ready ($(( ($(date +%s) - T0) / 60 )) min)"
cat <<EOF
Start the run in tmux, so that losing the SSH connection does not stop it:

  tmux new -s bench
  cd $REPO
  PVXS_BIN=$PVXS_BIN MIMUS_BIN=$MIMUS_BIN \\
    bench/bench.sh --profile profile.json --reps 5 2>&1 | tee $NOTES/bench-console.log

Detach with Ctrl-b then d; come back with: tmux attach -t bench
When it has finished:

  cd $REPO && zip -qr ~/mimus-bench-results.zip bench-*/ && zip -qj ~/mimus-bench-results.zip $NOTES/*

and, from your own computer: scp <user>@<server>:mimus-bench-results.zip .
EOF
