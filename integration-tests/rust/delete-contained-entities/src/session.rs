use std::io::Write;
use std::process::ExitCode;
use std::sync::atomic::{AtomicU8, Ordering};
use std::sync::{Arc, Condvar, Mutex};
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
const WAIT_STEP_SEC: i32 = 1;

const PHASE_RUNNING: u8 = 0;
const PHASE_DELETING: u8 = 1;
const PHASE_DELETED: u8 = 2;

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
    fn new() -> Arc<Self> {
        Arc::new(Self {
            flag: Mutex::new(false),
            cv: Condvar::new(),
        })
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

fn fail_if_torn_down(phase: &AtomicU8, cb: &str, topic: &str) {
    let p = phase.load(Ordering::SeqCst);
    if p == PHASE_RUNNING {
        return;
    }
    let when = if p == PHASE_DELETING { "during" } else { "after" };
    eprintln!(
        "FAIL: listener fired {} delete_contained_entities: {} on {}",
        when, cb, topic
    );
    let _ = std::io::stderr().flush();
    std::process::exit(1);
}

struct SessionWriterListener {
    phase: Arc<AtomicU8>,
    ready: Arc<ReadyEvent>,
    topic_name: &'static str,
}

impl ext::DataWriterListenerEx for SessionWriterListener {
    fn on_publication_matched(
        &self,
        _w: Option<DDS::DataWriter>,
        _s: DDS::PublicationMatchedStatus,
    ) {
        fail_if_torn_down(&self.phase, "on_publication_matched", self.topic_name);
    }

    fn on_reliable_reader_ready(&self, _reader_handle: DDS::InstanceHandle_t, is_ready: bool) {
        if is_ready {
            self.ready.set();
        }
    }
}

struct SessionReaderListener {
    phase: Arc<AtomicU8>,
    matched: Arc<ReadyEvent>,
    topic_name: &'static str,
}

impl DDS::DataReaderListener for SessionReaderListener {
    fn on_subscription_matched(
        &self,
        _r: Option<DDS::DataReader>,
        s: DDS::SubscriptionMatchedStatus,
    ) {
        fail_if_torn_down(&self.phase, "on_subscription_matched", self.topic_name);
        if s.current_count > 0 {
            self.matched.set();
        }
    }
}

fn main() -> ExitCode {
    let domain_id = parse_domain();
    let phase = Arc::new(AtomicU8::new(PHASE_RUNNING));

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
    let Some(pub_) = dp.create_publisher(&pub_qos, None, 0) else {
        eprintln!("FAIL: create_publisher() failed");
        return ExitCode::FAILURE;
    };

    let mut dw_qos = DDS::DataWriterQos::default();
    pub_.get_default_datawriter_qos(&mut dw_qos);
    dw_qos.reliability.kind = DDS::ReliabilityQosPolicyKind::RELIABLE_RELIABILITY_QOS;
    dw_qos.history.kind = DDS::HistoryQosPolicyKind::KEEP_ALL_HISTORY_QOS;

    let Some(z_pub) = runtime::as_zzdds_publisher(&pub_) else {
        eprintln!("FAIL: as_zzdds_publisher() failed");
        return ExitCode::FAILURE;
    };

    let out1_ready = ReadyEvent::new();
    let out2_ready = ReadyEvent::new();

    let Some(out1_dw) = z_pub.create_datawriter_ex(
        &out1_topic,
        &dw_qos,
        Some(Arc::new(SessionWriterListener {
            phase: Arc::clone(&phase),
            ready: Arc::clone(&out1_ready),
            topic_name: "SessionOut1",
        })),
        DDS::PUBLICATION_MATCHED_STATUS,
    ) else {
        eprintln!("FAIL: create_datawriter_ex() failed");
        return ExitCode::FAILURE;
    };
    let Some(out2_dw) = z_pub.create_datawriter_ex(
        &out2_topic,
        &dw_qos,
        Some(Arc::new(SessionWriterListener {
            phase: Arc::clone(&phase),
            ready: Arc::clone(&out2_ready),
            topic_name: "SessionOut2",
        })),
        DDS::PUBLICATION_MATCHED_STATUS,
    ) else {
        eprintln!("FAIL: create_datawriter_ex() failed");
        return ExitCode::FAILURE;
    };
    println!("Create writer for topic: SessionOut1");
    println!("Create writer for topic: SessionOut2");

    let sub_qos = DDS::SubscriberQos::default();
    let Some(sub) = dp.create_subscriber(&sub_qos, None, 0) else {
        eprintln!("FAIL: create_subscriber() failed");
        return ExitCode::FAILURE;
    };

    let mut dr_qos = DDS::DataReaderQos::default();
    sub.get_default_datareader_qos(&mut dr_qos);
    dr_qos.reliability.kind = DDS::ReliabilityQosPolicyKind::RELIABLE_RELIABILITY_QOS;
    dr_qos.history.kind = DDS::HistoryQosPolicyKind::KEEP_ALL_HISTORY_QOS;

    let in_matched = ReadyEvent::new();
    let cft_matched = ReadyEvent::new();

    let Some(in_dr) = sub.create_datareader(
        &in_topic,
        &dr_qos,
        Some(Arc::new(SessionReaderListener {
            phase: Arc::clone(&phase),
            matched: Arc::clone(&in_matched),
            topic_name: "SessionIn",
        })),
        DDS::SUBSCRIPTION_MATCHED_STATUS,
    ) else {
        eprintln!("FAIL: create_datareader(SessionIn) failed");
        return ExitCode::FAILURE;
    };
    println!("Create reader for topic: SessionIn");

    let empty_params: DDS::StringSeq = Vec::new();
    let Some(cft) =
        dp.create_contentfilteredtopic("SessionIn_cft", &in_topic, "seq >= 0", &empty_params)
    else {
        eprintln!("FAIL: create_contentfilteredtopic() failed");
        return ExitCode::FAILURE;
    };
    let Some(_cft_dr) = sub.create_datareader(
        &cft,
        &dr_qos,
        Some(Arc::new(SessionReaderListener {
            phase: Arc::clone(&phase),
            matched: Arc::clone(&cft_matched),
            topic_name: "SessionIn_cft",
        })),
        DDS::SUBSCRIPTION_MATCHED_STATUS,
    ) else {
        eprintln!("FAIL: create_datareader(SessionIn_cft) failed");
        return ExitCode::FAILURE;
    };
    println!("Create reader for topic: SessionIn_cft");

    let Some(ws) = DDS::WaitSet::create() else {
        eprintln!("FAIL: WaitSet/ReadCondition setup failed");
        return ExitCode::FAILURE;
    };
    let Some(in_rc) = in_dr.create_readcondition(
        DDS::ANY_SAMPLE_STATE,
        DDS::ANY_VIEW_STATE,
        DDS::ANY_INSTANCE_STATE,
    ) else {
        eprintln!("FAIL: WaitSet/ReadCondition setup failed");
        return ExitCode::FAILURE;
    };
    if runtime::waitset_attach_condition(&ws, &in_rc) != DDS::RETCODE_OK {
        eprintln!("FAIL: WaitSet/ReadCondition setup failed");
        return ExitCode::FAILURE;
    }

    let out1_writer = SessionEventDataWriter::new(out1_dw.clone());
    let out2_writer = SessionEventDataWriter::new(out2_dw.clone());
    let in_reader = SessionEventDataReader::new(in_dr);

    if !out1_ready.wait(READER_READY_TIMEOUT) || !out2_ready.wait(READER_READY_TIMEOUT) {
        eprintln!(
            "FAIL: no reliable reader became ready within {}s",
            READER_READY_TIMEOUT.as_secs()
        );
        return ExitCode::FAILURE;
    }
    if !in_matched.wait(READER_READY_TIMEOUT) || !cft_matched.wait(READER_READY_TIMEOUT) {
        eprintln!(
            "FAIL: readers not matched within {}s",
            READER_READY_TIMEOUT.as_secs()
        );
        return ExitCode::FAILURE;
    }

    for seq in 0..SAMPLE_COUNT {
        let ev = SessionEvent { seq };
        if out1_writer.write(&ev, DDS::HANDLE_NIL) != DDS::RETCODE_OK
            || out2_writer.write(&ev, DDS::HANDLE_NIL) != DDS::RETCODE_OK
        {
            eprintln!("FAIL: write() failed at seq={}", seq);
            return ExitCode::FAILURE;
        }
    }
    println!(
        "Session: wrote {} samples on SessionOut1/SessionOut2",
        SAMPLE_COUNT
    );

    let mut received: i32 = 0;
    let wait_step = DDS::Duration_t {
        sec: WAIT_STEP_SEC,
        nanosec: 0,
    };
    let deadline = Instant::now() + RECEIVE_TIMEOUT;
    while received < RECEIVE_TARGET {
        if Instant::now() > deadline {
            eprintln!(
                "FAIL: session did not receive from peer (got {})",
                received
            );
            return ExitCode::FAILURE;
        }
        match runtime::waitset_wait(&ws, wait_step.clone()) {
            Ok(_active) => {}
            Err(rc) if rc == DDS::RETCODE_TIMEOUT => continue,
            Err(rc) => {
                eprintln!("FAIL: WaitSet.wait() returned {}", rc);
                return ExitCode::FAILURE;
            }
        }
        match in_reader.take_n(
            SAMPLE_COUNT,
            DDS::ANY_SAMPLE_STATE,
            DDS::ANY_VIEW_STATE,
            DDS::ANY_INSTANCE_STATE,
        ) {
            Ok(samples) => {
                for s in samples {
                    if s.valid_data {
                        received += 1;
                    }
                }
            }
            Err(e) => {
                eprintln!("FAIL: take_n() failed: {}", e);
                return ExitCode::FAILURE;
            }
        }
    }
    println!("Session: received {} samples from peer.", received);

    // Deleting a reliable writer drops what its readers have not
    // acknowledged: wait for the peer's acks before the teardown.
    let ack_timeout = DDS::Duration_t { sec: 10, nanosec: 0 };
    for dw in [&out1_dw, &out2_dw] {
        let ack_rc = dw.wait_for_acknowledgments(&ack_timeout);
        if ack_rc != DDS::RETCODE_OK {
            eprintln!("FAIL: wait_for_acknowledgments() returned {}", ack_rc);
            return ExitCode::FAILURE;
        }
    }

    phase.store(PHASE_DELETING, Ordering::SeqCst);
    let rc1 = dp.delete_contained_entities();
    if rc1 != DDS::RETCODE_OK {
        eprintln!("FAIL: delete_contained_entities() returned {}", rc1);
        return ExitCode::FAILURE;
    }
    phase.store(PHASE_DELETED, Ordering::SeqCst);

    let rc2 = factory.delete_participant(&dp);
    if rc2 != DDS::RETCODE_OK {
        eprintln!(
            "FAIL: delete_participant() returned {} after delete_contained_entities",
            rc2
        );
        return ExitCode::FAILURE;
    }

    let _ = ws.destroy();
    let _ = factory.destroy();
    println!("Session: torn down via delete_contained_entities.");
    let _ = std::io::stdout().flush();
    ExitCode::SUCCESS
}
