use std::io::Write;
use std::process::ExitCode;
use std::thread;
use std::time::{Duration, Instant};

use zzdds::{ext, DDS};

#[path = "../build/gen/config_event.rs"]
#[allow(dead_code)]
mod config_event;
#[path = "../build/gen/config_event_zzdds.rs"]
mod config_event_zzdds;
use config_event_zzdds::{ConfigEventDataReader, ConfigEventTypeSupport};

const SAMPLE_TARGET: i32 = 5;
const PREMATURE_CHECK_WINDOW: Duration = Duration::from_secs(3);
const MATCH_TIMEOUT: Duration = Duration::from_secs(30);
const RECEIVE_TIMEOUT: Duration = Duration::from_secs(20);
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
    if ConfigEventTypeSupport::register_as(&dp, "ConfigEvent") != DDS::RETCODE_OK {
        eprintln!("FAIL: register ConfigEventTypeSupport failed");
        return ExitCode::FAILURE;
    }

    let topic_qos = DDS::TopicQos::default();
    let Some(topic) = dp.create_topic("ConfigTopic", "ConfigEvent", &topic_qos, None, 0) else {
        eprintln!("FAIL: create_topic(ConfigTopic) failed");
        return ExitCode::FAILURE;
    };
    println!("Create topic: ConfigTopic");

    let sub_qos = DDS::SubscriberQos::default();
    let Some(sub) = dp.create_subscriber(&sub_qos, None, 0) else {
        eprintln!("FAIL: create_subscriber() failed");
        return ExitCode::FAILURE;
    };

    let mut dr_qos = DDS::DataReaderQos::default();
    sub.get_default_datareader_qos(&mut dr_qos);
    dr_qos.reliability.kind = DDS::ReliabilityQosPolicyKind::RELIABLE_RELIABILITY_QOS;
    dr_qos.history.kind = DDS::HistoryQosPolicyKind::KEEP_ALL_HISTORY_QOS;

    let Some(dr) = sub.create_datareader(&topic, &dr_qos, None, 0) else {
        eprintln!("FAIL: create_datareader(ConfigTopic) failed");
        return ExitCode::FAILURE;
    };
    println!("Create reader for topic: ConfigTopic");

    let reader = ConfigEventDataReader::new(dr.clone());
    let mut status = DDS::SubscriptionMatchedStatus::default();

    let deadline = Instant::now() + PREMATURE_CHECK_WINDOW;
    while Instant::now() < deadline {
        if dr.get_subscription_matched_status(&mut status) != DDS::RETCODE_OK {
            eprintln!("FAIL: get_subscription_matched_status() failed");
            return ExitCode::FAILURE;
        }
        if status.current_count != 0 {
            eprintln!(
                "FAIL: matched before enable() was called (current_count={})",
                status.current_count
            );
            return ExitCode::FAILURE;
        }
        thread::sleep(POLL_PERIOD);
    }
    println!(
        "Peer: no premature match during {}s window.",
        PREMATURE_CHECK_WINDOW.as_secs()
    );

    let deadline = Instant::now() + MATCH_TIMEOUT;
    loop {
        if Instant::now() > deadline {
            eprintln!(
                "FAIL: never matched within {}s",
                MATCH_TIMEOUT.as_secs()
            );
            return ExitCode::FAILURE;
        }
        if dr.get_subscription_matched_status(&mut status) != DDS::RETCODE_OK {
            eprintln!("FAIL: get_subscription_matched_status() failed");
            return ExitCode::FAILURE;
        }
        if status.current_count > 0 {
            break;
        }
        thread::sleep(POLL_PERIOD);
    }

    let mut received: i32 = 0;
    let mut last_seq: i32 = -1;
    let deadline = Instant::now() + RECEIVE_TIMEOUT;
    while received < SAMPLE_TARGET {
        if Instant::now() > deadline {
            eprintln!(
                "FAIL: did not receive all {} samples (got {})",
                SAMPLE_TARGET, received
            );
            return ExitCode::FAILURE;
        }
        match reader.take_n(
            SAMPLE_TARGET,
            DDS::ANY_SAMPLE_STATE,
            DDS::ANY_VIEW_STATE,
            DDS::ANY_INSTANCE_STATE,
        ) {
            Ok(samples) => {
                for s in samples {
                    if !s.valid_data {
                        continue;
                    }
                    if s.data.seq != last_seq + 1 {
                        eprintln!(
                            "FAIL: out-of-order sample, expected seq={} got seq={}",
                            last_seq + 1,
                            s.data.seq
                        );
                        return ExitCode::FAILURE;
                    }
                    last_seq = s.data.seq;
                    received += 1;
                }
            }
            Err(e) => {
                eprintln!("FAIL: take_n() failed: {}", e);
                return ExitCode::FAILURE;
            }
        }
        if received < SAMPLE_TARGET {
            thread::sleep(POLL_PERIOD);
        }
    }

    println!("Peer: no premature match; matched and received cleanly after enable().");
    let _ = std::io::stdout().flush();
    let _ = dp.delete_contained_entities();
    let _ = factory.delete_participant(&dp);
    let _ = factory.destroy();
    ExitCode::SUCCESS
}
