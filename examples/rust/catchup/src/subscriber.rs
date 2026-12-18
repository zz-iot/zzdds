use std::process::ExitCode;
use std::sync::{Arc, Condvar, Mutex};
use std::thread;
use std::time::{Duration, Instant};

use zzdds::{ext, DDS};

#[path = "../build/gen/catchup_sample.rs"]
#[allow(dead_code)]
mod catchup_sample;
#[path = "../build/gen/catchup_sample_zzdds.rs"]
mod catchup_sample_zzdds;
use catchup_sample_zzdds::{HistoryEventDataReader, HistoryEventTypeSupport};

const HISTORICAL_COUNT: usize = 10;
const LIVE_COUNT: usize = 5;
const HISTORICAL_WAIT_TIMEOUT_S: i32 = 10;
const RECEIVE_TIMEOUT: Duration = Duration::from_secs(30);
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

fn wait_for_match(raw_reader: &DDS::DataReader) -> bool {
    let deadline = Instant::now() + Duration::from_secs(HISTORICAL_WAIT_TIMEOUT_S as u64);
    while Instant::now() < deadline {
        let mut matched = DDS::SubscriptionMatchedStatus::default();
        if raw_reader.get_subscription_matched_status(&mut matched) == DDS::RETCODE_OK
            && matched.current_count > 0
        {
            return true;
        }
        thread::sleep(POLL_PERIOD);
    }
    false
}

struct CatchupState {
    historical_received: [bool; HISTORICAL_COUNT],
    live_received: [bool; LIVE_COUNT],
    historical_confirmed: bool,
    failed: bool,
    done: bool,
}

impl CatchupState {
    fn ready_to_finish(&self) -> bool {
        self.historical_confirmed && self.live_received.iter().all(|&v| v)
    }
}

fn take_available(
    reader: &HistoryEventDataReader,
    state: &Arc<Mutex<CatchupState>>,
    cv: &Arc<Condvar>,
) {
    while let Ok(Some(sample)) = reader.take() {
        if !sample.valid_data {
            continue;
        }
        let seq_num = sample.data.seq_num;
        let mut st = state.lock().unwrap();
        if seq_num >= 0 && (seq_num as usize) < HISTORICAL_COUNT {
            st.historical_received[seq_num as usize] = true;
        } else if seq_num >= (HISTORICAL_COUNT as i32)
            && (seq_num as usize) < HISTORICAL_COUNT + LIVE_COUNT
        {
            println!("LIVE SAMPLE seq_num={}", seq_num);
            st.live_received[(seq_num as usize) - HISTORICAL_COUNT] = true;
            if !st.done && st.ready_to_finish() {
                st.done = true;
                cv.notify_all();
            }
        } else {
            eprintln!("FAIL: unexpected seq_num={}", seq_num);
            st.failed = true;
            st.done = true;
            cv.notify_all();
            return;
        }
    }
}

struct LiveListener {
    reader: HistoryEventDataReader,
    state: Arc<Mutex<CatchupState>>,
    cv: Arc<Condvar>,
}

impl DDS::DataReaderListener for LiveListener {
    fn on_data_available(&self, _r: Option<DDS::DataReader>) {
        take_available(&self.reader, &self.state, &self.cv);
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

    let Some(raw_reader) = sub.create_datareader(&topic, &dr_qos, None, 0) else {
        eprintln!("FAIL: create_datareader() failed");
        return ExitCode::FAILURE;
    };
    println!("Create reader for topic: HistoryEvent");
    let reader = HistoryEventDataReader::new(raw_reader.clone());

    if !wait_for_match(&raw_reader) {
        eprintln!(
            "FAIL: no writer matched within {} s",
            HISTORICAL_WAIT_TIMEOUT_S
        );
        return ExitCode::FAILURE;
    }

    let hist_timeout = DDS::Duration_t {
        sec: HISTORICAL_WAIT_TIMEOUT_S,
        nanosec: 0,
    };
    let rc = raw_reader.wait_for_historical_data(&hist_timeout);
    if rc != DDS::RETCODE_OK {
        eprintln!("FAIL: wait_for_historical_data() returned {}", rc);
        return ExitCode::FAILURE;
    }
    println!("Subscriber: wait_for_historical_data() returned");

    let state = Arc::new(Mutex::new(CatchupState {
        historical_received: [false; HISTORICAL_COUNT],
        live_received: [false; LIVE_COUNT],
        historical_confirmed: false,
        failed: false,
        done: false,
    }));
    let cv = Arc::new(Condvar::new());

    take_available(&reader, &state, &cv);
    {
        let mut st = state.lock().unwrap();
        let hist_count = st.historical_received.iter().filter(|&&v| v).count();
        if hist_count != HISTORICAL_COUNT {
            eprintln!(
                "FAIL: wait_for_historical_data() returned OK but only {}/{} historical samples were actually received",
                hist_count, HISTORICAL_COUNT
            );
            return ExitCode::FAILURE;
        }
        println!("HISTORICAL BATCH COMPLETE ({} samples)", HISTORICAL_COUNT);
        st.historical_confirmed = true;
        if st.ready_to_finish() {
            st.done = true;
        }
    }

    let listener = Arc::new(LiveListener {
        reader: reader.clone(),
        state: Arc::clone(&state),
        cv: Arc::clone(&cv),
    });
    if raw_reader.set_listener(Some(listener), DDS::DATA_AVAILABLE_STATUS) != DDS::RETCODE_OK {
        eprintln!("FAIL: set_listener() failed");
        return ExitCode::FAILURE;
    }

    // Drain any samples that arrived between the initial take and set_listener.
    take_available(&reader, &state, &cv);

    let deadline = Instant::now() + RECEIVE_TIMEOUT;
    {
        let mut st = state.lock().unwrap();
        while !st.done {
            let now = Instant::now();
            if now >= deadline {
                eprintln!(
                    "FAIL: did not observe the full live batch within {}s",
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
    println!("Subscriber: observed historical batch then live batch correctly.");
    let _ = dp.delete_contained_entities();
    let _ = factory.delete_participant(&dp);
    let _ = factory.destroy();
    ExitCode::SUCCESS
}
