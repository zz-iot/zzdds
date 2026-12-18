use std::io::Write;
use std::process::ExitCode;
use std::sync::{Arc, Condvar, Mutex};
use std::thread;
use std::time::{Duration, Instant};

use zzdds::{ext, DDS};

#[path = "../build/gen/history_event.rs"]
#[allow(dead_code)]
mod history_event;
#[path = "../build/gen/history_event_zzdds.rs"]
mod history_event_zzdds;
use history_event_zzdds::{HistoryEventDataReader, HistoryEventTypeSupport};

const HISTORICAL_COUNT: usize = 8;
const LIVE_COUNT: usize = 4;
const UNMATCHED_WAIT_NSEC: u32 = 300_000_000;
const HISTORICAL_WAIT_TIMEOUT_S: i32 = 15;
const RECEIVE_TIMEOUT: Duration = Duration::from_secs(30);
const POLL_PERIOD: Duration = Duration::from_millis(20);
const UNPUBLISHED_TOPIC: &str = "HistoryEventUnpublished";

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

fn reader_matched(dr: &DDS::DataReader) -> i32 {
    let mut status = DDS::SubscriptionMatchedStatus::default();
    if dr.get_subscription_matched_status(&mut status) == DDS::RETCODE_OK {
        status.current_count
    } else {
        -1
    }
}

fn wait_for_match(dr: &DDS::DataReader) -> bool {
    let deadline = Instant::now() + Duration::from_secs(HISTORICAL_WAIT_TIMEOUT_S as u64);
    while Instant::now() < deadline {
        if reader_matched(dr) > 0 {
            return true;
        }
        thread::sleep(POLL_PERIOD);
    }
    false
}

struct SubState {
    historical_received: [bool; HISTORICAL_COUNT],
    live_received: [bool; LIVE_COUNT],
    historical_confirmed: bool,
    done: bool,
    fail_msg: Option<String>,
}

impl SubState {
    fn ready_to_finish(&self) -> bool {
        self.historical_confirmed && self.live_received.iter().all(|&v| v)
    }
}

struct SubShared {
    state: Mutex<SubState>,
    cv: Condvar,
}

impl SubShared {
    fn new() -> Arc<Self> {
        Arc::new(Self {
            state: Mutex::new(SubState {
                historical_received: [false; HISTORICAL_COUNT],
                live_received: [false; LIVE_COUNT],
                historical_confirmed: false,
                done: false,
                fail_msg: None,
            }),
            cv: Condvar::new(),
        })
    }

    fn take_available(&self, reader: &HistoryEventDataReader) {
        while let Ok(Some(sample)) = reader.take() {
            if !sample.valid_data {
                continue;
            }
            let seq_num = sample.data.seq_num;
            let mut st = self.state.lock().unwrap();
            if seq_num >= 0 && (seq_num as usize) < HISTORICAL_COUNT {
                st.historical_received[seq_num as usize] = true;
            } else if seq_num >= HISTORICAL_COUNT as i32
                && (seq_num as usize) < HISTORICAL_COUNT + LIVE_COUNT
            {
                println!("LIVE SAMPLE seq_num={}", seq_num);
                let _ = std::io::stdout().flush();
                st.live_received[(seq_num as usize) - HISTORICAL_COUNT] = true;
                if st.ready_to_finish() {
                    st.done = true;
                    self.cv.notify_all();
                }
            } else {
                st.fail_msg = Some(format!("FAIL: unexpected seq_num={}", seq_num));
                st.done = true;
                self.cv.notify_all();
                return;
            }
        }
    }

    fn wait_done(&self, timeout: Duration) -> bool {
        let deadline = Instant::now() + timeout;
        let mut st = self.state.lock().unwrap();
        while !st.done {
            let now = Instant::now();
            if now >= deadline {
                return false;
            }
            let (nst, _) = self.cv.wait_timeout(st, deadline - now).unwrap();
            st = nst;
        }
        true
    }
}

struct ReaderListener {
    shared: Arc<SubShared>,
}

