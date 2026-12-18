use std::io::{self, Write};
use std::process::ExitCode;
use std::sync::{Arc, Mutex};
use std::thread;
use std::time::{Duration, Instant};

use zzdds::DDS;

#[path = "../build/gen/liveliness_event.rs"]
#[allow(dead_code)]
mod liveliness_event;
#[path = "../build/gen/liveliness_event_zzdds.rs"]
mod liveliness_event_zzdds;
use liveliness_event_zzdds::{LivelinessEvent, LivelinessEventDataWriter, LivelinessEventTypeSupport};

const LEASE_DURATION_SEC: i32 = 2;
const WRITE_PERIOD: Duration = Duration::from_millis(500);
const WRITE_COUNT: i32 = 16;
const MATCH_TIMEOUT: Duration = Duration::from_secs(40);
const DRAIN_TIMEOUT: Duration = Duration::from_secs(15);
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

fn log_line(msg: &str) {
    println!("{}", msg);
    let _ = io::stdout().flush();
}

struct WriterState {
    matched_count: i32,
    liveliness_lost_count: i32,
}

impl WriterState {
    fn new() -> Self {
        Self {
            matched_count: 0,
            liveliness_lost_count: 0,
        }
    }
}

struct WriterListener {
    state: Arc<Mutex<WriterState>>,
}

impl DDS::DataWriterListener for WriterListener {
    fn on_liveliness_lost(
        &self,
        _w: Option<DDS::DataWriter>,
        _s: DDS::LivelinessLostStatus,
    ) {
        self.state.lock().unwrap().liveliness_lost_count += 1;
    }

    fn on_publication_matched(
        &self,
        _w: Option<DDS::DataWriter>,
        s: DDS::PublicationMatchedStatus,
    ) {
        self.state.lock().unwrap().matched_count = s.current_count;
    }
}

fn writer_matched(dw: &DDS::DataWriter) -> i32 {
    let mut s = DDS::PublicationMatchedStatus::default();
    if dw.get_publication_matched_status(&mut s) == DDS::RETCODE_OK {
        s.current_count
    } else {
        -1
    }
}

fn create_writer(
    dp: &DDS::DomainParticipant,
    pub_: &DDS::Publisher,
    topic_name: &str,
    kind: DDS::LivelinessQosPolicyKind,
    state: Arc<Mutex<WriterState>>,
) -> Option<DDS::DataWriter> {
    let topic_qos = DDS::TopicQos::default();
    let Some(topic) = dp.create_topic(topic_name, "LivelinessEvent", &topic_qos, None, 0) else {
        eprintln!("FAIL: create_topic({}) failed", topic_name);
        return None;
    };
    log_line(&format!("Create topic: {}", topic_name));

    let mut dw_qos = DDS::DataWriterQos::default();
    pub_.get_default_datawriter_qos(&mut dw_qos);
    dw_qos.reliability.kind = DDS::ReliabilityQosPolicyKind::RELIABLE_RELIABILITY_QOS;
    dw_qos.history.kind = DDS::HistoryQosPolicyKind::KEEP_ALL_HISTORY_QOS;
    dw_qos.liveliness.kind = kind;
    dw_qos.liveliness.lease_duration.sec = LEASE_DURATION_SEC;
    dw_qos.liveliness.lease_duration.nanosec = 0;

    let listener = Arc::new(WriterListener { state });
    let Some(dw) = pub_.create_datawriter(
        &topic,
        &dw_qos,
        Some(listener),
        DDS::PUBLICATION_MATCHED_STATUS | DDS::LIVELINESS_LOST_STATUS,
    ) else {
        eprintln!("FAIL: create_datawriter({}) failed", topic_name);
        return None;
    };
    log_line(&format!("Create writer for topic: {}", topic_name));
    Some(dw)
}

