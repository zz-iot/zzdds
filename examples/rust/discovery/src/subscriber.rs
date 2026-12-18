use std::process::ExitCode;
use std::sync::{Arc, Condvar, Mutex};
use std::thread;
use std::time::{Duration, Instant};

use zzdds::{ext, DDS};

#[path = "../build/gen/discovery_ping.rs"]
#[allow(dead_code)]
mod discovery_ping;
#[path = "../build/gen/discovery_ping_zzdds.rs"]
mod discovery_ping_zzdds;
use discovery_ping_zzdds::{DiscoveryPingDataReader, DiscoveryPingTypeSupport};

const EXPECTED_SAMPLES: i32 = 3;
const MATCH_TIMEOUT: Duration = Duration::from_secs(10);
const RECEIVE_TIMEOUT: Duration = Duration::from_secs(30);
const POLL_PERIOD: Duration = Duration::from_millis(20);
const TOPIC_NAME: &str = "DiscoveryPing";
const TYPE_NAME: &str = "DiscoveryPing";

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
    reader: DiscoveryPingDataReader,
    state: Arc<Mutex<SubState>>,
    cv: Arc<Condvar>,
}

impl DDS::DataReaderListener for ReaderListener {
    fn on_data_available(&self, _r: Option<DDS::DataReader>) {
        while let Ok(Some(sample)) = self.reader.take() {
            if !sample.valid_data {
                continue;
            }
            let mut st = self.state.lock().unwrap();
            let count = sample.data.count;
            if count != st.expected_next {
                eprintln!(
                    "FAIL: expected count={} but got count={}",
                    st.expected_next, count
                );
                st.failed = true;
                st.done = true;
                self.cv.notify_all();
                return;
            }
            println!("Subscriber: received count={}", count);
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

    let Some(factory) = ext::DomainParticipantFactory::create() else {
        eprintln!("FAIL: DomainParticipantFactory::create() failed");
        return ExitCode::FAILURE;
    };

    let dp_qos = DDS::DomainParticipantQos::default();
    let Some(dp) = factory.create_participant(domain_id, &dp_qos, None, 0) else {
        eprintln!("FAIL: create_participant() failed on domain {}", domain_id);
        return ExitCode::FAILURE;
    };

    if DiscoveryPingTypeSupport::register_as(&dp, TOPIC_NAME) != DDS::RETCODE_OK {
        eprintln!("FAIL: register_type_support failed");
        return ExitCode::FAILURE;
    }

    let topic_qos = DDS::TopicQos::default();
    let Some(topic) = dp.create_topic(TOPIC_NAME, TYPE_NAME, &topic_qos, None, 0) else {
        eprintln!("FAIL: create_topic() failed");
        return ExitCode::FAILURE;
    };
    println!("Create topic: {}", TOPIC_NAME);

    let sub_qos = DDS::SubscriberQos::default();
    let Some(sub) = dp.create_subscriber(&sub_qos, None, 0) else {
        eprintln!("FAIL: create_subscriber() failed");
        return ExitCode::FAILURE;
    };

    let mut dr_qos = DDS::DataReaderQos::default();
    sub.get_default_datareader_qos(&mut dr_qos);
    dr_qos.reliability.kind = DDS::ReliabilityQosPolicyKind::RELIABLE_RELIABILITY_QOS;
    dr_qos.history.kind = DDS::HistoryQosPolicyKind::KEEP_ALL_HISTORY_QOS;

    let Some(raw_reader) = sub.create_datareader(&topic, &dr_qos, None, 0) else {
        eprintln!("FAIL: create_datareader() failed");
        return ExitCode::FAILURE;
    };
    println!("Create reader for topic: {}", TOPIC_NAME);

    let reader = DiscoveryPingDataReader::new(raw_reader.clone());
    let state = Arc::new(Mutex::new(SubState {
        expected_next: 0,
        failed: false,
        done: false,
    }));
    let cv = Arc::new(Condvar::new());
    let listener = Arc::new(ReaderListener {
        reader: reader.clone(),
        state: Arc::clone(&state),
        cv: Arc::clone(&cv),
    });

    if raw_reader.set_listener(Some(listener), DDS::DATA_AVAILABLE_STATUS) != DDS::RETCODE_OK {
        eprintln!("FAIL: set_listener() failed");
        return ExitCode::FAILURE;
    }

    let mut pub_handles: DDS::InstanceHandleSeq = Vec::new();
    let match_deadline = Instant::now() + MATCH_TIMEOUT;
    loop {
        if raw_reader.get_matched_publications(&mut pub_handles) != DDS::RETCODE_OK {
            eprintln!("FAIL: get_matched_publications() failed");
            return ExitCode::FAILURE;
        }
        if !pub_handles.is_empty() {
            break;
        }
        if Instant::now() > match_deadline {
            eprintln!(
                "FAIL: no matched publication within {}s",
                MATCH_TIMEOUT.as_secs()
            );
            return ExitCode::FAILURE;
        }
        thread::sleep(POLL_PERIOD);
    }

    let mut pub_data = DDS::PublicationBuiltinTopicData::default();
    if raw_reader.get_matched_publication_data(&mut pub_data, pub_handles[0]) != DDS::RETCODE_OK {
        eprintln!("FAIL: get_matched_publication_data() failed");
        return ExitCode::FAILURE;
    }
    if pub_data.topic_name != TOPIC_NAME || pub_data.type_name != TYPE_NAME {
        eprintln!(
            "FAIL: matched publication topic_name/type_name mismatch: got '{}'/'{}'",
            pub_data.topic_name, pub_data.type_name
        );
        return ExitCode::FAILURE;
    }
    println!(
        "Discovery OK (reader): matched_publication.topic_name='{}' type_name='{}'",
        pub_data.topic_name, pub_data.type_name
    );

    println!("Subscriber: waiting for {} samples...", EXPECTED_SAMPLES);
    let receive_deadline = Instant::now() + RECEIVE_TIMEOUT;
    {
        let mut st = state.lock().unwrap();
        while !st.done {
            let now = Instant::now();
            if now >= receive_deadline {
                eprintln!(
                    "FAIL: only received {}/{} samples within {}s",
                    st.expected_next,
                    EXPECTED_SAMPLES,
                    RECEIVE_TIMEOUT.as_secs()
                );
                return ExitCode::FAILURE;
            }
            let (ns, _) = cv.wait_timeout(st, receive_deadline - now).unwrap();
            st = ns;
        }
        if st.failed {
            return ExitCode::FAILURE;
        }
    }

    let _ = sub.delete_datareader(&raw_reader);
    println!(
        "Subscriber: received all {} samples in order.",
        EXPECTED_SAMPLES
    );
    let _ = dp.delete_contained_entities();
    let _ = factory.delete_participant(&dp);
    let _ = factory.destroy();
    ExitCode::SUCCESS
}