impl DDS::DataReaderListener for ReaderListener {
    fn on_data_available(&self, r: Option<DDS::DataReader>) {
        let Some(raw) = r else { return };
        let reader = HistoryEventDataReader::new(raw);
        self.shared.take_available(&reader);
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

    if HistoryEventTypeSupport::register_as(&dp, "HistoryEvent") != DDS::RETCODE_OK {
        eprintln!("FAIL: register_type_support failed");
        return ExitCode::FAILURE;
    }

    let topic_qos = DDS::TopicQos::default();
    let Some(topic) = dp.create_topic("HistoryEvent", "HistoryEvent", &topic_qos, None, 0) else {
        eprintln!("FAIL: create_topic() failed");
        return ExitCode::FAILURE;
    };
    println!("Create topic: HistoryEvent");

    let sub_qos = DDS::SubscriberQos::default();
    let Some(sub) = dp.create_subscriber(&sub_qos, None, 0) else {
        eprintln!("FAIL: create_subscriber() failed");
        return ExitCode::FAILURE;
    };

    let mut dr_qos = DDS::DataReaderQos::default();
    sub.get_default_datareader_qos(&mut dr_qos);
    dr_qos.reliability.kind = DDS::ReliabilityQosPolicyKind::RELIABLE_RELIABILITY_QOS;
    dr_qos.durability.kind = DDS::DurabilityQosPolicyKind::TRANSIENT_LOCAL_DURABILITY_QOS;
    dr_qos.history.kind = DDS::HistoryQosPolicyKind::KEEP_ALL_HISTORY_QOS;

    // Unmatched case: no writer on UNPUBLISHED_TOPIC -> returns OK at once.
    let Some(unpublished) =
        dp.create_topic(UNPUBLISHED_TOPIC, "HistoryEvent", &topic_qos, None, 0)
    else {
        eprintln!("FAIL: create_topic({}) failed", UNPUBLISHED_TOPIC);
        return ExitCode::FAILURE;
    };
    let Some(unmatched_reader) = sub.create_datareader(&unpublished, &dr_qos, None, 0) else {
        eprintln!("FAIL: create_datareader({}) failed", UNPUBLISHED_TOPIC);
        return ExitCode::FAILURE;
    };
    let unmatched_wait = DDS::Duration_t {
        sec: 0,
        nanosec: UNMATCHED_WAIT_NSEC,
    };
    let unmatched_rc = unmatched_reader.wait_for_historical_data(&unmatched_wait);
    if unmatched_rc != DDS::RETCODE_OK {
        eprintln!(
            "FAIL: wait_for_historical_data() with no writer matched returned {}, expected RETCODE_OK",
            unmatched_rc
        );
        return ExitCode::FAILURE;
    }
    let _ = sub.delete_datareader(&unmatched_reader);
    println!("Subscriber: unmatched check (no writer on its topic) returned OK at once.");
    let _ = std::io::stdout().flush();

    let Some(raw_reader) = sub.create_datareader(&topic, &dr_qos, None, 0) else {
        eprintln!("FAIL: create_datareader() failed");
        return ExitCode::FAILURE;
    };
    println!("Create reader for topic: HistoryEvent");
    let _ = std::io::stdout().flush();

    let reader = HistoryEventDataReader::new(raw_reader.clone());
    let shared = SubShared::new();

    if !wait_for_match(&raw_reader) {
        eprintln!(
            "FAIL: no writer matched within {} s",
            HISTORICAL_WAIT_TIMEOUT_S
        );
        return ExitCode::FAILURE;
    }

    let max_wait = DDS::Duration_t {
        sec: HISTORICAL_WAIT_TIMEOUT_S,
        nanosec: 0,
    };
    let rc = raw_reader.wait_for_historical_data(&max_wait);
    if rc != DDS::RETCODE_OK {
        eprintln!("FAIL: wait_for_historical_data() returned {}", rc);
        return ExitCode::FAILURE;
    }
    println!("Subscriber: wait_for_historical_data() returned");
    let _ = std::io::stdout().flush();

    shared.take_available(&reader);
    let hist_count = {
        let st = shared.state.lock().unwrap();
        if let Some(ref msg) = st.fail_msg {
            eprintln!("{}", msg);
            return ExitCode::FAILURE;
        }
        st.historical_received.iter().filter(|&&v| v).count()
    };
    if hist_count != HISTORICAL_COUNT {
        eprintln!(
            "FAIL: wait_for_historical_data() returned OK but only {}/{} historical samples were actually received",
            hist_count, HISTORICAL_COUNT
        );
        return ExitCode::FAILURE;
    }
    println!("HISTORICAL BATCH COMPLETE ({} samples)", HISTORICAL_COUNT);
    let _ = std::io::stdout().flush();

    let already_done = {
        let mut st = shared.state.lock().unwrap();
        st.historical_confirmed = true;
        if st.ready_to_finish() {
            st.done = true;
            true
        } else {
            false
        }
    };
    if !already_done {
        if raw_reader.set_listener(
            Some(Arc::new(ReaderListener {
                shared: Arc::clone(&shared),
            })),
            DDS::DATA_AVAILABLE_STATUS,
        ) != DDS::RETCODE_OK
        {
            eprintln!("FAIL: set_listener() failed");
            return ExitCode::FAILURE;
        }
        // Drain anything that may have arrived between the initial take and set_listener.
        shared.take_available(&reader);
    }

    if !shared.wait_done(RECEIVE_TIMEOUT) {
        eprintln!("  matched: reader={}", reader_matched(&raw_reader));
        eprintln!(
            "FAIL: did not observe the full live batch within {}s",
            RECEIVE_TIMEOUT.as_secs()
        );
        return ExitCode::FAILURE;
    }

    if let Some(ref msg) = shared.state.lock().unwrap().fail_msg {
        eprintln!("{}", msg);
        return ExitCode::FAILURE;
    }

    let _ = sub.delete_datareader(&raw_reader);
    println!("Subscriber: observed historical batch then live batch correctly.");
    let _ = std::io::stdout().flush();
    let _ = dp.delete_contained_entities();
    let _ = factory.delete_participant(&dp);
    let _ = factory.destroy();
    ExitCode::SUCCESS
}
