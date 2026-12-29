# Accounting

MIMUS knows exactly what it put on the wire. On exit it prints a summary and, with `--report`, writes it as JSON. Abridged, from a 12-second run of 1 000 channels at 10 Hz on two virtual IOCs, with `pvxmonitor` subscribed to all of them:

```json
{
  "emitted": 115564,
  "dropped_backpressure": 0,
  "bytes": 4886624,
  "elapsed_s": 12.001793013,
  "offered_eps": 10000.0,
  "achieved_eps": 9628.894605566382,
  "late_ticks": 0,
  "flow_control_holds": 0,
  "pipeline_acks": 0,
  "sessions": 2,
  "sessions_dropped": 0,
  "subscriptions": 1000,
  "wheel_steps": 22914,
  "profile": { "pvxs_version": "1.4.1", "epics_base_version": "7.0.8.1", "templates": 26, "synthetic": false, "...": "..." },
  "run": { "iocs": 2, "pvs": 1000, "rate_mix": "10:1", "mix": "ntscalar_f64:1", "backpressure": "block", "...": "..." }
}
```

| Field | Meaning |
|---|---|
| `emitted` | Updates put in a connection's send buffer, opening messages included. All reach the socket but those counted in `unsent` |
| `sessions`, `sessions_dropped`, `sessions_closed_down` | Connections accepted over the run, those MIMUS closed under `--drop-connections`, and those closed because a scenario took their IOC down |
| `dropped_backpressure` | Updates discarded under `--backpressure drop`. Counted, never silent |
| `bytes` | Bytes written, headers included |
| `elapsed_s` | Seconds from the moment MIMUS is listening to the end of the run |
| `offered_eps` | The load the fleet offers: every channel's rate, summed, whether a client subscribed to it or not |
| `achieved_eps` | `emitted / elapsed_s`, over the whole run, including any time before the consumer subscribed |
| `offered_bytes_per_s`, `bytes_per_s` | The same two in bytes, headers included: what the fleet offers, each message at its longest, and `bytes / elapsed_s` |
| `subscriptions` | Monitors still open when the run ended |
| `late_ticks` | Times a connection fell more than 16 ticks behind. Up to 16 missed ticks are made up; beyond that the rest is skipped, never sent, so nonzero means the offered rate was not delivered in full, and any figure from the run must say so |
| `pipeline_acks`, `flow_control_holds` | Credit acknowledgements received from pipelined monitors, and updates withheld from one with no credit left (`--pipeline strict` only) |
| `wheel_steps` | Turns of the timing wheel, to tell a wheel turning at the wrong speed from a wrong population |
| `held`, `burst` | Under a scenario: updates that fell due while their IOC was frozen and were never sent, and updates sent by bursts and resumes, a part of `emitted` |
| `quiet` | Under `--activity`: updates due while the channel was quiet, and so not sent |
| `alarms` | Under `--alarms`: updates that carried an alarm transition, a part of `emitted` |
| `squashed`, `suspensions` | Under `--backpressure ioc` and `ioc-1.4`: updates written over in a subscription's full queue, never sent, and the times a connection began holding its subscriptions' updates |
| `queued_at_close`, `unsent` | Updates still queued for a subscription, and still in MIMUS's send buffer, when the subscription stopped or the connection closed: never sent. `unsent` is a part of `emitted` |
| `behind_s`, `backlog_peak_bytes` | Seconds connections spent holding what their client would not take yet, summed over connections, and the most one connection held |
| `sessions_timed_out`, `sessions_overflowed` | Under `--backpressure ioc` and `ioc-1.4`: connections closed for the timeout, and past `--high-water` |
| `puts`, `put_bytes`, `channels_written` | Writes answered (not their INIT, nor the reads a client makes of the value it is about to write over), their bytes as received, headers included, and the channels that hold a value written under `--put apply`. Requests, not updates: neither `emitted` nor `bytes` includes them |
| `rpcs` | Calls answered, INIT apart |
| `scenario` | The scenario played, phase by phase, with its restarts' recovery times, its commands' outcomes and how the connections caught up after them; `null` without one |
| `profile`, `run` | The manifest: what was served, and with which options |

`emitted` is what makes an end-to-end conservation check possible on the consumer side. Updates dropped under `--backpressure drop` never reached the wire, so they are not part of it; those still in a closing connection's send buffer are, and `unsent` counts them. For an archiver:

```
mimus.emitted - mimus.unsent == rows_stored + <every loss counter the client exposes>
```

Any residual is either a bug in the client or a missing counter in it, and both are worth knowing. A consumer that cannot close this equation is a consumer that loses data without noticing. On MIMUS's side, an update due on a subscribed channel is either emitted, dropped (`dropped_backpressure`), withheld from a pipelined monitor with no credit (`flow_control_holds`), held while a scenario froze its IOC (`held`), left unsent while its channel was quiet under `--activity` (`quiet`), written over in a full queue (`squashed`) or still queued when its subscription closed (`queued_at_close`); only the time skipped after a late tick is in none of these.
