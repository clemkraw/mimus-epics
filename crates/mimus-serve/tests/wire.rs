//! End-to-end tests over real sockets.
//!
//! The client lays out every message itself rather than through the
//! server's message code. If both sides shared the code that lays a message
//! out, the same mistake could appear in both and go undetected, and every
//! test would pass against a wire format real clients do not accept. It
//! does share the low-level codec (sizes, strings, headers) and the framer
//! with the server; those have their own unit tests.
//!
//! These tests show that MIMUS serves a peer that builds its messages
//! independently. Compatibility with PVXS itself is checked against the
//! PVXS tools: `pvxinfo`, `pvxget` and `pvxmonitor` read every template in
//! phase 15 of `bench.sh`.
use std::sync::Arc;
use std::time::Duration;

use bytes::BytesMut;
use mimus_emit::{Backpressure, RateMix};
use mimus_profile::{
    Assignment, DescriptorPolicy, Introspection, Manifest, Profile, ScalarType, SessionRules, Slot,
    SlotRole, SlotWidth, Template,
};
use mimus_serve::Dropper;
use mimus_serve::fleet::{Fleet, FleetSpec, Layout};
use mimus_serve::session::{Put, Rpc, Session, SessionConfig};
use mimus_wire::codec::{Reader, put_i16, put_i32, put_size, put_string};
use mimus_wire::header::{ByteOrder, Direction, Header, Segmentation};
use mimus_wire::{Frame, Framer, commands};
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::{TcpListener, TcpStream};

const LE: ByteOrder = ByteOrder::Little;
const MONITOR: u8 = 0x0D;

// ---------------------------------------------------------------- fixtures

fn template(name: &str, intro_tag: u8) -> Template {
    let mut t = Template::new(name, MONITOR);
    // Match the format stored by calibration: an OK status followed by
    // the descriptor. Omitting the status would shift the descriptor
    // offset and make the fixture inconsistent with real profiles.
    t.with_introspection(Introspection {
        full: vec![0xFF, 0xFD, intro_tag, 0x00, 0x80],
        id_only: Some(vec![0xFF, 0xFE, intro_tag, 0x00]),
    })
    .push_fixed(vec![0x03, 0x83, 0x01])
    .push_slot(
        Slot::new(1, SlotWidth::Fixed { bytes: 8 }).with_role(SlotRole::Value {
            scalar: ScalarType::F64,
        }),
    )
    .push_slot(Slot::new(2, SlotWidth::Fixed { bytes: 8 }).with_role(SlotRole::TimestampSeconds))
    .push_slot(Slot::new(3, SlotWidth::Fixed { bytes: 4 }).with_role(SlotRole::TimestampNanos));
    t.observations = 100;
    t
}

fn profile() -> Profile {
    let mut p = Profile::new(
        Manifest {
            pvxs_version: "1.4.2".into(),
            epics_base_version: "7.0.8".into(),
            catalogue_checksum: "d".repeat(64),
            host: "test".into(),
            captured_at: "2026-08-15T00:00:00Z".into(),
            mimus_version: "0.1.0".into(),
            study_duration_s: 1.0,
            pvs_observed: 2,
            synthetic: false,
            incomplete: false,
        },
        SessionRules::default(),
    );
    p.templates.push(template("dbl", 1));
    p.templates.push(template("int", 2));
    p.assignments = vec![
        Assignment {
            pv: "A".into(),
            template: "dbl".into(),
        },
        Assignment {
            pv: "B".into(),
            template: "int".into(),
        },
    ];
    p
}

fn fleet(pvs: u32, iocs: u16) -> Arc<Fleet> {
    let p = profile();
    let spec = FleetSpec {
        iocs,
        pvs,
        layout: Layout::Blocked,
        mix: vec![("dbl".into(), 1), ("int".into(), 1)],
        rate_mix: mimus_emit::RateMix::uniform(1.0),
        names: mimus_serve::NameTemplate::default_pattern("MIM"),
    };
    Arc::new(Fleet::build(&p, &spec).unwrap())
}

/// Starts a session on an ephemeral port and returns its socket address.
async fn start(fleet: Arc<Fleet>, cfg: SessionConfig) -> std::net::SocketAddr {
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let addr = listener.local_addr().unwrap();
    let mut cfg = cfg;
    cfg.port = addr.port();
    tokio::spawn(async move {
        let (stream, _) = listener.accept().await.unwrap();
        let session = Session::new(cfg, fleet).unwrap();
        session.run(stream).await;
    });
    addr
}

fn fast_config() -> SessionConfig {
    SessionConfig {
        // Use a 50 Hz update rate with a 1 ms tick. Tests finish quickly
        // while the scheduler still has enough buckets to exercise its wheel.
        rate_mix: RateMix::uniform(50.0),
        tick_us: 1000,
        ..Default::default()
    }
}

// ------------------------------------------------------------- test client

/// A minimal PVA client implemented independently of the server.
struct Client {
    stream: TcpStream,
    framer: Framer,
    inbox: BytesMut,
    next_id: i32,
}

impl Client {
    async fn connect(addr: std::net::SocketAddr) -> Self {
        let stream = TcpStream::connect(addr).await.unwrap();
        stream.set_nodelay(true).unwrap();
        Self {
            stream,
            framer: Framer::new(),
            inbox: BytesMut::with_capacity(64 * 1024),
            next_id: 1,
        }
    }

    fn id(&mut self) -> i32 {
        let id = self.next_id;
        self.next_id += 1;
        id
    }

    async fn send(&mut self, command: u8, payload: &[u8]) {
        let hdr = Header::application(
            command,
            payload.len() as i32,
            LE,
            Direction::FromClient,
            Segmentation::None,
        );
        self.stream.write_all(&hdr.encode()).await.unwrap();
        self.stream.write_all(payload).await.unwrap();
    }

    /// Reads the next complete frame, or returns `None` if the deadline
    /// expires or the connection encounters an error.
    async fn recv(&mut self, within: Duration) -> Option<Frame> {
        let deadline = tokio::time::Instant::now() + within;
        loop {
            if let Ok(Some(frame)) = self.framer.next_frame(&mut self.inbox) {
                return Some(frame);
            }
            let read = tokio::time::timeout_at(deadline, self.stream.read_buf(&mut self.inbox));
            match read.await {
                Ok(Ok(0)) | Err(_) => return None,
                Ok(Ok(_)) => continue,
                Ok(Err(_)) => return None,
            }
        }
    }

    /// Reads until an application frame with the requested command arrives,
    /// or the deadline expires.
    async fn recv_command(&mut self, command: u8, within: Duration) -> Option<Frame> {
        let deadline = tokio::time::Instant::now() + within;
        loop {
            let left = deadline.saturating_duration_since(tokio::time::Instant::now());
            if left.is_zero() {
                return None;
            }
            let frame = self.recv(left).await?;
            if frame.header.is_application() && frame.command() == command {
                return Some(frame);
            }
        }
    }

    /// Performs the byte-order exchange and connection-validation handshake.
    async fn handshake(&mut self) {
        let marker = self.recv(Duration::from_secs(2)).await.expect("byte order");
        assert!(marker.is_control());
        assert_eq!(marker.header.command, commands::CTRL_SET_BYTE_ORDER);
        assert_eq!(
            marker.header.direction(),
            Direction::FromServer,
            "the server must mark its own messages"
        );

        let validation = self
            .recv_command(commands::CONNECTION_VALIDATION, Duration::from_secs(2))
            .await
            .expect("validation");
        let mut r = Reader::new(&validation.payload, LE);
        assert!(r.i32().unwrap() > 0, "buffer size");
        let _registry = r.i16().unwrap();
        assert_eq!(r.size().unwrap().or_empty(), 1);
        assert_eq!(r.string().unwrap(), "anonymous");

        let mut p = Vec::new();
        put_i32(&mut p, 32768, LE);
        put_i16(&mut p, 1024, LE);
        put_i16(&mut p, 0, LE);
        put_string(&mut p, "anonymous", LE);
        // The null type code represents absent authentication data.
        //
        // This independently implemented client is intended to catch
        // disagreements between the two sides, but it cannot catch a mistake
        // they share. Both implementations omitted this byte and therefore
        // agreed with each other, while PVXS rejected the connection.
        // Only comparison with the reference implementation can establish
        // compatibility with the actual protocol.
        p.push(0xFF);
        self.send(commands::CONNECTION_VALIDATION, &p).await;

        let validated = self
            .recv_command(commands::CONNECTION_VALIDATED, Duration::from_secs(2))
            .await
            .expect("validated");
        assert_eq!(validated.payload[0], 0xFF, "OK status");
    }

    /// Searches as a PVXS client does for channels: by unicast, asking for
    /// no reply to a miss.
    async fn search(&mut self, names: &[&str]) -> Vec<i32> {
        self.search_with(0x80, names)
            .await
            .map(|(_, found)| found)
            .unwrap_or_default()
    }

    /// Searches with the given flags, and returns the reply's found flag
    /// and the channels found, if a reply comes.
    async fn search_with(&mut self, flags: u8, names: &[&str]) -> Option<(u8, Vec<i32>)> {
        let mut p = Vec::new();
        put_i32(&mut p, 42, LE);
        p.push(flags);
        p.extend_from_slice(&[0, 0, 0]);
        p.extend_from_slice(&[0u8; 16]);
        p.extend_from_slice(&0u16.to_le_bytes());
        put_size(&mut p, 1, LE);
        put_string(&mut p, "tcp", LE);
        put_i16(&mut p, names.len() as i16, LE);
        let mut ids = Vec::new();
        for name in names {
            let id = self.id();
            ids.push(id);
            put_i32(&mut p, id, LE);
            put_string(&mut p, name, LE);
        }
        self.send(commands::SEARCH, &p).await;

        let frame = self
            .recv_command(commands::SEARCH_RESPONSE, Duration::from_millis(500))
            .await?;
        let mut r = Reader::new(&frame.payload, LE);
        r.skip(mimus_wire::GUID_LEN).unwrap();
        assert_eq!(r.i32().unwrap(), 42, "sequence id echoed");
        r.skip(16).unwrap();
        let _port = r.u16().unwrap();
        assert_eq!(r.string().unwrap(), "tcp");
        let found = r.u8().unwrap();
        let n = r.i16().unwrap();
        let ids: Vec<i32> = (0..n).map(|_| r.i32().unwrap()).collect();
        assert_eq!(
            found,
            u8::from(!ids.is_empty()),
            "the found flag says whether any was"
        );
        Some((found, ids))
    }

    /// Opens a channel and returns its server-assigned channel ID.
    ///
    /// Returns `None` if the server does not reply before the timeout.
    async fn create_channel(&mut self, name: &str) -> Option<i32> {
        let cid = self.id();
        let mut p = Vec::new();
        put_i16(&mut p, 1, LE);
        put_i32(&mut p, cid, LE);
        put_string(&mut p, name, LE);
        self.send(commands::CREATE_CHANNEL, &p).await;

        let frame = self
            .recv_command(commands::CREATE_CHANNEL, Duration::from_millis(500))
            .await?;
        let mut r = Reader::new(&frame.payload, LE);
        assert_eq!(r.i32().unwrap(), cid, "client channel id echoed");
        let server_cid = r.i32().unwrap();
        assert_eq!(r.u8().unwrap(), 0xFF, "OK status");
        Some(server_cid)
    }

    /// Sends a monitor INIT request and returns its request ID and descriptor.
    async fn monitor_init(&mut self, server_cid: i32) -> (i32, Vec<u8>) {
        let request_id = self.id();
        let mut p = Vec::new();
        put_i32(&mut p, server_cid, LE);
        put_i32(&mut p, request_id, LE);
        p.push(commands::monitor::INIT);
        p.push(0xFF); // empty pvRequest
        self.send(commands::MONITOR, &p).await;

        // Monitors started earlier may already be sending updates on this
        // connection. The INIT reply is therefore not necessarily the next
        // MONITOR frame, so filter by request ID and sub-command.
        let deadline = tokio::time::Instant::now() + Duration::from_millis(500);
        loop {
            let left = deadline.saturating_duration_since(tokio::time::Instant::now());
            assert!(!left.is_zero(), "no monitor init reply for {request_id}");
            let Some(frame) = self.recv_command(commands::MONITOR, left).await else {
                panic!("connection closed before the init reply");
            };
            let mut r = Reader::new(&frame.payload, LE);
            if r.i32().unwrap() != request_id {
                continue;
            }
            if r.u8().unwrap() & commands::monitor::INIT == 0 {
                continue;
            }
            return (request_id, r.rest().to_vec());
        }
    }

    /// Starts a subscription.
    ///
    /// The sub-command is `0x44`, with both state bits set. A bare `0x04`
    /// means stop, not start. A permissive server may accept it as a start,
    /// allowing this mistake to go unnoticed until a real PVXS server
    /// rejected every subscription opened by MIMUS.
    async fn monitor_start(&mut self, server_cid: i32, request_id: i32) {
        self.monitor_start_with(server_cid, request_id, commands::monitor::START)
            .await;
    }

    /// Opens a pipelined monitor the way a PVXS client does: INIT with the
    /// pipeline bit, the pvRequest, then the queue size as first credit.
    /// The START that follows is an ordinary one.
    async fn monitor_init_pipelined(&mut self, server_cid: i32, queue_size: i32) -> i32 {
        let request_id = self.id();
        let mut p = Vec::new();
        put_i32(&mut p, server_cid, LE);
        put_i32(&mut p, request_id, LE);
        p.push(commands::monitor::INIT | commands::monitor::PIPELINE);
        p.push(0xFF); // empty pvRequest
        put_i32(&mut p, queue_size, LE);
        self.send(commands::MONITOR, &p).await;
        let frame = self
            .recv_command(commands::MONITOR, Duration::from_millis(500))
            .await
            .expect("monitor init reply");
        let mut r = Reader::new(&frame.payload, LE);
        assert_eq!(r.i32().unwrap(), request_id);
        request_id
    }

    /// Returns credit to a pipelined monitor, optionally with a state change
    /// in the same message, which PVXS accepts.
    async fn monitor_ack(&mut self, server_cid: i32, request_id: i32, state: u8, free: i32) {
        let mut p = Vec::new();
        put_i32(&mut p, server_cid, LE);
        put_i32(&mut p, request_id, LE);
        p.push(commands::monitor::PIPELINE | state);
        put_i32(&mut p, free, LE);
        self.send(commands::MONITOR, &p).await;
    }

    async fn monitor_start_with(&mut self, server_cid: i32, request_id: i32, sub: u8) {
        let mut p = Vec::new();
        put_i32(&mut p, server_cid, LE);
        put_i32(&mut p, request_id, LE);
        p.push(sub);
        self.send(commands::MONITOR, &p).await;
    }

    /// Collects up to `n` steady-state monitor updates for the given request ID
    /// before the deadline expires.
    async fn collect_updates(
        &mut self,
        request_id: i32,
        n: usize,
        within: Duration,
    ) -> Vec<Vec<u8>> {
        let deadline = tokio::time::Instant::now() + within;
        let mut out = Vec::with_capacity(n);
        while out.len() < n {
            let left = deadline.saturating_duration_since(tokio::time::Instant::now());
            if left.is_zero() {
                break;
            }
            let Some(frame) = self.recv_command(commands::MONITOR, left).await else {
                break;
            };
            let mut r = Reader::new(&frame.payload, LE);
            if r.i32().unwrap() != request_id {
                continue;
            }
            let sub = r.u8().unwrap();
            if sub & commands::monitor::INIT != 0 {
                continue;
            }
            out.push(r.rest().to_vec());
        }
        out
    }

    async fn subscribe(&mut self, name: &str) -> (i32, Vec<u8>) {
        let cid = self.create_channel(name).await.expect("channel");
        let (request_id, intro) = self.monitor_init(cid).await;
        self.monitor_start(cid, request_id).await;
        (request_id, intro)
    }
}

// -------------------------------------------------------------------- tests

#[tokio::test]
async fn a_client_can_handshake() {
    let addr = start(fleet(10, 1), fast_config()).await;
    let mut c = Client::connect(addr).await;
    c.handshake().await;
}

#[tokio::test]
async fn search_finds_channels_that_exist() {
    let f = fleet(10, 1);
    let name = f.names[3].clone();
    let addr = start(Arc::clone(&f), fast_config()).await;
    let mut c = Client::connect(addr).await;
    c.handshake().await;
    assert_eq!(c.search(&[&name]).await.len(), 1);
}

#[tokio::test]
async fn search_stays_silent_for_channels_that_do_not() {
    // Replying to every search miss would turn a single broadcast round
    // into a flood of unnecessary responses.
    let addr = start(fleet(10, 1), fast_config()).await;
    let mut c = Client::connect(addr).await;
    c.handshake().await;
    assert!(c.search(&["NO:SUCH:PV"]).await.is_empty());
}

/// Reads until the server closes, for `within` at most: true if it closed.
/// For a peer that has not validated, so has no [`Client`].
async fn raw_closed_within(stream: &mut TcpStream, within: Duration) -> bool {
    let mut buf = [0u8; 4096];
    let until = tokio::time::Instant::now() + within;
    loop {
        match tokio::time::timeout_at(until, stream.read(&mut buf)).await {
            Ok(Ok(0)) | Ok(Err(_)) => return true,
            Ok(Ok(_)) => {}
            Err(_) => return false,
        }
    }
}

#[tokio::test]
async fn a_peer_that_never_validates_is_closed_after_the_connection_timeout() {
    let cfg = SessionConfig {
        conn_timeout: Duration::from_millis(300),
        ..fast_config()
    };
    let addr = start(fleet(10, 1), cfg).await;
    let mut stream = TcpStream::connect(addr).await.unwrap();
    assert!(raw_closed_within(&mut stream, Duration::from_secs(5)).await);
}

#[tokio::test]
async fn a_peer_that_never_validates_is_closed_when_the_run_ends() {
    let (end, end_rx) = tokio::sync::watch::channel(false);
    let cfg = SessionConfig {
        run_end: Some(end_rx),
        ..fast_config()
    };
    let addr = start(fleet(10, 1), cfg).await;
    let mut stream = TcpStream::connect(addr).await.unwrap();
    assert!(!raw_closed_within(&mut stream, Duration::from_millis(300)).await);
    end.send(true).unwrap();
    assert!(raw_closed_within(&mut stream, Duration::from_secs(5)).await);
}

#[tokio::test]
async fn requests_sent_with_the_validation_are_answered() {
    // A client may send its first requests in the same packet as its
    // validation. The session read them with it, and then waited for more
    // bytes before looking at them: a client waiting for the replies waited
    // for ever.
    let f = fleet(10, 1);
    let addr = start(Arc::clone(&f), fast_config()).await;
    let mut c = Client::connect(addr).await;
    c.recv_command(commands::CONNECTION_VALIDATION, Duration::from_secs(2))
        .await
        .expect("validation");
    let frame = |command: u8, payload: &[u8]| {
        let h = Header::application(
            command,
            payload.len() as i32,
            LE,
            Direction::FromClient,
            Segmentation::None,
        );
        let mut b = h.encode().to_vec();
        b.extend_from_slice(payload);
        b
    };
    let mut validation = Vec::new();
    put_i32(&mut validation, 32768, LE);
    put_i16(&mut validation, 1024, LE);
    put_i16(&mut validation, 0, LE);
    put_string(&mut validation, "anonymous", LE);
    validation.push(0xFF);
    let mut create = Vec::new();
    put_i16(&mut create, 1, LE);
    put_i32(&mut create, 7, LE);
    put_string(&mut create, &f.names[0], LE);
    let mut packet = frame(commands::CONNECTION_VALIDATION, &validation);
    packet.extend(frame(commands::CREATE_CHANNEL, &create));
    packet.extend(frame(commands::ECHO, b"too"));
    c.stream.write_all(&packet).await.unwrap();
    let created = c
        .recv_command(commands::CREATE_CHANNEL, Duration::from_secs(2))
        .await
        .expect("the channel, created without a further message");
    assert_eq!(
        i32::from_le_bytes(created.payload[..4].try_into().unwrap()),
        7
    );
    assert!(
        c.recv_command(commands::ECHO, Duration::from_secs(2))
            .await
            .is_some()
    );
}

