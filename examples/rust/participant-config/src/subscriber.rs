use std::process::ExitCode;
use std::sync::{Arc, Condvar, Mutex};
use std::time::{Duration, Instant};

use zzdds::{ext, runtime, DDS};

#[path = "../build/gen/config_ping.rs"]
#[allow(dead_code)]
mod config_ping;
#[path = "../build/gen/config_ping_zzdds.rs"]
mod config_ping_zzdds;
use config_ping_zzdds::{ConfigPingDataReader, ConfigPingTypeSupport};

const EXPECTED_SAMPLES: i32 = 3;
const RECEIVE_TIMEOUT: Duration = Duration::from_secs(30);
const CONFIG_PARTICIPANT_NAME: &str = "participant-config-example";
const CONFIG_FRAGMENT_SIZE: u16 = 9000;

fn parse_args() -> (DDS::DomainId_t, Option<String>) {
    let args: Vec<String> = std::env::args().skip(1).collect();
    let mut domain_id: DDS::DomainId_t = 0;
    let mut config_path: Option<String> = None;
    let mut i = 0;
    while i < args.len() {
        if (args[i] == "-d" || args[i] == "--domain") && i + 1 < args.len() {
            if let Ok(d) = args[i + 1].parse() {
                domain_id = d;
            }
            i += 2;
        } else if args[i] == "--config" && i + 1 < args.len() {
            config_path = Some(args[i + 1].clone());
            i += 2;
        } else {
            i += 1;
        }
    }
    (domain_id, config_path)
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
        let reader = ConfigPingDataReader::new(raw);
        while let Ok(Some(sample)) = reader.take() {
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
    let (domain_id, config_path) = parse_args();

    if let Some(ref path) = config_path {
        let cfg_rc = runtime::configure_from_file(path);
        if cfg_rc != DDS::RETCODE_OK {
            eprintln!("FAIL: failed to load config file '{}' (rc={})", path, cfg_rc);
            return ExitCode::FAILURE;
        }
    }

    let Some(factory) = ext::DomainParticipantFactory::create() else {
        eprintln!("FAIL: DomainParticipantFactory::create() failed");
        return ExitCode::FAILURE;
    };

    let dp_qos = DDS::DomainParticipantQos::default();
    let dp = if config_path.is_none() {
        let mut cfg = ext::DomainParticipantConfig::default();
        cfg.participant.name = CONFIG_PARTICIPANT_NAME.into();
        cfg.rtps.fragment_size = CONFIG_FRAGMENT_SIZE;

        if factory.set_default_participant_config(&cfg) != DDS::RETCODE_OK {
            eprintln!("FAIL: set_default_participant_config() failed");
            return ExitCode::FAILURE;
        }

        let mut readback = ext::DomainParticipantConfig::default();
        if factory.get_default_participant_config(&mut readback) != DDS::RETCODE_OK {
            eprintln!("FAIL: get_default_participant_config() failed");
            return ExitCode::FAILURE;
        }

        if readback.participant.name != CONFIG_PARTICIPANT_NAME {
            eprintln!(
                "FAIL: participant.name round-trip mismatch: expected '{}', got '{}'",
                CONFIG_PARTICIPANT_NAME, readback.participant.name
            );
            return ExitCode::FAILURE;
        }
        if readback.rtps.fragment_size != CONFIG_FRAGMENT_SIZE {
            eprintln!(
                "FAIL: rtps.fragment_size round-trip mismatch: expected {}, got {}",
                CONFIG_FRAGMENT_SIZE, readback.rtps.fragment_size
            );
            return ExitCode::FAILURE;
        }
        println!(
            "Config round-trip OK: participant.name='{}' rtps.fragment_size={}",
            readback.participant.name, readback.rtps.fragment_size
        );
        factory.create_participant_ex(domain_id, &dp_qos, None, 0, &cfg)
    } else {
        factory.create_participant(domain_id, &dp_qos, None, 0)
    };

    let Some(dp) = dp else {
        eprintln!("FAIL: create_participant() failed on domain {}", domain_id);
        return ExitCode::FAILURE;
    };

    if ConfigPingTypeSupport::register_as(&dp, "ConfigPing") != DDS::RETCODE_OK {
        eprintln!("FAIL: register_type_support failed");
        return ExitCode::FAILURE;
    }

    let topic_qos = DDS::TopicQos::default();
    let Some(topic) = dp.create_topic("ConfigPing", "ConfigPing", &topic_qos, None, 0) else {
        eprintln!("FAIL: create_topic() failed");
        return ExitCode::FAILURE;
    };
    println!("Create topic: ConfigPing");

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
    println!("Create reader for topic: ConfigPing");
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
    println!(
        "Subscriber: received all {} samples in order.",
        EXPECTED_SAMPLES
    );

    if dp.delete_contained_entities() != DDS::RETCODE_OK
        || factory.delete_participant(&dp) != DDS::RETCODE_OK
        || factory.destroy() != DDS::RETCODE_OK
    {
        eprintln!("FAIL: deleting the participant or the factory failed");
        return ExitCode::FAILURE;
    }
    ExitCode::SUCCESS
}
