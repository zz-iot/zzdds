use std::io::{self, Write};
use std::process::ExitCode;
use std::thread;
use std::time::Duration;

use zzdds::DDS;

#[path = "../build/gen/ignore_event.rs"]
#[allow(dead_code)]
mod ignore_event;
#[path = "../build/gen/ignore_event_zzdds.rs"]
mod ignore_event_zzdds;
use ignore_event_zzdds::{IgnoreEvent, IgnoreEventDataWriter, IgnoreEventTypeSupport};

const SAMPLE_COUNT: i32 = 5;
const PRE_WRITER_DELAY: Duration = Duration::from_secs(22);
const POST_WRITE_SETTLE: Duration = Duration::from_secs(6);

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
    log_line("Bystander: ready.");

    thread::sleep(PRE_WRITER_DELAY);

    if IgnoreEventTypeSupport::register_as(&dp, "IgnoreEvent") != DDS::RETCODE_OK {
        eprintln!("FAIL: register_type_support failed");
        return ExitCode::FAILURE;
    }

    let topic_qos = DDS::TopicQos::default();
    let Some(topic) = dp.create_topic("ParticipantIgnoredTopic", "IgnoreEvent", &topic_qos, None, 0)
    else {
        eprintln!("FAIL: create_topic() failed");
        return ExitCode::FAILURE;
    };

    let pub_qos = DDS::PublisherQos::default();
    let Some(pub_) = dp.create_publisher(&pub_qos, None, 0) else {
        eprintln!("FAIL: create_publisher() failed");
        return ExitCode::FAILURE;
    };

    let mut dw_qos = DDS::DataWriterQos::default();
    pub_.get_default_datawriter_qos(&mut dw_qos);
    dw_qos.reliability.kind = DDS::ReliabilityQosPolicyKind::RELIABLE_RELIABILITY_QOS;

    let Some(dw) = pub_.create_datawriter(&topic, &dw_qos, None, 0) else {
        eprintln!("FAIL: create_datawriter() failed");
        return ExitCode::FAILURE;
    };
    log_line("Bystander: created writer for ParticipantIgnoredTopic.");

    let writer = IgnoreEventDataWriter::new(dw);
    for seq in 0..SAMPLE_COUNT {
        let _ = writer.write(&IgnoreEvent { seq }, DDS::HANDLE_NIL);
    }

    thread::sleep(POST_WRITE_SETTLE);

    log_line("Bystander: done.");
    if dp.delete_contained_entities() != DDS::RETCODE_OK
        || factory.delete_participant(&dp) != DDS::RETCODE_OK
        || DDS::DomainParticipantFactory::delete_instance() != DDS::RETCODE_OK
    {
        eprintln!("FAIL: deleting the participant or the factory failed");
        return ExitCode::FAILURE;
    }
    ExitCode::SUCCESS
}