#[tokio::test]
async fn a_search_that_requires_a_reply_gets_one_even_when_it_finds_nothing() {
    // `pvxlist` finds servers with a search that names no channel and asks
    // for a reply: PVXS answers it, found or not.
    let f = fleet(10, 1);
    let addr = start(Arc::clone(&f), fast_config()).await;
    let mut c = Client::connect(addr).await;
    c.handshake().await;
    assert_eq!(c.search_with(0x81, &[]).await, Some((0, vec![])));
    assert_eq!(
        c.search_with(0x81, &["NO:SUCH:PV"]).await,
        Some((0, vec![]))
    );
    let found = c.search_with(0x81, &[&f.names[0]]).await.unwrap();
    assert_eq!((found.0, found.1.len()), (1, 1));
    assert_eq!(c.search_with(0x80, &["NO:SUCH:PV"]).await, None);
}

#[tokio::test]
async fn an_ioc_does_not_claim_another_ioc_s_channels() {
    // Each virtual IOC must answer only for its own channels. If every
    // IOC claimed every channel, multi-round client searches would always
    // succeed in the first round, leaving later search rounds untested.
    let f = fleet(100, 4);
    let mine = f.names[0].clone();
    let theirs = f.names[99].clone();
    assert_ne!(f.instances[0].ioc, f.instances[99].ioc);

    let mut cfg = fast_config();
    cfg.ioc = 0;
    let addr = start(Arc::clone(&f), cfg).await;
    let mut c = Client::connect(addr).await;
    c.handshake().await;

    assert_eq!(c.search(&[&mine]).await.len(), 1);
    assert!(c.search(&[&theirs]).await.is_empty());
}

#[tokio::test]
async fn a_channel_can_be_opened_and_monitored() {
    let f = fleet(10, 1);
    let name = f.names[0].clone();
    let addr = start(Arc::clone(&f), fast_config()).await;
    let mut c = Client::connect(addr).await;
    c.handshake().await;

    let (request_id, intro) = c.subscribe(&name).await;
    assert!(!intro.is_empty(), "init must carry a type descriptor");
    assert_eq!(intro[0], 0xFF, "an OK status comes first");
    assert_eq!(intro[1], 0xFD, "first channel gets the full descriptor");

    let updates = c
        .collect_updates(request_id, 3, Duration::from_secs(3))
        .await;
    assert_eq!(updates.len(), 3, "expected three updates");
}

#[tokio::test]
async fn updates_carry_changing_values() {
    // Repeating an identical frame could allow consumer-side
    // deduplication to hide a throughput problem. Verify that successive
    // updates contain changing values while retaining a fixed length.
    let f = fleet(10, 1);
    let name = f.names[0].clone();
    let addr = start(Arc::clone(&f), fast_config()).await;
    let mut c = Client::connect(addr).await;
    c.handshake().await;

    let (request_id, _) = c.subscribe(&name).await;
    let updates = c
        .collect_updates(request_id, 5, Duration::from_secs(3))
        .await;
    assert!(updates.len() >= 2);
    assert_ne!(updates[0], updates[1], "consecutive updates must differ");
    assert!(
        updates.iter().all(|u| u.len() == updates[0].len()),
        "a fixed-width template must produce fixed-length updates"
    );
}

#[tokio::test]
async fn the_second_channel_of_a_type_gets_the_cached_identifier() {
    // Descriptor caching avoids sending the full type descriptor for
    // every subscription. At million-channel scale, this reduces setup
    // traffic from one full descriptor per channel to one per type.
    let f = fleet(10, 1);
    let first = f.names[0].clone();
    let second = f.names[2].clone();
    assert_eq!(
        f.instances[0].template, f.instances[2].template,
        "fixture must use two channels of one type"
    );

    let addr = start(Arc::clone(&f), fast_config()).await;
    let mut c = Client::connect(addr).await;
    c.handshake().await;

    let (_, intro_a) = c.subscribe(&first).await;
    let (_, intro_b) = c.subscribe(&second).await;

    assert_eq!(intro_a[1], 0xFD, "full descriptor");
    assert_eq!(intro_b[1], 0xFE, "identifier only");
    assert!(intro_b.len() < intro_a.len());
}

#[tokio::test]
async fn each_type_introduces_itself_once() {
    let f = fleet(10, 1);
    let dbl = f.names[0].clone();
    let int = f.names[1].clone();
    assert_ne!(f.instances[0].template, f.instances[1].template);

    let addr = start(Arc::clone(&f), fast_config()).await;
    let mut c = Client::connect(addr).await;
    c.handshake().await;

    let (_, a) = c.subscribe(&dbl).await;
    let (_, b) = c.subscribe(&int).await;
    assert_eq!(a[1], 0xFD);
    assert_eq!(b[1], 0xFD, "a different type introduces itself too");
    assert_ne!(a, b, "the two descriptors must be distinguishable");
}

#[tokio::test]
async fn a_fresh_connection_starts_with_an_empty_type_cache() {
    let f = fleet(10, 1);
    let name = f.names[0].clone();
    let addr = start(Arc::clone(&f), fast_config()).await;

    let mut c = Client::connect(addr).await;
    c.handshake().await;
    let (_, first) = c.subscribe(&name).await;
    assert_eq!(first[1], 0xFD);
    drop(c);

    // The type cache belongs to the session, not the fleet. A new
    // connection must receive the full descriptor even when another
    // client has already subscribed to a channel of the same type.
    let addr2 = start(Arc::clone(&f), fast_config()).await;
    let mut c2 = Client::connect(addr2).await;
    c2.handshake().await;
    let (_, again) = c2.subscribe(&name).await;
    assert_eq!(again[1], 0xFD, "the new client's cache is empty");
}

#[tokio::test]
async fn nothing_is_emitted_before_start() {
    // INIT establishes the monitor and provides its descriptor.
    // Updates must not be sent until the client explicitly starts it.
    let f = fleet(10, 1);
    let name = f.names[0].clone();
    let addr = start(Arc::clone(&f), fast_config()).await;
    let mut c = Client::connect(addr).await;
    c.handshake().await;

    let cid = c.create_channel(&name).await.unwrap();
    let (request_id, _) = c.monitor_init(cid).await;

    let updates = c
        .collect_updates(request_id, 1, Duration::from_millis(300))
        .await;
    assert!(updates.is_empty(), "no updates before START");
}

#[tokio::test]
async fn an_echo_comes_back_unchanged() {
    // PVXS clients use echo requests to detect inactive connections.
    // If the server ignores them, clients eventually close their sessions,
    // making the disconnection difficult to diagnose from either side.
    let addr = start(fleet(10, 1), fast_config()).await;
    let mut c = Client::connect(addr).await;
    c.handshake().await;

    c.send(commands::ECHO, b"ping").await;
    let reply = c
        .recv_command(commands::ECHO, Duration::from_millis(500))
        .await
        .expect("echo reply");
    assert_eq!(&reply.payload[..], b"ping");
}

#[tokio::test]
async fn many_channels_all_flow() {
    let f = fleet(50, 1);
    let addr = start(Arc::clone(&f), fast_config()).await;
    let mut c = Client::connect(addr).await;
    c.handshake().await;

    let mut ids = Vec::new();
    for i in 0..20 {
        let (request_id, _) = c.subscribe(&f.names[i].clone()).await;
        ids.push(request_id);
    }

    let deadline = tokio::time::Instant::now() + Duration::from_secs(3);
    let mut seen = std::collections::HashSet::new();
    while seen.len() < ids.len() {
        let left = deadline.saturating_duration_since(tokio::time::Instant::now());
        if left.is_zero() {
            break;
        }
        let Some(frame) = c.recv_command(commands::MONITOR, left).await else {
            break;
        };
        let mut r = Reader::new(&frame.payload, LE);
        let request_id = r.i32().unwrap();
        if r.u8().unwrap() & commands::monitor::INIT == 0 {
            seen.insert(request_id);
        }
    }
    assert_eq!(seen.len(), ids.len(), "every subscribed channel must emit");
}

#[tokio::test]
async fn a_malformed_message_does_not_kill_the_connection() {
    // A malformed payload does not corrupt the frame boundaries, so the
    // server can safely process the next message. Closing the session
    // instead would turn a recoverable request error into a disconnect.
    let addr = start(fleet(10, 1), fast_config()).await;
    let mut c = Client::connect(addr).await;
    c.handshake().await;

    c.send(commands::SEARCH, &[0x01, 0x02]).await;

    c.send(commands::ECHO, b"still here").await;
    let reply = c
        .recv_command(commands::ECHO, Duration::from_millis(500))
        .await
        .expect("connection survived");
    assert_eq!(&reply.payload[..], b"still here");
}

#[tokio::test]
async fn stopping_a_monitor_stops_the_updates() {
    let f = fleet(10, 1);
    let name = f.names[0].clone();
    let addr = start(Arc::clone(&f), fast_config()).await;
    let mut c = Client::connect(addr).await;
    c.handshake().await;

    let cid = c.create_channel(&name).await.unwrap();
    let (request_id, _) = c.monitor_init(cid).await;
    c.monitor_start(cid, request_id).await;
    assert!(
        !c.collect_updates(request_id, 1, Duration::from_secs(2))
            .await
            .is_empty()
    );

    let mut p = Vec::new();
    put_i32(&mut p, cid, LE);
    put_i32(&mut p, request_id, LE);
    p.push(commands::monitor::STOP);
    c.send(commands::MONITOR, &p).await;

    // Drain updates that may already be queued before checking for silence.
    let _ = c
        .collect_updates(request_id, 100, Duration::from_millis(200))
        .await;
    let after = c
        .collect_updates(request_id, 1, Duration::from_millis(500))
        .await;
    assert!(after.is_empty(), "no updates after STOP");
}

#[tokio::test]
async fn the_drop_policy_is_selectable() {
    // This verifies that the Drop policy is passed through to the session;
    // it does not test saturation, which requires a client that stops
    // reading from the socket.
    let cfg = SessionConfig {
        backpressure: Backpressure::Drop,
        high_water: 4096,
        ..fast_config()
    };
    let f = fleet(10, 1);
    let name = f.names[0].clone();
    let addr = start(Arc::clone(&f), cfg).await;
    let mut c = Client::connect(addr).await;
    c.handshake().await;
    let (request_id, _) = c.subscribe(&name).await;
    assert!(
        !c.collect_updates(request_id, 1, Duration::from_secs(2))
            .await
            .is_empty()
    );
}

#[tokio::test]
async fn always_full_policy_never_caches() {
    let cfg = SessionConfig {
        descriptor_policy: DescriptorPolicy::AlwaysFull,
        ..fast_config()
    };
    let f = fleet(10, 1);
    let a = f.names[0].clone();
    let b = f.names[2].clone();
    let addr = start(Arc::clone(&f), cfg).await;
    let mut c = Client::connect(addr).await;
    c.handshake().await;

    let (_, first) = c.subscribe(&a).await;
    let (_, second) = c.subscribe(&b).await;
    assert_eq!(first[1], 0xFD);
    assert_eq!(second[1], 0xFD, "AlwaysFull must not use the cache");
}

#[tokio::test]
async fn a_big_endian_search_is_answered() {
    // PVXS sends search requests in big-endian order, regardless of the
    // byte order declared by the server in CTRL_SET_BYTE_ORDER. Decoding
    // them with a connection-wide byte order misreads the channel count
    // and can silently suppress the response. The little-endian test
    // client above could not expose this mismatch; it only became apparent
    // when testing against a real PVXS client.
    let f = fleet(10, 1);
    let name = f.names[0].clone();
    let addr = start(Arc::clone(&f), fast_config()).await;
    let mut c = Client::connect(addr).await;
    c.handshake().await;

    const BE: ByteOrder = ByteOrder::Big;
    let mut p = Vec::new();
    put_i32(&mut p, 42, BE);
    p.push(0x81);
    p.extend_from_slice(&[0, 0, 0]);
    p.extend_from_slice(&[0u8; 16]);
    p.extend_from_slice(&0u16.to_be_bytes());
    put_size(&mut p, 1, BE);
    put_string(&mut p, "tcp", BE);
    put_i16(&mut p, 1, BE);
    put_i32(&mut p, 7, BE);
    put_string(&mut p, &name, BE);

    let hdr = Header::application(
        commands::SEARCH,
        p.len() as i32,
        BE,
        Direction::FromClient,
        Segmentation::None,
    );
    c.stream.write_all(&hdr.encode()).await.unwrap();
    c.stream.write_all(&p).await.unwrap();

    let frame = c
        .recv_command(commands::SEARCH_RESPONSE, Duration::from_millis(500))
        .await
        .expect("a big-endian search must be answered");
    let mut r = Reader::new(&frame.payload, LE);
    r.skip(mimus_wire::GUID_LEN).unwrap();
    assert_eq!(r.i32().unwrap(), 42, "sequence id echoed");
    r.skip(16).unwrap();
    let _port = r.u16().unwrap();
    assert_eq!(r.string().unwrap(), "tcp");
    assert_eq!(r.u8().unwrap(), 1, "found flag");
    assert_eq!(r.i16().unwrap(), 1);
    assert_eq!(r.i32().unwrap(), 7, "the search instance id we sent");
}

#[tokio::test]
async fn a_big_endian_channel_and_monitor_work_too() {
    // The byte-order requirement applies to every client message, not just searches.
    // Exercise the full channel and monitor setup path in big-endian order so a
    // search-only fix cannot pass this test.
    let f = fleet(10, 1);
    let name = f.names[0].clone();
    let addr = start(Arc::clone(&f), fast_config()).await;
    let mut c = Client::connect(addr).await;
    c.handshake().await;

    const BE: ByteOrder = ByteOrder::Big;

    let mut p = Vec::new();
    put_i16(&mut p, 1, BE);
    put_i32(&mut p, 555, BE);
    put_string(&mut p, &name, BE);
    let hdr = Header::application(
        commands::CREATE_CHANNEL,
        p.len() as i32,
        BE,
        Direction::FromClient,
        Segmentation::None,
    );
    c.stream.write_all(&hdr.encode()).await.unwrap();
    c.stream.write_all(&p).await.unwrap();

    let frame = c
        .recv_command(commands::CREATE_CHANNEL, Duration::from_millis(500))
        .await
        .expect("a big-endian create must be answered");
    let mut r = Reader::new(&frame.payload, LE);
    assert_eq!(r.i32().unwrap(), 555, "client channel id echoed");
    let server_cid = r.i32().unwrap();

    for sub in [commands::monitor::INIT, commands::monitor::START | 0x40] {
        let mut p = Vec::new();
        put_i32(&mut p, server_cid, BE);
        put_i32(&mut p, 9, BE);
        p.push(sub);
        if sub == commands::monitor::INIT {
            p.push(0xFF);
        }
        let hdr = Header::application(
            commands::MONITOR,
            p.len() as i32,
            BE,
            Direction::FromClient,
            Segmentation::None,
        );
        c.stream.write_all(&hdr.encode()).await.unwrap();
        c.stream.write_all(&p).await.unwrap();
    }

    let updates = c.collect_updates(9, 2, Duration::from_secs(3)).await;
    assert_eq!(updates.len(), 2, "big-endian setup must still produce data");
}

#[tokio::test]
async fn the_first_update_arrives_immediately_after_start() {
    // A real IOC posts the current value as soon as a monitor starts.
    // Waiting for the next scheduled tick instead would add up to one full
    // period of startup latency at low update rates, which shows in an
    // archiver's startup profile at scale.
    let f = fleet(10, 1);
    let name = f.names[0].clone();
    // At one update per second, no scheduled update can arrive within
    // the 300 ms window below. Only an immediate post can satisfy it.
    let cfg = SessionConfig {
        rate_mix: RateMix::uniform(1.0),
        tick_us: 1000,
        ..Default::default()
    };
    let addr = start(Arc::clone(&f), cfg).await;
    let mut c = Client::connect(addr).await;
    c.handshake().await;

    let (request_id, _) = c.subscribe(&name).await;
    let updates = c
        .collect_updates(request_id, 1, Duration::from_millis(300))
        .await;
    assert_eq!(
        updates.len(),
        1,
        "START must post the current value at once"
    );
}

#[tokio::test]
async fn the_immediate_update_has_the_same_shape_as_the_rest() {
    // The immediate and scheduled updates deliberately use the same code
    // path. Their payloads must have the same structure so that clients
    // can process the first update just like every subsequent one.
    let f = fleet(10, 1);
    let name = f.names[0].clone();
    let addr = start(Arc::clone(&f), fast_config()).await;
    let mut c = Client::connect(addr).await;
    c.handshake().await;

    let (request_id, _) = c.subscribe(&name).await;
    let updates = c
        .collect_updates(request_id, 3, Duration::from_secs(3))
        .await;
    assert_eq!(updates.len(), 3);
    assert_eq!(
        updates[0].len(),
        updates[1].len(),
        "the first update must be the same shape as the second"
    );
    assert_ne!(updates[0], updates[1], "and it must not repeat it");
}

#[tokio::test]
async fn starting_twice_does_not_double_the_rate() {
    // A duplicate START could schedule the same monitor twice, doubling
    // its update rate for the remainder of the test.
    //
    // Counting updates over a short window would not reliably detect this.
    // The monitor is assigned to a bucket by the spreading logic, so its
    // first scheduled update can occur anywhere within one full period.
    // This is also consistent with real IOC scan threads, which run on
    // their own schedules. The reliable signal is the sustained update rate.
    let f = fleet(10, 1);
    let name = f.names[0].clone();
    let addr = start(Arc::clone(&f), fast_config()).await;
    let mut c = Client::connect(addr).await;
    c.handshake().await;

    let cid = c.create_channel(&name).await.unwrap();
    let (request_id, _) = c.monitor_init(cid).await;
    c.monitor_start(cid, request_id).await;
    c.monitor_start(cid, request_id).await;

    // At 50 Hz, expect about 50 scheduled updates plus the immediate post.
    // A duplicate subscription would produce roughly twice as many.
    let updates = c
        .collect_updates(request_id, 200, Duration::from_millis(1000))
        .await;
    assert!(
        updates.len() < 75,
        "expected about 50 updates, got {} — the monitor is scheduled twice",
        updates.len()
    );
}

// ---------------------------------------------------- scheduling and rates

#[tokio::test]
async fn a_channel_faster_than_the_tick_bursts() {
    // At 5 kHz with a 1 ms tick, the channel must produce five updates
    // per tick. The old wheel rejected this rate and limited each channel
    // to one update per tick.
    //
    // Check the timestamps rather than the wall-clock arrival rate.
    // Counting arrivals measures the test client's throughput, which can
    // be much lower than the server's and varies across machines. An
    // earlier throughput-based assertion failed on a laptop even though
    // the server was behaving correctly.
    //
    // Updates within a burst are separated by less than one tick. A
    // scheduler limited to one update per tick cannot produce such a gap,
    // regardless of the client's speed.
    let f = fleet(10, 1);
    let name = f.names[0].clone();
    let cfg = SessionConfig {
        rate_mix: RateMix::uniform(5000.0),
        tick_us: 1000,
        ..Default::default()
    };
    let addr = start(Arc::clone(&f), cfg).await;
    let mut c = Client::connect(addr).await;
    c.handshake().await;

    let (request_id, _) = c.subscribe(&name).await;
    let updates = c
        .collect_updates(request_id, 20, Duration::from_secs(3))
        .await;
    assert!(updates.len() >= 6, "got only {} updates", updates.len());

    // The fixture body is [changed-set 3][value 8][seconds 8][nanos 4].
    let at = |u: &Vec<u8>| {
        let n = u.len();
        let secs = i64::from_le_bytes(u[n - 12..n - 4].try_into().unwrap());
        let nanos = i32::from_le_bytes(u[n - 4..].try_into().unwrap()) as i64;
        secs * 1_000_000_000 + nanos
    };
    let smallest_gap = updates
        .windows(2)
        .map(|w| (at(&w[1]) - at(&w[0])).abs())
        .min()
        .expect("at least two updates");
    assert!(
        smallest_gap < 1_000_000,
        "closest updates are {smallest_gap} ns apart; a tick is 1 ms, so nothing burst"
    );
}

