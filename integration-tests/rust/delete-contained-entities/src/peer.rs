use std::io::Write;
use std::process::ExitCode;
use std::sync::{Arc, Condvar, Mutex};
use std::thread;
use std::time::{Duration, Instant};

use zzdds::{ext, runtime, DDS};

#[path = "../build/gen/session_event.rs"]
#[allow(dead_code)]
mod session_event;
#[path = "../build/gen/session_event_zzdds.rs"]
mod session_event_zzdds;
use session_event_zzdds::{
    SessionEvent, SessionEventDataReader, SessionEventDataWriter, SessionEventTypeSupport,
};

const SAMPLE_COUNT: i32 = 5;
const RECEIVE_TARGET: i32 = 2;
const READER_READY_TIMEOUT: Duration = Duration::from_secs(10);
const RECEIVE_TIMEOUT: Duration = Duration::from_secs(20);
const DISCONNECT_TIMEOUT: Duration = Duration::from_secs(30);
const POLL_PERIOD: Duration = Duration::from_millis(20);

fn parse_domain() -> DDS::DomainId_t {
    let args: Vec<String> = std::env::args().skip(1).collect();
    for i in 0..args.len().saturating_sub(1) {
        if args[i] == "-d" || args[i] == "--domain" {
            if let Ok(d) = args[i + 1].parse() {
                return d;
            }
        }
    }
    0
}

struct ReadyEvent {
    flag: Mutex<bool>,
    cv: Condvar,
}

impl ReadyEvent {
    fn new() -> Self {
        Self {
            flag: Mutex::new(false),
            cv: Condvar::new(),
        }
    }

    fn set(&self) {
        let mut g = self.flag.lock().unwrap();
        *g = true;
        self.cv.notify_all();
    }

    fn wait(&self, timeout: Duration) -> bool {
        let deadline = Instant::now() + timeout;
        let mut g = self.flag.lock().unwrap();
        while !*g {
            let now = Instant::now();
            if now >= deadline {
                return false;
            }
            let (ng, _) = self.cv.wait_timeout(g, deadline - now).unwrap();
            g = ng;
        }
        true
    }
}

struct MatchCounts {
    ever_matched: bool,
    matched_count: i32,
}

struct MatchState {
    reader_ready: ReadyEvent,
    counts: Mutex<MatchCounts>,
}

impl MatchState {
    fn new() -> Arc<Self> {
        Arc::new(Self {
            reader_ready: ReadyEvent::new(),
            counts: Mutex::new(MatchCounts {
                ever_matched: false,
                matched_count: 0,
            }),
        })
    }
}

struct PeerWriterListener {
    state: Arc<MatchState>,
}

impl ext::DataWriterListenerEx for PeerWriterListener {
    fn on_publication_matched(
        &self,
        _w: Option<DDS::DataWriter>,
        s: DDS::PublicationMatchedStatus,
    ) {
        let mut g = self.state.counts.lock().unwrap();
        g.matched_count = s.current_count;
        if s.current_count > 0 {
            g.ever_matched = true;
        }
    }

    fn on_reliable_reader_ready(&self, _reader_handle: DDS::InstanceHandle_t, is_ready: bool) {
        if is_ready {
            self.state.reader_ready.set();
        }
    }
}

struct PeerReaderListener {
    state: Arc<MatchState>,
}

impl DDS::DataReaderListener for PeerReaderListener {
    fn on_subscription_matched(
        &self,
        _r: Option<DDS::DataReader>,
        s: DDS::SubscriptionMatchedStatus,
    ) {
        let mut g = self.state.counts.lock().unwrap();
        g.matched_count = s.current_count;
        if s.current_count > 0 {
            g.ever_matched = true;
        }
    }
}

