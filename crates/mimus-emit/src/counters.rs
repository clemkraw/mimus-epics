//! Emission accounting.
//!
//! MIMUS tracks how many updates it emits and how many it drops.
//! These counts let consumers verify end-to-end update delivery.
//! Without them, a zero-loss claim covers only the network boundary.
//!
//! Counters are plain and local to each emitter. Each virtual IOC
//! maintains its own counts, which are merged at the end of the run.
//! No atomic operations are needed on the hot path.

/// Emission totals for one emitter.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub struct Counters {
    /// Updates put in a connection's send buffer, opening messages
    /// included. Each reaches the socket, unless the connection closes
    /// first: see `unsent`.
    pub emitted: u64,
    /// Updates discarded because the consumer could not keep up.
    /// Always counted, never silently dropped.
    pub dropped_backpressure: u64,
    /// Bytes written, including headers.
    pub bytes: u64,
    /// Credit updates received from pipelined clients.
    pub pipeline_acks: u64,
    /// Updates withheld because a pipelined client had no available credit.
    /// Nonzero only under the strict policy. High values indicate that
    /// the consumer, rather than the emitter, is the bottleneck.
    pub flow_control_holds: u64,
    /// Times a session fell more than 16 ticks behind and skipped the rest
    /// instead of sending it late. What was skipped is never sent, so a
    /// nonzero value means the configured rate was not delivered in full.
    pub late_ticks: u64,
    /// Number of wheel steps taken, used as the denominator for reported rates.
    ///
    /// Needed to distinguish an incorrect wheel speed from an incorrect
    /// population. Both can produce the same update count but require
    /// different fixes.
    pub wheel_steps: u64,
    /// Updates a scenario held back: due while their virtual IOC was frozen,
    /// and never sent. An IOC that stops processing does not send late what
    /// it did not process, so these are not losses of the consumer's making.
    pub held: u64,
    /// Updates sent by a scenario's bursts, and by frozen IOCs resuming:
    /// a part of `emitted`, counted apart so a report can say which phase
    /// asked for them.
    pub burst: u64,
    /// Updates a channel was due but did not send because the activity model
    /// had it quiet, as a value that moved less than its deadband. Not a
    /// loss: an IOC would not have sent them either.
    pub quiet: u64,
    /// Updates that carried an alarm transition under `--alarms`: a part of
    /// `emitted`.
    pub alarms: u64,
    /// PUT requests answered: the writes themselves, not their INIT, and not
    /// the reads a client makes of the value it is about to write. Not
    /// updates: none of the counts above includes them.
    pub puts: u64,
    /// The bytes of those PUT requests, headers included: what the clients
    /// wrote, where `bytes` is what MIMUS sent.
    pub put_bytes: u64,
    /// RPC requests answered, INIT apart.
    pub rpcs: u64,
    /// Under `--backpressure ioc` and `ioc-1.4`: updates written over in a
    /// subscription's full queue, as a PVXS IOC writes the newest over the
    /// last it holds. Never sent, and the client is not told.
    pub squashed: u64,
    /// Under `--backpressure ioc` and `ioc-1.4`: updates still in a
    /// subscription's queue when the subscription stopped or the connection
    /// closed. Never sent.
    pub queued_at_close: u64,
    /// Updates still in a connection's send buffer when it closed: a part
    /// of `emitted` that never reached the socket.
    pub unsent: u64,
    /// Microseconds connections spent behind: holding updates the client's
    /// socket would not take yet, or queued while the connection was
    /// suspended. Summed over connections.
    pub behind_us: u64,
    /// Under `--backpressure ioc`: times a connection's send buffer reached
    /// the IOC's limit, and the connection stopped taking updates from its
    /// subscriptions. Under `ioc-1.4`: times it did so on a message from
    /// the client, and the connection stopped reading too.
    pub suspensions: u64,
}

impl Counters {
    /// Returns the total number of updates offered, including dropped updates.
    #[inline]
    pub fn offered(&self) -> u64 {
        self.emitted + self.dropped_backpressure
    }

    /// Returns the fraction of offered updates that reached the wire.
    ///
    /// Returns `None` if no updates were offered.
    pub fn delivery_ratio(&self) -> Option<f64> {
        let offered = self.offered();
        (offered > 0).then(|| self.emitted as f64 / offered as f64)
    }

