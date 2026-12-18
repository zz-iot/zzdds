use std::process::ExitCode;
use std::thread;
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use zzdds::{ext, DDS};

#[path = "../build/gen/sensor.rs"]
#[allow(dead_code)]
mod sensor;
#[path = "../build/gen/sensor_zzdds.rs"]
mod sensor_zzdds;
use sensor_zzdds::{SensorSample, SensorSampleDataWriter, SensorSampleTypeSupport};

const DOMAIN_ID: DDS::DomainId_t = 0;
const SAMPLE_COUNT: usize = 10;

fn main() -> ExitCode {
    let Some(factory) = ext::DomainParticipantFactory::create() else {
        eprintln!("FAIL: DomainParticipantFactory::create() returned None");
        return ExitCode::FAILURE;
    };

    let dp_qos = DDS::DomainParticipantQos::default();
    let Some(participant) = factory.create_participant(DOMAIN_ID, &dp_qos, None, 0) else {
        eprintln!("FAIL: create_participant() returned None");
        return ExitCode::FAILURE;
    };

    let rc = SensorSampleTypeSupport::register(&participant);
    if rc != DDS::RETCODE_OK {
        eprintln!("FAIL: TypeSupport::register rc={}", rc);
        return ExitCode::FAILURE;
    }

    let topic_qos = DDS::TopicQos::default();
    let pub_qos = DDS::PublisherQos::default();
    let Some(topic) = participant.create_topic("SensorTopic", "SensorSample", &topic_qos, None, 0)
    else {
        eprintln!("FAIL: entity creation returned None");
        return ExitCode::FAILURE;
    };
    let Some(publisher) = participant.create_publisher(&pub_qos, None, 0) else {
        eprintln!("FAIL: entity creation returned None");
        return ExitCode::FAILURE;
    };
    let mut dw_qos = DDS::DataWriterQos::default();
    publisher.get_default_datawriter_qos(&mut dw_qos);
    let Some(raw_writer) = publisher.create_datawriter(&topic, &dw_qos, None, 0) else {
        eprintln!("FAIL: entity creation returned None");
        return ExitCode::FAILURE;
    };

    let writer = SensorSampleDataWriter::new(raw_writer.clone());

    println!("Publisher: waiting for a subscriber to match...");
    let mut status = DDS::PublicationMatchedStatus::default();
    for _ in 0..100 {
        let _ = raw_writer.get_publication_matched_status(&mut status);
        if status.current_count > 0 {
            break;
        }
        thread::sleep(Duration::from_millis(100));
    }
    if status.current_count == 0 {
        eprintln!("FAIL: no subscriber matched within 10s");
        return ExitCode::FAILURE;
    }
    println!(
        "Publisher: matched a subscriber, writing {} samples.",
        SAMPLE_COUNT
    );

    for i in 0..SAMPLE_COUNT {
        let now_ms = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap_or_default()
            .as_millis() as u64;
        let sample = SensorSample {
            sensor_id: 1,
            timestamp_ms: now_ms,
            temperature_c: 20.0 + (i as f64) * 0.5,
            label: "sensor-1".into(),
        };
        let wrc = writer.write(&sample, DDS::HANDLE_NIL);
        if wrc != DDS::RETCODE_OK {
            eprintln!("FAIL: write() rc={} at sample {}", wrc, i);
            return ExitCode::FAILURE;
        }
        println!(
            "Publisher: wrote sample {} temperature_c={}",
            i, sample.temperature_c
        );
        thread::sleep(Duration::from_secs(1));
    }

    println!("Publisher: done.");
    let _ = participant.delete_contained_entities();
    let _ = factory.delete_participant(&participant);
    let _ = factory.destroy();
    ExitCode::SUCCESS
}