#[tokio::test]
async fn burst_updates_do_not_share_a_timestamp() {
    // An IOC does not assign the same timestamp to every update in a
    // burst. Repeated timestamps would also make latency measurements
    // based on this field unreliable.
    let f = fleet(10, 1);
    let name = f.names[0].clone();
    let cfg = SessionConfig {
        rate_mix: RateMix::uniform(4000.0),
        tick_us: 1000,
        ..Default::default()
    };
    let addr = start(Arc::clone(&f), cfg).await;
    let mut c = Client::connect(addr).await;
    c.handshake().await;

    let (request_id, _) = c.subscribe(&name).await;
    let updates = c
        .collect_updates(request_id, 8, Duration::from_millis(500))
        .await;
    assert!(updates.len() >= 4);

    // The fixture template is [changed-set][value 8][seconds 8][nanos 4].
    let nanos_of = |u: &Vec<u8>| {
        let n = u.len();
        i32::from_le_bytes(u[n - 4..].try_into().unwrap())
    };
    let distinct: std::collections::HashSet<i32> = updates.iter().map(nanos_of).collect();
    assert!(
        distinct.len() > 1,
        "every update in the burst carried the same timestamp"
    );
}

#[tokio::test]
async fn rate_groups_fire_at_their_own_rates() {
    // A rate mix allows a small group of fast channels to coexist with
    // a larger group of slow channels, as in a real facility. A uniform
    // rate cannot represent this distribution.
    let p = profile();
    let spec = FleetSpec {
        iocs: 1,
        pvs: 100,
        layout: Layout::Blocked,
        mix: vec![("dbl".into(), 1)],
        // Half the channels run at 50 Hz and half at 1 Hz.
        rate_mix: RateMix::parse("50:1,1:1").unwrap(),
        names: mimus_serve::NameTemplate::default_pattern("MIM"),
    };
    let f = Arc::new(Fleet::build(&p, &spec).unwrap());

    let cfg = SessionConfig {
        rate_mix: spec.rate_mix.clone(),
        tick_us: 1000,
        ..Default::default()
    };
    let addr = start(Arc::clone(&f), cfg).await;
    let mut c = Client::connect(addr).await;
    c.handshake().await;

    // Channel 0 belongs to the first rate group; channel 1 belongs to the second.
    assert_eq!(f.instances[0].rate_group, 0);
    assert_eq!(f.instances[1].rate_group, 1);

    let (fast_id, _) = c.subscribe(&f.names[0].clone()).await;
    let (slow_id, _) = c.subscribe(&f.names[1].clone()).await;

    let fast = c
        .collect_updates(fast_id, 20, Duration::from_millis(1200))
        .await;
    let slow = c
        .collect_updates(slow_id, 20, Duration::from_millis(200))
        .await;
    assert!(
        fast.len() > slow.len() * 3,
        "fast group produced {} updates, slow group {}",
        fast.len(),
        slow.len()
    );
}

#[tokio::test]
async fn names_follow_the_template() {
    let p = profile();
    let spec = FleetSpec {
        iocs: 4,
        pvs: 100,
        layout: Layout::Blocked,
        mix: vec![("dbl".into(), 1)],
        rate_mix: RateMix::uniform(50.0),
        names: mimus_serve::NameTemplate::new("SR:C{ioc:02}:DEV-{n:04}:{i:05}").unwrap(),
    };
    let f = Arc::new(Fleet::build(&p, &spec).unwrap());
    assert_eq!(f.names[0], "SR:C00:DEV-0000:00000");
    assert_eq!(f.names[99], "SR:C03:DEV-0024:00099");

    // Verify that a client can search for a generated name.
    let cfg = SessionConfig {
        rate_mix: RateMix::uniform(50.0),
        ioc: 0,
        ..Default::default()
    };
    let addr = start(Arc::clone(&f), cfg).await;
    let mut c = Client::connect(addr).await;
    c.handshake().await;
    assert_eq!(c.search(&["SR:C00:DEV-0000:00000"]).await.len(), 1);
}

// ---------------------------------------------------- pipeline flow control

#[tokio::test]
async fn a_strict_pipeline_stops_when_credit_runs_out() {
    // A PVXS server withholds updates when the client has no available
    // credit. Sending regardless of credit would flood a consumer with
    // updates it has not yet made room for.
    let f = fleet(10, 1);
    let name = f.names[0].clone();
    let cfg = SessionConfig {
        rate_mix: RateMix::uniform(200.0),
        pipeline: mimus_serve::session::Pipeline::Strict,
        ..Default::default()
    };
    let addr = start(Arc::clone(&f), cfg).await;
    let mut c = Client::connect(addr).await;
    c.handshake().await;

    let cid = c.create_channel(&name).await.unwrap();
    let request_id = c.monitor_init_pipelined(cid, 3).await;
    c.monitor_start(cid, request_id).await;

    // A queue size of three covers the opening value and two updates.
    let updates = c
        .collect_updates(request_id, 20, Duration::from_millis(1500))
        .await;
    assert_eq!(
        updates.len(),
        3,
        "the queue size the client gave is the credit"
    );
}

#[tokio::test]
async fn credits_resume_a_stalled_pipeline() {
    let f = fleet(10, 1);
    let name = f.names[0].clone();
    let cfg = SessionConfig {
        rate_mix: RateMix::uniform(200.0),
        pipeline: mimus_serve::session::Pipeline::Strict,
        ..Default::default()
    };
    let addr = start(Arc::clone(&f), cfg).await;
    let mut c = Client::connect(addr).await;
    c.handshake().await;

    let cid = c.create_channel(&name).await.unwrap();
    let request_id = c.monitor_init_pipelined(cid, 2).await;
    c.monitor_start(cid, request_id).await;

    let before = c
        .collect_updates(request_id, 10, Duration::from_millis(400))
        .await;
    assert_eq!(before.len(), 2);

    // Acknowledge five, as a client does once it has consumed a batch.
    c.monitor_ack(cid, request_id, 0, 5).await;
    let after = c
        .collect_updates(request_id, 20, Duration::from_millis(600))
        .await;
    assert_eq!(
        after.len(),
        5,
        "each acknowledged update is sent, and no more"
    );
}

#[tokio::test]
async fn the_permissive_policy_ignores_credit() {
    // Permissive is the default: the subscription keeps the offered rate
    // whatever its client acknowledges.
    let f = fleet(10, 1);
    let name = f.names[0].clone();
    let cfg = SessionConfig {
        rate_mix: RateMix::uniform(200.0),
        ..Default::default()
    };
    assert_eq!(cfg.pipeline, mimus_serve::session::Pipeline::Permissive);

    let addr = start(Arc::clone(&f), cfg).await;
    let mut c = Client::connect(addr).await;
    c.handshake().await;

    let cid = c.create_channel(&name).await.unwrap();
    let request_id = c.monitor_init_pipelined(cid, 2).await;
    c.monitor_start(cid, request_id).await;
    let updates = c
        .collect_updates(request_id, 20, Duration::from_millis(1500))
        .await;
    assert!(
        updates.len() > 5,
        "permissive must keep sending regardless of credit, got {}",
        updates.len()
    );
}

#[tokio::test]
async fn a_non_pipelined_monitor_is_never_flow_controlled() {
    // Credit-based flow control applies only to subscriptions that request
    // pipelining on INIT. A regular monitor must not be affected by a policy
    // it did not opt into, even if a stray credit or a START carries the
    // pipeline bit.
    let f = fleet(10, 1);
    let name = f.names[0].clone();
    let cfg = SessionConfig {
        rate_mix: RateMix::uniform(200.0),
        pipeline: mimus_serve::session::Pipeline::Strict,
        ..Default::default()
    };
    let addr = start(Arc::clone(&f), cfg).await;
    let mut c = Client::connect(addr).await;
    c.handshake().await;

    let cid = c.create_channel(&name).await.unwrap();
    let (request_id, _) = c.monitor_init(cid).await;
    c.monitor_ack(cid, request_id, commands::monitor::START, 1)
        .await;

    let updates = c
        .collect_updates(request_id, 10, Duration::from_millis(500))
        .await;
    assert!(
        updates.len() > 3,
        "a non-pipelined monitor must flow freely, got {}",
        updates.len()
    );
}

#[tokio::test]
async fn a_credit_alongside_a_start_both_credits_and_starts() {
    // PVXS accepts a credit and a START in the same message. Handling the
    // credit as a separate command, for example by returning early, would
    // leave the subscription initialized but never started. The connection
    // still succeeds, so the failure would appear only as missing updates.
    let f = fleet(10, 1);
    let name = f.names[0].clone();
    let cfg = SessionConfig {
        rate_mix: RateMix::uniform(200.0),
        pipeline: mimus_serve::session::Pipeline::Strict,
        ..Default::default()
    };
    let addr = start(Arc::clone(&f), cfg).await;
    let mut c = Client::connect(addr).await;
    c.handshake().await;

    let cid = c.create_channel(&name).await.unwrap();
    let request_id = c.monitor_init_pipelined(cid, 0).await;
    c.monitor_ack(cid, request_id, commands::monitor::START, 3)
        .await;

    let updates = c
        .collect_updates(request_id, 10, Duration::from_millis(800))
        .await;
    assert_eq!(
        updates.len(),
        3,
        "started, and held to the credit given with the start"
    );
}

#[tokio::test]
async fn a_bare_stop_subcommand_stops_rather_than_starts() {
    // 0x04 is the STOP subcommand. Treating its bits as independent flags
    // can cause a server to interpret it as START, masking an invalid
    // client command until it connects to a stricter implementation.
    let f = fleet(10, 1);
    let name = f.names[0].clone();
    let addr = start(Arc::clone(&f), fast_config()).await;
    let mut c = Client::connect(addr).await;
    c.handshake().await;

    let cid = c.create_channel(&name).await.unwrap();
    let (request_id, _) = c.monitor_init(cid).await;
    c.monitor_start_with(cid, request_id, commands::monitor::STOP)
        .await;

    let updates = c
        .collect_updates(request_id, 3, Duration::from_millis(600))
        .await;
    assert!(
        updates.is_empty(),
        "0x04 started a subscription instead of stopping it: {} updates",
        updates.len()
    );
}

#[tokio::test]
async fn a_subscription_opens_with_the_complete_value() {
    // A subscription starts with a complete value, followed by deltas.
    // If the initial complete value is missing, fields not covered by
    // subsequent deltas remain undefined for the lifetime of the connection.
    // In comparisons with pvxmonitor, this left only four fields populated
    // where a real IOC populated thirty-four.
    let p = profile_with_initial();
    let spec = FleetSpec {
        iocs: 1,
        pvs: 4,
        layout: Layout::Blocked,
        mix: vec![("dbl".into(), 1)],
        rate_mix: RateMix::uniform(50.0),
        names: mimus_serve::NameTemplate::default_pattern("MIM"),
    };
    let f = Arc::new(Fleet::build(&p, &spec).unwrap());
    let addr = start(Arc::clone(&f), fast_config()).await;
    let mut c = Client::connect(addr).await;
    c.handshake().await;

    let (request_id, _) = c.subscribe(&f.names[0].clone()).await;
    let updates = c
        .collect_updates(request_id, 3, Duration::from_secs(2))
        .await;
    assert!(updates.len() >= 2);
    assert_eq!(
        updates[0][0], 0xAA,
        "the first update must be the complete value"
    );
    assert!(
        updates[0].len() > updates[1].len(),
        "the opening message carries more than a delta: {} then {}",
        updates[0].len(),
        updates[1].len()
    );
    for later in &updates[1..] {
        assert_eq!(later[0], 0x03, "everything after it is a delta");
    }
}

#[tokio::test]
async fn two_channels_do_not_open_with_identical_bytes() {
    // The initial sample is specific to each channel, not just its type.
    // Reusing one sample for every channel of a type would make their
    // opening values identical, unlike independent PVs in a real facility.
    let p = profile_with_initial();
    let spec = FleetSpec {
        iocs: 1,
        pvs: 4,
        layout: Layout::Blocked,
        mix: vec![("dbl".into(), 1)],
        rate_mix: RateMix::uniform(50.0),
        names: mimus_serve::NameTemplate::default_pattern("MIM"),
    };
    let f = Arc::new(Fleet::build(&p, &spec).unwrap());
    let addr = start(Arc::clone(&f), fast_config()).await;
    let mut c = Client::connect(addr).await;
    c.handshake().await;

    let (a, _) = c.subscribe(&f.names[0].clone()).await;
    let first_a = c.collect_updates(a, 1, Duration::from_secs(1)).await;
    let (b, _) = c.subscribe(&f.names[1].clone()).await;
    let first_b = c.collect_updates(b, 1, Duration::from_secs(1)).await;

    assert_eq!(first_a.len(), 1);
    assert_eq!(first_b.len(), 1);
    assert_ne!(first_a[0], first_b[0]);
}

/// Builds a profile with an initial message that can be distinguished from
/// subsequent deltas by its first byte and payload length.
fn profile_with_initial() -> Profile {
    let mut steady = template("dbl", 1);
    let mut opening = Template::new("dbl_initial", 0x0D);
    opening
        .with_introspection(Introspection {
            full: vec![0xFF, 0xFD, 0x01],
            id_only: Some(vec![0xFF, 0xFE, 0x01]),
        })
        .push_fixed(vec![0xAA, 0xBB, 0xCC, 0xDD])
        .push_slot(
            Slot::new(1, SlotWidth::Fixed { bytes: 8 }).with_role(SlotRole::Value {
                scalar: ScalarType::F64,
            }),
        )
        .push_fixed(vec![0xEE; 16]);
    opening.observations = 100;
    steady.with_initial(opening);

    let mut p = Profile::new(
        Manifest {
            pvxs_version: "1.4.2".into(),
            epics_base_version: "7.0.8.1".into(),
            catalogue_checksum: "e".repeat(64),
            host: "test".into(),
            captured_at: "posix:0".into(),
            mimus_version: "0.1.0".into(),
            study_duration_s: 30.0,
            pvs_observed: 2,
            synthetic: false,
            incomplete: false,
        },
        SessionRules::default(),
    );
    p.templates.push(steady);
    p.assignments.push(Assignment {
        pv: "A".into(),
        template: "dbl".into(),
    });
    p
}

#[tokio::test]
async fn a_channel_can_be_described_without_subscribing() {
    // This is how `pvxinfo` queries a channel descriptor and how clients
    // discover the fields a server exposes. Without GET_FIELD support,
    // MIMUS would appear to offer no introspection, and the same
    // `pvxinfo -v` comparison against a reference IOC and MIMUS could
    // not be performed using PVXS as the independent verifier.
    let f = fleet(10, 1);
    let name = f.names[0].clone();
    let addr = start(Arc::clone(&f), fast_config()).await;
    let mut c = Client::connect(addr).await;
    c.handshake().await;

    let cid = c.create_channel(&name).await.unwrap();
    let mut p = Vec::new();
    put_i32(&mut p, cid, LE);
    put_i32(&mut p, 77, LE);
    put_string(&mut p, "", LE);
    c.send(commands::GET_FIELD, &p).await;

    let frame = c
        .recv_command(commands::GET_FIELD, Duration::from_millis(500))
        .await
        .expect("no reply to GET_FIELD");
    let mut r = Reader::new(&frame.payload, LE);
    assert_eq!(r.i32().unwrap(), 77, "request id echoed");
    let rest = r.rest();
    assert_eq!(rest[0], 0xFF, "OK status");
    assert_eq!(rest[1], 0xFD, "then the descriptor the monitor would carry");
}

#[tokio::test]
async fn asking_for_a_sub_field_is_refused_rather_than_answered_wrongly() {
    // MIMUS replays descriptors without parsing their contents, so it cannot resolve
    // individual fields. Returning the full descriptor instead would answer a
    // different request without the client being able to detect the mismatch.
    let f = fleet(10, 1);
    let name = f.names[0].clone();
    let addr = start(Arc::clone(&f), fast_config()).await;
    let mut c = Client::connect(addr).await;
    c.handshake().await;

    let cid = c.create_channel(&name).await.unwrap();
    let mut p = Vec::new();
    put_i32(&mut p, cid, LE);
    put_i32(&mut p, 78, LE);
    put_string(&mut p, "timeStamp", LE);
    c.send(commands::GET_FIELD, &p).await;

    let frame = c
        .recv_command(commands::GET_FIELD, Duration::from_millis(500))
        .await
        .expect("no reply");
    let mut r = Reader::new(&frame.payload, LE);
    assert_eq!(r.i32().unwrap(), 78);
    assert_ne!(r.u8().unwrap(), 0xFF, "must not claim success");
}

#[tokio::test]
async fn describing_an_unknown_channel_says_nothing() {
    // The channel ID was never issued by the server. A response would
    // imply that the server knows the type of a nonexistent channel.
    let f = fleet(10, 1);
    let addr = start(Arc::clone(&f), fast_config()).await;
    let mut c = Client::connect(addr).await;
    c.handshake().await;

    let mut p = Vec::new();
    put_i32(&mut p, 4242, LE);
    put_i32(&mut p, 79, LE);
    put_string(&mut p, "", LE);
    c.send(commands::GET_FIELD, &p).await;
    assert!(
        c.recv_command(commands::GET_FIELD, Duration::from_millis(300))
            .await
            .is_none()
    );

    // The connection remains usable after the invalid request.
    c.send(commands::ECHO, b"alive").await;
    assert!(
        c.recv_command(commands::ECHO, Duration::from_millis(500))
            .await
            .is_some()
    );
}

// ------------------------------------------------------------- reading once

#[tokio::test]
async fn a_channel_can_be_read_without_subscribing() {
    // This is how `pvxget` requests a value. The exchange mirrors a monitor:
    // an INIT carrying the type, followed by a value carrying the changed-set
    // and data. MIMUS replies with both using the data it already holds.
    let p = profile_with_initial();
    let spec = FleetSpec {
        iocs: 1,
        pvs: 4,
        layout: Layout::Blocked,
        mix: vec![("dbl".into(), 1)],
        rate_mix: RateMix::uniform(50.0),
        names: mimus_serve::NameTemplate::default_pattern("MIM"),
    };
    let f = Arc::new(Fleet::build(&p, &spec).unwrap());
    let addr = start(Arc::clone(&f), fast_config()).await;
    let mut c = Client::connect(addr).await;
    c.handshake().await;

    let cid = c.create_channel(&f.names[0].clone()).await.unwrap();

    let mut req = Vec::new();
    put_i32(&mut req, cid, LE);
    put_i32(&mut req, 55, LE);
    req.push(commands::get::INIT);
    req.push(0xFF);
    c.send(commands::GET, &req).await;

    let frame = c
        .recv_command(commands::GET, Duration::from_millis(500))
        .await
        .expect("no reply to a get init");
    let mut r = Reader::new(&frame.payload, LE);
    assert_eq!(r.i32().unwrap(), 55);
    assert_eq!(r.u8().unwrap(), commands::get::INIT);
    let rest = r.rest();
    assert_eq!(rest[0], 0xFF, "OK status");
    assert_eq!(rest[1], 0xFD, "then the type");

    let mut read = Vec::new();
    put_i32(&mut read, cid, LE);
    put_i32(&mut read, 55, LE);
    read.push(0x00);
    c.send(commands::GET, &read).await;

    let frame = c
        .recv_command(commands::GET, Duration::from_millis(500))
        .await
        .expect("no reply to a get");
    let mut r = Reader::new(&frame.payload, LE);
    assert_eq!(r.i32().unwrap(), 55);
    assert_eq!(r.u8().unwrap(), 0x00);
    let body = r.rest();
    assert_eq!(body[0], 0xFF, "OK status");
    assert_eq!(
        body[1], 0xAA,
        "then the complete value, not a delta with nothing to apply it to"
    );
}

