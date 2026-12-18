use std::process::ExitCode;
use std::sync::{Arc, Condvar, Mutex};
use std::time::{Duration, Instant};

use zzdds::{ext, DDS};

#[path = "../build/gen/presence_sample.rs"]
#[allow(dead_code)]
mod presence_sample;
#[path = "../build/gen/presence_sample_zzdds.rs"]
mod presence_sample_zzdds;
use presence_sample_zzdds::{PresenceBeaconDataReader, PresenceBeaconTypeSupport};

const CYCLE_TIMEOUT: Duration = Duration::from_secs(30);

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

struct PresenceListener {
    step: Arc<Mutex<u32>>,
    cv: Arc<Condvar>,
}

impl DDS::DataReaderListener for PresenceListener {
    fn on_liveliness_changed(
        &self,
        _r: Option<DDS::DataReader>,
        s: DDS::LivelinessChangedStatus,
    ) {
        let online = s.alive_count > 0;
        if online {
            println!(
                "ONLINE alive_count={} not_alive_count={}",
                s.alive_count, s.not_alive_count
            );
        } else {
            println!(
                "OFFLINE alive_count={} not_alive_count={}",
                s.alive_count, s.not_alive_count
            );
        }

        let mut step = self.step.lock().unwrap();
        if *step == 0 && online {
            *step = 1;
        } else if *step == 1 && !online {
            *step = 2;
        } else if *step == 2 && online {
            *step = 3;
            self.cv.notify_all();
        }
    }

    fn on_data_available(&self, r: Option<DDS::DataReader>) {
        let Some(raw) = r else { return };
        let reader = PresenceBeaconDataReader::new(raw);
        while let Ok(Some(sample)) = reader.take() {
            if !sample.valid_data {
                continue;
            }
            println!("Subscriber: received sequence={}", sample.data.seq_num);
        }
    }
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

    if PresenceBeaconTypeSupport::register_as(&dp, "PresenceBeacon") != DDS::RETCODE_OK {
        eprintln!("FAIL: register_type_support failed");
        return ExitCode::FAILURE;
    }

    let topic_qos = DDS::TopicQos::default();
    let Some(topic) = dp.create_topic("PresenceBeacon", "PresenceBeacon", &topic_qos, None, 0)
    else {
        eprintln!("FAIL: create_topic() failed");
        return ExitCode::FAILURE;
    };
    println!("Create topic: PresenceBeacon");

    let sub_qos = DDS::SubscriberQos::default();
    let Some(sub) = dp.create_subscriber(&sub_qos, None, 0) else {
        eprintln!("FAIL: create_subscriber() failed");
        return ExitCode::FAILURE;
    };

    let mut dr_qos = DDS::DataReaderQos::default();
    sub.get_default_datareader_qos(&mut dr_qos);
    dr_qos.reliability.kind = DDS::ReliabilityQosPolicyKind::RELIABLE_RELIABILITY_QOS;
    dr_qos.history.kind = DDS::HistoryQosPolicyKind::KEEP_LAST_HISTORY_QOS;
    dr_qos.history.depth = 1;
    dr_qos.liveliness.kind = DDS::LivelinessQosPolicyKind::MANUAL_BY_TOPIC_LIVELINESS_QOS;
    dr_qos.liveliness.lease_duration.sec = 2;
    dr_qos.liveliness.lease_duration.nanosec = 0;

    let step = Arc::new(Mutex::new(0u32));
    let cv = Arc::new(Condvar::new());
    let listener = Arc::new(PresenceListener {
        step: Arc::clone(&step),
        cv: Arc::clone(&cv),
    });

    let mask = DDS::DATA_AVAILABLE_STATUS | DDS::LIVELINESS_CHANGED_STATUS;
    let Some(raw_reader) = sub.create_datareader(&topic, &dr_qos, Some(listener), mask) else {
        eprintln!("FAIL: create_datareader() failed");
        return ExitCode::FAILURE;
    };
    println!("Create reader for topic: PresenceBeacon");
    println!("Subscriber: waiting for online -> offline -> online cycle...");

    let deadline = Instant::now() + CYCLE_TIMEOUT;
    {
        let mut s = step.lock().unwrap();
        while *s < 3 {
            let now = Instant::now();
            if now >= deadline {
                eprintln!(
                    "FAIL: did not observe the full cycle within {}s (stuck at step={})",
                    CYCLE_TIMEOUT.as_secs(),
                    *s
                );
                return ExitCode::FAILURE;
            }
            let (ns, _) = cv.wait_timeout(s, deadline - now).unwrap();
            s = ns;
        }
    }

    if raw_reader.set_listener(None, 0) != DDS::RETCODE_OK {
        eprintln!("FAIL: set_listener() failed");
        return ExitCode::FAILURE;
    }
    let _ = sub.delete_datareader(&raw_reader);
    println!("Subscriber: observed full online -> offline -> online cycle.");

    if dp.delete_contained_entities() != DDS::RETCODE_OK
        || factory.delete_participant(&dp) != DDS::RETCODE_OK
        || factory.destroy() != DDS::RETCODE_OK
    {
        eprintln!("FAIL: deleting the participant or the factory failed");
        return ExitCode::FAILURE;
    }
    ExitCode::SUCCESS
}