    /// Returns the average number of bytes per emitted update.
    ///
    /// Returns `None` if no updates were emitted.
    pub fn bytes_per_event(&self) -> Option<f64> {
        (self.emitted > 0).then(|| self.bytes as f64 / self.emitted as f64)
    }

    /// Adds another emitter's counters to these totals.
    pub fn merge(&mut self, other: &Self) {
        self.emitted += other.emitted;
        self.dropped_backpressure += other.dropped_backpressure;
        self.bytes += other.bytes;
        self.late_ticks += other.late_ticks;
        self.wheel_steps += other.wheel_steps;
        self.pipeline_acks += other.pipeline_acks;
        self.flow_control_holds += other.flow_control_holds;
        self.held += other.held;
        self.burst += other.burst;
        self.quiet += other.quiet;
        self.alarms += other.alarms;
        self.puts += other.puts;
        self.put_bytes += other.put_bytes;
        self.rpcs += other.rpcs;
        self.squashed += other.squashed;
        self.queued_at_close += other.queued_at_close;
        self.unsent += other.unsent;
        self.behind_us += other.behind_us;
        self.suspensions += other.suspensions;
    }

    /// Returns what was counted between `earlier` and these totals.
    ///
    /// Both must come from the same counters, `earlier` first, as when a
    /// scenario takes a snapshot at each phase boundary. A count that went
    /// down, which those cannot, gives zero rather than wrapping around.
    pub fn since(&self, earlier: &Self) -> Self {
        Self {
            emitted: self.emitted.saturating_sub(earlier.emitted),
            dropped_backpressure: self
                .dropped_backpressure
                .saturating_sub(earlier.dropped_backpressure),
            bytes: self.bytes.saturating_sub(earlier.bytes),
            pipeline_acks: self.pipeline_acks.saturating_sub(earlier.pipeline_acks),
            flow_control_holds: self
                .flow_control_holds
                .saturating_sub(earlier.flow_control_holds),
            late_ticks: self.late_ticks.saturating_sub(earlier.late_ticks),
            wheel_steps: self.wheel_steps.saturating_sub(earlier.wheel_steps),
            held: self.held.saturating_sub(earlier.held),
            burst: self.burst.saturating_sub(earlier.burst),
            quiet: self.quiet.saturating_sub(earlier.quiet),
            alarms: self.alarms.saturating_sub(earlier.alarms),
            puts: self.puts.saturating_sub(earlier.puts),
            put_bytes: self.put_bytes.saturating_sub(earlier.put_bytes),
            rpcs: self.rpcs.saturating_sub(earlier.rpcs),
            squashed: self.squashed.saturating_sub(earlier.squashed),
            queued_at_close: self.queued_at_close.saturating_sub(earlier.queued_at_close),
            unsent: self.unsent.saturating_sub(earlier.unsent),
            behind_us: self.behind_us.saturating_sub(earlier.behind_us),
            suspensions: self.suspensions.saturating_sub(earlier.suspensions),
        }
    }
}

/// What to do when the consumer stops reading.
///
/// Each policy measures a different aspect of performance, so published
/// results must identify which one was used.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub enum Backpressure {
    /// Let TCP throttle the emitter. The achieved rate measures the
    /// consumer's actual absorption capacity.
    #[default]
    Block,
    /// Maintain the nominal rate and count updates that cannot be sent
    /// as dropped. Models an IOC monitor queue overflowing under load.
    Drop,
    /// Do what a PVXS IOC does, from PVXS 1.5.0 on. Once twice the
    /// socket's send buffer waits for a client, whether it reads or not,
    /// each of its subscriptions holds a few updates and writes the newest
    /// over the last, until less waits. A client that sends nothing for
    /// the connection timeout is closed.
    Ioc,
    /// Do what a PVXS IOC did before 1.5.0. What a client does not read is
    /// kept, with no limit, until the connection times out. A client still
    /// sending while too much waits for it suspends the connection: the IOC
    /// stops reading it, and each of its subscriptions holds a few updates
    /// and writes the newest over the last, until the client catches up.
    Ioc14,
}

impl Backpressure {
    /// Whether the policy does what a PVXS IOC does, of either version.
    pub fn is_ioc(self) -> bool {
        matches!(self, Self::Ioc | Self::Ioc14)
    }
}

impl std::fmt::Display for Backpressure {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(match self {
            Self::Block => "block",
            Self::Drop => "drop",
            Self::Ioc => "ioc",
            Self::Ioc14 => "ioc-1.4",
        })
    }
}