#[tokio::test]
async fn a_read_without_a_complete_value_says_so() {
    // This profile was calibrated before opening messages were captured,
    // so it has no complete initial value. Sending a delta would leave the
    // client with data it cannot interpret as a complete value.
    let f = fleet(10, 1);
    let addr = start(Arc::clone(&f), fast_config()).await;
    let mut c = Client::connect(addr).await;
    c.handshake().await;

    let cid = c.create_channel(&f.names[0].clone()).await.unwrap();
    let mut read = Vec::new();
    put_i32(&mut read, cid, LE);
    put_i32(&mut read, 56, LE);
    read.push(0x00);
    c.send(commands::GET, &read).await;

    let frame = c
        .recv_command(commands::GET, Duration::from_millis(500))
        .await
        .expect("no reply");
    let mut r = Reader::new(&frame.payload, LE);
    assert_eq!(r.i32().unwrap(), 56);
    assert_eq!(r.u8().unwrap(), 0x00);
    assert_ne!(r.u8().unwrap(), 0xFF, "must not claim success");
}

#[tokio::test]
async fn the_last_read_of_an_operation_is_still_answered() {
    // The destroy bit on a GET marks the client's last request on that
    // operation, not a teardown without a read. PVXS's server executes the
    // request and then releases the operation (`lastRequest` in serverget.cpp).
    // core-pva, the client used by Phoebus and the Archiver Appliance,
    // sends every read this way. MIMUS once silently ignored such requests,
    // leaving the Archiver's engine waiting indefinitely for a response.
    let p = profile_with_initial();
    let spec = FleetSpec {
        iocs: 1,
        pvs: 4,
        layout: Layout::Blocked,
        mix: vec![("dbl".into(), 1)],
        rate_mix: RateMix::uniform(50.0),
        names: mimus_serve::NameTemplate::default_pattern("MIM"),
    };
    let f = Arc::new(Fleet::build(&p, &spec).unwrap());
    let addr = start(Arc::clone(&f), fast_config()).await;
    let mut c = Client::connect(addr).await;
    c.handshake().await;

    let cid = c.create_channel(&f.names[0].clone()).await.unwrap();
    let mut init = Vec::new();
    put_i32(&mut init, cid, LE);
    put_i32(&mut init, 57, LE);
    init.push(commands::get::INIT);
    init.push(0xFF);
    c.send(commands::GET, &init).await;
    c.recv_command(commands::GET, Duration::from_millis(500))
        .await
        .expect("no reply to a get init");

    let mut last = Vec::new();
    put_i32(&mut last, cid, LE);
    put_i32(&mut last, 57, LE);
    last.push(commands::get::DESTROY);
    c.send(commands::GET, &last).await;

    let frame = c
        .recv_command(commands::GET, Duration::from_millis(500))
        .await
        .expect("a last read must still be answered");
    let mut r = Reader::new(&frame.payload, LE);
    assert_eq!(r.i32().unwrap(), 57);
    assert_eq!(
        r.u8().unwrap(),
        commands::get::DESTROY,
        "the sub-command is echoed"
    );
    let body = r.rest();
    assert_eq!(body[0], 0xFF, "OK status");
    assert_eq!(body[1], 0xAA, "then the complete value");

    c.send(commands::ECHO, b"alive").await;
    assert!(
        c.recv_command(commands::ECHO, Duration::from_millis(500))
            .await
            .is_some()
    );
}

/// Seconds encoded in the recorded opening message: the calibration timestamp,
/// long past by the time the data is served.
const RECORDED_SECONDS: i64 = 1_000_000;

/// Encodes a descriptor for an NTScalar-like type with a double value, an
/// alarm whose message is a string, and a timestamp. The descriptor is cached
/// under ID 3 so a second channel can refer to it. Since the string precedes
/// the timestamp, locating the timestamp requires traversing the value rather
/// than relying on fixed byte offsets.
fn ntscalar_descriptor() -> Vec<u8> {
    let mut d = vec![0xFF, 0xFD, 0x03, 0x00, 0x80];
    put_string(&mut d, "epics:nt/NTScalar:1.0", LE);
    put_size(&mut d, 3, LE);
    put_string(&mut d, "value", LE);
    d.push(0x43);
    put_string(&mut d, "alarm", LE);
    d.push(0x80);
    put_string(&mut d, "alarm_t", LE);
    put_size(&mut d, 3, LE);
    put_string(&mut d, "severity", LE);
    d.push(0x22);
    put_string(&mut d, "status", LE);
    d.push(0x22);
    put_string(&mut d, "message", LE);
    d.push(0x60);
    put_string(&mut d, "timeStamp", LE);
    d.push(0x80);
    put_string(&mut d, "time_t", LE);
    put_size(&mut d, 3, LE);
    put_string(&mut d, "secondsPastEpoch", LE);
    d.push(0x23);
    put_string(&mut d, "nanoseconds", LE);
    d.push(0x22);
    put_string(&mut d, "userTag", LE);
    d.push(0x22);
    d
}

/// Offset of the timestamp in the opening body: the changed set (two bytes),
/// the double, severity, status, and the empty message.
const OPENING_SECONDS_AT: usize = 2 + 8 + 4 + 4 + 1;

/// Builds a profile with a complete opening value carrying an old timestamp,
/// followed by the overrun set at the end of a monitor update.
fn profile_with_stamped_opening() -> Profile {
    let mut steady = template("nts", 3);
    steady.with_introspection(Introspection {
        full: ntscalar_descriptor(),
        id_only: Some(vec![0xFF, 0xFE, 0x03, 0x00]),
    });
    let mut tail = Vec::new();
    tail.extend_from_slice(&0i32.to_le_bytes()); // severity
    tail.extend_from_slice(&0i32.to_le_bytes()); // status
    tail.push(0x00); // empty message
    tail.extend_from_slice(&RECORDED_SECONDS.to_le_bytes());
    tail.extend_from_slice(&7i32.to_le_bytes()); // nanoseconds
    tail.extend_from_slice(&0i32.to_le_bytes()); // userTag
    tail.push(0x00); // empty overrun set
    let mut opening = Template::new("nts_initial", MONITOR);
    opening
        .push_fixed(vec![0x01, 0x01]) // changed set {0}: the whole value
        .push_slot(
            Slot::new(1, SlotWidth::Fixed { bytes: 8 }).with_role(SlotRole::Value {
                scalar: ScalarType::F64,
            }),
        )
        .push_fixed(tail);
    opening.observations = 100;
    steady.with_initial(opening);

    let mut p = Profile::new(
        Manifest {
            pvxs_version: "1.4.2".into(),
            epics_base_version: "7.0.8.1".into(),
            catalogue_checksum: "f".repeat(64),
            host: "test".into(),
            captured_at: "posix:0".into(),
            mimus_version: "0.1.0".into(),
            study_duration_s: 30.0,
            pvs_observed: 2,
            synthetic: false,
            incomplete: false,
        },
        SessionRules::default(),
    );
    p.templates.push(steady);
    p.assignments.push(Assignment {
        pv: "A".into(),
        template: "nts".into(),
    });
    p
}

fn stamped_fleet() -> Arc<Fleet> {
    stamped_fleet_at(50.0)
}

fn stamped_fleet_at(rate_hz: f64) -> Arc<Fleet> {
    let spec = FleetSpec {
        iocs: 1,
        pvs: 4,
        layout: Layout::Blocked,
        mix: vec![("nts".into(), 1)],
        rate_mix: RateMix::uniform(rate_hz),
        names: mimus_serve::NameTemplate::default_pattern("MIM"),
    };
    Arc::new(Fleet::build(&profile_with_stamped_opening(), &spec).unwrap())
}

/// Returns the opening body's timestamp as a single nanosecond count.
fn stamp_ns(body: &[u8]) -> i128 {
    let at = OPENING_SECONDS_AT;
    let s = i64::from_le_bytes(body[at..at + 8].try_into().unwrap());
    let n = i32::from_le_bytes(body[at + 8..at + 12].try_into().unwrap());
    s as i128 * 1_000_000_000 + n as i128
}

fn posix_now() -> i64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .unwrap()
        .as_secs() as i64
}

fn assert_current(body: &[u8], at: usize, what: &str) {
    let seconds = i64::from_le_bytes(body[at..at + 8].try_into().unwrap());
    let nanos = i32::from_le_bytes(body[at + 8..at + 12].try_into().unwrap());
    assert_ne!(
        seconds, RECORDED_SECONDS,
        "{what}: still the recorded instant"
    );
    assert!(
        (seconds - posix_now()).abs() <= 5,
        "{what}: {seconds} is not the current time"
    );
    assert!(
        (0..1_000_000_000).contains(&nanos),
        "{what}: nanoseconds {nanos}"
    );
}

#[test]
fn every_opening_of_the_fixture_can_be_stamped() {
    assert!(stamped_fleet().unstamped_openings().is_empty());
    // A template with an invalid descriptor is reported rather than silently accepted.
    let p = profile_with_initial();
    let spec = FleetSpec {
        iocs: 1,
        pvs: 1,
        layout: Layout::Blocked,
        mix: vec![("dbl".into(), 1)],
        rate_mix: RateMix::uniform(1.0),
        names: mimus_serve::NameTemplate::default_pattern("MIM"),
    };
    let f = Fleet::build(&p, &spec).unwrap();
    assert_eq!(f.unstamped_openings().len(), 1);
}

#[tokio::test]
async fn an_opening_message_carries_the_current_time() {
    let f = stamped_fleet();
    let addr = start(Arc::clone(&f), fast_config()).await;
    let mut c = Client::connect(addr).await;
    c.handshake().await;

    for name in [f.names[0].clone(), f.names[1].clone()] {
        let (request_id, _) = c.subscribe(&name).await;
        let updates = c
            .collect_updates(request_id, 2, Duration::from_secs(2))
            .await;
        assert_eq!(updates.len(), 2);
        let opening = &updates[0];
        assert_eq!(&opening[..2], &[0x01, 0x01], "the complete value");
        assert_current(opening, OPENING_SECONDS_AT, "opening message");
        // The user tag and overrun set remain unchanged, and the message retains
        // its original length.
        assert_eq!(opening.len(), OPENING_SECONDS_AT + 8 + 4 + 4 + 1);
        assert_eq!(&opening[OPENING_SECONDS_AT + 12..], &[0, 0, 0, 0, 0]);
    }
}

#[tokio::test]
async fn a_read_and_an_opening_message_carry_one_instant() {
    // An IOC stamps a GET reply and a monitor's opening message with the
    // record's last processing time. The Archiver Appliance's engine reads
    // a value and then subscribes to it. If the two messages carry different
    // timestamps, the engine may store the same value twice, milliseconds
    // apart. A slow channel makes the shared instant observable: at 0.1 Hz,
    // both messages fall within the same ten-second period, or in consecutive
    // periods if a period boundary falls between them.
    const PERIOD_NS: i128 = 10_000_000_000;
    let f = stamped_fleet_at(0.1);
    let cfg = SessionConfig {
        rate_mix: RateMix::uniform(0.1),
        ..fast_config()
    };
    let addr = start(Arc::clone(&f), cfg).await;
    let mut c = Client::connect(addr).await;
    c.handshake().await;

    let mut instants = Vec::new();
    for (k, name) in [f.names[0].clone(), f.names[1].clone()]
        .into_iter()
        .enumerate()
    {
        let cid = c.create_channel(&name).await.unwrap();
        let rid = 80 + k as i32;
        let mut init = Vec::new();
        put_i32(&mut init, cid, LE);
        put_i32(&mut init, rid, LE);
        init.push(commands::get::INIT);
        init.push(0xFF);
        c.send(commands::GET, &init).await;
        c.recv_command(commands::GET, Duration::from_millis(500))
            .await
            .expect("no reply to a get init");
        let mut read = Vec::new();
        put_i32(&mut read, cid, LE);
        put_i32(&mut read, rid, LE);
        read.push(commands::get::DESTROY);
        c.send(commands::GET, &read).await;
        let frame = c
            .recv_command(commands::GET, Duration::from_millis(500))
            .await
            .expect("no reply to a read");
        let got = stamp_ns(&frame.payload[6..]);

        let (request_id, _) = c.subscribe(&name).await;
        let updates = c
            .collect_updates(request_id, 1, Duration::from_secs(2))
            .await;
        let opened = stamp_ns(&updates[0]);

        let now = posix_now() as i128 * 1_000_000_000;
        assert!(
            got <= now + 1_000_000_000,
            "{name}: a read stamped in the future"
        );
        assert!(
            now - got < PERIOD_NS + 2_000_000_000,
            "{name}: a read stamped more than a period ago"
        );
        assert!(
            opened == got || opened - got == PERIOD_NS,
            "{name}: read at {got}, opened at {opened}: not one processing"
        );
        instants.push(got % PERIOD_NS);
    }
    assert_ne!(
        instants[0], instants[1],
        "two channels processed at the same phase"
    );
}

#[tokio::test]
async fn a_read_carries_the_current_time_and_ends_with_the_value() {
    // PVXS ends a GET reply with the value. The overrun set is specific to
    // monitor updates; it was present in the opening message MIMUS replayed.
    let f = stamped_fleet();
    let addr = start(Arc::clone(&f), fast_config()).await;
    let mut c = Client::connect(addr).await;
    c.handshake().await;
    let cid = c.create_channel(&f.names[0].clone()).await.unwrap();

    // 0x00 and 0x40 are plain reads; 0x10 and 0x50 are last reads.
    for (i, sub) in [0x00u8, 0x40, 0x10, 0x50].into_iter().enumerate() {
        let rid = 60 + i as i32;
        let mut init = Vec::new();
        put_i32(&mut init, cid, LE);
        put_i32(&mut init, rid, LE);
        init.push(commands::get::INIT);
        init.push(0xFF);
        c.send(commands::GET, &init).await;
        c.recv_command(commands::GET, Duration::from_millis(500))
            .await
            .expect("no reply to a get init");

        let mut read = Vec::new();
        put_i32(&mut read, cid, LE);
        put_i32(&mut read, rid, LE);
        read.push(sub);
        c.send(commands::GET, &read).await;
        let frame = c
            .recv_command(commands::GET, Duration::from_millis(500))
            .await
            .unwrap_or_else(|| panic!("no reply to a read with sub-command {sub:#04x}"));
        let mut r = Reader::new(&frame.payload, LE);
        assert_eq!(r.i32().unwrap(), rid);
        assert_eq!(r.u8().unwrap(), sub, "the sub-command is echoed");
        assert_eq!(r.u8().unwrap(), 0xFF, "OK status");
        let body = r.rest();
        assert_eq!(body.len(), OPENING_SECONDS_AT + 8 + 4 + 4, "no overrun set");
        assert_current(body, OPENING_SECONDS_AT, "read");
    }
}

#[tokio::test]
async fn an_idle_connection_does_not_tick() {
    // A connection with no active subscriptions that woke up a thousand
    // times per second would put Tokio's timer machinery at the top of a
    // profile with no data flowing: `process_at_time` and `Sleep::poll`
    // together cost more than MIMUS itself. An archiver opening hundreds of
    // connections would pay that on every one before receiving an update.
    //
    // This is observable only through the absence of activity: a connection
    // with no subscriptions should send nothing and remain alive.
    let f = fleet(10, 1);
    let cfg = SessionConfig {
        rate_mix: RateMix::uniform(1000.0),
        tick_us: 1000,
        ..Default::default()
    };
    let addr = start(Arc::clone(&f), cfg).await;
    let mut c = Client::connect(addr).await;
    c.handshake().await;

    // A channel is open, but no monitor has started.
    let _cid = c.create_channel(&f.names[0].clone()).await.unwrap();
    assert!(
        c.recv_command(commands::MONITOR, Duration::from_millis(400))
            .await
            .is_none(),
        "an unsubscribed connection sent an update"
    );

    c.send(commands::ECHO, b"alive").await;
    assert!(
        c.recv_command(commands::ECHO, Duration::from_millis(500))
            .await
            .is_some(),
        "the connection died when its timer was disarmed"
    );
}

#[tokio::test]
async fn a_connection_starts_ticking_again_when_a_monitor_starts() {
    // The timer must also be re-armed when needed. A subscription arriving
    // after an idle period must restart it.
    let f = fleet(10, 1);
    let name = f.names[0].clone();
    let addr = start(Arc::clone(&f), fast_config()).await;
    let mut c = Client::connect(addr).await;
    c.handshake().await;

    // Stay idle long enough for the timer to be dropped.
    c.send(commands::ECHO, b"wait").await;
    let _ = c
        .recv_command(commands::ECHO, Duration::from_millis(500))
        .await;

    let (request_id, _) = c.subscribe(&name).await;
    let updates = c
        .collect_updates(request_id, 3, Duration::from_secs(2))
        .await;
    assert!(
        updates.len() >= 2,
        "updates stopped after an idle period: {}",
        updates.len()
    );
}

#[tokio::test]
async fn stopping_the_last_monitor_makes_a_connection_idle_again() {
    // The connection must become idle again after its last monitor stops;
    // otherwise the optimization only applies before the first subscription.
    let f = fleet(10, 1);
    let name = f.names[0].clone();
    let addr = start(Arc::clone(&f), fast_config()).await;
    let mut c = Client::connect(addr).await;
    c.handshake().await;

    let cid = c.create_channel(&name).await.unwrap();
    let (request_id, _) = c.monitor_init(cid).await;
    c.monitor_start(cid, request_id).await;
    assert!(
        !c.collect_updates(request_id, 2, Duration::from_millis(500))
            .await
            .is_empty()
    );

    c.monitor_start_with(cid, request_id, commands::monitor::STOP)
        .await;
    let after = c
        .collect_updates(request_id, 5, Duration::from_millis(600))
        .await;
    assert!(after.is_empty(), "{} updates after a stop", after.len());

    c.send(commands::ECHO, b"alive").await;
    assert!(
        c.recv_command(commands::ECHO, Duration::from_millis(500))
            .await
            .is_some()
    );
}

#[tokio::test]
async fn creating_an_unknown_channel_is_refused_not_ignored() {
    // Silence and refusal are indistinguishable to a client until it times
    // out. A load test asking for names that do not exist would otherwise
    // wait for replies indefinitely and report zero bytes delivered, with
    // no indication of the cause.
    let f = fleet(10, 1);
    let addr = start(Arc::clone(&f), fast_config()).await;
    let mut c = Client::connect(addr).await;
    c.handshake().await;

    let mut p = Vec::new();
    put_i16(&mut p, 1, LE);
    put_i32(&mut p, 4242, LE);
    put_string(&mut p, "NOT:A:CHANNEL", LE);
    c.send(commands::CREATE_CHANNEL, &p).await;

    let frame = c
        .recv_command(commands::CREATE_CHANNEL, Duration::from_millis(500))
        .await
        .expect("an unknown channel got no answer at all");
    let mut r = Reader::new(&frame.payload, LE);
    assert_eq!(r.i32().unwrap(), 4242, "the client's id is echoed back");
    let _server_cid = r.i32().unwrap();
    assert_ne!(r.u8().unwrap(), 0xFF, "must not report success");
}

#[tokio::test]
async fn a_refusal_does_not_disturb_the_channels_that_do_exist() {
    // A batch containing both known and unknown names must still grant
    // access to the known channels.
    let f = fleet(10, 1);
    let name = f.names[0].clone();
    let addr = start(Arc::clone(&f), fast_config()).await;
    let mut c = Client::connect(addr).await;
    c.handshake().await;

    let mut p = Vec::new();
    put_i16(&mut p, 2, LE);
    put_i32(&mut p, 1, LE);
    put_string(&mut p, "NOT:A:CHANNEL", LE);
    put_i32(&mut p, 2, LE);
    put_string(&mut p, &name, LE);
    c.send(commands::CREATE_CHANNEL, &p).await;

    let mut seen = Vec::new();
    for _ in 0..2 {
        let frame = c
            .recv_command(commands::CREATE_CHANNEL, Duration::from_millis(500))
            .await
            .expect("a reply per channel asked for");
        let mut r = Reader::new(&frame.payload, LE);
        let cid = r.i32().unwrap();
        let _server = r.i32().unwrap();
        seen.push((cid, r.u8().unwrap()));
    }
    seen.sort();
    assert_ne!(seen[0].1, 0xFF, "the unknown one was refused");
    assert_eq!(seen[1].1, 0xFF, "the known one was granted");
}