fn main() -> ExitCode {
    let domain_id = parse_domain();

    let Some(factory) = ext::DomainParticipantFactory::create() else {
        eprintln!("FAIL: DomainParticipantFactory::create() failed");
        return ExitCode::FAILURE;
    };
    let dp_qos = DDS::DomainParticipantQos::default();
    let Some(dp) = factory.create_participant(domain_id, &dp_qos, None, 0) else {
        eprintln!("FAIL: create_participant() failed on domain {}", domain_id);
        return ExitCode::FAILURE;
    };
    if SessionEventTypeSupport::register_as(&dp, "SessionEvent") != DDS::RETCODE_OK {
        eprintln!("FAIL: register SessionEventTypeSupport failed");
        return ExitCode::FAILURE;
    }

    let topic_qos = DDS::TopicQos::default();
    let Some(out1_topic) = dp.create_topic("SessionOut1", "SessionEvent", &topic_qos, None, 0) else {
        eprintln!("FAIL: create_topic() failed");
        return ExitCode::FAILURE;
    };
    let Some(out2_topic) = dp.create_topic("SessionOut2", "SessionEvent", &topic_qos, None, 0) else {
        eprintln!("FAIL: create_topic() failed");
        return ExitCode::FAILURE;
    };
    let Some(in_topic) = dp.create_topic("SessionIn", "SessionEvent", &topic_qos, None, 0) else {
        eprintln!("FAIL: create_topic() failed");
        return ExitCode::FAILURE;
    };
    println!("Create topic: SessionOut1");
    println!("Create topic: SessionOut2");
    println!("Create topic: SessionIn");

    let pub_qos = DDS::PublisherQos::default();
    let sub_qos = DDS::SubscriberQos::default();
    let Some(pub_) = dp.create_publisher(&pub_qos, None, 0) else {
        eprintln!("FAIL: create_publisher/create_subscriber failed");
        return ExitCode::FAILURE;
    };
    let Some(sub) = dp.create_subscriber(&sub_qos, None, 0) else {
        eprintln!("FAIL: create_publisher/create_subscriber failed");
        return ExitCode::FAILURE;
    };

    let mut dw_qos = DDS::DataWriterQos::default();
    pub_.get_default_datawriter_qos(&mut dw_qos);
    dw_qos.reliability.kind = DDS::ReliabilityQosPolicyKind::RELIABLE_RELIABILITY_QOS;
    dw_qos.history.kind = DDS::HistoryQosPolicyKind::KEEP_ALL_HISTORY_QOS;

    let writer_state = MatchState::new();
    let out1_state = MatchState::new();
    let out2_state = MatchState::new();

    let Some(z_pub) = runtime::as_zzdds_publisher(&pub_) else {
        eprintln!("FAIL: as_zzdds_publisher() failed");
        return ExitCode::FAILURE;
    };
    let Some(in_dw) = z_pub.create_datawriter_ex(
        &in_topic,
        &dw_qos,
        Some(Arc::new(PeerWriterListener {
            state: Arc::clone(&writer_state),
        })),
        DDS::PUBLICATION_MATCHED_STATUS,
    ) else {
        eprintln!("FAIL: create_datawriter(SessionIn) failed");
        return ExitCode::FAILURE;
    };
    println!("Create writer for topic: SessionIn");

    let mut dr_qos = DDS::DataReaderQos::default();
    sub.get_default_datareader_qos(&mut dr_qos);
    dr_qos.reliability.kind = DDS::ReliabilityQosPolicyKind::RELIABLE_RELIABILITY_QOS;
    dr_qos.history.kind = DDS::HistoryQosPolicyKind::KEEP_ALL_HISTORY_QOS;

    let Some(out1_dr) = sub.create_datareader(
        &out1_topic,
        &dr_qos,
        Some(Arc::new(PeerReaderListener {
            state: Arc::clone(&out1_state),
        })),
        DDS::SUBSCRIPTION_MATCHED_STATUS,
    ) else {
        eprintln!("FAIL: create_datareader() failed");
        return ExitCode::FAILURE;
    };
    let Some(out2_dr) = sub.create_datareader(
        &out2_topic,
        &dr_qos,
        Some(Arc::new(PeerReaderListener {
            state: Arc::clone(&out2_state),
        })),
        DDS::SUBSCRIPTION_MATCHED_STATUS,
    ) else {
        eprintln!("FAIL: create_datareader() failed");
        return ExitCode::FAILURE;
    };
    println!("Create reader for topic: SessionOut1");
    println!("Create reader for topic: SessionOut2");

    let in_writer = SessionEventDataWriter::new(in_dw);
    let out1_reader = SessionEventDataReader::new(out1_dr);
    let out2_reader = SessionEventDataReader::new(out2_dr);

    if !writer_state.reader_ready.wait(READER_READY_TIMEOUT) {
        eprintln!(
            "FAIL: no reliable reader became ready within {}s",
            READER_READY_TIMEOUT.as_secs()
        );
        return ExitCode::FAILURE;
    }

    for seq in 0..SAMPLE_COUNT {
        if in_writer.write(&SessionEvent { seq }, DDS::HANDLE_NIL) != DDS::RETCODE_OK {
            eprintln!("FAIL: write() failed at seq={}", seq);
            return ExitCode::FAILURE;
        }
    }
    println!("Peer: wrote {} samples on SessionIn", SAMPLE_COUNT);

    let mut r1: i32 = 0;
    let mut r2: i32 = 0;
    let deadline = Instant::now() + RECEIVE_TIMEOUT;
    while r1 < RECEIVE_TARGET || r2 < RECEIVE_TARGET {
        if Instant::now() > deadline {
            eprintln!(
                "FAIL: peer did not receive from session (out1={} out2={})",
                r1, r2
            );
            return ExitCode::FAILURE;
        }
        if let Ok(samples) = out1_reader.take_n(
            SAMPLE_COUNT,
            DDS::ANY_SAMPLE_STATE,
            DDS::ANY_VIEW_STATE,
            DDS::ANY_INSTANCE_STATE,
        ) {
            for s in samples {
                if s.valid_data {
                    r1 += 1;
                }
            }
        }
        if let Ok(samples) = out2_reader.take_n(
            SAMPLE_COUNT,
            DDS::ANY_SAMPLE_STATE,
            DDS::ANY_VIEW_STATE,
            DDS::ANY_INSTANCE_STATE,
        ) {
            for s in samples {
                if s.valid_data {
                    r2 += 1;
                }
            }
        }
        if r1 < RECEIVE_TARGET || r2 < RECEIVE_TARGET {
            thread::sleep(POLL_PERIOD);
        }
    }
    println!("Peer: received from session (out1={} out2={}).", r1, r2);

    let deadline = Instant::now() + DISCONNECT_TIMEOUT;
    loop {
        let done = {
            let wg = writer_state.counts.lock().unwrap();
            let o1g = out1_state.counts.lock().unwrap();
            let o2g = out2_state.counts.lock().unwrap();
            wg.ever_matched
                && wg.matched_count == 0
                && o1g.ever_matched
                && o1g.matched_count == 0
                && o2g.ever_matched
                && o2g.matched_count == 0
        };
        if done {
            break;
        }
        if Instant::now() > deadline {
            eprintln!(
                "FAIL: peer never saw a clean disconnect within {}s",
                DISCONNECT_TIMEOUT.as_secs()
            );
            return ExitCode::FAILURE;
        }
        thread::sleep(POLL_PERIOD);
    }

    println!("Peer: session disconnected cleanly.");
    let _ = std::io::stdout().flush();
    let _ = dp.delete_contained_entities();
    let _ = factory.delete_participant(&dp);
    let _ = factory.destroy();
    ExitCode::SUCCESS
}
