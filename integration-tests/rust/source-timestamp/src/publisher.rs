use std::io::{self, Write};
use std::process::ExitCode;
use std::sync::atomic::{AtomicI32, Ordering};
use std::sync::Arc;
use std::thread;
use std::time::{Duration, Instant};

use zzdds::DDS;

#[path = "../build/gen/timestamp_event.rs"]
#[allow(dead_code)]
mod timestamp_event;
#[path = "../build/gen/timestamp_event_zzdds.rs"]
mod timestamp_event_zzdds;
use timestamp_event_zzdds::{TimestampEvent, TimestampEventDataWriter, TimestampEventTypeSupport};

const SAMPLE_COUNT: i32 = 5;
const WRITE_BASE_SEC: i32 = 1_000_000;
const DISPOSE_SEC: i32 = 2_000_000;
const DISPOSE_NSEC: u32 = 123_456_789;
const MATCH_TIMEOUT: Duration = Duration::from_secs(20);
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

fn writer_matched(dw: &DDS::DataWriter) -> i32 {
    let mut s = DDS::PublicationMatchedStatus::default();
    if dw.get_publication_matched_status(&mut s) == DDS::RETCODE_OK {
        s.current_count
    } else {
        -1
    }
}

struct PubListener {
    matched_count: Arc<AtomicI32>,
}

impl DDS::DataWriterListener for PubListener {
    fn on_publication_matched(
        &self,
        _w: Option<DDS::DataWriter>,
        s: DDS::PublicationMatchedStatus,
    ) {
        self.matched_count.store(s.current_count, Ordering::SeqCst);
    }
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

    if TimestampEventTypeSupport::register_as(&dp, "TimestampEvent") != DDS::RETCODE_OK {
        eprintln!("FAIL: register_type_support failed");
        return ExitCode::FAILURE;
    }

    let topic_qos = DDS::TopicQos::default();
    let Some(topic) = dp.create_topic("TimestampEvent", "TimestampEvent", &topic_qos, None, 0)
    else {
        eprintln!("FAIL: create_topic() failed");
        return ExitCode::FAILURE;
    };
    log_line("Create topic: TimestampEvent");

    let pub_qos = DDS::PublisherQos::default();
    let Some(pub_) = dp.create_publisher(&pub_qos, None, 0) else {
        eprintln!("FAIL: create_publisher() failed");
        return ExitCode::FAILURE;
    };

    let mut dw_qos = DDS::DataWriterQos::default();
    pub_.get_default_datawriter_qos(&mut dw_qos);
    dw_qos.reliability.kind = DDS::ReliabilityQosPolicyKind::RELIABLE_RELIABILITY_QOS;
    dw_qos.history.kind = DDS::HistoryQosPolicyKind::KEEP_ALL_HISTORY_QOS;

    let matched_count = Arc::new(AtomicI32::new(0));
    let listener = Arc::new(PubListener {
        matched_count: Arc::clone(&matched_count),
    });

    let Some(dw) =
        pub_.create_datawriter(&topic, &dw_qos, Some(listener), DDS::PUBLICATION_MATCHED_STATUS)
    else {
        eprintln!("FAIL: create_datawriter() failed");
        return ExitCode::FAILURE;
    };
    log_line("Create writer for topic: TimestampEvent");

    let writer = TimestampEventDataWriter::new(dw.clone());

    let deadline = Instant::now() + MATCH_TIMEOUT;
    loop {
        let mc = matched_count.load(Ordering::SeqCst);
        if mc >= 1 {
            break;
        }
        if Instant::now() > deadline {
            eprintln!(
                "  matched: writer listener={} status={}",
                mc,
                writer_matched(&dw)
            );
            eprintln!(
                "FAIL: no reader matched within {}s",
                MATCH_TIMEOUT.as_secs()
            );
            return ExitCode::FAILURE;
        }
        thread::sleep(POLL_PERIOD);
    }

    let key = TimestampEvent { id: 0, seq: 0 };
    for seq in 0..SAMPLE_COUNT {
        let ev = TimestampEvent { id: 0, seq };
        let ts = DDS::Time_t {
            sec: WRITE_BASE_SEC + seq,
            nanosec: 0,
        };
        if writer.write_w_timestamp(&ev, DDS::HANDLE_NIL, ts) != DDS::RETCODE_OK {
            eprintln!("FAIL: write_w_timestamp() failed at seq={}", seq);
            return ExitCode::FAILURE;
        }
        log_line(&format!(
            "Publisher: wrote seq={} with explicit timestamp sec={}",
            seq,
            WRITE_BASE_SEC + seq
        ));
    }

    let dispose_ts = DDS::Time_t {
        sec: DISPOSE_SEC,
        nanosec: DISPOSE_NSEC,
    };
    if writer.dispose_w_timestamp(&key, DDS::HANDLE_NIL, dispose_ts) != DDS::RETCODE_OK {
        eprintln!("FAIL: dispose_w_timestamp() failed");
        return ExitCode::FAILURE;
    }
    log_line(&format!(
        "Publisher: disposed instance with explicit timestamp sec={} nanosec={}",
        DISPOSE_SEC, DISPOSE_NSEC
    ));

    let deadline = Instant::now() + DRAIN_TIMEOUT;
    loop {
        let mc = matched_count.load(Ordering::SeqCst);
        if mc == 0 {
            break;
        }
        if Instant::now() > deadline {
            eprintln!(
                "  matched: writer listener={} status={}",
                mc,
                writer_matched(&dw)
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
