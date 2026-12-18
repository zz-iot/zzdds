use std::io::{self, Write};
use std::process::ExitCode;
use std::sync::{Arc, Mutex};
use std::thread;
use std::time::{Duration, Instant};

use zzdds::DDS;

#[path = "../build/gen/liveliness_event.rs"]
#[allow(dead_code)]
mod liveliness_event;
#[path = "../build/gen/liveliness_event_zzdds.rs"]
mod liveliness_event_zzdds;
use liveliness_event_zzdds::LivelinessEventTypeSupport;

const LEASE_DURATION_SEC: i32 = 2;
const OBSERVE_WINDOW: Duration = Duration::from_secs(12);
const MATCH_TIMEOUT: Duration = Duration::from_secs(40);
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

struct ReaderState {
    matched_count: i32,
    alive_count: i32,
    ever_not_alive: bool,
}

impl ReaderState {
    fn new() -> Self {
        Self {
            matched_count: 0,
            alive_count: 0,
            ever_not_alive: false,
        }
    }
}

struct ReaderListener {
    state: Arc<Mutex<ReaderState>>,
}

impl DDS::DataReaderListener for ReaderListener {
    fn on_subscription_matched(
        &self,
        _r: Option<DDS::DataReader>,
        s: DDS::SubscriptionMatchedStatus,
    ) {
        self.state.lock().unwrap().matched_count = s.current_count;
    }

    fn on_liveliness_changed(
        &self,
        _r: Option<DDS::DataReader>,
        s: DDS::LivelinessChangedStatus,
    ) {
        let mut st = self.state.lock().unwrap();
        st.alive_count = s.alive_count;
        if s.alive_count == 0 {
            st.ever_not_alive = true;
        }
    }
}

fn create_reader(
    dp: &DDS::DomainParticipant,
    sub: &DDS::Subscriber,
    topic_name: &str,
    kind: DDS::LivelinessQosPolicyKind,
    state: Arc<Mutex<ReaderState>>,
) -> Option<DDS::DataReader> {
    let topic_qos = DDS::TopicQos::default();
    let Some(topic) = dp.create_topic(topic_name, "LivelinessEvent", &topic_qos, None, 0) else {
        eprintln!("FAIL: create_topic({}) failed", topic_name);
        return None;
    };
    log_line(&format!("Create topic: {}", topic_name));

    let mut dr_qos = DDS::DataReaderQos::default();
    sub.get_default_datareader_qos(&mut dr_qos);
    dr_qos.reliability.kind = DDS::ReliabilityQosPolicyKind::RELIABLE_RELIABILITY_QOS;
    dr_qos.history.kind = DDS::HistoryQosPolicyKind::KEEP_ALL_HISTORY_QOS;
    dr_qos.liveliness.kind = kind;
    dr_qos.liveliness.lease_duration.sec = LEASE_DURATION_SEC;
    dr_qos.liveliness.lease_duration.nanosec = 0;

    let listener = Arc::new(ReaderListener { state });
    let Some(dr) = sub.create_datareader(
        &topic,
        &dr_qos,
        Some(listener),
        DDS::SUBSCRIPTION_MATCHED_STATUS | DDS::LIVELINESS_CHANGED_STATUS,
    ) else {
        eprintln!("FAIL: create_datareader({}) failed", topic_name);
        return None;
    };
    log_line(&format!("Create reader for topic: {}", topic_name));
    Some(dr)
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

    if LivelinessEventTypeSupport::register_as(&dp, "LivelinessEvent") != DDS::RETCODE_OK {
        eprintln!("FAIL: register_type_support failed");
        return ExitCode::FAILURE;
    }

    let sub_qos = DDS::SubscriberQos::default();
    let Some(sub) = dp.create_subscriber(&sub_qos, None, 0) else {
        eprintln!("FAIL: create_subscriber() failed");
        return ExitCode::FAILURE;
    };

    let auto_state = Arc::new(Mutex::new(ReaderState::new()));
    let manual_state = Arc::new(Mutex::new(ReaderState::new()));

    let Some(_auto_dr) = create_reader(
        &dp,
        &sub,
        "AutomaticLivelinessTopic",
        DDS::LivelinessQosPolicyKind::AUTOMATIC_LIVELINESS_QOS,
        Arc::clone(&auto_state),
    ) else {
        return ExitCode::FAILURE;
    };
    let Some(_manual_dr) = create_reader(
        &dp,
        &sub,
        "ManualByParticipantLivelinessTopic",
        DDS::LivelinessQosPolicyKind::MANUAL_BY_PARTICIPANT_LIVELINESS_QOS,
        Arc::clone(&manual_state),
    ) else {
        return ExitCode::FAILURE;
    };

    let deadline = Instant::now() + MATCH_TIMEOUT;
    loop {
        let matched = {
            let a = auto_state.lock().unwrap();
            let m = manual_state.lock().unwrap();
            a.matched_count >= 1 && m.matched_count >= 1
        };
        if matched {
            break;
        }
        if Instant::now() > deadline {
            eprintln!(
                "FAIL: writers never matched within {}s",
                MATCH_TIMEOUT.as_secs()
            );
            return ExitCode::FAILURE;
        }
        thread::sleep(POLL_PERIOD);
    }
    log_line("Subscriber: both writers matched.");

    thread::sleep(OBSERVE_WINDOW);

    let auto_not_alive = auto_state.lock().unwrap().ever_not_alive;
    if auto_not_alive {
        eprintln!(
            "FAIL: AUTOMATIC reader observed NOT_ALIVE (alive_count dropped to 0) at some point, expected never"
        );
        return ExitCode::FAILURE;
    }
    log_line("Subscriber: AUTOMATIC reader never observed NOT_ALIVE, as expected.");

    let manual_not_alive = manual_state.lock().unwrap().ever_not_alive;
    if !manual_not_alive {
        eprintln!(
            "FAIL: MANUAL_BY_PARTICIPANT reader never observed NOT_ALIVE despite the writer never asserting liveliness, expected at least once"
        );
        return ExitCode::FAILURE;
    }
    log_line("Subscriber: MANUAL_BY_PARTICIPANT reader observed NOT_ALIVE at least once, as expected.");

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
