use std::io::{self, Write};
use std::process::ExitCode;
use std::thread;
use std::time::{Duration, Instant};

use zzdds::{ext, DDS};

#[path = "../build/gen/payload_frame.rs"]
#[allow(dead_code)]
mod payload_frame;
#[path = "../build/gen/payload_frame_zzdds.rs"]
mod payload_frame_zzdds;
use payload_frame_zzdds::{PayloadFrame, PayloadFrameDataWriter, PayloadFrameTypeSupport};

const FRAME_BYTES: usize = 256 * 1024;
const MATCH_TIMEOUT: Duration = Duration::from_secs(30);
const SETTLE: Duration = Duration::from_secs(1);
const DRAIN_TIMEOUT: Duration = Duration::from_secs(60);
const HANG_TIMEOUT: Duration = Duration::from_secs(120);
const POLL_PERIOD: Duration = Duration::from_millis(20);

fn log_line(msg: &str) {
    println!("{}", msg);
    let _ = io::stdout().flush();
}

fn writer_matched(dw: &DDS::DataWriter) -> i32 {
    let mut status = DDS::PublicationMatchedStatus::default();
    if dw.get_publication_matched_status(&mut status) == DDS::RETCODE_OK {
        status.current_count
    } else {
        -1
    }
}

fn main() -> ExitCode {
    let args: Vec<String> = std::env::args().skip(1).collect();
    let mut domain_id: DDS::DomainId_t = 0;
    let mut count: i32 = 20;
    let mut period_ms: u64 = 20;
    let mut best_effort = false;
    let mut hang = false;

    let mut i = 0;
    while i < args.len() {
        match args[i].as_str() {
            "-d" | "--domain" if i + 1 < args.len() => {
                if let Ok(v) = args[i + 1].parse() {
                    domain_id = v;
                }
                i += 2;
            }
            "-n" if i + 1 < args.len() => {
                if let Ok(v) = args[i + 1].parse() {
                    count = v;
                }
                i += 2;
            }
            "--period-ms" if i + 1 < args.len() => {
                if let Ok(v) = args[i + 1].parse() {
                    period_ms = v;
                }
                i += 2;
            }
            "-b" => {
                best_effort = true;
                i += 1;
            }
            "--hang" => {
                hang = true;
                i += 1;
            }
            _ => {
                i += 1;
            }
        }
    }

    let pattern: Vec<u8> = (0..(FRAME_BYTES + 251)).map(|idx| (idx % 251) as u8).collect();

    let Some(factory) = ext::DomainParticipantFactory::create() else {
        eprintln!("FAIL: DomainParticipantFactory::create() failed");
        return ExitCode::FAILURE;
    };
    let dp_qos = DDS::DomainParticipantQos::default();
    let Some(dp) = factory.create_participant(domain_id, &dp_qos, None, 0) else {
        eprintln!("FAIL: create_participant() failed on domain {}", domain_id);
        factory.destroy();
        return ExitCode::FAILURE;
    };
    if PayloadFrameTypeSupport::register(&dp) != DDS::RETCODE_OK {
        eprintln!("FAIL: register_type_support failed");
        dp.delete_contained_entities();
        factory.delete_participant(&dp);
        factory.destroy();
        return ExitCode::FAILURE;
    }
    let topic_qos = DDS::TopicQos::default();
    let Some(topic) = dp.create_topic("PayloadFrame", "PayloadFrame", &topic_qos, None, 0) else {
        eprintln!("FAIL: create_topic() failed");
        dp.delete_contained_entities();
        factory.delete_participant(&dp);
        factory.destroy();
        return ExitCode::FAILURE;
    };
    let pub_qos = DDS::PublisherQos::default();
    let Some(publisher) = dp.create_publisher(&pub_qos, None, 0) else {
        eprintln!("FAIL: create_publisher() failed");
        dp.delete_contained_entities();
        factory.delete_participant(&dp);
        factory.destroy();
        return ExitCode::FAILURE;
    };

    let mut dw_qos = DDS::DataWriterQos::default();
    publisher.get_default_datawriter_qos(&mut dw_qos);
    dw_qos.reliability.kind = if best_effort {
        DDS::ReliabilityQosPolicyKind::BEST_EFFORT_RELIABILITY_QOS
    } else {
        DDS::ReliabilityQosPolicyKind::RELIABLE_RELIABILITY_QOS
    };
    dw_qos.history.kind = DDS::HistoryQosPolicyKind::KEEP_ALL_HISTORY_QOS;

    let Some(dw) = publisher.create_datawriter(&topic, &dw_qos, None, 0) else {
        eprintln!("FAIL: create_datawriter() failed");
        dp.delete_contained_entities();
        factory.delete_participant(&dp);
        factory.destroy();
        return ExitCode::FAILURE;
    };
    log_line("Create writer for topic: PayloadFrame");
    let writer = PayloadFrameDataWriter::new(dw.clone());

    let deadline = Instant::now() + MATCH_TIMEOUT;
    while writer_matched(&dw) < 1 {
        if Instant::now() > deadline {
            eprintln!("FAIL: no reader matched within {}s", MATCH_TIMEOUT.as_secs());
            dp.delete_contained_entities();
            factory.delete_participant(&dp);
            factory.destroy();
            return ExitCode::FAILURE;
        }
        thread::sleep(POLL_PERIOD);
    }
    thread::sleep(SETTLE);

    for seq in 0..count {
        let start = (seq as usize) % 251;
        let sample = PayloadFrame {
            seq,
            data: pattern[start..start + FRAME_BYTES].to_vec(),
        };
        if writer.write(&sample, DDS::HANDLE_NIL) != DDS::RETCODE_OK {
            eprintln!("FAIL: write() failed at seq={}", seq);
            dp.delete_contained_entities();
            factory.delete_participant(&dp);
            factory.destroy();
            return ExitCode::FAILURE;
        }
        log_line(&format!("Publisher: wrote seq={}", seq));
        if period_ms > 0 {
            thread::sleep(Duration::from_millis(period_ms));
        }
    }

    if hang {
        log_line("Publisher: wrote all; waiting to be killed.");
        thread::sleep(HANG_TIMEOUT);
        eprintln!("FAIL: not killed within {}s", HANG_TIMEOUT.as_secs());
        dp.delete_contained_entities();
        factory.delete_participant(&dp);
        factory.destroy();
        return ExitCode::FAILURE;
    }

    let deadline = Instant::now() + DRAIN_TIMEOUT;
    while writer_matched(&dw) != 0 {
        if Instant::now() > deadline {
            eprintln!(
                "FAIL: readers did not leave within {}s (matched: {})",
                DRAIN_TIMEOUT.as_secs(),
                writer_matched(&dw)
            );
            dp.delete_contained_entities();
            factory.delete_participant(&dp);
            factory.destroy();
            return ExitCode::FAILURE;
        }
        thread::sleep(POLL_PERIOD);
    }
    log_line("Publisher: done.");

    dp.delete_contained_entities();
    factory.delete_participant(&dp);
    factory.destroy();
    ExitCode::SUCCESS
}
