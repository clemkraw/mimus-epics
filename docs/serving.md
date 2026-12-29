# Serving

What `mimus serve` does beyond a steady stream: what it does with a client that cannot keep up or stops, irregular updates, alarm transitions, images and large arrays, writes and calls, and scenarios that stage the moments a consumer fails in. [Usage](usage.md) lists every option.

## Backpressure: three different questions

When the client under test cannot keep up, TCP would normally throttle the sender, which silently turns a throughput measurement into something else. A real IOC does not behave that way: its monitor queue overflows, it drops, and it keeps running at its scan rate. MIMUS makes the choice explicit:

- **`--backpressure block`**: MIMUS lets TCP throttle it. What it managed to send over the window *is* the client's real absorption capacity. This is the saturation measurement.
- **`--backpressure drop`**: MIMUS holds its nominal rate and discards what does not fit within `--high-water`, counting every discard, as intermediate values are lost when an IOC's monitor queue overflows. This is the loss-under-offered-load measurement.
- **`--backpressure ioc`**: MIMUS does what a PVXS IOC does with a client that falls behind, described below; `ioc-1.4` does what one did before PVXS 1.5.0. This is the measurement of what a consumer loses when it stalls in a facility, and of how long it takes to recover.

These answer different questions. Any published figure must state which mode produced it.

## A client that falls behind

A consumer does not only run slower than its load; it also stops: a garbage-collection pause, a saturated disk, a stopped process. What it loses then depends on what the IOC does, and PVXS 1.5.0 changed that.

**From PVXS 1.5.0, `--backpressure ioc`.** As the server code of PVXS 1.5.1 to 1.5.3 shows, once the IOC's send buffer for a client holds twice the socket's send buffer, whatever the client sends, each subscription keeps four updates, or the `queueSize` the client asked for, writing the newest over the last, until less than that waits. The client is not told: PVXS sends no overrun mask. A consumer that pauses loses intermediate updates as soon as the buffers between it and the IOC are full, and finds on its return what they held and the last few updates of each channel. A connection that sends nothing for the IOC's timeout, 40 s by default (PVXS scales `EPICS_PVA_CONN_TMO`, 30 by default, by 4/3), is closed.

**Before PVXS 1.5.0, `--backpressure ioc-1.4`.** The IOC did one of two things, as its server code in PVXS 1.4.1 shows:

- **The client sends nothing**, stopped or in a long pause. The IOC keeps what the client does not read in its send buffer, without limit, until the connection has been silent for its timeout. A client back within the timeout finds every update, in one burst; past it, the IOC closes the connection, and what it held is lost.
- **The client still sends**, an echo every 15 s or a pipeline acknowledgement, but reads less than it is sent. A message from it while the IOC's send buffer holds twice the socket's send buffer or more suspends the connection: the IOC stops reading from it, and each subscription keeps four updates, or the `queueSize` the client asked for, writing the newest over the last. Once what waits has drained to half that mark, one socket buffer, the IOC reads again and the subscriptions send what they hold.

Under both, a pipelined monitor out of credit under `--pipeline strict` queues in the same way. Where an IOC before 1.5.0 would run out of memory, MIMUS stops at `--high-water`, 256 MiB by default under these policies, and closes the connection. A `--conn-timeout-s` of 15 s or less also closes clients that are well, unless their own `EPICS_PVA_CONN_TMO` is lowered with it: a PVXS client sends an echo every half of it, 15 s at most.

