use std::process::ExitCode;
use std::sync::{Arc, Condvar, Mutex};
use std::time::{Duration, Instant};

use zzdds::DDS;

#[path = "../build/gen/hello_world.rs"]
#[allow(dead_code)]
mod hello_world;
#[path = "../build/gen/hello_world_zzdds.rs"]
mod hello_world_zzdds;
use hello_world_zzdds::{HelloWorldDataReader, HelloWorldTypeSupport};

const EXPECTED_SAMPLES: i32 = 10;
const RECEIVE_TIMEOUT: Duration = Duration::from_secs(30);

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

struct SubState {
    expected_next: i32,
    failed: bool,
    done: bool,
}

struct ReaderListener {
    state: Arc<Mutex<SubState>>,
    cv: Arc<Condvar>,
}

impl DDS::DataReaderListener for ReaderListener {
    fn on_data_available(&self, r: Option<DDS::DataReader>) {
        let Some(raw) = r else { return };
        let reader = HelloWorldDataReader::new(raw);
        while let Ok(Some(sample)) = reader.take() {
            if !sample.valid_data {
                continue;
            }
            let mut st = self.state.lock().unwrap();
            let count = sample.data.count;
            if count != st.expected_next {
                eprintln!("FAIL: expected count={} but got count={}", st.expected_next, count);
                st.failed = true;
                st.done = true;
                self.cv.notify_all();
                return;
            }
            println!(
                "Subscriber: received count={} message=\"{}\"",
                count, sample.data.message
            );
            st.expected_next += 1;
            if st.expected_next == EXPECTED_SAMPLES {
                st.done = true;
                self.cv.notify_all();
            }
        }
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

    if HelloWorldTypeSupport::register_as(&dp, "HelloWorld") != DDS::RETCODE_OK {
        eprintln!("FAIL: register_type_support failed");
        return ExitCode::FAILURE;
    }

    let topic_qos = DDS::TopicQos::default();
    let Some(topic) = dp.create_topic("HelloWorld", "HelloWorld", &topic_qos, None, 0) else {
        eprintln!("FAIL: create_topic() failed");
        return ExitCode::FAILURE;
    };
    println!("Create topic: HelloWorld");

    let sub_qos = DDS::SubscriberQos::default();
    let Some(sub) = dp.create_subscriber(&sub_qos, None, 0) else {
        eprintln!("FAIL: create_subscriber() failed");
        return ExitCode::FAILURE;
    };

    let mut dr_qos = DDS::DataReaderQos::default();
    sub.get_default_datareader_qos(&mut dr_qos);
    dr_qos.reliability.kind = DDS::ReliabilityQosPolicyKind::RELIABLE_RELIABILITY_QOS;
    dr_qos.history.kind = DDS::HistoryQosPolicyKind::KEEP_ALL_HISTORY_QOS;

    let state = Arc::new(Mutex::new(SubState {
        expected_next: 0,
        failed: false,
        done: false,
    }));
    let cv = Arc::new(Condvar::new());
    let listener = Arc::new(ReaderListener {
        state: Arc::clone(&state),
        cv: Arc::clone(&cv),
    });

    let Some(raw_reader) =
        sub.create_datareader(&topic, &dr_qos, Some(listener), DDS::DATA_AVAILABLE_STATUS)
    else {
        eprintln!("FAIL: create_datareader() failed");
        return ExitCode::FAILURE;
    };
    println!("Create reader for topic: HelloWorld");
    println!("Subscriber: waiting for {} samples...", EXPECTED_SAMPLES);

    let deadline = Instant::now() + RECEIVE_TIMEOUT;
    {
        let mut st = state.lock().unwrap();
        while !st.done {
            let now = Instant::now();
            if now >= deadline {
                eprintln!(
                    "FAIL: only received {}/{} samples within {}s",
                    st.expected_next,
                    EXPECTED_SAMPLES,
                    RECEIVE_TIMEOUT.as_secs()
                );
                return ExitCode::FAILURE;
            }
            let (ns, _) = cv.wait_timeout(st, deadline - now).unwrap();
            st = ns;
        }
        if st.failed {
            return ExitCode::FAILURE;
        }
    }

    let _ = sub.delete_datareader(&raw_reader);
    println!("Subscriber: received all {} samples in order.", EXPECTED_SAMPLES);

    if dp.delete_contained_entities() != DDS::RETCODE_OK
        || factory.delete_participant(&dp) != DDS::RETCODE_OK
        || DDS::DomainParticipantFactory::delete_instance() != DDS::RETCODE_OK
    {
        eprintln!("FAIL: deleting the participant or the factory failed");
        return ExitCode::FAILURE;
    }
    ExitCode::SUCCESS
}
