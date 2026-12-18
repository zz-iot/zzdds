use std::io::Write;
use std::process::ExitCode;
use std::thread;
use std::time::{Duration, Instant};

use zzdds::{ext, DDS};

#[path = "../build/gen/status_event.rs"]
#[allow(dead_code)]
mod status_event;
#[path = "../build/gen/status_event_zzdds.rs"]
mod status_event_zzdds;
use status_event_zzdds::{StatusEventDataReader, StatusEventTypeSupport};

const SYNC_TIMEOUT: Duration = Duration::from_secs(20);
const STATUS_TIMEOUT: Duration = Duration::from_secs(20);
const POLL_PERIOD: Duration = Duration::from_millis(20);
const MAX_SAMPLES: i32 = 8;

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

    if StatusEventTypeSupport::register_as(&dp, "StatusEvent") != DDS::RETCODE_OK {
        eprintln!("FAIL: register StatusEventTypeSupport failed");
        return ExitCode::FAILURE;
    }

    let topic_qos = DDS::TopicQos::default();
    let Some(rejected_topic) = dp.create_topic("RejectedTopic", "StatusEvent", &topic_qos, None, 0)
    else {
        eprintln!("FAIL: create_topic() failed");
        return ExitCode::FAILURE;
    };
    let Some(lost_topic) = dp.create_topic("LostTopic", "StatusEvent", &topic_qos, None, 0) else {
        eprintln!("FAIL: create_topic() failed");
        return ExitCode::FAILURE;
    };
    let Some(sync_topic) = dp.create_topic("SyncTopic", "StatusEvent", &topic_qos, None, 0) else {
        eprintln!("FAIL: create_topic() failed");
        return ExitCode::FAILURE;
    };
    println!("Create topic: RejectedTopic");
    println!("Create topic: LostTopic");
    println!("Create topic: SyncTopic");

    let sub_qos = DDS::SubscriberQos::default();
    let Some(sub) = dp.create_subscriber(&sub_qos, None, 0) else {
        eprintln!("FAIL: create_subscriber() failed");
        return ExitCode::FAILURE;
    };

    let mut rejected_qos = DDS::DataReaderQos::default();
    sub.get_default_datareader_qos(&mut rejected_qos);
    rejected_qos.reliability.kind = DDS::ReliabilityQosPolicyKind::RELIABLE_RELIABILITY_QOS;
    rejected_qos.history.kind = DDS::HistoryQosPolicyKind::KEEP_ALL_HISTORY_QOS;
    rejected_qos.resource_limits.max_samples = 3;
    rejected_qos.resource_limits.max_instances = 1;
    rejected_qos.resource_limits.max_samples_per_instance = 3;
    let Some(rejected_dr) = sub.create_datareader(&rejected_topic, &rejected_qos, None, 0) else {
        eprintln!("FAIL: create_datareader(RejectedTopic) failed");
        return ExitCode::FAILURE;
    };
    println!("Create reader for topic: RejectedTopic");

    let mut sync_qos = DDS::DataReaderQos::default();
    sub.get_default_datareader_qos(&mut sync_qos);
    sync_qos.reliability.kind = DDS::ReliabilityQosPolicyKind::RELIABLE_RELIABILITY_QOS;
    let Some(sync_dr) = sub.create_datareader(&sync_topic, &sync_qos, None, 0) else {
        eprintln!("FAIL: create_datareader(SyncTopic) failed");
        return ExitCode::FAILURE;
    };
    println!("Create reader for topic: SyncTopic");
    let _ = std::io::stdout().flush();

    let rejected_reader = StatusEventDataReader::new(rejected_dr.clone());
    let sync_reader = StatusEventDataReader::new(sync_dr);

    let deadline = Instant::now() + SYNC_TIMEOUT;
    loop {
        if Instant::now() > deadline {
            eprintln!(
                "FAIL: sync sample never arrived within {}s",
                SYNC_TIMEOUT.as_secs()
            );
            return ExitCode::FAILURE;
        }
        if let Ok(samples) = sync_reader.take_n(
            MAX_SAMPLES,
            DDS::ANY_SAMPLE_STATE,
            DDS::ANY_VIEW_STATE,
            DDS::ANY_INSTANCE_STATE,
        ) {
            if !samples.is_empty() {
                break;
            }
        }
        thread::sleep(POLL_PERIOD);
    }

    let mut lost_qos = DDS::DataReaderQos::default();
    sub.get_default_datareader_qos(&mut lost_qos);
    lost_qos.reliability.kind = DDS::ReliabilityQosPolicyKind::RELIABLE_RELIABILITY_QOS;
    lost_qos.history.kind = DDS::HistoryQosPolicyKind::KEEP_LAST_HISTORY_QOS;
    lost_qos.history.depth = 1;
    lost_qos.durability.kind = DDS::DurabilityQosPolicyKind::TRANSIENT_LOCAL_DURABILITY_QOS;
    let Some(lost_dr) = sub.create_datareader(&lost_topic, &lost_qos, None, 0) else {
        eprintln!("FAIL: create_datareader(LostTopic) failed");
        return ExitCode::FAILURE;
    };
    println!("Create reader for topic: LostTopic");
    let _ = std::io::stdout().flush();
    let lost_reader = StatusEventDataReader::new(lost_dr.clone());

    let mut rejected_status = DDS::SampleRejectedStatus::default();
    let deadline = Instant::now() + STATUS_TIMEOUT;
    loop {
        if rejected_dr.get_sample_rejected_status(&mut rejected_status) != DDS::RETCODE_OK {
            eprintln!("FAIL: get_sample_rejected_status() failed");
            return ExitCode::FAILURE;
        }
        if rejected_status.total_count > 0 {
            break;
        }
        if Instant::now() > deadline {
            eprintln!(
                "FAIL: no sample ever rejected on RejectedTopic within {}s",
                STATUS_TIMEOUT.as_secs()
            );
            return ExitCode::FAILURE;
        }
        thread::sleep(POLL_PERIOD);
    }

    let rejected_taken = match rejected_reader.take_n(
        MAX_SAMPLES,
        DDS::ANY_SAMPLE_STATE,
        DDS::ANY_VIEW_STATE,
        DDS::ANY_INSTANCE_STATE,
    ) {
        Ok(v) => v,
        Err(e) => {
            eprintln!("FAIL: RejectedTopic take_n() failed: {}", e);
            return ExitCode::FAILURE;
        }
    };
    let rejected_total = rejected_status.total_count + rejected_taken.len() as i32;
    if rejected_total != 5 {
        eprintln!(
            "FAIL: RejectedTopic count mismatch -- rejected={} buffered={} total={}, expected 5",
            rejected_status.total_count,
            rejected_taken.len(),
            rejected_total
        );
        return ExitCode::FAILURE;
    }
    if rejected_taken.is_empty() {
        eprintln!("FAIL: RejectedTopic: nothing was ever successfully buffered (rejected everything)");
        return ExitCode::FAILURE;
    }
    println!(
        "Subscriber: sample_rejected confirmed (count={}, buffered={}).",
        rejected_status.total_count,
        rejected_taken.len()
    );

    let mut lost_status = DDS::SampleLostStatus::default();
    let deadline = Instant::now() + STATUS_TIMEOUT;
    loop {
        if lost_dr.get_sample_lost_status(&mut lost_status) != DDS::RETCODE_OK {
            eprintln!("FAIL: get_sample_lost_status() failed");
            return ExitCode::FAILURE;
        }
        if lost_status.total_count > 0 {
            break;
        }
        if Instant::now() > deadline {
            eprintln!(
                "FAIL: no sample ever lost on LostTopic within {}s",
                STATUS_TIMEOUT.as_secs()
            );
            return ExitCode::FAILURE;
        }
        thread::sleep(POLL_PERIOD);
    }

    let mut max_seq: i32 = -1;
    let deadline = Instant::now() + STATUS_TIMEOUT;
    loop {
        if let Ok(lost_taken) = lost_reader.take_n(
            MAX_SAMPLES,
            DDS::ANY_SAMPLE_STATE,
            DDS::ANY_VIEW_STATE,
            DDS::ANY_INSTANCE_STATE,
        ) {
            for s in lost_taken {
                if s.valid_data && s.data.seq > max_seq {
                    max_seq = s.data.seq;
                }
            }
        }
        if max_seq == 4 || Instant::now() > deadline {
            break;
        }
        thread::sleep(POLL_PERIOD);
    }

    if max_seq != 4 {
        eprintln!(
            "FAIL: LostTopic did not deliver the writer's last sample (seq=4) -- last seen={}",
            max_seq
        );
        return ExitCode::FAILURE;
    }
    println!(
        "Subscriber: sample_lost confirmed (count={}, last seq={}).",
        lost_status.total_count, max_seq
    );
    println!("Subscriber: SAMPLE_REJECTED/SAMPLE_LOST both verified.");
    let _ = std::io::stdout().flush();

    let _ = dp.delete_contained_entities();
    let _ = factory.delete_participant(&dp);
    let _ = factory.destroy();
    ExitCode::SUCCESS
}
