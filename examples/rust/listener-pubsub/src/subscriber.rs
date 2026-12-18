use std::process::ExitCode;
use std::sync::{Arc, Condvar, Mutex};
use std::time::{Duration, Instant};

use zzdds::{ext, DDS};

#[path = "../build/gen/sensor.rs"]
#[allow(dead_code)]
mod sensor;
#[path = "../build/gen/sensor_zzdds.rs"]
mod sensor_zzdds;
use sensor_zzdds::{SensorSampleDataReader, SensorSampleTypeSupport};

const DOMAIN_ID: DDS::DomainId_t = 0;
const EXPECTED_SAMPLES: usize = 10;

struct SensorListener {
    received: Arc<Mutex<usize>>,
    cv: Arc<Condvar>,
}

impl DDS::DataReaderListener for SensorListener {
    fn on_data_available(&self, r: Option<DDS::DataReader>) {
        let Some(raw) = r else { return };
        let reader = SensorSampleDataReader::new(raw);
        while let Ok(Some(sample)) = reader.take() {
            if !sample.valid_data {
                continue;
            }
            println!(
                "Subscriber: received sensor_id={} temperature_c={} label={}",
                sample.data.sensor_id, sample.data.temperature_c, sample.data.label
            );
            let mut count = self.received.lock().unwrap();
            *count += 1;
            if *count >= EXPECTED_SAMPLES {
                self.cv.notify_all();
            }
        }
    }
}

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
    let sub_qos = DDS::SubscriberQos::default();
    let Some(topic) = participant.create_topic("SensorTopic", "SensorSample", &topic_qos, None, 0)
    else {
        eprintln!("FAIL: entity creation returned None");
        return ExitCode::FAILURE;
    };
    let Some(subscriber) = participant.create_subscriber(&sub_qos, None, 0) else {
        eprintln!("FAIL: entity creation returned None");
        return ExitCode::FAILURE;
    };

    let received = Arc::new(Mutex::new(0usize));
    let cv = Arc::new(Condvar::new());
    let listener = Arc::new(SensorListener {
        received: Arc::clone(&received),
        cv: Arc::clone(&cv),
    });

    let mut dr_qos = DDS::DataReaderQos::default();
    subscriber.get_default_datareader_qos(&mut dr_qos);
    let Some(_raw_reader) =
        subscriber.create_datareader(&topic, &dr_qos, Some(listener), 0xFFFF_FFFF)
    else {
        eprintln!("FAIL: create_datareader() returned None");
        return ExitCode::FAILURE;
    };

    println!("Subscriber: waiting for {} samples...", EXPECTED_SAMPLES);
    let deadline = Instant::now() + Duration::from_secs(30);
    let final_count = {
        let mut count = received.lock().unwrap();
        while *count < EXPECTED_SAMPLES {
            let now = Instant::now();
            if now >= deadline {
                break;
            }
            let (nc, _) = cv.wait_timeout(count, deadline - now).unwrap();
            count = nc;
        }
        *count
    };

    if final_count < EXPECTED_SAMPLES {
        eprintln!(
            "FAIL: only received {}/{} samples within 30s",
            final_count, EXPECTED_SAMPLES
        );
        return ExitCode::FAILURE;
    }

    println!("Subscriber: done, received {} samples.", final_count);
    let _ = participant.delete_contained_entities();
    let _ = factory.delete_participant(&participant);
    let _ = factory.destroy();
    ExitCode::SUCCESS
}