MIMUS cannot stop the consumer itself; a phase of a scenario can, with a command as it starts and another as it ends (see [Scenarios](#scenarios)). [`scenarios/slow-client.toml`](../scenarios/slow-client.toml) stops it for 15 s, then for 50 s, either side of the timeout:

```bash
CONSUMER_PID=4242 mimus serve -p profile.json --pvs 100000 \
    --backpressure ioc --scenario scenarios/slow-client.toml
```

The report counts what a pause cost: the updates written over, the time the connections spent behind and the most one of them held, the connections closed for the timeout, and, after each phase with a command at its end, how long the connections took to catch up. From 500 channels at 200 Hz on one host, with `pvxmonitor` stopped for 5 s by a phase's commands, under `--backpressure ioc`:

```
written over               205483
suspensions                     1
behind                        4.5 s, holding 7.5 MiB at most
...
  phase                          start    length     offered     emitted   dropped      held  late closed   subscr.
  before                         0.0 s     4.0 s      400048      399700         0         0     1      0       500
  paused 5 s                     4.0 s     5.0 s      500013      294317         0         0     0      0       500
  after the pause                9.0 s     5.0 s      500088      483100         0         0     2      0       500
  after paused 5 s: 1 connection behind, caught up 0.52 s later
```

Once 7.5 MiB waited, twice the send buffer of a loopback socket, the subscriptions kept their last updates and wrote the others over: 205 483 of them, of which `pvxmonitor` learned nothing. On a network interface the socket's buffer, and so the mark, is far smaller. The same pause under `--backpressure ioc-1.4` wrote nothing over: `pvxmonitor` sent nothing while stopped, so the connection was never suspended, and MIMUS held the 15.7 MiB that piled up, then caught up 0.91 s after the pause.

Both policies were checked against `softIocPVX` itself, on one host: 1 000 counters at 10 Hz, read by a raw client stopped for 10 s, with `net.ipv4.tcp_wmem` capped at 256 KiB so that the mark is reached within the pause. PVXS 1.4.1 lost nothing, as `ioc-1.4` did. PVXS 1.5.3 wrote 76 021 updates over, and `ioc` 73 056. PVXS 1.5.1 wrote some 122 000 over: once the client resumed, it sent nothing for about 5 s more, a stall that 1.5.3 no longer shows and MIMUS does not reproduce.

## Irregular updates

A real IOC does not post every channel like a clock. A monitor with a deadband sends only when the value has moved far enough: a channel posts at its scan rate while its process moves, and not at all while it is still. A consumer fed only regular updates is spared the gaps, runs and uneven batches a facility puts on it, and its figures flatter it.

`--activity FRACTION:BURST` gives every channel that behavior. A channel is either active, and sends each update it is due, or quiet, and sends none. After each update it is due, an active channel falls quiet with probability `1/BURST`, and a quiet one wakes at the rate that keeps it active `FRACTION` of the time. Its bursts then last `BURST` updates on average, its silences `BURST × (1 − FRACTION) / FRACTION`, and it sends `FRACTION` of what its rate asks, which is the offered load MIMUS reports. The draws come from the channel's seed and the count of updates it was due, so the same channel goes through the same bursts and silences on every run.

What a quiet channel does not send is counted as `quiet`, not as a loss: an IOC would not have sent it either. Bursts asked for by a scenario send from every channel they select, quiet or not.

## Alarm transitions

An update that crosses an alarm limit carries more than the ordinary one: the alarm's severity, status and message, besides the value and the timestamp. An archiver that indexes alarms, or a display that colors them, takes a path the ordinary update never exercises.

Calibration learns these updates from the reference IOC. Besides the ordinary update of each type, it templates and checks, as **variants**, the other changed-sets the channels of that type sent; the catalogue's `MIM:ALM:*` channels cross their limits for that purpose (see the [catalogue README](../catalogue/README.md#from-catalogue-to-profile)). `mimus inspect` lists the variants under their template.

`--alarms N` sends the alarm variant N times per channel and per hour, on average, in place of an ordinary update, on every channel whose type has one. The transitions follow one another as the IOC sent them, a raise and later its clear, each with its own value, severity, status and message, and `pvxmonitor` shows them as it shows the IOC's. Which updates carry one comes from the channel's seed, so the same channels alarm at the same moments on every run. A profile calibrated before MIMUS learned variants has none, and `--alarms` says so.

## Images and large arrays

A consumer of a facility's cameras is loaded by bytes, not by updates: thirty frames a second of a megapixel at 8 bits are thirty megabytes. An NTNDArray also takes decode paths no scalar reaches: a union holding the pixels, arrays of structures for its dimensions and attributes, a variant union in each attribute, and a second stamp, `dataTimeStamp`, for when the frame was taken.

No EPICS base record produces one, so the catalogue adds a small reference server, `catalogue/ndarray/mimus-ndarray`, built with PVXS's own normative-type builders: two NTNDArray images and two waveforms of doubles, posting frames that differ as a camera's do. It is calibrated as an IOC is, into a profile of its own, at the frame size, pixel depth and waveform length it was started with (see the [catalogue README](../catalogue/README.md#images-and-large-waveforms-ndarray)):

```bash
make -C catalogue/ndarray        # against PVXS and EPICS base; see its Makefile
EPICS_PVAS_SERVER_PORT=5085 catalogue/ndarray/mimus-ndarray --width 1024 --height 1024 &
mimus calibrate -a 127.0.0.1:5085 -c catalogue/ndarray/channels.txt -o images.json \
    --catalogue catalogue/ndarray/mimus-ndarray.cpp \
    --pvxs-version <PVXS version> --epics-version <EPICS base version>
kill %1
```

Compared byte by byte, a frame of a megapixel would be a million one-byte fields. The type descriptor says where a value's arrays lie, and calibration keeps any array of `--array-from` bytes or more (4096) whole: one slot, replayed as observed, with the bytes around it analysed as before, so both stamps beside the pixels are still found and filled with the current time. A template carries the updates it was learned from, and `--sample-budget` (4 MiB) bounds how many: past it, a type keeps the first updates that fit, two at least, each still reproduced byte for byte. From that run:

```
  ntndarray_union                2 channels    31 updates  31 observations reproduced exactly, 0% of each message pinned to fixed bytes
      array of 1 MiB kept whole; replays the first 3 of 31 updates, 1 MiB each, within --sample-budget
  ntscalararray_f64a             2 channels    30 updates  30 observations reproduced exactly, 0% of each message pinned to fixed bytes
      array of 128 KiB kept whole
```

None of a frame is fixed bytes, so none is checked as fixed; all of it is checked against the frame it came from.

Served, each channel sends the frames kept in turn, each with the `uniqueId` recorded with it and both stamps current, its opening message included. The banner gives the offered load in bytes as well as in updates, and the report the throughput:

```bash
mimus serve -p images.json --pvs 8 --mix ntndarray_union --rate-hz 30 \
    --backpressure drop --high-water 8388608
# offered load 240 updates/s, about 251.7 MB/s, backpressure drop
```

Under `--backpressure drop`, `--high-water` is a connection's queue, counted in bytes: the default megabyte holds thousands of scalar updates and not one frame. A PVXS monitor queues four updates; MIMUS warns when the mark holds fewer than two of the largest type served, and gives the size that holds four.

Larger frames weigh on calibration and on the profile. Each channel retains up to 128 MiB of updates while it is observed: a channel of 8 MiB frames keeps fifteen, its opening message among them, and the criterion asks no more of it than the fourteen others. The profile carries two frames for the steady state and the opening frame of each channel, in hexadecimal: 75 MB for two channels of 2048 × 2048 frames at 16 bits.

A run serves one profile. To put a facility's scalars and its cameras in front of one consumer, run two, each on its own ports and with its own prefix, and give the consumer both search addresses:

```bash
mimus serve -p profile.json --pvs 100000 --rate-hz 1 &
mimus serve -p images.json --pvs 8 --rate-hz 10 --prefix CAM \
    --base-port 5175 --search-port 5176 --high-water 8388608 &
EPICS_PVA_AUTO_ADDR_LIST=NO EPICS_PVA_ADDR_LIST="127.0.0.1:5076 127.0.0.1:5176" \
    pvxget MIM:ntscalar_f64:0 CAM:ntndarray_union:0
```

## Writes and calls

Some clients write: an operator screen sets a setpoint and reads it back, a gateway forwards the puts of the screens behind it, an alarm handler acknowledges. MIMUS answers `PUT` and `RPC` as a PVXS IOC does, so those paths can be loaded too.

Under `--put apply`, the default, what a client writes under a channel's `value` is kept, and every later update, read and RPC reply of that channel carries it, on every connection of the run, in place of the recorded value. The channel's value stops moving, as a setpoint's does; the timestamp and the alarm are still replayed as recorded. MIMUS posts no update on a write: the channel's next update carries the value, as the next scan of a periodic record would, and a read right after the write returns it at once. A string or an array may change length, an enum takes its new index, and a write in the other byte order is read in it. A write that is not of the channel's type is answered with an error and changes nothing. What is written is kept in memory for the run, and never saved.

`--put accept` answers every write with success and changes nothing: the cheapest path for a write-heavy load, when what is written does not matter. `--put refuse` answers with an error, as an IOC whose channel refuses writes does.

Under `--rpc value`, the default, an RPC gets the channel's type and its whole value, whatever the request carried. MIMUS runs no service, but the RPC path of a client or a gateway gets replies of the type and size each channel has, written values included. `--rpc refuse` answers with an error.

The report counts the writes answered (`puts`), their bytes (`put_bytes`), the channels written to (`channels_written`) and the calls answered (`rpcs`). It gives no latency for them: MIMUS answers a request as soon as it reads it, before reading the next, so what a client waits for is the network and the updates queued ahead of the reply on the same connection, as on an IOC. That round trip is the client's to measure.

## Scenarios

Consumers seldom fail in steady state. They fail when thousands of channels change at the same instant, when an IOC restarts and every channel it served reconnects together, when a stalled IOC resumes, or when the load climbs past what they absorb. `--scenario` stages those moments against the same fleet, from a TOML file of phases played in order:

```toml
name = "IOC restart"

[start]
subscriptions = "all"    # play nothing until the consumer has subscribed to every channel
timeout = "10m"

[[phase]]
kind = "steady"
duration = "30s"

[[phase]]
kind = "restart"
iocs = [0]
down = "10s"             # gone for ten seconds...
duration = "90s"         # ...then eighty to come back

[[phase]]
kind = "steady"
duration = "30s"
```

| `kind` | Fields | What happens |
|---|---|---|
| `steady` | `duration` | The configured rates |
| `gain` | `duration`, `gain`, `iocs` | Every channel of the IOCs targeted at `gain` times its rate. `gain = { from = 1, to = 20 }` ramps over the phase; with `steps = 10` as well, it climbs in ten equal steps, each reported apart |
| `burst` | `share`, `iocs`, `duration` | When the phase starts, `share` of the subscribed channels (all by default) send one update each, all with the same timestamp, as in a beam dump. The same channels are picked on every run |
| `freeze` | `duration`, `iocs`, `resume` | The IOCs targeted send nothing; what falls due is counted as `held` and never sent. At the end, `resume = "burst"` (the default) sends every subscription its latest value at once, as a monitor queue does; `"silent"` carries on at the rates |
| `restart` | `down`, `duration`, `iocs` | The IOCs targeted close every connection, refuse new ones and answer no search for `down`, then come back on the same ports. The rest of `duration` (`down` by default) is left for the consumer to reconnect |

`iocs` is `"all"`, the default, or a list of indices. `label` names a phase in the report. Durations carry their unit: `500ms`, `60s`, `5m`, `1h`, `1m30s`. `repeat = 3` plays the phases three times. [`scenarios/`](../scenarios) holds a beam dump, an IOC restart, a freeze, a staircase to find a consumer's limit, a bad day that combines them, and a slow client.

Any phase can also run a command, through the shell, as it starts (`on_start`) and as it ends (`on_end`), to act where MIMUS cannot: stop the consumer and resume it, slow its disk, shape its network with `tc`. A staircase runs them at its first and last steps. The commands inherit MIMUS's environment, with `MIMUS_PHASE` and `MIMUS_CYCLE` set. MIMUS does not wait for them, reports at once one that fails, and records what each returned. After a phase with a command at its end, the report gives how many connections were behind and how long they took to catch up. A scenario file runs its commands with MIMUS's rights: play only files you trust.

Each phase starts from the configured rates, and what it changes lasts as long as it does. A raised rate is not a rebuilt wheel: every schedule is built at the highest gain of the scenario and thinned back to the gain of the moment, so a channel at three times its rate sends three evenly spread updates, not three at once. A file that cannot be played is refused before MIMUS listens, with the line and the phase at fault.

The report accounts for each phase apart, and for how the consumer came back from each restart. From a run of 1 000 channels at 10 Hz on two virtual IOCs, with `pvxmonitor` subscribed to all of them:

```
scenario readme (readme.toml)
  waited 1.4 s for 1000 subscriptions before the first phase
  phase                          start    length     offered     emitted   dropped      held  late closed   subscr.
  before                         0.0 s    10.0 s      100008      100015         0         0     0      0      1000
  burst 100%                    10.0 s     0.0 s        1308        1295         0         0     0      0      1000
  restart IOC 0                 10.0 s    12.0 s      109689      101580         0         0     0      1      1000
  freeze                        22.0 s     2.0 s        1307        1295         0     20005     0      0      1000
  after                         24.0 s     5.0 s       49696       49705         0         0     0      0      1000
  IOC 0 (restart IOC 0): reconnected 0.95 s after it came back; all 500 subscriptions back after 2.96 s
```

`offered` is what the phase asked for if every channel was subscribed throughout: the rates times the phase's gain, nothing from a frozen or a down IOC, plus the updates of its bursts. The restart's shortfall is the time `pvxmonitor` took to subscribe again to the 500 channels of IOC 0, and the line under the table measures it: the first connection came back 0.95 s after the IOC did, and the last subscription 2.96 s after. The JSON report holds the same, under `scenario`.

That time is mostly the consumer's own search schedule, and MIMUS sends no beacons. A PVXS client searches for a lost channel within a second, then waits one second longer after each search left unanswered, up to thirty; the first beacon of a server it had not heard, or of a restarted one under its new GUID, makes it search again for every channel it lacks within six seconds, at most once every 30 s. Against MIMUS, only the schedule finds a restarted IOC. On one host, with an IOC down for 10 s and `pvxmonitor` searching by UDP, the first update after the IOC came back took between 1 and 17 s over eight runs, against `softIocPVX` and against MIMUS alike, and 1.3 s in the one run where `softIocPVX`'s beacon reached `pvxmonitor`. Quote a recovery time with `down` and the consumer's search settings: it describes the consumer, and how long the IOC was gone.