// ------------------------------------------------------------- coalescing

#[tokio::test]
async fn without_coalescing_updates_go_out_on_every_tick() {
    // This is the default behavior and matches an IOC: one write per connection per tick.
    // Each write incurs a syscall, but the update timestamp reflects when it was sent.
    let f = fleet(10, 1);
    let name = f.names[0].clone();
    let addr = start(Arc::clone(&f), fast_config()).await;
    let mut c = Client::connect(addr).await;
    c.handshake().await;

    let (request_id, _) = c.subscribe(&name).await;
    let updates = c
        .collect_updates(request_id, 3, Duration::from_millis(400))
        .await;
    assert!(
        updates.len() >= 2,
        "an update should arrive within a tick or two, got {}",
        updates.len()
    );
}

#[tokio::test]
async fn coalescing_delays_delivery_and_says_so() {
    // Coalescing trades latency for fewer, larger writes. Measurements showed that sending
    // the same data across eight connections separately used 3.6 times as much CPU
    // because each write carried only one eighth of the data.
    //
    // Updates must not be held indefinitely, so this test checks that they
    // still arrive, albeit later and in batches.
    let f = fleet(10, 1);
    let name = f.names[0].clone();
    let cfg = SessionConfig {
        rate_mix: RateMix::uniform(200.0),
        tick_us: 1000,
        coalesce_us: 100_000,
        ..Default::default()
    };
    let addr = start(Arc::clone(&f), cfg).await;
    let mut c = Client::connect(addr).await;
    c.handshake().await;

    let (request_id, _) = c.subscribe(&name).await;
    let updates = c
        .collect_updates(request_id, 40, Duration::from_millis(1200))
        .await;
    assert!(
        updates.len() > 10,
        "coalescing must delay delivery, not prevent it: {} updates",
        updates.len()
    );
}

#[tokio::test]
async fn a_reply_is_never_held_back_by_coalescing() {
    // Coalescing applies only to the update emission path. Echoes are
    // request-response exchanges, and a client waiting 100 ms for one
    // may conclude that the server is unresponsive.
    let f = fleet(10, 1);
    let cfg = SessionConfig {
        coalesce_us: 500_000,
        ..Default::default()
    };
    let addr = start(Arc::clone(&f), cfg).await;
    let mut c = Client::connect(addr).await;
    c.handshake().await;

    c.send(commands::ECHO, b"now").await;
    assert!(
        c.recv_command(commands::ECHO, Duration::from_millis(200))
            .await
            .is_some(),
        "an echo was held back by a setting meant for updates"
    );
}

#[tokio::test]
async fn coalescing_yields_before_the_drop_policy_would_bite() {
    // Delaying updates beyond the high-water mark turns a latency trade-off
    // into dropped updates, which is not the intended behavior.
    let f = fleet(10, 1);
    let name = f.names[0].clone();
    let cfg = SessionConfig {
        rate_mix: RateMix::uniform(1000.0),
        tick_us: 1000,
        coalesce_us: 10_000_000,
        high_water: 4096,
        backpressure: Backpressure::Drop,
        ..Default::default()
    };
    let addr = start(Arc::clone(&f), cfg).await;
    let mut c = Client::connect(addr).await;
    c.handshake().await;

    let (request_id, _) = c.subscribe(&name).await;
    let updates = c
        .collect_updates(request_id, 20, Duration::from_millis(800))
        .await;
    assert!(
        !updates.is_empty(),
        "a ten-second coalescing window swallowed everything"
    );
}

#[tokio::test]
async fn the_drop_policy_keeps_its_cadence_when_a_client_stops_reading() {
    // This is the promise of `--backpressure drop`: maintain the offered rate and count
    // updates that cannot be queued. A session that waited in `write_all` once the
    // socket filled would stop its own tick loop: with a client that subscribes and
    // then stops reading, it would emit a few thousand updates per second out of
    // 400,000 offered and report zero drops, since no update would ever reach the
    // point where it could be dropped.
    let f = fleet(200, 1);
    let cfg = SessionConfig {
        rate_mix: RateMix::uniform(500.0),
        tick_us: 1000,
        backpressure: Backpressure::Drop,
        high_water: 4096,
        ..Default::default()
    };
    let addr = start(Arc::clone(&f), cfg).await;
    let mut c = Client::connect(addr).await;
    c.handshake().await;

    for i in 0..60 {
        let cid = c.create_channel(&f.names[i].clone()).await.unwrap();
        let (rid, _) = c.monitor_init(cid).await;
        c.monitor_start(cid, rid).await;
    }

    // Stop reading. The socket fills, but the server must keep running.
    tokio::time::sleep(Duration::from_millis(1200)).await;

    // The session must still respond, rather than being stuck in a write.
    c.send(commands::ECHO, b"alive").await;
    assert!(
        c.recv_command(commands::ECHO, Duration::from_secs(2))
            .await
            .is_some(),
        "the session blocked in a write and stopped serving"
    );
}

#[tokio::test]
async fn the_block_policy_still_waits_for_the_consumer() {
    // The other side of the contract: Block measures what the consumer can
    // absorb. Discarding updates instead would overstate its throughput.
    let f = fleet(10, 1);
    let name = f.names[0].clone();
    let cfg = SessionConfig {
        rate_mix: RateMix::uniform(50.0),
        backpressure: Backpressure::Block,
        ..Default::default()
    };
    let addr = start(Arc::clone(&f), cfg).await;
    let mut c = Client::connect(addr).await;
    c.handshake().await;

    let (request_id, _) = c.subscribe(&name).await;
    let updates = c
        .collect_updates(request_id, 5, Duration::from_secs(2))
        .await;
    assert!(updates.len() >= 3, "{} updates", updates.len());
}

#[tokio::test]
async fn subscriptions_keep_registering_while_a_client_stops_reading() {
    // A client that sends a burst of monitor starts and then stops reading
    // is a common load-test pattern, but it exposed this bug twice.
    //
    // The reply path used a blocking write to flush responses. Once the socket filled,
    // the session stalled inside that await and stopped reading commands,
    // leaving most of the burst unregistered. In one measurement, only 3,000 of 20,000
    // starts became live subscriptions. The server handled just one seventh of the
    // offered load, with no counter to report the shortfall.
    let f = fleet(400, 1);
    let cfg = SessionConfig {
        rate_mix: RateMix::uniform(200.0),
        tick_us: 1000,
        backpressure: Backpressure::Drop,
        high_water: 8192,
        ..Default::default()
    };
    let addr = start(Arc::clone(&f), cfg).await;
    let mut c = Client::connect(addr).await;
    c.handshake().await;

    // Open all channels first so the monitor starts can be sent in one burst.
    let mut pairs = Vec::new();
    for i in 0..300 {
        let cid = c.create_channel(&f.names[i].clone()).await.unwrap();
        let (rid, _) = c.monitor_init(cid).await;
        pairs.push((cid, rid));
    }
    for (cid, rid) in &pairs {
        c.monitor_start(*cid, *rid).await;
    }

    // Let the socket fill while the server continues processing monitor starts.
    tokio::time::sleep(Duration::from_millis(800)).await;

    // Verify that the session is still responsive after registering the burst.
    c.send(commands::ECHO, b"alive").await;
    assert!(
        c.recv_command(commands::ECHO, Duration::from_secs(2))
            .await
            .is_some(),
        "the session stalled while registering a burst of subscriptions"
    );
}

#[tokio::test]
async fn the_subscription_gauge_follows_what_is_live() {
    // This metric distinguishes low offered load from a slow scheduler.
    // Without it, producing only one seventh of the expected updates could
    // mean either that only one seventh of the subscriptions registered or
    // that the scheduler is seven times too slow. These require opposite
    // fixes, and the ambiguity caused two rounds of investigation before
    // anyone thought to count live subscriptions.
    let f = fleet(20, 1);
    let totals = mimus_serve::shared::SharedCounters::new();
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let addr = listener.local_addr().unwrap();
    let cfg = fast_config();
    let fleet = Arc::clone(&f);
    let shared = Arc::clone(&totals);
    tokio::spawn(async move {
        let (stream, _) = listener.accept().await.unwrap();
        let session = Session::new(cfg, fleet).unwrap().with_shared(shared);
        let _ = session.run(stream).await;
    });

    let mut c = Client::connect(addr).await;
    c.handshake().await;
    assert_eq!(totals.subscriptions(), 0);

    let mut pairs = Vec::new();
    for i in 0..5 {
        let cid = c.create_channel(&f.names[i].clone()).await.unwrap();
        let (rid, _) = c.monitor_init(cid).await;
        c.monitor_start(cid, rid).await;
        pairs.push((cid, rid));
    }
    tokio::time::sleep(Duration::from_millis(200)).await;
    assert_eq!(totals.subscriptions(), 5, "five starts, five live");

    // A channel that is opened and initialized but never started is not live.
    let cid = c.create_channel(&f.names[9].clone()).await.unwrap();
    let _ = c.monitor_init(cid).await;
    tokio::time::sleep(Duration::from_millis(200)).await;
    assert_eq!(totals.subscriptions(), 5, "an init is not a subscription");

    let (cid, rid) = pairs[0];
    c.monitor_start_with(cid, rid, commands::monitor::STOP)
        .await;
    tokio::time::sleep(Duration::from_millis(200)).await;
    assert_eq!(totals.subscriptions(), 4, "a stop puts one back");

    // Ending the session must release its remaining subscriptions.
    // Otherwise, the gauge keeps increasing across reconnections and can
    // report more live monitors than there are channels.
    drop(c);
    tokio::time::sleep(Duration::from_millis(400)).await;
    assert_eq!(
        totals.subscriptions(),
        0,
        "a closed session releases its own"
    );
}

#[tokio::test]
async fn the_wheel_delivers_the_rate_it_was_asked_for() {
    // Measure updates per wheel step rather than per second. A per-second
    // rate divides by the entire run, including the period before any
    // subscriptions existed and the wheel was intentionally idle. This
    // calculation made a correctly functioning wheel appear 30% too slow
    // during two rounds of investigation and led to an unnecessary scheduler
    // change.
    let f = fleet(500, 1);
    let cfg = SessionConfig {
        rate_mix: RateMix::uniform(20.0),
        tick_us: 1000,
        ..Default::default()
    };
    let addr = start(Arc::clone(&f), cfg).await;
    let mut c = Client::connect(addr).await;
    c.handshake().await;

    for i in 0..100 {
        let cid = c.create_channel(&f.names[i].clone()).await.unwrap();
        let (rid, _) = c.monitor_init(cid).await;
        c.monitor_start(cid, rid).await;
    }

    // Measure one subscription's cadence directly: at 20 Hz, it should
    // receive one update every 50 ms.
    let (cid, rid) = {
        let cid = c.create_channel(&f.names[200].clone()).await.unwrap();
        let (rid, _) = c.monitor_init(cid).await;
        c.monitor_start(cid, rid).await;
        (cid, rid)
    };
    let _ = cid;

    let began = std::time::Instant::now();
    let updates = c.collect_updates(rid, 9, Duration::from_secs(3)).await;
    let span = began.elapsed().as_secs_f64();
    assert!(updates.len() >= 6, "only {} updates", updates.len());

    // The initial update arrives immediately, so there is one fewer interval than updates.
    let observed = (updates.len() - 1) as f64 / span;
    assert!(
        observed > 12.0 && observed < 30.0,
        "asked for 20 Hz, delivered {observed} Hz over {span} s"
    );
}

// ------------------------------------------------------- connection drops

/// Whether the server has closed this connection, judged by a read that
/// returns end-of-stream before the deadline.
async fn closed_within(c: &mut Client, within: Duration) -> bool {
    matches!(
        tokio::time::timeout(within, c.stream.read_buf(&mut c.inbox)).await,
        Ok(Ok(0)) | Ok(Err(_))
    )
}

#[tokio::test]
async fn a_drop_request_closes_exactly_one_live_connection() {
    let dropper = Dropper::new();
    let cfg = SessionConfig {
        dropper: Some(Arc::clone(&dropper)),
        ..fast_config()
    };
    let f = fleet(10, 1);
    let mut a = Client::connect(start(Arc::clone(&f), cfg.clone()).await).await;
    let mut b = Client::connect(start(f, cfg).await).await;
    a.handshake().await;
    b.handshake().await;

    dropper.request();
    let closed_a = closed_within(&mut a, Duration::from_millis(500)).await;
    let closed_b = closed_within(&mut b, Duration::from_millis(500)).await;
    assert!(
        closed_a ^ closed_b,
        "one request must close one connection: a closed {closed_a}, b closed {closed_b}"
    );
}

#[tokio::test]
async fn without_a_request_a_connection_stays_open() {
    let dropper = Dropper::new();
    let cfg = SessionConfig {
        dropper: Some(dropper),
        ..fast_config()
    };
    let mut c = Client::connect(start(fleet(10, 1), cfg).await).await;
    c.handshake().await;
    assert!(!closed_within(&mut c, Duration::from_millis(300)).await);
}

#[tokio::test]
async fn a_put_or_an_rpc_refused_is_refused_not_left_unanswered() {
    // A run that serves no PUT or RPC answers their INIT with an error
    // status, as a PVXS server does for an operation its channel does not
    // implement; silence would leave the client waiting until its timeout.
    let f = fleet(4, 1);
    let cfg = SessionConfig {
        put: Put::Refuse,
        rpc: Rpc::Refuse,
        ..fast_config()
    };
    let addr = start(Arc::clone(&f), cfg).await;
    let mut c = Client::connect(addr).await;
    c.handshake().await;
    let cid = c.create_channel(&f.names[0].clone()).await.unwrap();

    for (command, request_id) in [(commands::PUT, 61), (commands::RPC, 62)] {
        let mut req = Vec::new();
        put_i32(&mut req, cid, LE);
        put_i32(&mut req, request_id, LE);
        req.push(commands::get::INIT);
        req.push(0xFF);
        c.send(command, &req).await;

        let frame = c
            .recv_command(command, Duration::from_millis(500))
            .await
            .unwrap_or_else(|| panic!("no reply to command {command:#04x}"));
        let mut r = Reader::new(&frame.payload, LE);
        assert_eq!(r.i32().unwrap(), request_id);
        assert_eq!(r.u8().unwrap(), commands::get::INIT);
        assert_eq!(r.u8().unwrap(), 0x02, "an error status");
        assert!(r.string().unwrap().contains("refused"));
    }

    // The connection is still good for what MIMUS does serve.
    let (request_id, _) = c.subscribe(&f.names[1].clone()).await;
    assert!(
        !c.collect_updates(request_id, 1, Duration::from_secs(2))
            .await
            .is_empty()
    );
}

// ------------------------------------------------------------- scenarios

/// Starts a session that follows the scenario stages of IOC 0, and returns
/// its address and the counters it publishes.
async fn start_staged(
    fleet: Arc<Fleet>,
    mut cfg: SessionConfig,
    stages: &Arc<mimus_serve::Stages>,
) -> (std::net::SocketAddr, Arc<mimus_serve::SharedCounters>) {
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let addr = listener.local_addr().unwrap();
    cfg.port = addr.port();
    cfg.stages = Some(Arc::clone(stages));
    let totals = mimus_serve::SharedCounters::new();
    let shared = Arc::clone(&totals);
    tokio::spawn(async move {
        let (stream, _) = listener.accept().await.unwrap();
        let session = Session::new(cfg, fleet).unwrap().with_shared(shared);
        session.run(stream).await;
    });
    (addr, totals)
}

impl Client {
    /// Collects every monitor update arriving within `within`, with the
    /// request it belongs to.
    async fn collect_any(&mut self, within: Duration) -> Vec<(i32, Vec<u8>)> {
        let deadline = tokio::time::Instant::now() + within;
        let mut out = Vec::new();
        loop {
            let left = deadline.saturating_duration_since(tokio::time::Instant::now());
            if left.is_zero() {
                return out;
            }
            let Some(frame) = self.recv_command(commands::MONITOR, left).await else {
                return out;
            };
            let mut r = Reader::new(&frame.payload, LE);
            let request_id = r.i32().unwrap();
            if r.u8().unwrap() & commands::monitor::INIT == 0 {
                out.push((request_id, r.rest().to_vec()));
            }
        }
    }

    /// Subscribes to every channel named, and drains their opening values.
    async fn subscribe_all(&mut self, names: &[String]) -> Vec<i32> {
        let mut ids = Vec::new();
        for name in names {
            ids.push(self.subscribe(name).await.0);
        }
        let _ = self.collect_any(Duration::from_millis(100)).await;
        ids
    }
}

/// The timestamp of an update of the fixture's templates: the seconds and
/// nanoseconds after the changed-set and the value.
fn stamp(body: &[u8]) -> &[u8] {
    &body[11..23]
}

#[tokio::test]
async fn a_burst_sends_one_update_per_subscribed_channel_at_one_instant() {
    // One update every hundred seconds: within the test, every update with
    // the burst's timestamp comes from the burst.
    let f = fleet(6, 1);
    let stages = mimus_serve::Stages::new(1);
    let cfg = SessionConfig {
        rate_mix: RateMix::uniform(0.01),
        ..Default::default()
    };
    let (addr, _) = start_staged(Arc::clone(&f), cfg, &stages).await;
    let mut c = Client::connect(addr).await;
    c.handshake().await;
    let ids = c.subscribe_all(&f.names).await;

    stages.burst(0, 1.0);
    let got = c.collect_any(Duration::from_millis(300)).await;
    let mut burst: Vec<i32> = got
        .iter()
        .filter(|(_, b)| stamp(b) == stamp(&got[0].1))
        .map(|(id, _)| *id)
        .collect();
    burst.sort_unstable();
    let mut want = ids.clone();
    want.sort_unstable();
    assert_eq!(
        burst, want,
        "one update from every channel, all at one instant"
    );

    // A burst of half the channels picks some of them, and no channel twice.
    stages.burst(0, 0.5);
    let got = c.collect_any(Duration::from_millis(300)).await;
    let mut half: Vec<i32> = got.iter().map(|(id, _)| *id).collect();
    half.sort_unstable();
    half.dedup();
    assert_eq!(half.len(), got.len(), "no channel twice");
    assert!(half.len() < ids.len(), "{} of {}", half.len(), ids.len());
}

#[tokio::test]
async fn a_frozen_ioc_holds_its_updates_and_resumes_with_one_per_channel() {
    let f = fleet(4, 1);
    let stages = mimus_serve::Stages::new(1);
    let (addr, totals) = start_staged(Arc::clone(&f), fast_config(), &stages).await;
    let mut c = Client::connect(addr).await;
    c.handshake().await;
    let ids = c.subscribe_all(&f.names).await;
    assert!(!c.collect_any(Duration::from_millis(100)).await.is_empty());

    stages.modify(0, |s| s.frozen = true);
    let _ = c.collect_any(Duration::from_millis(50)).await;
    let during = c.collect_any(Duration::from_millis(300)).await;
    assert!(
        during.is_empty(),
        "{} updates from a frozen IOC",
        during.len()
    );
    assert!(
        totals.snapshot().held > 0,
        "what fell due is counted as held"
    );

    stages.modify(0, |s| {
        *s = s.normal();
        s.bursts += 1;
        s.burst_share = 1.0;
    });
    let after = c.collect_any(Duration::from_millis(15)).await;
    let mut first: Vec<i32> = after
        .iter()
        .filter(|(_, b)| stamp(b) == stamp(&after[0].1))
        .map(|(id, _)| *id)
        .collect();
    first.sort_unstable();
    let mut want = ids.clone();
    want.sort_unstable();
    assert_eq!(first, want, "the resume sends every channel at once");
    let flowing = c.collect_any(Duration::from_millis(200)).await;
    assert!(
        flowing.len() >= ids.len() * 5,
        "and the rates resume: {}",
        flowing.len()
    );
}

