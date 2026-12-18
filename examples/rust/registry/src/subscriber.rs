use std::process::ExitCode;
use std::sync::{Arc, Condvar, Mutex};
use std::time::{Duration, Instant};

use zzdds::{ext, DDS};

#[path = "../build/gen/registry_sample.rs"]
#[allow(dead_code)]
mod registry_sample;
#[path = "../build/gen/registry_sample_zzdds.rs"]
mod registry_sample_zzdds;
use registry_sample_zzdds::{SensorReading, SensorReadingDataReader, SensorReadingTypeSupport};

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

#[derive(Default)]
struct InstanceTrack {
    seen_alive: bool,
    reached_terminal: bool,
    handle: DDS::InstanceHandle_t,
}

struct SubState {
    tracks: [InstanceTrack; 3], // index 0 -> sensor_id 1, 1 -> 2, 2 -> 3
    failed: bool,
    done: bool,
}

fn state_name(s: DDS::InstanceStateKind) -> &'static str {
    if s == DDS::ALIVE_INSTANCE_STATE {
        "ALIVE"
    } else if s == DDS::NOT_ALIVE_DISPOSED_INSTANCE_STATE {
        "NOT_ALIVE_DISPOSED"
    } else if s == DDS::NOT_ALIVE_NO_WRITERS_INSTANCE_STATE {
        "NOT_ALIVE_NO_WRITERS"
    } else {
        "UNKNOWN"
    }
}

struct RegistryListener {
    state: Arc<Mutex<SubState>>,
    cv: Arc<Condvar>,
}

impl DDS::DataReaderListener for RegistryListener {
    fn on_data_available(&self, r: Option<DDS::DataReader>) {
        let Some(raw) = r else { return };
        let reader = SensorReadingDataReader::new(raw);
        let mut notify = false;

        while let Ok(Some(sample)) = reader.take() {
            let mut sid = sample.data.sensor_id;
            if !sample.valid_data && sid == 0 {
                let mut kh = SensorReading::default();
                if reader.get_key_value(&mut kh, sample.instance_handle) == DDS::RETCODE_OK {
                    sid = kh.sensor_id;
                }
            }

            let mut st = self.state.lock().unwrap();
            if !(1..=3).contains(&sid) {
                eprintln!("FAIL: unexpected sensor_id={}", sid);
                st.failed = true;
                st.done = true;
                self.cv.notify_all();
                return;
            }
            let idx = (sid - 1) as usize;
            println!(
                "Subscriber: sensor_id={} instance_state={}",
                sid,
                state_name(sample.instance_state)
            );
            st.tracks[idx].handle = sample.instance_handle;

            if sample.instance_state == DDS::ALIVE_INSTANCE_STATE {
                st.tracks[idx].seen_alive = true;
                if sid == 3 {
                    st.tracks[idx].reached_terminal = true;
                }
            } else if sample.instance_state == DDS::NOT_ALIVE_DISPOSED_INSTANCE_STATE {
                if sid != 1 || !st.tracks[idx].seen_alive {
                    eprintln!("FAIL: unexpected NOT_ALIVE_DISPOSED for sensor_id={}", sid);
                    st.failed = true;
                    st.done = true;
                    self.cv.notify_all();
                    return;
                }
                st.tracks[idx].reached_terminal = true;
            } else if sample.instance_state == DDS::NOT_ALIVE_NO_WRITERS_INSTANCE_STATE {
                if sid != 2 || !st.tracks[idx].seen_alive {
                    eprintln!(
                        "FAIL: unexpected NOT_ALIVE_NO_WRITERS for sensor_id={}",
                        sid
                    );
                    st.failed = true;
                    st.done = true;
                    self.cv.notify_all();
                    return;
                }
                st.tracks[idx].reached_terminal = true;
            } else {
                eprintln!(
                    "FAIL: unknown instance_state={} for sensor_id={}",
                    sample.instance_state, sid
                );
                st.failed = true;
                st.done = true;
                self.cv.notify_all();
                return;
            }

            let all_terminal = st.tracks.iter().all(|t| t.reached_terminal);
            if all_terminal && !st.done && !notify {
                let looked_up = reader.lookup_instance(&SensorReading {
                    sensor_id: 3,
                    value: 0,
                });
                if looked_up == DDS::HANDLE_NIL || looked_up != st.tracks[2].handle {
                    eprintln!("FAIL: lookup_instance() round-trip mismatch for sensor_id=3");
                    st.failed = true;
                    st.done = true;
                    self.cv.notify_all();
                    return;
                }
                println!("Subscriber: lookup_instance round-trip OK for sensor_id=3");
                st.done = true;
                notify = true;
            }
        }

        if notify {
            self.cv.notify_all();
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

    if SensorReadingTypeSupport::register_as(&dp, "SensorReading") != DDS::RETCODE_OK {
        eprintln!("FAIL: register_type_support failed");
        return ExitCode::FAILURE;
    }

    let topic_qos = DDS::TopicQos::default();
    let Some(topic) = dp.create_topic("SensorReading", "SensorReading", &topic_qos, None, 0) else {
        eprintln!("FAIL: create_topic() failed");
        return ExitCode::FAILURE;
    };
    println!("Create topic: SensorReading");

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
        tracks: [
            InstanceTrack::default(),
            InstanceTrack::default(),
            InstanceTrack::default(),
        ],
        failed: false,
        done: false,
    }));
    let cv = Arc::new(Condvar::new());
    let listener = Arc::new(RegistryListener {
        state: Arc::clone(&state),
        cv: Arc::clone(&cv),
    });

    let Some(raw_reader) =
        sub.create_datareader(&topic, &dr_qos, Some(listener), DDS::DATA_AVAILABLE_STATUS)
    else {
        eprintln!("FAIL: create_datareader() failed");
        return ExitCode::FAILURE;
    };
    println!("Create reader for topic: SensorReading");
    println!("Subscriber: waiting for all three instance lifecycles...");

    let deadline = Instant::now() + RECEIVE_TIMEOUT;
    {
        let mut st = state.lock().unwrap();
        while !st.done {
            let now = Instant::now();
            if now >= deadline {
                eprintln!(
                    "FAIL: did not observe all three instance lifecycles within {}s",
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
    println!("Subscriber: all three instance lifecycles observed correctly.");

    if dp.delete_contained_entities() != DDS::RETCODE_OK
        || factory.delete_participant(&dp) != DDS::RETCODE_OK
        || factory.destroy() != DDS::RETCODE_OK
    {
        eprintln!("FAIL: deleting the participant or the factory failed");
        return ExitCode::FAILURE;
    }
    ExitCode::SUCCESS
}