impl std::str::FromStr for Backpressure {
    type Err = String;
    fn from_str(s: &str) -> Result<Self, Self::Err> {
        match s {
            "block" => Ok(Self::Block),
            "drop" => Ok(Self::Drop),
            "ioc" => Ok(Self::Ioc),
            "ioc-1.4" => Ok(Self::Ioc14),
            other => Err(format!(
                "unknown backpressure policy {other:?}: block, drop, ioc or ioc-1.4"
            )),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_phase_counts_what_happened_since_its_start() {
        let start = Counters {
            emitted: 100,
            bytes: 4000,
            held: 7,
            ..Default::default()
        };
        let end = Counters {
            emitted: 250,
            bytes: 10_000,
            held: 7,
            late_ticks: 2,
            ..Default::default()
        };
        let phase = end.since(&start);
        assert_eq!(phase.emitted, 150);
        assert_eq!(phase.bytes, 6000);
        assert_eq!(phase.held, 0);
        assert_eq!(phase.late_ticks, 2);
        assert_eq!(
            start.since(&end).emitted,
            0,
            "saturates instead of wrapping"
        );
    }

    #[test]
    fn offered_is_emitted_plus_dropped() {
        let c = Counters {
            emitted: 990,
            dropped_backpressure: 10,
            ..Default::default()
        };
        assert_eq!(c.offered(), 1000);
        assert!((c.delivery_ratio().unwrap() - 0.99).abs() < 1e-9);
    }

    #[test]
    fn ratios_are_absent_rather_than_zero_when_nothing_ran() {
        let c = Counters::default();
        assert!(c.delivery_ratio().is_none());
        assert!(c.bytes_per_event().is_none());
    }

    #[test]
    fn bytes_per_event_reflects_the_wire() {
        let c = Counters {
            emitted: 100,
            bytes: 3600,
            ..Default::default()
        };
        assert_eq!(c.bytes_per_event().unwrap(), 36.0);
    }

    #[test]
    fn merging_sums_every_field() {
        let mut a = Counters {
            emitted: 1,
            dropped_backpressure: 2,
            bytes: 3,
            late_ticks: 4,
            wheel_steps: 40,
            pipeline_acks: 5,
            flow_control_holds: 6,
            held: 7,
            burst: 8,
            quiet: 9,
            alarms: 10,
            puts: 3,
            put_bytes: 12,
            rpcs: 1,
            squashed: 2,
            queued_at_close: 3,
            unsent: 4,
            behind_us: 5,
            suspensions: 6,
        };
        a.merge(&Counters {
            emitted: 10,
            dropped_backpressure: 20,
            bytes: 30,
            late_ticks: 40,
            wheel_steps: 400,
            pipeline_acks: 50,
            flow_control_holds: 60,
            held: 70,
            burst: 80,
            quiet: 90,
            alarms: 100,
            puts: 30,
            put_bytes: 120,
            rpcs: 10,
            squashed: 20,
            queued_at_close: 30,
            unsent: 40,
            behind_us: 50,
            suspensions: 60,
        });
        assert_eq!(
            a,
            Counters {
                emitted: 11,
                dropped_backpressure: 22,
                bytes: 33,
                late_ticks: 44,
                wheel_steps: 440,
                pipeline_acks: 55,
                flow_control_holds: 66,
                held: 77,
                burst: 88,
                quiet: 99,
                alarms: 110,
                puts: 33,
                put_bytes: 132,
                rpcs: 11,
                squashed: 22,
                queued_at_close: 33,
                unsent: 44,
                behind_us: 55,
                suspensions: 66,
            }
        );
    }

    #[test]
    fn backpressure_parses_every_way() {
        assert_eq!("block".parse(), Ok(Backpressure::Block));
        assert_eq!("drop".parse(), Ok(Backpressure::Drop));
        assert_eq!("ioc".parse(), Ok(Backpressure::Ioc));
        assert_eq!("ioc-1.4".parse(), Ok(Backpressure::Ioc14));
        assert!("wait".parse::<Backpressure>().is_err());
        assert_eq!(Backpressure::Drop.to_string(), "drop");
        assert_eq!(Backpressure::Ioc.to_string(), "ioc");
        assert_eq!(Backpressure::Ioc14.to_string(), "ioc-1.4");
        assert!(Backpressure::Ioc.is_ioc() && Backpressure::Ioc14.is_ioc());
        assert!(!Backpressure::Block.is_ioc() && !Backpressure::Drop.is_ioc());
    }
}