fn main() -> ExitCode {
    let domain_id = parse_domain();

    let Some(factory) = DDS::DomainParticipantFactory::get_instance() else {
        eprintln!("FAIL: DomainParticipantFactory::get_instance() failed");
        return ExitCode::FAILURE;
    };

    let dp_qos = DDS::DomainParticipantQos::default();
    let Some(dp) = factory.create_participant(domain_id, &dp_qos, None, 0) else {
        eprintln!("FAIL: create_participant() failed on domain {}", domain_id);
        return ExitCode::FAILURE;
    };

    if LivelinessEventTypeSupport::register_as(&dp, "LivelinessEvent") != DDS::RETCODE_OK {
        eprintln!("FAIL: register_type_support failed");
        return ExitCode::FAILURE;
    }

    let pub_qos = DDS::PublisherQos::default();
    let Some(pub_) = dp.create_publisher(&pub_qos, None, 0) else {
        eprintln!("FAIL: create_publisher() failed");
        return ExitCode::FAILURE;
    };

    let auto_state = Arc::new(Mutex::new(WriterState::new()));
    let manual_state = Arc::new(Mutex::new(WriterState::new()));

    let Some(auto_dw) = create_writer(
        &dp,
        &pub_,
        "AutomaticLivelinessTopic",
        DDS::LivelinessQosPolicyKind::AUTOMATIC_LIVELINESS_QOS,
        Arc::clone(&auto_state),
    ) else {
        return ExitCode::FAILURE;
    };
    let Some(manual_dw) = create_writer(
        &dp,
        &pub_,
        "ManualByParticipantLivelinessTopic",
        DDS::LivelinessQosPolicyKind::MANUAL_BY_PARTICIPANT_LIVELINESS_QOS,
        Arc::clone(&manual_state),
    ) else {
        return ExitCode::FAILURE;
    };

    let auto_writer = LivelinessEventDataWriter::new(auto_dw.clone());
    let manual_writer = LivelinessEventDataWriter::new(manual_dw.clone());

    let deadline = Instant::now() + MATCH_TIMEOUT;
    loop {
        let matched = {
            let a = auto_state.lock().unwrap();
            let m = manual_state.lock().unwrap();
            a.matched_count >= 1 && m.matched_count >= 1
        };
        if matched {
            break;
        }
        if Instant::now() > deadline {
            eprintln!(
                "FAIL: readers never matched within {}s",
                MATCH_TIMEOUT.as_secs()
            );
            return ExitCode::FAILURE;
        }
        thread::sleep(POLL_PERIOD);
    }
    log_line("Publisher: both readers matched.");

    for seq in 0..WRITE_COUNT {
        let ev = LivelinessEvent { seq };
        if auto_writer.write(&ev, DDS::HANDLE_NIL) != DDS::RETCODE_OK {
            eprintln!("FAIL: write(AUTOMATIC) failed at seq={}", seq);
            return ExitCode::FAILURE;
        }
        if manual_writer.write(&ev, DDS::HANDLE_NIL) != DDS::RETCODE_OK {
            eprintln!("FAIL: write(MANUAL_BY_PARTICIPANT) failed at seq={}", seq);
            return ExitCode::FAILURE;
        }
        thread::sleep(WRITE_PERIOD);
    }
    log_line("Publisher: write loop done.");

    let mut auto_status = DDS::LivelinessLostStatus::default();
    if auto_dw.get_liveliness_lost_status(&mut auto_status) != DDS::RETCODE_OK {
        eprintln!("FAIL: get_liveliness_lost_status(AUTOMATIC) failed");
        return ExitCode::FAILURE;
    }
    let mut manual_status = DDS::LivelinessLostStatus::default();
    if manual_dw.get_liveliness_lost_status(&mut manual_status) != DDS::RETCODE_OK {
        eprintln!("FAIL: get_liveliness_lost_status(MANUAL_BY_PARTICIPANT) failed");
        return ExitCode::FAILURE;
    }

    let auto_lost_cb = auto_state.lock().unwrap().liveliness_lost_count;
    if auto_lost_cb != 0 || auto_status.total_count != 0 {
        eprintln!(
            "FAIL: AUTOMATIC writer lost liveliness (listener_count={}, status.total_count={}), expected never",
            auto_lost_cb, auto_status.total_count
        );
        return ExitCode::FAILURE;
    }
    log_line("Publisher: AUTOMATIC writer never lost liveliness (total_count=0), as expected.");

    let manual_lost_cb = manual_state.lock().unwrap().liveliness_lost_count;
    if manual_lost_cb < 1 || manual_status.total_count < 1 {
        eprintln!(
            "FAIL: MANUAL_BY_PARTICIPANT writer never lost liveliness (listener_count={}, status.total_count={}) despite never asserting it, expected >=1",
            manual_lost_cb, manual_status.total_count
        );
        return ExitCode::FAILURE;
    }
    log_line(&format!(
        "Publisher: MANUAL_BY_PARTICIPANT writer lost liveliness (total_count={}) despite continuous writing, as expected.",
        manual_status.total_count
    ));

    let deadline = Instant::now() + DRAIN_TIMEOUT;
    loop {
        let (done, a_mc, m_mc) = {
            let a = auto_state.lock().unwrap();
            let m = manual_state.lock().unwrap();
            (
                a.matched_count == 0 && m.matched_count == 0,
                a.matched_count,
                m.matched_count,
            )
        };
        if done {
            break;
        }
        if Instant::now() > deadline {
            eprintln!(
                "  matched: automatic listener={} status={}",
                a_mc,
                writer_matched(&auto_dw)
            );
            eprintln!(
                "  matched: manual listener={} status={}",
                m_mc,
                writer_matched(&manual_dw)
            );
            eprintln!(
                "FAIL: subscriber did not disconnect within {}s",
                DRAIN_TIMEOUT.as_secs()
            );
            return ExitCode::FAILURE;
        }
        thread::sleep(POLL_PERIOD);
    }

    log_line("Publisher: done.");
    if dp.delete_contained_entities() != DDS::RETCODE_OK
        || factory.delete_participant(&dp) != DDS::RETCODE_OK
        || DDS::DomainParticipantFactory::delete_instance() != DDS::RETCODE_OK
    {
        eprintln!("FAIL: deleting the participant or the factory failed");
        return ExitCode::FAILURE;
    }
    ExitCode::SUCCESS
}
