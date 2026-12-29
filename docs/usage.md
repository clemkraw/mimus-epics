# Usage

Every option of the four commands, examples, and how a client finds the virtual IOCs. The [README](../README.md) gives the overview and a [quick start](../README.md#quick-start); `mimus <command> --help` describes every option too.

## Commands

```
mimus calibrate     extract templates by observing a reference softIocPVX
mimus inspect       print what a profile contains, without serving it
mimus serve         serve a fleet of virtual IOCs from a profile
mimus demo-profile  write a hand-made profile for trying the server out
```

## `mimus calibrate`

| Option | Default | What it does |
|---|---|---|
| `-a, --addr` | `127.0.0.1:5075` | Reference IOC, `host:port` |
| `-c, --channels` | `catalogue/channels.txt` | Channels to observe, one per line |
| `-o, --out` | `profile.json` | Profile to write |
| `--catalogue` | - | Database the reference IOC loaded, recorded in the manifest so a profile can be traced to what produced it. Give it once per database |
| `--pvxs-version`, `--epics-version` | `unknown` | Versions of the reference IOC, recorded in the manifest |
| `--min-distinct` | `30` | Distinct bodies a moving channel must show, or as many as it can keep in the 128 MiB each channel retains, for a channel of large frames |
| `--settled-after` | `30` | Seconds without anything new before a channel counts as settled |
| `--deadline-s` | `600` | Overall limit |
| `--array-from` | `4096` | Arrays of at least this many bytes, such as an image, are kept whole: one slot, replayed as observed, rather than compared byte by byte (see [Images and large arrays](serving.md#images-and-large-arrays)) |
| `--sample-budget` | `4194304` | Bytes of recorded updates a template keeps for replay, at most. Past it, a type keeps the first updates that fit, two at least, and says so |
| `--allow-incomplete` | off | Write a profile even if the criterion was not met (development only). The profile is marked incomplete, and every command that loads it says so |
| `--debug` | off | Print what was seen, channel by channel |

`mimus calibrate` exits 0 with a profile written, 3 when the completeness criterion was not met (no profile is written), and 1 on any other error.

## `mimus inspect`

`mimus inspect profile.json` lists the templates with the number of channels assigned to each, their body size and whether it varies, how many of their updates they replay when `--sample-budget` kept only the first, and how much of the observed traffic the dominant changed-set covers. `mimus inspect a.json --diff b.json` compares two profiles. It exits nonzero when they come from the same environment (the same PVXS and EPICS base versions and catalogue checksums, all recorded at calibration) and still differ in their types or type descriptors; differences in shape are reported but expected, since which bytes are fixed depends on what moved while each profile was observed.

## `mimus serve`

**Population and load**

| Option | Default | What it does |
|---|---|---|
| `-p, --profile` | - | Profile produced by `mimus calibrate` |
| `--pvs` | `1000` | Total channels across the fleet |
| `--iocs` | `1` | Virtual IOCs, one listening port each. A consumer typically runs one task per connection, so this caps how far its work can spread across cores |
| `--rate-hz` | `1` | Updates per second per channel. Offered load is `pvs × rate` |
| `--rate-mix` | - | Several rates at once: `10:2,1:60,0.1:38` puts 2 % of channels at 10 Hz, 60 % at 1 Hz, 38 % at 0.1 Hz. Shares are relative. Overrides `--rate-hz` |
| `--alarms` | - | Alarm transitions per channel and per hour, on the channels whose type carries one: the transitions the reference IOC sent, learned by calibration and sent in place of an ordinary update (see [Alarm transitions](serving.md#alarm-transitions)) |
| `--activity` | every update sent | Channels post in bursts and fall silent in between, as behind a monitor deadband: `0.3:20` keeps each channel active 30 % of the time, in bursts of 20 updates on average (see [Irregular updates](serving.md#irregular-updates)) |
| `--mix` | every template, equal shares | Which templates to serve and in what proportion: `ntscalar_f64:3,ntscalar_i32:1` |
| `--layout` | `blocked` | `blocked` gives each IOC a contiguous range of channels, as a facility does; `round-robin` interleaves them, each IOC still getting every template and rate of the mix |
| `--prefix` | `MIM` | Prefix of the default names; a `--name-template` replaces it |
| `--name-template` | `{prefix}:{t}:{i}` | Name pattern. Tokens: `{i}` global index, `{ioc}` IOC index, `{n}` index within the IOC, `{t}` template; `{i:06}` pads. Real names run to 30 or 40 characters, which drives a consumer's memory for name maps |

**Network and discovery**

| Option | Default | What it does |
|---|---|---|
| `--bind` | `127.0.0.1` | Address of the TCP listeners |
| `--base-port` | `5075` | First TCP port; each IOC takes the next one. `0` lets the OS pick |
| `--search-port` | `5076` | UDP port on which searches are answered. `0` turns the responder off |
| `--search-bind` | `0.0.0.0` | Address the UDP responder listens on |

**Protocol behavior**

| Option | Default | What it does |
|---|---|---|
| `--backpressure` | `block` | `block` lets TCP throttle MIMUS; `drop` holds the nominal rate and counts what it discards; `ioc` does what a PVXS IOC does with a client that falls behind, and `ioc-1.4` what one did before PVXS 1.5.0 (see [Serving](serving.md#a-client-that-falls-behind)) |
| `--high-water` | `1048576`, `268435456` under `ioc` and `ioc-1.4` | Bytes allowed to queue per connection before `drop` discards: the stand-in for an IOC's monitor queue. Raise it for images: MIMUS warns when it holds fewer than two updates of the largest type served. Under `ioc` and `ioc-1.4`, the most a connection may hold before MIMUS closes it, which only `ioc-1.4` reaches |
| `--conn-timeout-s` | `40` | Under `ioc` and `ioc-1.4`: seconds a connection may go without a message from the client, or without the client taking anything waiting for it, before MIMUS closes it, as a PVXS server does. Under every policy, a connection not validated within it is closed |
| `--put` | `apply` | What a write does. `apply` keeps the value written, and the channel's later updates, reads and RPC replies carry it; `accept` answers and changes nothing; `refuse` answers with an error (see [Writes and calls](serving.md#writes-and-calls)) |
| `--rpc` | `value` | What an RPC gets. `value` answers with the channel's type and whole value, whatever the request; `refuse` answers with an error |
| `--pipeline` | `permissive` | `strict` withholds updates from a pipelined monitor with no credit left, as PVXS does: the credit starts at the client's queue size and grows with each acknowledgement. `permissive` only counts acknowledgements |
| `--always-full-descriptor` | off | Send the full type descriptor on every monitor, whatever the profile recorded |
| `--tick-us` | `1000` | Scheduler resolution, from 1 µs to 1 s; lower it for rates above a few hundred hertz |
| `--coalesce-us` | `0` | Hold updates back up to this long to write them in fewer, larger writes. Zero writes on every tick; a nonzero value adds latency a consumer will see in the timestamps |

**Faults and run control**

| Option | Default | What it does |
|---|---|---|
| `--drop-connections` | - | Close one live connection every N seconds without warning: the consumer must reconnect and re-subscribe every channel it had there. A PVXS client that finds MIMUS through `EPICS_PVA_NAME_SERVERS` can take several seconds to come back, so keep N well above that |
| `--scenario` | - | Play a scenario: phases of steady load, raised rates, bursts, freezes and IOC restarts, one after the other, each accounted apart. The run ends with the last phase (see [Scenarios](serving.md#scenarios)) |
| `--duration-s` | until interrupted | Stop after this many seconds. Ctrl-C or SIGTERM ends a timed run early too, and the report is still written |
| `--report` | - | Write the accounting report (JSON) here on exit |
| `--debug` | off | Print the first message of each shape, in hex, as it goes out |

## `mimus demo-profile`

| Option | Default | What it does |
|---|---|---|
| `-o, --out` | `demo.profile.json` | Profile to write |

`mimus demo-profile` writes a hand-made profile, to try the server out without a reference IOC. It is not a substitute for calibration: the profile is marked synthetic, and every command that loads it says so.

## Examples

```bash
# one million channels at 1 Hz across 20 virtual IOCs, with facility-like names
mimus serve -p profile.json --iocs 20 --pvs 1000000 --rate-hz 1 \
    --name-template 'SR:C{ioc:02}:DEV{n:05}:{t}'

# a realistic spread of scan rates, a single type, one hour, with a report
mimus serve -p profile.json --iocs 8 --pvs 200000 \
    --rate-mix 10:2,1:60,0.1:38 --mix ntscalar_f64 \
    --duration-s 3600 --report run.json

# loss under offered load instead of saturation
mimus serve -p profile.json --iocs 16 --pvs 500000 --rate-hz 7 --backpressure drop

# one connection dropped without warning every 30 s
mimus serve -p profile.json --iocs 10 --pvs 100000 --drop-connections 30

# an IOC restarts once the consumer has subscribed to everything
mimus serve -p profile.json --iocs 8 --pvs 200000 \
    --scenario scenarios/ioc-restart.toml --report restart.json
```

## Discovery

With the defaults, MIMUS answers UDP searches on port 5076 while its TCP listeners stay on the loopback. A client on the same host that searches by unicast (`EPICS_PVA_ADDR_LIST=127.0.0.1`) finds it. A client that broadcasts, or one on another host, is told to connect to an address where nothing listens; MIMUS warns about this at startup. Choose one of:

- **`--bind 0.0.0.0`**: the server is reachable from the network, and UDP discovery works for every client.
- **`--search-port 0`** and `EPICS_PVA_NAME_SERVERS` set to the addresses MIMUS prints: no UDP at all.

MIMUS shares UDP port 5076 with an IOC on the same host, as PVAccess servers do, and both stay discoverable; only the TCP port must differ from the IOC's 5075 (`--base-port`).

`pvxlist` finds MIMUS's virtual IOCs, but cannot list one IOC's channels (`pvxlist <server>`, `pvxlist -i`): that list comes from the `server` channel a PVXS server keeps, which MIMUS does not serve.
