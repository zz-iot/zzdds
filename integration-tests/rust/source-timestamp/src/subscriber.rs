use std::io::{self, Write};
use std::process::ExitCode;
use std::sync::{Arc, Mutex};
use std::thread;
use std::time::{Duration, Instant};

use zzdds::DDS;

#[path = "../build/gen/timestamp_event.rs"]
#[allow(dead_code)]
mod timestamp_event;
#[path = "../build/gen/timestamp_event_zzdds.rs"]
mod timestamp_event_zzdds;
use timestamp_event_zzdds::{TimestampEventDataReader, TimestampEventTypeSupport};

const SAMPLE_COUNT: usize = 5;
const WRITE_BASE_SEC: i32 = 1_000_000;
const DISPOSE_SEC: i32 = 2_000_000;
const DISPOSE_NSEC: u32 = 123_456_789;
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

fn reader_matched(dr: &DDS::DataReader) -> i32 {
    let mut s = DDS::SubscriptionMatchedStatus::default();
    if dr.get_subscription_matched_status(&mut s) == DDS::RETCODE_OK {
        s.current_count
    } else {
        -1
    }
}

struct SubState {
    alive_received: [bool; SAMPLE_COUNT],
    alive_count: usize,
    dispose_received: bool,
    dispose_timestamp_ok: bool,
    fail_msg: Option<String>,
}

impl SubState {
    fn new() -> Self {
        Self {
            alive_received: [false; SAMPLE_COUNT],
            alive_count: 0,
            dispose_received: false,
            dispose_timestamp_ok: false,
            fail_msg: None,
        }
    }
}

struct SubListener {
    reader: TimestampEventDataReader,
    state: Arc<Mutex<SubState>>,
}

impl DDS::DataReaderListener for SubListener {
    fn on_data_available(&self, _r: Option<DDS::DataReader>) {
        loop {
            match self.reader.take() {
                Ok(Some(sample)) => {
                    let ts = sample.info.source_timestamp;
                    if sample.valid_data {
                        let seq = sample.data.seq;
                        if seq < 0 || (seq as usize) >= SAMPLE_COUNT {
                            let mut st = self.state.lock().unwrap();
                            if st.fail_msg.is_none() {
                                st.fail_msg = Some(format!("FAIL: unexpected seq={}", seq));
                            }
                            return;
                        }
                        if ts.sec != WRITE_BASE_SEC + seq || ts.nanosec != 0 {
                            let mut st = self.state.lock().unwrap();
                            if st.fail_msg.is_none() {
                                st.fail_msg = Some(format!(
                                    "FAIL: seq={} source_timestamp sec={} nanosec={} does not match expected sec={} nanosec=0",
                                    seq,
                                    ts.sec,
                                    ts.nanosec,
                                    WRITE_BASE_SEC + seq
                                ));
                            }
                            return;
                        }
                        log_line(&format!(
                            "Subscriber: received seq={} with source_timestamp sec={} matching the explicit write timestamp.",
                            seq, ts.sec
                        ));
                        let idx = seq as usize;
                        let mut st = self.state.lock().unwrap();
                        if !st.alive_received[idx] {
                            st.alive_received[idx] = true;
                            st.alive_count += 1;
                        }
                    } else if sample.instance_state == DDS::NOT_ALIVE_DISPOSED_INSTANCE_STATE {
                        let mut st = self.state.lock().unwrap();
                        st.dispose_received = true;
                        if ts.sec == DISPOSE_SEC && ts.nanosec == DISPOSE_NSEC {
                            st.dispose_timestamp_ok = true;
                        } else {
                            if st.fail_msg.is_none() {
                                st.fail_msg = Some(format!(
                                    "FAIL: disposed-instance source_timestamp sec={} nanosec={} does not match expected sec={} nanosec={}",
                                    ts.sec, ts.nanosec, DISPOSE_SEC, DISPOSE_NSEC
                                ));
                            }
                            return;
                        }
                    }
                }
                Ok(None) => break,
                Err(e) => {
                    let mut st = self.state.lock().unwrap();
                    if st.fail_msg.is_none() {
                        st.fail_msg = Some(format!("FAIL: take() CDR error: {}", e));
                    }
                    return;
                }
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

    if TimestampEventTypeSupport::register_as(&dp, "TimestampEvent") != DDS::RETCODE_OK {
        eprintln!("FAIL: register_type_support failed");
        return ExitCode::FAILURE;
    }

    let topic_qos = DDS::TopicQos::default();
    let Some(topic) = dp.create_topic("TimestampEvent", "TimestampEvent", &topic_qos, None, 0)
    else {
        eprintln!("FAIL: create_topic() failed");
        return ExitCode::FAILURE;
    };
    log_line("Create topic: TimestampEvent");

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
    log_line("Create reader for topic: TimestampEvent");

    let state = Arc::new(Mutex::new(SubState::new()));
    let listener = Arc::new(SubListener {
        reader: TimestampEventDataReader::new(raw_reader.clone()),
        state: Arc::clone(&state),
    });

    if raw_reader.set_listener(Some(listener), DDS::DATA_AVAILABLE_STATUS) != DDS::RETCODE_OK {
        eprintln!("FAIL: set_listener() failed");
        return ExitCode::FAILURE;
    }

    log_line("Subscriber: ready.");

    let deadline = Instant::now() + RECEIVE_TIMEOUT;
    loop {
        let (fail_msg, done, ac, dr_flag) = {
            let st = state.lock().unwrap();
            (
                st.fail_msg.clone(),
                st.alive_count >= SAMPLE_COUNT && st.dispose_received,
                st.alive_count,
                st.dispose_received,
            )
        };
        if let Some(msg) = fail_msg {
            eprintln!("{}", msg);
            return ExitCode::FAILURE;
        }
        if done {
            break;
        }
        if Instant::now() > deadline {
            eprintln!("  matched: reader={}", reader_matched(&raw_reader));
            eprintln!(
                "FAIL: only received {}/{} alive samples and disposeReceived={} within {}s",
                ac,
                SAMPLE_COUNT,
                dr_flag,
                RECEIVE_TIMEOUT.as_secs()
            );
            return ExitCode::FAILURE;
        }
        thread::sleep(POLL_PERIOD);
    }

    let ts_ok = state.lock().unwrap().dispose_timestamp_ok;
    if !ts_ok {
        eprintln!("FAIL: dispose sample was received but its timestamp never matched");
        return ExitCode::FAILURE;
    }
    log_line("Subscriber: received disposed instance with source_timestamp matching the explicit dispose timestamp.");
    log_line("Subscriber: done.");

    if dp.delete_contained_entities() != DDS::RETCODE_OK
        || factory.delete_participant(&dp) != DDS::RETCODE_OK
        || DDS::DomainParticipantFactory::delete_instance() != DDS::RETCODE_OK
    {
        eprintln!("FAIL: deleting the participant or the factory failed");
        return ExitCode::FAILURE;
    }
    ExitCode::SUCCESS
}