#[tokio::test]
async fn a_gain_multiplies_the_rate_and_thinning_gives_it_back() {
    // Built for a gain of up to 4, run at 1, then at 4.
    let f = fleet(1, 1);
    let stages = mimus_serve::Stages::new(1);
    let cfg = SessionConfig {
        headroom: 4.0,
        ..fast_config()
    };
    let (addr, _) = start_staged(Arc::clone(&f), cfg, &stages).await;
    let mut c = Client::connect(addr).await;
    c.handshake().await;
    let ids = c.subscribe_all(&f.names).await;
    let window = Duration::from_millis(1000);

    let base = c.collect_updates(ids[0], 1000, window).await.len();
    assert!(
        (40..=60).contains(&base),
        "50 Hz with a headroom of 4: {base}"
    );

    stages.modify(0, |s| s.gain = 4.0);
    let _ = c.collect_any(Duration::from_millis(20)).await;
    let fast = c.collect_updates(ids[0], 1000, window).await;
    assert!(
        (160..=240).contains(&fast.len()),
        "four times 50 Hz: {}",
        fast.len()
    );
    let mut stamps: Vec<&[u8]> = fast.iter().map(|b| stamp(b)).collect();
    stamps.dedup();
    assert_eq!(stamps.len(), fast.len(), "no two updates share a timestamp");
}

#[tokio::test]
async fn an_ioc_going_down_closes_its_connections() {
    let f = fleet(2, 1);
    let stages = mimus_serve::Stages::new(1);
    let (addr, totals) = start_staged(Arc::clone(&f), fast_config(), &stages).await;
    let mut c = Client::connect(addr).await;
    c.handshake().await;
    let _ = c.subscribe_all(&f.names).await;

    stages.modify(0, |s| s.down = true);
    let mut buf = [0u8; 4096];
    let closed = tokio::time::timeout(Duration::from_secs(2), async {
        loop {
            match c.stream.read(&mut buf).await {
                Ok(0) | Err(_) => return,
                Ok(_) => continue,
            }
        }
    })
    .await;
    assert!(closed.is_ok(), "the connection was not closed");
    tokio::time::sleep(Duration::from_millis(50)).await;
    assert_eq!(totals.sessions_closed_down(), 1);
    assert_eq!(totals.subscriptions(), 0, "its subscriptions are released");
}

