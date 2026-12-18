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
const SETTLE_WINDOW: Duration = Duration::from_secs(20);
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

    let (
        Some(control_topic),
        Some(topic_ignored_topic),
        Some(pub_ignored_topic),
        Some(sub_ignored_topic),
    ) = (
        control_topic,
        topic_ignored_topic,
        pub_ignored_topic,
        sub_ignored_topic,
    )
    else {
        eprintln!("FAIL: create_topic() failed");
        return ExitCode::FAILURE;
    };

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

    let mut dr_qos = DDS::DataReaderQos::default();
    sub.get_default_datareader_qos(&mut dr_qos);
    dr_qos.reliability.kind = DDS::ReliabilityQosPolicyKind::RELIABLE_RELIABILITY_QOS;
    dr_qos.history.kind = DDS::HistoryQosPolicyKind::KEEP_ALL_HISTORY_QOS;

    let control_dw = pub_.create_datawriter(&control_topic, &dw_qos, None, 0);
    let topic_ignored_dw = pub_.create_datawriter(&topic_ignored_topic, &dw_qos, None, 0);
    let pub_ignored_dw = pub_.create_datawriter(&pub_ignored_topic, &dw_qos, None, 0);
    let sub_ignored_dr = sub.create_datareader(&sub_ignored_topic, &dr_qos, None, 0);

    let (Some(control_dw), Some(topic_ignored_dw), Some(pub_ignored_dw), Some(sub_ignored_dr)) =
        (control_dw, topic_ignored_dw, pub_ignored_dw, sub_ignored_dr)
    else {
        eprintln!("FAIL: create_datawriter()/create_datareader() failed");
        return ExitCode::FAILURE;
    };
    log_line("Peer: ready.");

    let topic_ignored_writer = IgnoreEventDataWriter::new(topic_ignored_dw);
    let pub_ignored_writer = IgnoreEventDataWriter::new(pub_ignored_dw);
    for seq in 0..SAMPLE_COUNT {
        let ev = IgnoreEvent { seq };
        let _ = topic_ignored_writer.write(&ev, DDS::HANDLE_NIL);
        let _ = pub_ignored_writer.write(&ev, DDS::HANDLE_NIL);
    }

    thread::sleep(SETTLE_WINDOW);

    let sub_ignored_reader = IgnoreEventDataReader::new(sub_ignored_dr);
    let samples = match sub_ignored_reader.take_n(
        SAMPLE_COUNT,
        DDS::ANY_SAMPLE_STATE,
        DDS::ANY_VIEW_STATE,
        DDS::ANY_INSTANCE_STATE,
    ) {
        Ok(s) => s,
        Err(e) => {
            eprintln!("FAIL: take_n(SubscriptionIgnoredTopic) error: {}", e);
            return ExitCode::FAILURE;
        }
    };
    let taken_count = samples.iter().filter(|s| s.valid_data).count();
    if taken_count != 0 {
        eprintln!(
            "FAIL: SubscriptionIgnoredTopic reader received {} samples, expected 0",
            taken_count
        );
        return ExitCode::FAILURE;
    }
    log_line("Peer: SubscriptionIgnoredTopic reader received zero samples from the real (post-ignore) writer.");

    let mut control_status = DDS::PublicationMatchedStatus::default();
    let deadline = Instant::now() + MATCH_TIMEOUT;
    loop {
        if Instant::now() > deadline {
            eprintln!(
                "FAIL: ControlTopic writer never matched within {}s",
                MATCH_TIMEOUT.as_secs()
            );
            return ExitCode::FAILURE;
        }
        if control_dw.get_publication_matched_status(&mut control_status) != DDS::RETCODE_OK {
            eprintln!("FAIL: get_publication_matched_status(control) failed");
            return ExitCode::FAILURE;
        }
        if control_status.current_count > 0 {
            break;
        }
        thread::sleep(POLL_PERIOD);
    }

    let control_writer = IgnoreEventDataWriter::new(control_dw.clone());
    for seq in 0..SAMPLE_COUNT {
        if control_writer.write(&IgnoreEvent { seq }, DDS::HANDLE_NIL) != DDS::RETCODE_OK {
            eprintln!("FAIL: write(ControlTopic) failed at seq={}", seq);
            return ExitCode::FAILURE;
        }
    }

    let deadline = Instant::now() + DRAIN_TIMEOUT;
    loop {
        if control_dw.get_publication_matched_status(&mut control_status) != DDS::RETCODE_OK {
            eprintln!("FAIL: get_publication_matched_status(control) failed");
            return ExitCode::FAILURE;
        }
        if control_status.current_count == 0 {
            break;
        }
        if Instant::now() > deadline {
            eprintln!(
                "  matched: control writer status={}",
                control_status.current_count
            );
            eprintln!(
                "FAIL: ignorer did not disconnect within {}s",
                DRAIN_TIMEOUT.as_secs()
            );
            return ExitCode::FAILURE;
        }
        thread::sleep(POLL_PERIOD);
    }

    log_line("Peer: done.");
    if dp.delete_contained_entities() != DDS::RETCODE_OK
        || factory.delete_participant(&dp) != DDS::RETCODE_OK
        || DDS::DomainParticipantFactory::delete_instance() != DDS::RETCODE_OK
    {
        eprintln!("FAIL: deleting the participant or the factory failed");
        return ExitCode::FAILURE;
    }
    ExitCode::SUCCESS
}
