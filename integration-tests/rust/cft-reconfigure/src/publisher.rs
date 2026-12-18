use std::io::{self, Write};
use std::process::ExitCode;
use std::sync::atomic::{AtomicI32, Ordering};
use std::sync::Arc;
use std::thread;
use std::time::{Duration, Instant};

use zzdds::DDS;

#[path = "../build/gen/cft_event.rs"]
#[allow(dead_code)]
mod cft_event;
#[path = "../build/gen/cft_event_zzdds.rs"]
mod cft_event_zzdds;
use cft_event_zzdds::{CftEvent, CftEventDataReader, CftEventDataWriter, CftEventTypeSupport};

const PHASE1_COUNT: i32 = 5;
const PHASE2_COUNT: i32 = 5;
const MATCH_TIMEOUT: Duration = Duration::from_secs(40);
const GO_TIMEOUT: Duration = Duration::from_secs(20);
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

fn reader_matched(dr: &DDS::DataReader) -> i32 {
    let mut s = DDS::SubscriptionMatchedStatus::default();
    if dr.get_subscription_matched_status(&mut s) == DDS::RETCODE_OK {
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

    if CftEventTypeSupport::register_as(&dp, "CftEvent") != DDS::RETCODE_OK {
        eprintln!("FAIL: register_type_support failed");
        return ExitCode::FAILURE;
    }

    let topic_qos = DDS::TopicQos::default();
    let Some(topic) = dp.create_topic("CftEvent", "CftEvent", &topic_qos, None, 0) else {
        eprintln!("FAIL: create_topic(CftEvent) failed");
        return ExitCode::FAILURE;
    };
    let Some(go_topic) = dp.create_topic("GoTopic", "CftEvent", &topic_qos, None, 0) else {
        eprintln!("FAIL: create_topic(GoTopic) failed");
        return ExitCode::FAILURE;
    };
    log_line("Create topic: CftEvent");
    log_line("Create topic: GoTopic");

    let pub_qos = DDS::PublisherQos::default();
    let sub_qos = DDS::SubscriberQos::default();
    let (Some(pub_), Some(sub)) = (
        dp.create_publisher(&pub_qos, None, 0),
        dp.create_subscriber(&sub_qos, None, 0),
    ) else {
        eprintln!("FAIL: create_publisher()/create_subscriber() failed");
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
    log_line("Create writer for topic: CftEvent");

    let mut dr_qos = DDS::DataReaderQos::default();
    sub.get_default_datareader_qos(&mut dr_qos);
    dr_qos.reliability.kind = DDS::ReliabilityQosPolicyKind::RELIABLE_RELIABILITY_QOS;
    dr_qos.history.kind = DDS::HistoryQosPolicyKind::KEEP_ALL_HISTORY_QOS;

    let Some(go_dr) = sub.create_datareader(&go_topic, &dr_qos, None, 0) else {
        eprintln!("FAIL: create_datareader(GoTopic) failed");
        return ExitCode::FAILURE;
    };

    let writer = CftEventDataWriter::new(dw.clone());
    let go_reader = CftEventDataReader::new(go_dr.clone());

    let deadline = Instant::now() + MATCH_TIMEOUT;
    while writer_matched(&dw) < 2 {
        if Instant::now() > deadline {
            eprintln!(
                "  matched: writer listener={} status={} GoTopic_reader={}",
                matched_count.load(Ordering::SeqCst),
                writer_matched(&dw),
                reader_matched(&go_dr)
            );
            eprintln!(
                "FAIL: fewer than 2 readers matched within {}s (got {})",
                MATCH_TIMEOUT.as_secs(),
                writer_matched(&dw)
            );
            return ExitCode::FAILURE;
        }
        thread::sleep(POLL_PERIOD);
    }

    for seq in 0..PHASE1_COUNT {
        if writer.write(&CftEvent { seq }, DDS::HANDLE_NIL) != DDS::RETCODE_OK {
            eprintln!("FAIL: write(phase1) failed at seq={}", seq);
            return ExitCode::FAILURE;
        }
        log_line(&format!("Publisher: wrote phase1 seq={}", seq));
    }

    let deadline = Instant::now() + GO_TIMEOUT;
    loop {
        if Instant::now() > deadline {
            eprintln!(
                "FAIL: go-ahead signal never arrived within {}s",
                GO_TIMEOUT.as_secs()
            );
            return ExitCode::FAILURE;
        }
        match go_reader.take() {
            Ok(Some(sample)) if sample.valid_data => break,
            Ok(_) => {}
            Err(e) => {
                eprintln!("FAIL: take(GoTopic) error: {}", e);
                return ExitCode::FAILURE;
            }
        }
        thread::sleep(POLL_PERIOD);
    }
    log_line("Publisher: received go-ahead signal.");

    for seq in PHASE1_COUNT..(PHASE1_COUNT + PHASE2_COUNT) {
        if writer.write(&CftEvent { seq }, DDS::HANDLE_NIL) != DDS::RETCODE_OK {
            eprintln!("FAIL: write(phase2) failed at seq={}", seq);
            return ExitCode::FAILURE;
        }
        log_line(&format!("Publisher: wrote phase2 seq={}", seq));
    }

    let deadline = Instant::now() + DRAIN_TIMEOUT;
    while writer_matched(&dw) != 0 {
        if Instant::now() > deadline {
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