#[tokio::test]
async fn a_down_ioc_refuses_connections_and_comes_back_on_the_same_port() {
    let f = fleet(2, 1);
    let stages = mimus_serve::Stages::new(1);
    let cfg = SessionConfig {
        stages: Some(Arc::clone(&stages)),
        ..fast_config()
    };
    let ioc = mimus_serve::Ioc::bind(0, "127.0.0.1:0", cfg, Arc::clone(&f))
        .await
        .unwrap();
    let addr = ioc.addr;
    tokio::spawn(ioc.serve());

    let mut c = Client::connect(addr).await;
    c.handshake().await;
    let _ = c.subscribe_all(&f.names).await;

    stages.modify(0, |s| s.down = true);
    tokio::time::sleep(Duration::from_millis(100)).await;
    assert!(
        TcpStream::connect(addr).await.is_err(),
        "a down IOC refuses connections"
    );

    stages.normal(0);
    let back = tokio::time::timeout(Duration::from_secs(2), async {
        loop {
            if let Ok(s) = TcpStream::connect(addr).await {
                return s;
            }
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
    })
    .await
    .expect("the IOC came back");
    drop(back);
    let mut c = Client::connect(addr).await;
    c.handshake().await;
    let ids = c.subscribe_all(&f.names).await;
    assert!(
        !c.collect_updates(ids[0], 1, Duration::from_secs(1))
            .await
            .is_empty(),
        "and serves again"
    );
}

// -------------------------------------------------------------- activity

/// Seconds and nanoseconds of an update's timestamp, as nanoseconds.
fn stamp_of(body: &[u8]) -> i128 {
    let s = i64::from_le_bytes(body[11..19].try_into().unwrap());
    let ns = i32::from_le_bytes(body[19..23].try_into().unwrap());
    i128::from(s) * 1_000_000_000 + i128::from(ns)
}

#[tokio::test]
async fn channels_with_an_activity_model_post_in_bursts_and_fall_silent() {
    // 200 Hz, active a quarter of the time in bursts of ten updates: about
    // 150 updates in three seconds, in runs one period apart, between
    // silences many periods long.
    let f = fleet(1, 1);
    let stages = mimus_serve::Stages::new(1);
    let cfg = SessionConfig {
        rate_mix: RateMix::uniform(200.0),
        activity: Some(mimus_emit::Activity::new(0.25, 10.0).unwrap()),
        ..Default::default()
    };
    let (addr, totals) = start_staged(Arc::clone(&f), cfg, &stages).await;
    let mut c = Client::connect(addr).await;
    c.handshake().await;
    let ids = c.subscribe_all(&f.names).await;

    let got = c
        .collect_updates(ids[0], 10_000, Duration::from_secs(3))
        .await;
    assert!(
        (90..=220).contains(&got.len()),
        "a quarter of 600: {}",
        got.len()
    );
    let period = 5_000_000i128;
    let gaps: Vec<i128> = got
        .windows(2)
        .map(|w| stamp_of(&w[1]) - stamp_of(&w[0]))
        .collect();
    let in_bursts = gaps.iter().filter(|&&g| g < period * 3 / 2).count();
    let silences = gaps.iter().filter(|&&g| g > period * 5).count();
    assert!(
        in_bursts > gaps.len() / 2,
        "most updates follow one another a period apart: {in_bursts} of {}",
        gaps.len()
    );
    assert!(silences >= 3, "with silences between bursts: {silences}");
    assert!(
        totals.snapshot().quiet > 0,
        "what was not sent is counted as quiet"
    );
}

// ---------------------------------------------------------------- alarms

/// A profile whose `dbl` type carries an alarm variant: changed set
/// `03 ba 01`, then the value, a severity that goes 1, 2, 1, 0 as recorded,
/// and the timestamp.
fn alarm_fleet(pvs: u32) -> Arc<Fleet> {
    let mut p = profile();
    let mut alarm = Template::new("dbl+alarm", MONITOR);
    alarm
        .with_introspection(p.templates[0].introspection.clone().unwrap())
        .push_fixed(vec![0x03, 0xBA, 0x01])
        .push_slot(
            Slot::new(1, SlotWidth::Fixed { bytes: 8 }).with_samples(
                [11.0f64, 12.0, 13.0, 14.0]
                    .iter()
                    .map(|v| v.to_le_bytes().to_vec())
                    .collect(),
            ),
        )
        .push_slot(
            Slot::new(2, SlotWidth::Fixed { bytes: 4 }).with_samples(
                [1i32, 2, 1, 0]
                    .iter()
                    .map(|s| s.to_le_bytes().to_vec())
                    .collect(),
            ),
        )
        .push_slot(
            Slot::new(3, SlotWidth::Fixed { bytes: 8 }).with_role(SlotRole::TimestampSeconds),
        )
        .push_slot(Slot::new(4, SlotWidth::Fixed { bytes: 4 }).with_role(SlotRole::TimestampNanos));
    alarm.observations = 4;
    alarm.changes = vec!["value".into(), "alarm".into(), "timeStamp".into()];
    p.templates[0].with_variant(alarm);
    p.validate(0).unwrap();
    let spec = FleetSpec {
        iocs: 1,
        pvs,
        layout: Layout::Blocked,
        mix: vec![("dbl".into(), 1)],
        rate_mix: mimus_emit::RateMix::uniform(1.0),
        names: mimus_serve::NameTemplate::default_pattern("MIM"),
    };
    Arc::new(Fleet::build(&p, &spec).unwrap())
}

#[tokio::test]
async fn alarm_transitions_are_sent_in_place_of_ordinary_updates_in_the_order_recorded() {
    // At 50 Hz, 36 000 transitions an hour is one update in five.
    let f = alarm_fleet(1);
    let stages = mimus_serve::Stages::new(1);
    let cfg = SessionConfig {
        alarms: Some(36_000.0),
        ..fast_config()
    };
    let (addr, totals) = start_staged(Arc::clone(&f), cfg, &stages).await;
    let mut c = Client::connect(addr).await;
    c.handshake().await;

    // Every update is kept from the start. Draining the first ones, as
    // `subscribe_all` does, would also drain whatever transitions fell in
    // the drain, and how many do depends on the machine's timers: on
    // Windows the sequence then began at its second transition.
    let cid = c.create_channel(&f.names[0]).await.unwrap();
    let (request_id, _) = c.monitor_init(cid).await;
    c.monitor_start(cid, request_id).await;
    let mut got = c
        .collect_updates(request_id, 1000, Duration::from_secs(2))
        .await;
    // Then the monitor is stopped and what was already on its way is kept
    // too, so that the count the session publishes covers exactly what
    // arrived.
    c.monitor_start_with(cid, request_id, commands::monitor::STOP)
        .await;
    got.extend(
        c.collect_updates(request_id, 1000, Duration::from_millis(300))
            .await,
    );

    let alarms: Vec<&Vec<u8>> = got
        .iter()
        .filter(|b| b[..3] == [0x03, 0xBA, 0x01])
        .collect();
    let ordinary = got.iter().filter(|b| b[..3] == [0x03, 0x83, 0x01]).count();
    assert_eq!(alarms.len() + ordinary, got.len(), "only the two shapes");
    assert!(
        (8..=45).contains(&alarms.len()),
        "about one in five of {}: {}",
        got.len(),
        alarms.len()
    );

    // Each transition is the recorded one, value and severity together:
    // 11 with severity 1 first, then 12 with 2, 13 with 1, 14 with 0, again.
    let sent: Vec<(f64, i32)> = alarms
        .iter()
        .map(|b| {
            (
                f64::from_le_bytes(b[3..11].try_into().unwrap()),
                i32::from_le_bytes(b[11..15].try_into().unwrap()),
            )
        })
        .collect();
    let recorded = [(11.0, 1), (12.0, 2), (13.0, 1), (14.0, 0)];
    for (k, transition) in sent.iter().enumerate() {
        assert_eq!(
            *transition,
            recorded[k % 4],
            "transition {k} out of order: {sent:?}"
        );
    }
    assert_eq!(totals.snapshot().alarms, alarms.len() as u64);
}

#[tokio::test]
async fn without_alarms_asked_for_the_variant_is_never_sent() {
    let f = alarm_fleet(1);
    let stages = mimus_serve::Stages::new(1);
    let (addr, totals) = start_staged(Arc::clone(&f), fast_config(), &stages).await;
    let mut c = Client::connect(addr).await;
    c.handshake().await;
    let ids = c.subscribe_all(&f.names).await;
    let got = c
        .collect_updates(ids[0], 1000, Duration::from_millis(600))
        .await;
    assert!(!got.is_empty());
    assert!(got.iter().all(|b| b[..3] == [0x03, 0x83, 0x01]));
    assert_eq!(totals.snapshot().alarms, 0);
}

// ------------------------------------------------------------ large frames

/// Pixels in each frame of the image fixture: one megabyte, so that a frame
/// is larger than anything else these tests send by four orders of magnitude.
const PIXELS: usize = 1 << 20;

/// Encodes a descriptor shaped like an NTNDArray's, reduced to what the
/// fixture moves: the pixels in a union, a frame counter, and the two stamps.
///
/// ```text
///   bit 0  the structure          bit 3  dataTimeStamp (4, 5, 6)
///   bit 1  value                  bit 7  timeStamp (8, 9, 10)
///   bit 2  uniqueId
/// ```
fn ntndarray_descriptor() -> Vec<u8> {
    let mut d = vec![0xFF, 0xFD, 0x04, 0x00, 0x80];
    put_string(&mut d, "epics:nt/NTNDArray:1.0", LE);
    put_size(&mut d, 4, LE);
    put_string(&mut d, "value", LE);
    d.push(0x81);
    put_string(&mut d, "", LE);
    put_size(&mut d, 1, LE);
    put_string(&mut d, "ubyteValue", LE);
    d.push(0x2C);
    put_string(&mut d, "uniqueId", LE);
    d.push(0x22);
    for stamp in ["dataTimeStamp", "timeStamp"] {
        put_string(&mut d, stamp, LE);
        d.push(0x80);
        put_string(&mut d, "time_t", LE);
        put_size(&mut d, 3, LE);
        put_string(&mut d, "secondsPastEpoch", LE);
        d.push(0x23);
        put_string(&mut d, "nanoseconds", LE);
        d.push(0x22);
        put_string(&mut d, "userTag", LE);
        d.push(0x22);
    }
    d
}

/// The bytes before the pixels: the union's selector and the array's size.
fn pixels_prefix() -> Vec<u8> {
    let mut v = vec![0x00];
    put_size(&mut v, PIXELS, LE);
    v
}

/// A frame of the fixture: every pixel is `k`, so a frame names itself.
fn frame(k: u8) -> Vec<u8> {
    vec![k; PIXELS]
}

/// A stamp's three members, as calibration would leave them in a template:
/// two live slots and the user tag.
fn push_stamp(t: &mut Template, first_id: u16) {
    t.push_slot(
        Slot::new(first_id, SlotWidth::Fixed { bytes: 8 }).with_role(SlotRole::TimestampSeconds),
    )
    .push_slot(
        Slot::new(first_id + 1, SlotWidth::Fixed { bytes: 4 }).with_role(SlotRole::TimestampNanos),
    )
    .push_fixed(0i32.to_le_bytes().to_vec());
}

/// A profile with one image type, as calibration builds it with the image
/// kept whole: three frames replayed, the counter replayed beside them, both
/// stamps live. Its opening message was recorded with both stamps at
/// [`RECORDED_SECONDS`].
fn image_profile() -> Profile {
    let mut steady = Template::new("ntndarray_union", MONITOR);
    steady
        .with_introspection(Introspection {
            full: ntndarray_descriptor(),
            id_only: Some(vec![0xFF, 0xFE, 0x04, 0x00]),
        })
        // Changed set {1, 2, 3, 7}: value, uniqueId and the two stamps.
        .push_fixed([vec![0x01, 0x8E], pixels_prefix()].concat())
        .push_slot(
            Slot::new(1, SlotWidth::Fixed { bytes: PIXELS })
                .with_samples((0..3).map(frame).collect()),
        )
        .push_slot(
            Slot::new(2, SlotWidth::Fixed { bytes: 4 })
                .with_samples((101i32..104).map(|id| id.to_le_bytes().to_vec()).collect()),
        );
    push_stamp(&mut steady, 3);
    push_stamp(&mut steady, 5);
    steady.push_fixed(vec![0x00]);
    steady.observations = 30;

    let mut recorded = Vec::new();
    for _ in 0..2 {
        recorded.extend_from_slice(&RECORDED_SECONDS.to_le_bytes());
        recorded.extend_from_slice(&7i32.to_le_bytes());
        recorded.extend_from_slice(&0i32.to_le_bytes());
    }
    let mut opening = Template::new("ntndarray_union_initial", MONITOR);
    opening.push_fixed(
        [
            vec![0x01, 0x01],
            pixels_prefix(),
            frame(9),
            100i32.to_le_bytes().to_vec(),
            recorded,
            vec![0x00],
        ]
        .concat(),
    );
    opening.observations = 1;
    steady.with_initial(opening);

    let mut p = profile();
    p.templates = vec![steady];
    p.assignments = vec![Assignment {
        pv: "IMG".into(),
        template: "ntndarray_union".into(),
    }];
    p.validate(0).unwrap();
    p
}

/// Where the parts of an image update lie: after the changed set, the
/// selector, the size and the pixels come the counter and the two stamps.
const IMAGE_HEAD: usize = 2 + 1 + 5;
const UNIQUE_AT: usize = IMAGE_HEAD + PIXELS;
const DATA_STAMP_AT: usize = UNIQUE_AT + 4;
const STAMP_AT: usize = DATA_STAMP_AT + 16;
const IMAGE_LEN: usize = STAMP_AT + 16 + 1;

#[tokio::test]
async fn an_image_of_a_megabyte_arrives_whole_frame_after_frame() {
    let spec = FleetSpec {
        iocs: 1,
        pvs: 1,
        layout: Layout::Blocked,
        mix: vec![("ntndarray_union".into(), 1)],
        rate_mix: RateMix::uniform(50.0),
        names: mimus_serve::NameTemplate::default_pattern("MIM"),
    };
    let f = Arc::new(Fleet::build(&image_profile(), &spec).unwrap());
    assert!(f.unstamped_openings().is_empty());
    let cfg = SessionConfig {
        high_water: 16 << 20,
        ..fast_config()
    };
    let addr = start(Arc::clone(&f), cfg).await;
    let mut c = Client::connect(addr).await;
    c.handshake().await;
    let (request_id, intro) = c.subscribe(&f.names[0]).await;
    assert!(intro.ends_with(&ntndarray_descriptor()[1..]));

    let updates = c
        .collect_updates(request_id, 7, Duration::from_secs(5))
        .await;
    assert_eq!(
        updates.len(),
        7,
        "seven updates of a megabyte in five seconds"
    );

    // The opening message: the recorded frame, both stamps current.
    let opening = &updates[0];
    assert_eq!(opening.len(), IMAGE_LEN);
    assert!(opening[IMAGE_HEAD..UNIQUE_AT].iter().all(|&p| p == 9));
    assert_current(opening, DATA_STAMP_AT, "the opening's dataTimeStamp");
    assert_current(opening, STAMP_AT, "the opening's timeStamp");

    // Then the recorded frames in turn, each whole, each with the counter
    // recorded with it and current stamps.
    let mut seen = Vec::new();
    for u in &updates[1..] {
        assert_eq!(u.len(), IMAGE_LEN);
        assert_eq!(
            &u[..IMAGE_HEAD],
            &[vec![0x01, 0x8E], pixels_prefix()].concat()[..]
        );
        let k = u[IMAGE_HEAD];
        assert!(k < 3, "frame {k} was never recorded");
        assert!(
            u[IMAGE_HEAD..UNIQUE_AT].iter().all(|&p| p == k),
            "frame {k} arrived torn"
        );
        let unique = i32::from_le_bytes(u[UNIQUE_AT..DATA_STAMP_AT].try_into().unwrap());
        assert_eq!(
            unique,
            101 + i32::from(k),
            "the counter recorded with frame {k}"
        );
        assert_current(u, DATA_STAMP_AT, "dataTimeStamp");
        assert_current(u, STAMP_AT, "timeStamp");
        seen.push(k);
    }
    for k in 0..3u8 {
        assert!(seen.contains(&k), "frame {k} never replayed: {seen:?}");
    }
}

// ------------------------------------------------------------ writes and calls

/// A profile of one NTScalar double whose updates the walker can read, as
/// calibration leaves them: the value, the stamp's seconds and nanoseconds
/// (bits 1, 7, 8), the overrun set; its opening as in
/// [`profile_with_stamped_opening`].
fn writable_fleet() -> Arc<Fleet> {
    let mut p = profile_with_stamped_opening();
    let initial = p.templates[0].initial.take().unwrap();
    let mut steady = Template::new("nts", MONITOR);
    steady
        .with_introspection(Introspection {
            full: ntscalar_descriptor(),
            id_only: Some(vec![0xFF, 0xFE, 0x03, 0x00]),
        })
        .push_fixed(vec![0x02, 0x82, 0x01])
        .push_slot(
            Slot::new(1, SlotWidth::Fixed { bytes: 8 }).with_role(SlotRole::Value {
                scalar: ScalarType::F64,
            }),
        )
        .push_slot(
            Slot::new(2, SlotWidth::Fixed { bytes: 8 }).with_role(SlotRole::TimestampSeconds),
        )
        .push_slot(Slot::new(3, SlotWidth::Fixed { bytes: 4 }).with_role(SlotRole::TimestampNanos))
        .push_fixed(vec![0x00]);
    steady.observations = 100;
    steady.with_initial(*initial);
    p.templates = vec![steady];
    p.validate(0).unwrap();
    let spec = FleetSpec {
        iocs: 1,
        pvs: 2,
        layout: Layout::Blocked,
        mix: vec![("nts".into(), 1)],
        rate_mix: RateMix::uniform(50.0),
        names: mimus_serve::NameTemplate::default_pattern("MIM"),
    };
    Arc::new(Fleet::build(&p, &spec).unwrap())
}

/// Serves a fleet on one IOC that takes any number of connections, with
/// `cfg`, and returns its address.
async fn serve_ioc(fleet: Arc<Fleet>, cfg: SessionConfig) -> std::net::SocketAddr {
    let ioc = mimus_serve::Ioc::bind(0, "127.0.0.1:0", cfg, fleet)
        .await
        .unwrap();
    let addr = ioc.addr;
    tokio::spawn(ioc.serve());
    addr
}

impl Client {
    /// Sends a GET, PUT or RPC request: the channel, the request, the
    /// sub-command and what follows it.
    async fn gpr(&mut self, command: u8, cid: i32, ioid: i32, sub: u8, rest: &[u8]) {
        let mut p = Vec::new();
        put_i32(&mut p, cid, LE);
        put_i32(&mut p, ioid, LE);
        p.push(sub);
        p.extend_from_slice(rest);
        self.send(command, &p).await;
    }

    /// The reply to a GET, PUT or RPC request after its request ID and
    /// sub-command, which it checks.
    async fn gpr_reply(&mut self, command: u8, ioid: i32, sub: u8) -> Vec<u8> {
        let frame = self
            .recv_command(command, Duration::from_millis(500))
            .await
            .unwrap_or_else(|| panic!("no reply to command {command:#04x}"));
        let mut r = Reader::new(&frame.payload, LE);
        assert_eq!(r.i32().unwrap(), ioid);
        assert_eq!(r.u8().unwrap(), sub, "the sub-command is echoed");
        r.rest().to_vec()
    }

    /// Writes a double as `pvxput` does: INIT, then the value's bit and
    /// the value. Returns the status the write was answered with.
    async fn put_f64(&mut self, cid: i32, ioid: i32, v: f64) -> u8 {
        self.gpr(commands::PUT, cid, ioid, commands::get::INIT, &[0xFF])
            .await;
        let init = self
            .gpr_reply(commands::PUT, ioid, commands::get::INIT)
            .await;
        assert_eq!(init[0], 0xFF, "OK status");
        assert_eq!(&init[1..], &ntscalar_descriptor()[1..], "then the type");
        let mut value = vec![0x01, 0x02];
        value.extend_from_slice(&v.to_le_bytes());
        self.gpr(commands::PUT, cid, ioid, 0x00, &value).await;
        self.gpr_reply(commands::PUT, ioid, 0x00).await[0]
    }

    /// Reads a channel once and returns the double it carries.
    async fn get_f64(&mut self, cid: i32, ioid: i32) -> f64 {
        self.gpr(commands::GET, cid, ioid, commands::get::INIT, &[0xFF])
            .await;
        self.gpr_reply(commands::GET, ioid, commands::get::INIT)
            .await;
        self.gpr(commands::GET, cid, ioid, 0x00, &[]).await;
        let body = self.gpr_reply(commands::GET, ioid, 0x00).await;
        assert_eq!(&body[..3], &[0xFF, 0x01, 0x01], "OK, then the whole value");
        f64::from_le_bytes(body[3..11].try_into().unwrap())
    }
}

#[tokio::test]
async fn a_value_written_is_read_back_and_carried_on_every_connection() {
    let f = writable_fleet();
    let cfg = SessionConfig {
        written: Some(mimus_serve::Written::new(f.instances.len())),
        ..fast_config()
    };
    let addr = serve_ioc(Arc::clone(&f), cfg).await;

    let mut writer = Client::connect(addr).await;
    writer.handshake().await;
    let cid = writer.create_channel(&f.names[0]).await.unwrap();
    assert_eq!(writer.put_f64(cid, 70, 42.5).await, 0xFF, "OK status");
    // A read right after the write returns it.
    assert_eq!(writer.get_f64(cid, 71).await, 42.5);

    // Another connection subscribes: the opening value and each update
    // carry what was written, each with a current stamp.
    let mut reader = Client::connect(addr).await;
    reader.handshake().await;
    let (rid, _) = reader.subscribe(&f.names[0]).await;
    let updates = reader.collect_updates(rid, 4, Duration::from_secs(2)).await;
    assert_eq!(updates.len(), 4);
    let opening = &updates[0];
    assert_eq!(&opening[..2], &[0x01, 0x01]);
    assert_eq!(f64::from_le_bytes(opening[2..10].try_into().unwrap()), 42.5);
    assert_current(opening, OPENING_SECONDS_AT, "the opening");
    for u in &updates[1..] {
        assert_eq!(&u[..3], &[0x02, 0x82, 0x01]);
        assert_eq!(f64::from_le_bytes(u[3..11].try_into().unwrap()), 42.5);
        assert_current(u, 11, "an update");
    }

    // The other channel of the type was not written to.
    let other = writer.create_channel(&f.names[1]).await.unwrap();
    assert_ne!(writer.get_f64(other, 72).await, 42.5);
}

#[tokio::test]
async fn a_client_reads_the_value_it_is_about_to_write_over() {
    // The 0x40 bit asks for the present value rather than writing one, as
    // a PVXS client does before it builds its value from the one present.
    let f = writable_fleet();
    let addr = start(Arc::clone(&f), fast_config()).await;
    let mut c = Client::connect(addr).await;
    c.handshake().await;
    let cid = c.create_channel(&f.names[0]).await.unwrap();
    c.gpr(commands::PUT, cid, 80, commands::get::INIT, &[0xFF])
        .await;
    c.gpr_reply(commands::PUT, 80, commands::get::INIT).await;
    c.gpr(commands::PUT, cid, 80, commands::put::GET, &[]).await;
    let body = c.gpr_reply(commands::PUT, 80, commands::put::GET).await;
    assert_eq!(&body[..3], &[0xFF, 0x01, 0x01], "OK, then the whole value");
    assert_current(&body[1..], OPENING_SECONDS_AT, "the value present");
}

#[tokio::test]
async fn a_write_in_the_other_byte_order_is_read_in_it() {
    const BE: ByteOrder = ByteOrder::Big;
    let f = writable_fleet();
    let addr = start(Arc::clone(&f), fast_config()).await;
    let mut c = Client::connect(addr).await;
    c.handshake().await;
    let cid = c.create_channel(&f.names[0]).await.unwrap();
    c.gpr(commands::PUT, cid, 90, commands::get::INIT, &[0xFF])
        .await;
    c.gpr_reply(commands::PUT, 90, commands::get::INIT).await;

    let mut p = Vec::new();
    put_i32(&mut p, cid, BE);
    put_i32(&mut p, 90, BE);
    p.push(0x00);
    p.extend_from_slice(&[0x01, 0x02]);
    p.extend_from_slice(&42.5f64.to_be_bytes());
    let hdr = Header::application(
        commands::PUT,
        p.len() as i32,
        BE,
        Direction::FromClient,
        Segmentation::None,
    );
    c.stream.write_all(&hdr.encode()).await.unwrap();
    c.stream.write_all(&p).await.unwrap();
    assert_eq!(c.gpr_reply(commands::PUT, 90, 0x00).await[0], 0xFF);
    assert_eq!(c.get_f64(cid, 91).await, 42.5, "kept in the server's order");
}

#[tokio::test]
async fn a_write_that_is_not_of_the_channel_s_type_is_refused_and_changes_nothing() {
    let f = writable_fleet();
    let addr = start(Arc::clone(&f), fast_config()).await;
    let mut c = Client::connect(addr).await;
    c.handshake().await;
    let cid = c.create_channel(&f.names[0]).await.unwrap();
    let before = c.get_f64(cid, 100).await;
    c.gpr(commands::PUT, cid, 101, commands::get::INIT, &[0xFF])
        .await;
    c.gpr_reply(commands::PUT, 101, commands::get::INIT).await;
    // The value's bit, and four bytes of a double.
    c.gpr(commands::PUT, cid, 101, 0x00, &[0x01, 0x02, 0, 0, 0, 0])
        .await;
    assert_ne!(c.gpr_reply(commands::PUT, 101, 0x00).await[0], 0xFF);
    assert_eq!(c.get_f64(cid, 102).await, before);
}

#[tokio::test]
async fn an_accepted_write_is_answered_and_counted_and_changes_nothing() {
    let f = writable_fleet();
    let stages = mimus_serve::Stages::new(1);
    let cfg = SessionConfig {
        put: Put::Accept,
        ..fast_config()
    };
    let (addr, totals) = start_staged(Arc::clone(&f), cfg, &stages).await;
    let mut c = Client::connect(addr).await;
    c.handshake().await;
    let cid = c.create_channel(&f.names[0]).await.unwrap();
    let before = c.get_f64(cid, 110).await;
    assert_eq!(c.put_f64(cid, 111, 42.5).await, 0xFF);
    assert_eq!(c.get_f64(cid, 112).await, before);
    // Counted when the session publishes, on its next tick.
    tokio::time::sleep(Duration::from_millis(50)).await;
    let (rid, _) = c.subscribe(&f.names[0]).await;
    let _ = c.collect_updates(rid, 2, Duration::from_secs(1)).await;
    let counted = totals.snapshot();
    assert_eq!(counted.puts, 1, "the write, not its INIT");
    // Header, server id, request id, sub-command, then the changed set and
    // the double.
    assert_eq!(counted.put_bytes, 8 + 4 + 4 + 1 + 2 + 8);
}

#[tokio::test]
async fn an_rpc_gets_the_channel_s_value_in_full_whatever_it_asks() {
    let f = writable_fleet();
    let stages = mimus_serve::Stages::new(1);
    let (addr, totals) = start_staged(Arc::clone(&f), fast_config(), &stages).await;
    let mut c = Client::connect(addr).await;
    c.handshake().await;
    let cid = c.create_channel(&f.names[0]).await.unwrap();
    assert_eq!(c.put_f64(cid, 120, 42.5).await, 0xFF);

    c.gpr(commands::RPC, cid, 121, commands::get::INIT, &[0xFF])
        .await;
    assert_eq!(
        c.gpr_reply(commands::RPC, 121, commands::get::INIT).await,
        vec![0xFF],
        "the INIT reply is a status alone"
    );
    // An NTURI-like request MIMUS does not read: its type, then its value.
    let mut request = vec![0x80];
    put_string(&mut request, "epics:nt/NTURI:1.0", LE);
    put_size(&mut request, 1, LE);
    put_string(&mut request, "path", LE);
    request.push(0x60);
    put_string(&mut request, "anything", LE);
    c.gpr(commands::RPC, cid, 121, 0x00, &request).await;
    let reply = c.gpr_reply(commands::RPC, 121, 0x00).await;

    // A status and the channel's type, then its value, every field, with
    // no changed set before it and no overrun set after it.
    // The stored descriptor begins with the OK status.
    let desc = ntscalar_descriptor();
    assert_eq!(&reply[..desc.len()], &desc[..]);
    let value = &reply[desc.len()..];
    assert_eq!(value.len(), OPENING_SECONDS_AT - 2 + 8 + 4 + 4);
    assert_eq!(f64::from_le_bytes(value[..8].try_into().unwrap()), 42.5);
    assert_current(value, OPENING_SECONDS_AT - 2, "the reply");

    tokio::time::sleep(Duration::from_millis(50)).await;
    let (rid, _) = c.subscribe(&f.names[0]).await;
    let _ = c.collect_updates(rid, 2, Duration::from_secs(1)).await;
    let counted = totals.snapshot();
    assert_eq!((counted.puts, counted.rpcs), (1, 1));
}

// ------------------------------------------------ an IOC's back-pressure

/// Serves an IOC on an ephemeral port, every connection it accepts, and
/// returns its address and the counters its sessions publish.
async fn serve_counted(
    fleet: Arc<Fleet>,
    cfg: SessionConfig,
) -> (std::net::SocketAddr, Arc<mimus_serve::SharedCounters>) {
    let ioc = mimus_serve::Ioc::bind(0, "127.0.0.1:0", cfg, fleet)
        .await
        .unwrap();
    let addr = ioc.addr;
    let totals = ioc.totals();
    tokio::spawn(ioc.serve());
    (addr, totals)
}

/// The IOC policy, with a rate high enough, and a send buffer small
/// enough, that a client that stops reading leaves the session holding
/// what follows within a few milliseconds.
fn ioc_config() -> SessionConfig {
    SessionConfig {
        rate_mix: RateMix::uniform(1000.0),
        backpressure: Backpressure::Ioc,
        send_buffer: Some(16 * 1024),
        high_water: 256 << 20,
        ..Default::default()
    }
}

/// The same, with the policy of a PVXS IOC before 1.5.0.
fn ioc14_config() -> SessionConfig {
    SessionConfig {
        backpressure: Backpressure::Ioc14,
        ..ioc_config()
    }
}

impl Client {
    /// Connects with a receive buffer of about `window` bytes, so that a
    /// client that stops reading leaves the server holding what follows.
    async fn connect_with_window(addr: std::net::SocketAddr, window: u32) -> Self {
        let socket = tokio::net::TcpSocket::new_v4().unwrap();
        socket.set_recv_buffer_size(window).unwrap();
        let stream = socket.connect(addr).await.unwrap();
        stream.set_nodelay(true).unwrap();
        Self {
            stream,
            framer: Framer::new(),
            inbox: BytesMut::with_capacity(64 * 1024),
            next_id: 1,
        }
    }

    /// Asks for a monitor without waiting for the reply.
    async fn monitor_init_unread(&mut self, server_cid: i32) -> i32 {
        let request_id = self.id();
        let mut p = Vec::new();
        put_i32(&mut p, server_cid, LE);
        put_i32(&mut p, request_id, LE);
        p.push(commands::monitor::INIT);
        p.push(0xFF);
        self.send(commands::MONITOR, &p).await;
        request_id
    }

    /// Reads to the end of the connection and counts the monitor updates
    /// that arrive, opening values included.
    async fn count_updates_to_the_end(&mut self, within: Duration) -> u64 {
        let mut n = 0;
        while let Some(frame) = self.recv_command(commands::MONITOR, within).await {
            let mut r = Reader::new(&frame.payload, LE);
            let _ = r.i32().unwrap();
            if r.u8().unwrap() & commands::monitor::INIT == 0 {
                n += 1;
            }
        }
        n
    }
}

/// When an update of the fixture's templates was stamped, in nanoseconds.
fn update_ns(body: &[u8]) -> i128 {
    let s = stamp(body);
    i128::from(i64::from_le_bytes(s[..8].try_into().unwrap())) * 1_000_000_000
        + i128::from(i32::from_le_bytes(s[8..].try_into().unwrap()))
}

/// The widest gap between the stamps of consecutive updates, in
/// milliseconds.
fn widest_gap_ms(updates: &[Vec<u8>]) -> i128 {
    updates
        .windows(2)
        .map(|w| update_ns(&w[1]) - update_ns(&w[0]))
        .max()
        .unwrap_or(0)
        / 1_000_000
}

/// Waits until no connection is behind, for at most `within`.
async fn caught_up(totals: &mimus_serve::SharedCounters, within: Duration) -> bool {
    let deadline = tokio::time::Instant::now() + within;
    while totals.behind() > 0 {
        if tokio::time::Instant::now() >= deadline {
            return false;
        }
        tokio::time::sleep(Duration::from_millis(10)).await;
    }
    true
}

#[tokio::test]
async fn the_ioc_1_4_policy_keeps_what_a_frozen_client_does_not_read() {
    // A client stopped, or in a long pause, reads nothing and sends
    // nothing. A PVXS IOC before 1.5.0 keeps what it has for it, with no
    // limit, until the connection times out: when the client comes back,
    // every update is there. Nothing is dropped or written over, and the
    // session keeps its own cadence meanwhile.
    let f = fleet(80, 1);
    let (addr, totals) = serve_counted(Arc::clone(&f), ioc14_config()).await;
    let mut c = Client::connect_with_window(addr, 4096).await;
    c.handshake().await;
    let ids = c.subscribe_all(&f.names[..40]).await;

    tokio::time::sleep(Duration::from_millis(1000)).await;
    assert_eq!(totals.behind(), 1, "the session holds what is not read");
    assert!(
        totals.backlog_peak() > 64 * 1024,
        "{} bytes waited",
        totals.backlog_peak()
    );

    let updates = c
        .collect_updates(ids[0], 100_000, Duration::from_millis(2500))
        .await;
    assert!(updates.len() > 2000, "{} updates", updates.len());
    assert!(
        widest_gap_ms(&updates) < 100,
        "an update went missing: a gap of {} ms",
        widest_gap_ms(&updates)
    );
    assert!(caught_up(&totals, Duration::from_secs(2)).await);
    let counted = totals.snapshot();
    assert_eq!(counted.dropped_backpressure, 0);
    assert_eq!((counted.squashed, counted.suspensions), (0, 0));
    assert!(counted.behind_us >= 500_000, "{} µs", counted.behind_us);
}

#[tokio::test]
async fn under_ioc_1_4_a_slow_client_still_talking_suspends_the_connection() {
    // A client that falls behind but still sends, as an echo every fifteen
    // seconds does, finds the IOC's send buffer over its limit: a PVXS IOC
    // before 1.5.0 then stops reading, and each subscription keeps four
    // updates, the newest written over the last, until what waits has
    // drained to half the limit.
    let f = fleet(80, 1);
    let cfg = SessionConfig {
        send_limit: Some(8 * 1024),
        ..ioc14_config()
    };
    let (addr, totals) = serve_counted(Arc::clone(&f), cfg).await;
    let mut c = Client::connect_with_window(addr, 4096).await;
    c.handshake().await;
    let ids = c.subscribe_all(&f.names[..40]).await;

    tokio::time::sleep(Duration::from_millis(300)).await;
    c.send(commands::ECHO, b"still here").await;
    tokio::time::sleep(Duration::from_millis(700)).await;
    let counted = totals.snapshot();
    assert_eq!(counted.suspensions, 1, "the echo found too much waiting");
    assert!(counted.squashed > 1000, "{} written over", counted.squashed);

    let updates = c
        .collect_updates(ids[0], 100_000, Duration::from_millis(2500))
        .await;
    assert!(
        widest_gap_ms(&updates) > 300,
        "the updates written over leave a gap: {} ms",
        widest_gap_ms(&updates)
    );
    assert!(caught_up(&totals, Duration::from_secs(2)).await);
    // The echo is answered once the client has caught up.
    c.send(commands::ECHO, b"and now").await;
    assert!(
        c.recv_command(commands::ECHO, Duration::from_secs(2))
            .await
            .is_some()
    );
    assert_eq!(totals.snapshot().dropped_backpressure, 0);
}

#[tokio::test]
async fn the_ioc_policy_writes_over_for_a_frozen_client_once_the_limit_waits() {
    // From PVXS 1.5.0, an IOC holds no more than its limit for a client that
    // does not read, whether the client sends anything or not: past it,
    // each subscription keeps four updates, the newest written over the
    // last, until less waits. A client back from a pause finds a gap.
    let f = fleet(80, 1);
    let cfg = SessionConfig {
        send_limit: Some(8 * 1024),
        ..ioc_config()
    };
    let (addr, totals) = serve_counted(Arc::clone(&f), cfg).await;
    let mut c = Client::connect_with_window(addr, 4096).await;
    c.handshake().await;
    let ids = c.subscribe_all(&f.names[..40]).await;

    tokio::time::sleep(Duration::from_millis(1000)).await;
    assert_eq!(totals.behind(), 1, "the client is behind");
    let counted = totals.snapshot();
    assert!(
        counted.suspensions >= 1,
        "the limit was reached without a word from the client"
    );
    assert!(counted.squashed > 1000, "{} written over", counted.squashed);
    assert!(
        totals.backlog_peak() < 16 * 1024,
        "{} bytes waited, past the limit",
        totals.backlog_peak()
    );

    let updates = c
        .collect_updates(ids[0], 100_000, Duration::from_millis(2500))
        .await;
    assert!(
        widest_gap_ms(&updates) > 300,
        "the updates written over leave a gap: {} ms",
        widest_gap_ms(&updates)
    );
    assert!(caught_up(&totals, Duration::from_secs(2)).await);
    assert_eq!(totals.snapshot().dropped_backpressure, 0);
}

#[tokio::test]
async fn under_the_ioc_policy_a_connection_behind_still_reads() {
    // PVXS 1.5.0 stopped suspending reads: a client far behind is still
    // heard. Before it, the first message from such a client suspended the
    // connection, and the next was not read until the client caught up.
    for (policy, heard) in [(Backpressure::Ioc, 2), (Backpressure::Ioc14, 1)] {
        let f = fleet(80, 1);
        let cfg = SessionConfig {
            send_limit: Some(8 * 1024),
            backpressure: policy,
            ..ioc_config()
        };
        let (addr, totals) = serve_counted(Arc::clone(&f), cfg).await;
        let mut c = Client::connect_with_window(addr, 4096).await;
        c.handshake().await;
        let cid = c.create_channel(&f.names[0]).await.unwrap();
        let request_id = c.monitor_init_pipelined(cid, 4).await;
        c.subscribe_all(&f.names[1..40]).await;
        c.monitor_start(cid, request_id).await;

        tokio::time::sleep(Duration::from_millis(700)).await;
        c.monitor_ack(cid, request_id, 0, 1).await;
        tokio::time::sleep(Duration::from_millis(200)).await;
        c.monitor_ack(cid, request_id, 0, 1).await;
        tokio::time::sleep(Duration::from_millis(300)).await;
        assert_eq!(
            totals.snapshot().pipeline_acks,
            heard,
            "acknowledgements read under {policy}"
        );
    }
}

#[tokio::test]
async fn a_monitor_without_credit_queues_and_writes_over_under_the_ioc_policy() {
    // Out of credit, a PVXS subscription holds its updates rather than
    // dropping them: four, the newest over the last. The credit that comes
    // back takes the four first, then what falls due.
    let f = fleet(10, 1);
    let cfg = SessionConfig {
        rate_mix: RateMix::uniform(200.0),
        pipeline: mimus_serve::session::Pipeline::Strict,
        backpressure: Backpressure::Ioc,
        ..Default::default()
    };
    let (addr, totals) = serve_counted(Arc::clone(&f), cfg).await;
    let mut c = Client::connect(addr).await;
    c.handshake().await;
    let cid = c.create_channel(&f.names[0]).await.unwrap();
    let request_id = c.monitor_init_pipelined(cid, 2).await;
    c.monitor_start(cid, request_id).await;

    let before = c
        .collect_updates(request_id, 10, Duration::from_millis(400))
        .await;
    assert_eq!(before.len(), 2, "the opening value and one update");

    c.monitor_ack(cid, request_id, 0, 10).await;
    let after = c
        .collect_updates(request_id, 20, Duration::from_millis(300))
        .await;
    assert_eq!(after.len(), 10, "ten credits, ten updates");
    // The fourth held is the newest due before the credit came back.
    let held_gap = (update_ns(&after[3]) - update_ns(&after[2])) / 1_000_000;
    assert!(held_gap > 200, "{held_gap} ms between the third and fourth");
    let counted = totals.snapshot();
    assert_eq!(counted.flow_control_holds, 0);
    assert!(counted.squashed > 50, "{} written over", counted.squashed);
}

#[tokio::test]
async fn the_ioc_policy_closes_a_connection_silent_for_the_timeout() {
    // A PVXS IOC closes a connection that has sent nothing for its timeout;
    // a client sends an echo well within it, and keeps its connection.
    let f = fleet(10, 1);
    let cfg = SessionConfig {
        rate_mix: RateMix::uniform(50.0),
        conn_timeout: Duration::from_millis(400),
        ..ioc_config()
    };
    let (addr, totals) = serve_counted(Arc::clone(&f), cfg).await;
    let mut talking = Client::connect(addr).await;
    talking.handshake().await;
    talking.subscribe(&f.names[0]).await;
    let mut silent = Client::connect(addr).await;
    silent.handshake().await;
    silent.subscribe(&f.names[1]).await;

    for _ in 0..10 {
        talking.send(commands::ECHO, b"here").await;
        let _ = talking.collect_any(Duration::from_millis(100)).await;
    }
    assert_eq!(totals.sessions_timed_out(), 1);
    assert_eq!(
        silent
            .count_updates_to_the_end(Duration::from_millis(500))
            .await
            .min(1),
        1,
        "what was sent before the close still arrives"
    );
    assert!(
        silent.recv(Duration::from_millis(200)).await.is_none(),
        "closed"
    );
    talking.send(commands::ECHO, b"still").await;
    assert!(
        talking
            .recv_command(commands::ECHO, Duration::from_secs(1))
            .await
            .is_some()
    );
}

#[tokio::test]
async fn the_ioc_1_4_policy_closes_a_connection_past_the_high_water_mark() {
    // An IOC before PVXS 1.5.0 keeps what a client does not read until it
    // runs out of memory; MIMUS stops at the high-water mark, closes, and
    // counts what it never sent.
    let f = fleet(80, 1);
    let cfg = SessionConfig {
        high_water: 64 * 1024,
        ..ioc14_config()
    };
    let (addr, totals) = serve_counted(Arc::clone(&f), cfg).await;
    let mut c = Client::connect_with_window(addr, 4096).await;
    c.handshake().await;
    c.subscribe_all(&f.names[..40]).await;
    tokio::time::sleep(Duration::from_millis(1500)).await;
    assert_eq!(totals.sessions_overflowed(), 1);
    assert!(totals.snapshot().unsent > 0);
}

#[tokio::test]
async fn what_reaches_the_client_is_what_was_emitted_less_what_was_never_sent() {
    // A connection closed with updates still in MIMUS's send buffer: those
    // were emitted, and never written. What the client reads to the end is
    // the difference, exactly.
    let f = fleet(80, 1);
    let dropper = Dropper::new();
    let cfg = SessionConfig {
        rate_mix: RateMix::uniform(1000.0),
        backpressure: Backpressure::Drop,
        dropper: Some(Arc::clone(&dropper)),
        send_buffer: Some(16 * 1024),
        ..Default::default()
    };
    let (addr, totals) = serve_counted(Arc::clone(&f), cfg).await;
    let mut c = Client::connect_with_window(addr, 4096).await;
    c.handshake().await;
    // Channels first, then monitors, without reading between: every update
    // stays unread until the count.
    let mut cids = Vec::new();
    for name in &f.names[..40] {
        cids.push(c.create_channel(name).await.unwrap());
    }
    for &cid in &cids {
        let rid = c.monitor_init_unread(cid).await;
        c.monitor_start(cid, rid).await;
    }
    tokio::time::sleep(Duration::from_millis(500)).await;
    dropper.request();
    tokio::time::sleep(Duration::from_millis(200)).await;

    let read = c.count_updates_to_the_end(Duration::from_millis(500)).await;
    let counted = totals.snapshot();
    assert!(counted.unsent > 0, "the drop policy's buffer held some");
    assert_eq!(read, counted.emitted - counted.unsent);
}

// ------------------------------------------------ a peer that sends anything

/// SplitMix64, seeded, so that a failure names the case that reproduces it.
struct Rng(u64);

impl Rng {
    fn next(&mut self) -> u64 {
        self.0 = self.0.wrapping_add(0x9E37_79B9_7F4A_7C15);
        let mut z = self.0;
        z = (z ^ (z >> 30)).wrapping_mul(0xBF58_476D_1CE4_E5B9);
        z = (z ^ (z >> 27)).wrapping_mul(0x94D0_49BB_1331_11EB);
        z ^ (z >> 31)
    }
    fn below(&mut self, n: usize) -> usize {
        (self.next() % n as u64) as usize
    }
    fn chance(&mut self, one_in: usize) -> bool {
        self.below(one_in) == 0
    }
    fn bytes(&mut self, max: usize) -> Vec<u8> {
        let n = self.below(max + 1);
        (0..n).map(|_| self.next() as u8).collect()
    }
    fn pick<T: Copy>(&mut self, from: &[T]) -> T {
        from[self.below(from.len())]
    }
}

/// What the peer knows: the channels and requests it opened, so that its
/// messages name real ones as often as not.
#[derive(Default)]
struct Known {
    channels: Vec<i32>,
    requests: Vec<i32>,
}

/// A message from a peer that follows the grammar loosely: real commands,
/// real and invented identifiers, sub-commands real and not, values right,
/// damaged and random.
fn any_message(rng: &mut Rng, names: &[String], known: &mut Known) -> (bool, u8, Vec<u8>) {
    let sid = |rng: &mut Rng, known: &Known| {
        if !known.channels.is_empty() && !rng.chance(4) {
            rng.pick(&known.channels)
        } else {
            rng.next() as i32
        }
    };
    let ioid = |rng: &mut Rng, known: &mut Known| {
        if !known.requests.is_empty() && rng.chance(2) {
            rng.pick(&known.requests)
        } else {
            let id = (rng.next() % 64) as i32;
            known.requests.push(id);
            id
        }
    };
    let name = |rng: &mut Rng| {
        if rng.chance(3) {
            String::from_utf8_lossy(&rng.bytes(20)).into_owned()
        } else {
            names[rng.below(names.len())].clone()
        }
    };
    // The value of a PUT to the writable fixture: the changed set, then the
    // double, right or not.
    let put_value = |rng: &mut Rng| -> Vec<u8> {
        match rng.below(4) {
            0 => {
                let mut v = vec![0x01, 0x02];
                v.extend_from_slice(&(rng.next() as f64).to_le_bytes());
                v
            }
            1 => {
                let mut v = vec![0x01, 0x01];
                v.extend(rng.bytes(40));
                v
            }
            _ => rng.bytes(24),
        }
    };
    let request = |rng: &mut Rng| -> Vec<u8> {
        match rng.below(5) {
            0 => vec![0xFF],
            1 => vec![0x80, 0x00, 0x00],
            2 => {
                // record[queueSize=…], right or not.
                let mut d = vec![0x80, 0x00, 0x01];
                put_string(&mut d, "record", LE);
                d.extend_from_slice(&[0x80, 0x00, 0x01]);
                put_string(&mut d, "_options", LE);
                d.extend_from_slice(&[0x80, 0x00, 0x01]);
                put_string(&mut d, "queueSize", LE);
                d.push(0x60);
                put_string(&mut d, &format!("{}", rng.next() as i64 % 10), LE);
                d
            }
            _ => rng.bytes(32),
        }
    };
    let gpr_subs = [0x08u8, 0x00, 0x40, 0x10, 0x48, 0x50, 0x08, 0x00];
    let monitor_subs = [0x08u8, 0x88, 0x44, 0x04, 0x10, 0x80, 0x00, 0x44];
    match rng.below(16) {
        0 => (false, commands::ECHO, rng.bytes(32)),
        1 => {
            let mut p = Vec::new();
            put_i32(&mut p, rng.next() as i32, LE);
            p.push(rng.pick(&[0x00u8, 0x01, 0x80, 0x81]));
            p.extend_from_slice(&[0; 19]);
            put_size(&mut p, 1, LE);
            put_string(&mut p, "tcp", LE);
            let n = rng.below(4);
            put_i16(&mut p, n as i16, LE);
            for _ in 0..n {
                put_i32(&mut p, rng.next() as i32, LE);
                put_string(&mut p, &name(rng), LE);
            }
            (false, commands::SEARCH, p)
        }
        2 | 3 => {
            let mut p = Vec::new();
            let n = 1 + rng.below(3);
            put_i16(&mut p, n as i16, LE);
            for _ in 0..n {
                put_i32(&mut p, rng.next() as i32 & 0xFFFF, LE);
                put_string(&mut p, &name(rng), LE);
            }
            (false, commands::CREATE_CHANNEL, p)
        }
        4 => {
            let mut p = Vec::new();
            put_i32(&mut p, sid(rng, known), LE);
            put_i32(&mut p, rng.next() as i32, LE);
            (false, commands::DESTROY_CHANNEL, p)
        }
        5..=8 => {
            let command = rng.pick(&[
                commands::GET,
                commands::PUT,
                commands::RPC,
                commands::MONITOR,
            ]);
            let mut p = Vec::new();
            put_i32(&mut p, sid(rng, known), LE);
            put_i32(&mut p, ioid(rng, known), LE);
            let sub = if command == commands::MONITOR {
                rng.pick(&monitor_subs)
            } else {
                rng.pick(&gpr_subs)
            };
            p.push(sub);
            if sub & 0x08 != 0 {
                p.extend(request(rng));
                if sub & 0x80 != 0 {
                    put_i32(&mut p, rng.below(8) as i32, LE);
                }
            } else if command == commands::MONITOR && sub == 0x80 {
                put_i32(&mut p, rng.below(16) as i32, LE);
            } else if command == commands::PUT {
                p.extend(put_value(rng));
            } else if command == commands::RPC {
                p.extend(request(rng));
            } else if rng.chance(3) {
                p.extend(rng.bytes(16));
            }
            (false, command, p)
        }
        9 => {
            let mut p = Vec::new();
            put_i32(&mut p, sid(rng, known), LE);
            put_i32(&mut p, ioid(rng, known), LE);
            (false, commands::DESTROY_REQUEST, p)
        }
        10 => {
            let mut p = Vec::new();
            put_i32(&mut p, sid(rng, known), LE);
            put_i32(&mut p, ioid(rng, known), LE);
            put_string(&mut p, &name(rng), LE);
            (false, commands::GET_FIELD, p)
        }
        11 => (true, rng.pick(&[0u8, 1, 2, 3, 4, 0x7F]), Vec::new()),
        12 => (false, commands::CONNECTION_VALIDATION, rng.bytes(16)),
        _ => (false, rng.next() as u8, rng.bytes(48)),
    }
}

/// A configuration drawn from every policy MIMUS has.
fn any_config(rng: &mut Rng) -> SessionConfig {
    SessionConfig {
        rate_mix: RateMix::uniform([1.0, 50.0, 500.0][rng.below(3)]),
        tick_us: 1000,
        backpressure: [
            Backpressure::Block,
            Backpressure::Drop,
            Backpressure::Ioc,
            Backpressure::Ioc14,
        ][rng.below(4)],
        pipeline: if rng.chance(2) {
            mimus_serve::session::Pipeline::Strict
        } else {
            mimus_serve::session::Pipeline::Permissive
        },
        put: [Put::Apply, Put::Accept, Put::Refuse][rng.below(3)],
        rpc: [Rpc::Value, Rpc::Refuse][rng.below(2)],
        coalesce_us: [0, 0, 200][rng.below(3)],
        high_water: [1 << 20, 4096, 64 << 20][rng.below(3)],
        send_limit: [None, Some(1024)][rng.below(2)],
        conn_timeout: Duration::from_secs(5),
        ..Default::default()
    }
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_session_survives_whatever_a_peer_sends() {
    // A session may answer, refuse or close; it may not panic, and it may
    // not stop answering a peer that still talks while it is open.
    let sessions: u64 = std::env::var("MIMUS_FUZZ_SESSIONS")
        .ok()
        .and_then(|v| v.parse().ok())
        .unwrap_or(40);
    // MIMUS_FUZZ_SEED replays one case, and MIMUS_FUZZ_TRACE prints it.
    let only: Option<u64> = std::env::var("MIMUS_FUZZ_SEED")
        .ok()
        .and_then(|v| v.parse().ok());
    let trace = std::env::var_os("MIMUS_FUZZ_TRACE").is_some();
    for seed in only.map_or(0..sessions, |s| s..s + 1) {
        let mut rng = Rng(seed.wrapping_mul(0x2545_F491_4F6C_DD1D));
        let f = if rng.chance(2) {
            writable_fleet()
        } else {
            fleet(10, 1)
        };
        let names: Vec<String> = f.names.clone();
        let cfg = any_config(&mut rng);
        if trace {
            eprintln!(
                "seed {seed}: {} {} put {} rpc {} coalesce {} high water {} send limit {:?}",
                cfg.backpressure,
                cfg.pipeline,
                cfg.put,
                cfg.rpc,
                cfg.coalesce_us,
                cfg.high_water,
                cfg.send_limit
            );
        }
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let addr = listener.local_addr().unwrap();
        let session = tokio::spawn({
            let f = Arc::clone(&f);
            let mut cfg = cfg;
            cfg.port = addr.port();
            async move {
                let (stream, _) = listener.accept().await.unwrap();
                Session::new(cfg, f).unwrap().run(stream).await
            }
        });
        let mut c = Client::connect(addr).await;
        let mut alive = true;
        // A session waits for the peer's validation before it answers
        // anything else, so only a peer that gave it is owed answers.
        let validated = !rng.chance(5);
        if validated {
            c.handshake().await;
        } else {
            // Garbage before the handshake.
            alive = c.stream.write_all(&rng.bytes(64)).await.is_ok();
        }
        let mut known = Known::default();
        let steps = rng.below(60);
        for step in 0..steps {
            if !alive {
                break;
            }
            let (control, command, payload) = any_message(&mut rng, &names, &mut known);
            let seg = if !control && rng.chance(12) {
                rng.pick(&[
                    Segmentation::First,
                    Segmentation::Middle,
                    Segmentation::Last,
                ])
            } else {
                Segmentation::None
            };
            let hdr = if control {
                Header::control(command, rng.next() as i32, LE, Direction::FromClient)
            } else {
                Header::application(
                    command,
                    payload.len() as i32,
                    LE,
                    Direction::FromClient,
                    seg,
                )
            };
            let mut bytes = hdr.encode().to_vec();
            bytes.extend_from_slice(&payload);
            if trace {
                eprintln!("  {step}: {hdr} {:02x?}", &payload[..payload.len().min(24)]);
            }
            // A message cut short, now and then: the rest never comes, so
            // it is the last.
            let cut = rng.chance(30);
            if cut {
                bytes.truncate(rng.below(bytes.len()));
            }
            alive = c.stream.write_all(&bytes).await.is_ok();
            if cut {
                break;
            }
            // Read what came back, and note the channels created.
            while let Some(frame) = c.recv(Duration::from_millis(5)).await {
                if trace {
                    eprintln!(
                        "    <- {} {:02x?}",
                        frame.header,
                        &frame.payload[..frame.payload.len().min(16)]
                    );
                }
                if frame.header.command == commands::CREATE_CHANNEL && frame.payload.len() >= 9 {
                    let mut r = Reader::new(&frame.payload, LE);
                    let _client = r.i32().unwrap();
                    let server = r.i32().unwrap();
                    if r.u8().unwrap() == 0xFF {
                        known.channels.push(server);
                    }
                }
            }
            // Now and then, is it still there?
            if step % 10 == 9 && alive && validated {
                let _ = c
                    .stream
                    .write_all(&{
                        let h = Header::application(
                            commands::ECHO,
                            2,
                            LE,
                            Direction::FromClient,
                            Segmentation::None,
                        );
                        let mut b = h.encode().to_vec();
                        b.extend_from_slice(b"ok");
                        b
                    })
                    .await;
                let answered = c
                    .recv_command(commands::ECHO, Duration::from_secs(3))
                    .await
                    .is_some();
                let closed = session.is_finished();
                if trace && !answered {
                    eprintln!(
                        "  no echo: inbox {} bytes {:02x?}, framer {:?}",
                        c.inbox.len(),
                        &c.inbox[..c.inbox.len().min(48)],
                        c.framer.next_frame(&mut c.inbox.clone())
                    );
                }
                assert!(
                    answered || closed || c.framer.is_reassembling(),
                    "seed {seed}: the session neither answered nor closed after {step} messages"
                );
                alive = answered;
            }
        }
        drop(c);
        match tokio::time::timeout(Duration::from_secs(8), session).await {
            Ok(Ok(_end)) => {}
            Ok(Err(e)) => panic!("seed {seed}: the session panicked: {e}"),
            Err(_) => panic!("seed {seed}: the session did not end after its peer left"),
        }
    }
}
