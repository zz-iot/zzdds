use std::io::{self, Write};
use std::process::ExitCode;
use std::thread;
use std::time::{Duration, Instant};

use zzdds::DDS;

#[path = "../build/gen/ignore_event.rs"]
#[allow(dead_code)]
mod ignore_event;
#[path = "../build/gen/ignore_event_zzdds.rs"]
mod ignore_event_zzdds;
use ignore_event_zzdds::{
    IgnoreEvent, IgnoreEventDataReader, IgnoreEventDataWriter, IgnoreEventTypeSupport,
};

const SAMPLE_COUNT: i32 = 5;
const DISCOVER_BYSTANDER_TIMEOUT: Duration = Duration::from_secs(15);
const PROBE_MATCH_TIMEOUT: Duration = Duration::from_secs(45);
const SETTLE_WINDOW: Duration = Duration::from_secs(3);
const MATCH_TIMEOUT: Duration = Duration::from_secs(20);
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

fn log_line(msg: &str) {
    println!("{}", msg);
    let _ = io::stdout().flush();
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

    if IgnoreEventTypeSupport::register_as(&dp, "IgnoreEvent") != DDS::RETCODE_OK {
        eprintln!("FAIL: register_type_support failed");
        return ExitCode::FAILURE;
    }

    let topic_qos = DDS::TopicQos::default();
    let control_topic = dp.create_topic("ControlTopic", "IgnoreEvent", &topic_qos, None, 0);
    let topic_ignored_topic =
        dp.create_topic("TopicIgnoredTopic", "IgnoreEvent", &topic_qos, None, 0);
    let pub_ignored_topic =
        dp.create_topic("PublicationIgnoredTopic", "IgnoreEvent", &topic_qos, None, 0);
    let sub_ignored_topic =
        dp.create_topic("SubscriptionIgnoredTopic", "IgnoreEvent", &topic_qos, None, 0);
    let participant_ignored_topic =
        dp.create_topic("ParticipantIgnoredTopic", "IgnoreEvent", &topic_qos, None, 0);

    let (
        Some(control_topic),
        Some(topic_ignored_topic),
        Some(pub_ignored_topic),
        Some(sub_ignored_topic),
        Some(participant_ignored_topic),
    ) = (
        control_topic,
        topic_ignored_topic,
        pub_ignored_topic,
        sub_ignored_topic,
        participant_ignored_topic,
    )
    else {
        eprintln!("FAIL: create_topic() failed");
        return ExitCode::FAILURE;
    };

    let topic_ignored_handle = topic_ignored_topic.get_instance_handle();
    if dp.ignore_topic(topic_ignored_handle) != DDS::RETCODE_OK {
        eprintln!("FAIL: ignore_topic() failed");
        return ExitCode::FAILURE;
    }
    log_line("Ignorer: ignore_topic() applied to TopicIgnoredTopic.");

    let sub_qos = DDS::SubscriberQos::default();
    let pub_qos = DDS::PublisherQos::default();
    let (Some(sub), Some(pub_)) = (
        dp.create_subscriber(&sub_qos, None, 0),
        dp.create_publisher(&pub_qos, None, 0),
    ) else {
        eprintln!("FAIL: create_subscriber()/create_publisher() failed");
        return ExitCode::FAILURE;
    };

    let mut dr_qos = DDS::DataReaderQos::default();
    sub.get_default_datareader_qos(&mut dr_qos);
    dr_qos.reliability.kind = DDS::ReliabilityQosPolicyKind::RELIABLE_RELIABILITY_QOS;
    dr_qos.history.kind = DDS::HistoryQosPolicyKind::KEEP_ALL_HISTORY_QOS;

    let mut dw_qos = DDS::DataWriterQos::default();
    pub_.get_default_datawriter_qos(&mut dw_qos);
    dw_qos.reliability.kind = DDS::ReliabilityQosPolicyKind::RELIABLE_RELIABILITY_QOS;
    dw_qos.history.kind = DDS::HistoryQosPolicyKind::KEEP_ALL_HISTORY_QOS;

    let topic_ignored_dr = sub.create_datareader(&topic_ignored_topic, &dr_qos, None, 0);
    let participant_ignored_dr =
        sub.create_datareader(&participant_ignored_topic, &dr_qos, None, 0);
    let control_dr = sub.create_datareader(&control_topic, &dr_qos, None, 0);
    let (Some(topic_ignored_dr), Some(participant_ignored_dr), Some(control_dr)) =
        (topic_ignored_dr, participant_ignored_dr, control_dr)
    else {
        eprintln!("FAIL: create_datareader() failed");
        return ExitCode::FAILURE;
    };

    log_line("Ignorer: ready for bystander.");

    // ignore_participant(): discover bystander's participant and ignore it.
    let deadline = Instant::now() + DISCOVER_BYSTANDER_TIMEOUT;
    loop {
        if Instant::now() > deadline {
            eprintln!(
                "FAIL: bystander's participant never appeared within {}s",
                DISCOVER_BYSTANDER_TIMEOUT.as_secs()
            );
            return ExitCode::FAILURE;
        }
        let mut handles: DDS::InstanceHandleSeq = Vec::new();
        let _ = dp.get_discovered_participants(&mut handles);
        if !handles.is_empty() {
            let rc = dp.ignore_participant(handles[0]);
            if rc != DDS::RETCODE_OK {
                eprintln!("FAIL: ignore_participant() returned {}", rc);
                return ExitCode::FAILURE;
            }
            break;
        }
        thread::sleep(POLL_PERIOD);
    }
    log_line("Ignorer: ignore_participant() applied to bystander.");

    // ignore_publication(): probe, learn peer's writer handle, ignore, then create real reader.
    let Some(probe_dr) = sub.create_datareader(&pub_ignored_topic, &dr_qos, None, 0) else {
        eprintln!("FAIL: create_datareader(probe, PublicationIgnoredTopic) failed");
        return ExitCode::FAILURE;
    };
    let mut probe_sub_status = DDS::SubscriptionMatchedStatus::default();
    let probe_deadline = Instant::now() + PROBE_MATCH_TIMEOUT;
    loop {
        if Instant::now() > probe_deadline {
            eprintln!(
                "FAIL: probe reader never matched peer's PublicationIgnoredTopic writer within {}s",
                PROBE_MATCH_TIMEOUT.as_secs()
            );
            return ExitCode::FAILURE;
        }
        if probe_dr.get_subscription_matched_status(&mut probe_sub_status) != DDS::RETCODE_OK {
            eprintln!("FAIL: get_subscription_matched_status(probe) failed");
            return ExitCode::FAILURE;
        }
        if probe_sub_status.current_count > 0 {
            break;
        }
        thread::sleep(POLL_PERIOD);
    }

    let mut pub_handles: DDS::InstanceHandleSeq = Vec::new();
    if probe_dr.get_matched_publications(&mut pub_handles) != DDS::RETCODE_OK
        || pub_handles.is_empty()
    {
        eprintln!("FAIL: get_matched_publications(probe) returned no handles");
        return ExitCode::FAILURE;
    }
    if dp.ignore_publication(pub_handles[0]) != DDS::RETCODE_OK {
        eprintln!("FAIL: ignore_publication() failed");
        return ExitCode::FAILURE;
    }
    let _ = sub.delete_datareader(&probe_dr);
    log_line("Ignorer: ignore_publication() applied via probe.");

    let Some(pub_ignored_dr) = sub.create_datareader(&pub_ignored_topic, &dr_qos, None, 0) else {
        eprintln!("FAIL: create_datareader(real, PublicationIgnoredTopic) failed");
        return ExitCode::FAILURE;
    };

    // ignore_subscription(): probe, learn peer's reader handle, ignore, then create real writer.
    let Some(probe_dw) = pub_.create_datawriter(&sub_ignored_topic, &dw_qos, None, 0) else {
        eprintln!("FAIL: create_datawriter(probe, SubscriptionIgnoredTopic) failed");
        return ExitCode::FAILURE;
    };
    let mut probe_pub_status = DDS::PublicationMatchedStatus::default();
    let probe_deadline = Instant::now() + PROBE_MATCH_TIMEOUT;
    loop {
        if Instant::now() > probe_deadline {
            eprintln!(
                "FAIL: probe writer never matched peer's SubscriptionIgnoredTopic reader within {}s",
                PROBE_MATCH_TIMEOUT.as_secs()
            );
            return ExitCode::FAILURE;
        }
        if probe_dw.get_publication_matched_status(&mut probe_pub_status) != DDS::RETCODE_OK {
            eprintln!("FAIL: get_publication_matched_status(probe) failed");
            return ExitCode::FAILURE;
        }
        if probe_pub_status.current_count > 0 {
            break;
        }
        thread::sleep(POLL_PERIOD);
    }

    let mut sub_handles: DDS::InstanceHandleSeq = Vec::new();
    if probe_dw.get_matched_subscriptions(&mut sub_handles) != DDS::RETCODE_OK
        || sub_handles.is_empty()
    {
        eprintln!("FAIL: get_matched_subscriptions(probe) returned no handles");
        return ExitCode::FAILURE;
    }
    if dp.ignore_subscription(sub_handles[0]) != DDS::RETCODE_OK {
        eprintln!("FAIL: ignore_subscription() failed");
        return ExitCode::FAILURE;
    }
    let _ = pub_.delete_datawriter(&probe_dw);
    log_line("Ignorer: ignore_subscription() applied via probe.");

    let Some(sub_ignored_dw) = pub_.create_datawriter(&sub_ignored_topic, &dw_qos, None, 0) else {
        eprintln!("FAIL: create_datawriter(real, SubscriptionIgnoredTopic) failed");
        return ExitCode::FAILURE;
    };
    let sub_ignored_writer = IgnoreEventDataWriter::new(sub_ignored_dw);
    for seq in 0..SAMPLE_COUNT {
        if sub_ignored_writer.write(&IgnoreEvent { seq }, DDS::HANDLE_NIL) != DDS::RETCODE_OK {
            eprintln!("FAIL: write(SubscriptionIgnoredTopic) failed at seq={}", seq);
            return ExitCode::FAILURE;
        }
    }

    thread::sleep(SETTLE_WINDOW);

    let mut topic_status = DDS::SubscriptionMatchedStatus::default();
    if topic_ignored_dr.get_subscription_matched_status(&mut topic_status) != DDS::RETCODE_OK
        || topic_status.current_count != 0
    {
        eprintln!(
            "FAIL: TopicIgnoredTopic reader matched despite ignore_topic() (current_count={})",
            topic_status.current_count
        );
        return ExitCode::FAILURE;
    }

    let mut participant_status = DDS::SubscriptionMatchedStatus::default();
    if participant_ignored_dr.get_subscription_matched_status(&mut participant_status)
        != DDS::RETCODE_OK
        || participant_status.current_count != 0
    {
        eprintln!(
            "FAIL: ParticipantIgnoredTopic reader matched despite ignore_participant() (current_count={})",
            participant_status.current_count
        );
        return ExitCode::FAILURE;
    }

    let mut pub_status = DDS::SubscriptionMatchedStatus::default();
    if pub_ignored_dr.get_subscription_matched_status(&mut pub_status) != DDS::RETCODE_OK
        || pub_status.current_count != 0
    {
        eprintln!(
            "FAIL: PublicationIgnoredTopic reader matched despite ignore_publication() (current_count={})",
            pub_status.current_count
        );
        return ExitCode::FAILURE;
    }

    let topic_ignored_reader = IgnoreEventDataReader::new(topic_ignored_dr);
    let topic_samples = match topic_ignored_reader.take_n(
        SAMPLE_COUNT,
        DDS::ANY_SAMPLE_STATE,
        DDS::ANY_VIEW_STATE,
        DDS::ANY_INSTANCE_STATE,
    ) {
        Ok(s) => s,
        Err(e) => {
            eprintln!("FAIL: take_n(TopicIgnoredTopic) error: {}", e);
            return ExitCode::FAILURE;
        }
    };
    let topic_taken = topic_samples.iter().filter(|s| s.valid_data).count();
    if topic_taken != 0 {
        eprintln!(
            "FAIL: TopicIgnoredTopic reader received {} samples, expected 0",
            topic_taken
        );
        return ExitCode::FAILURE;
    }

    let pub_ignored_reader = IgnoreEventDataReader::new(pub_ignored_dr);
    let pub_samples = match pub_ignored_reader.take_n(
        SAMPLE_COUNT,
        DDS::ANY_SAMPLE_STATE,
        DDS::ANY_VIEW_STATE,
        DDS::ANY_INSTANCE_STATE,
    ) {
        Ok(s) => s,
        Err(e) => {
            eprintln!("FAIL: take_n(PublicationIgnoredTopic) error: {}", e);
            return ExitCode::FAILURE;
        }
    };
    let pub_taken = pub_samples.iter().filter(|s| s.valid_data).count();
    if pub_taken != 0 {
        eprintln!(
            "FAIL: PublicationIgnoredTopic reader received {} samples, expected 0",
            pub_taken
        );
        return ExitCode::FAILURE;
    }

    log_line("Ignorer: all ignore checks passed.");

    // Control: prove an unignored reader matches and receives normally.
    let mut control_status = DDS::SubscriptionMatchedStatus::default();
    let match_deadline = Instant::now() + MATCH_TIMEOUT;
    loop {
        if Instant::now() > match_deadline {
            eprintln!(
                "FAIL: ControlTopic reader never matched within {}s",
                MATCH_TIMEOUT.as_secs()
            );
            return ExitCode::FAILURE;
        }
        if control_dr.get_subscription_matched_status(&mut control_status) != DDS::RETCODE_OK {
            eprintln!("FAIL: get_subscription_matched_status(control) failed");
            return ExitCode::FAILURE;
        }
        if control_status.current_count > 0 {
            break;
        }
        thread::sleep(POLL_PERIOD);
    }

    let control_reader = IgnoreEventDataReader::new(control_dr);
    let mut received: i32 = 0;
    let mut last_seq: i32 = -1;
    let receive_deadline = Instant::now() + RECEIVE_TIMEOUT;
    while received < SAMPLE_COUNT {
        if Instant::now() > receive_deadline {
            eprintln!(
                "FAIL: ControlTopic did not receive all {} samples within {}s (got {})",
                SAMPLE_COUNT,
                RECEIVE_TIMEOUT.as_secs(),
                received
            );
            return ExitCode::FAILURE;
        }
        let samples = match control_reader.take_n(
            SAMPLE_COUNT,
            DDS::ANY_SAMPLE_STATE,
            DDS::ANY_VIEW_STATE,
            DDS::ANY_INSTANCE_STATE,
        ) {
            Ok(s) => s,
            Err(e) => {
                eprintln!("FAIL: take_n(ControlTopic) error: {}", e);
                return ExitCode::FAILURE;
            }
        };
        for s in samples {
            if !s.valid_data {
                continue;
            }
            if s.data.seq != last_seq + 1 {
                eprintln!(
                    "FAIL: ControlTopic out-of-order sample, expected seq={} got seq={}",
                    last_seq + 1,
                    s.data.seq
                );
                return ExitCode::FAILURE;
            }
            last_seq = s.data.seq;
            received += 1;
        }
        if received < SAMPLE_COUNT {
            thread::sleep(POLL_PERIOD);
        }
    }

    log_line(&format!(
        "Ignorer: ControlTopic received all {} samples.",
        SAMPLE_COUNT
    ));
    log_line("Ignorer: done.");

    if dp.delete_contained_entities() != DDS::RETCODE_OK
        || factory.delete_participant(&dp) != DDS::RETCODE_OK
        || DDS::DomainParticipantFactory::delete_instance() != DDS::RETCODE_OK
    {
        eprintln!("FAIL: deleting the participant or the factory failed");
        return ExitCode::FAILURE;
    }
    ExitCode::SUCCESS
}
