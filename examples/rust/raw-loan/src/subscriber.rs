use std::process::ExitCode;
use std::sync::{Arc, Condvar, Mutex};
use std::time::{Duration, Instant};

use zidl_cdr::CdrReader;
use zzdds::{ext, runtime, DDS};

#[path = "../build/gen/loaned_ping.rs"]
#[allow(dead_code)]
mod loaned_ping;
#[path = "../build/gen/loaned_ping_zzdds.rs"]
mod loaned_ping_zzdds;
use loaned_ping_zzdds::{LoanedPing, LoanedPingTypeSupport};

const SAMPLE_COUNT: i32 = 5;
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

struct LoanListener {
    state: Arc<Mutex<SubState>>,
    cv: Arc<Condvar>,
}

impl DDS::DataReaderListener for LoanListener {
    fn on_data_available(&self, reader: Option<DDS::DataReader>) {
        let Some(reader) = reader else { return };
        loop {
            let loan = match runtime::take_raw_loan(
                &reader,
                DDS::HANDLE_NIL,
                None::<&DDS::ReadCondition>,
                DDS::ANY_SAMPLE_STATE,
                DDS::ANY_VIEW_STATE,
                DDS::ANY_INSTANCE_STATE,
                1,
                false,
                false,
            ) {
                Ok(l) => l,
                Err(rc) if rc == DDS::RETCODE_NO_DATA => break,
                Err(rc) => {
                    eprintln!("FAIL: take_raw() returned {}", rc);
                    let mut st = self.state.lock().unwrap();
                    st.failed = true;
                    st.done = true;
                    self.cv.notify_all();
                    return;
                }
            };

            if loan.is_empty() {
                let _ = loan.return_loan();
                break;
            }

            let info = loan.info(0).unwrap_or_default();
            if info.valid_data {
                let slice = loan.payload(0).unwrap_or(&[]);
                let decoded = CdrReader::from_bytes(slice)
                    .and_then(|mut r| LoanedPing::deserialize(&mut r));
                let value = match decoded {
                    Ok(v) => v,
                    Err(e) => {
                        eprintln!("FAIL: CDR deserialize failed: {}", e);
                        let _ = loan.return_loan();
                        let mut st = self.state.lock().unwrap();
                        st.failed = true;
                        st.done = true;
                        self.cv.notify_all();
                        return;
                    }
                };
                let mut st = self.state.lock().unwrap();
                if value.seq_num != st.expected_next {
                    eprintln!(
                        "FAIL: expected sequence={} but got sequence={}",
                        st.expected_next, value.seq_num
                    );
                    drop(st);
                    let _ = loan.return_loan();
                    let mut st = self.state.lock().unwrap();
                    st.failed = true;
                    st.done = true;
                    self.cv.notify_all();
                    return;
                }
                println!("Subscriber: received (loan) sequence={}", value.seq_num);
                st.expected_next += 1;
            }

            if loan.return_loan() != DDS::RETCODE_OK {
                eprintln!("FAIL: return_loan_raw() failed");
                let mut st = self.state.lock().unwrap();
                st.failed = true;
                st.done = true;
                self.cv.notify_all();
                return;
            }

            let mut st = self.state.lock().unwrap();
            if st.expected_next == SAMPLE_COUNT {
                st.done = true;
                self.cv.notify_all();
                break;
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

    if LoanedPingTypeSupport::register_as(&dp, "LoanedPing") != DDS::RETCODE_OK {
        eprintln!("FAIL: register_type_support failed");
        return ExitCode::FAILURE;
    }

    let topic_qos = DDS::TopicQos::default();
    let Some(topic) = dp.create_topic("LoanedPing", "LoanedPing", &topic_qos, None, 0) else {
        eprintln!("FAIL: create_topic() failed");
        return ExitCode::FAILURE;
    };
    println!("Create topic: LoanedPing");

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
    let listener = Arc::new(LoanListener {
        state: Arc::clone(&state),
        cv: Arc::clone(&cv),
    });

    let Some(dr) =
        sub.create_datareader(&topic, &dr_qos, Some(listener), DDS::DATA_AVAILABLE_STATUS)
    else {
        eprintln!("FAIL: create_datareader() failed");
        return ExitCode::FAILURE;
    };
    println!("Create reader for topic: LoanedPing");
    println!("Subscriber: waiting for {} samples...", SAMPLE_COUNT);

    let deadline = Instant::now() + RECEIVE_TIMEOUT;
    {
        let mut st = state.lock().unwrap();
        while !st.done {
            let now = Instant::now();
            if now >= deadline {
                eprintln!(
                    "FAIL: only received {}/{} samples within {}s",
                    st.expected_next,
                    SAMPLE_COUNT,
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

    if sub.delete_datareader(&dr) != DDS::RETCODE_OK {
        eprintln!("FAIL: delete_datareader() did not return RETCODE_OK -- an outstanding loan leaked");
        return ExitCode::FAILURE;
    }
    println!(
        "Subscriber: received all {} samples in order.",
        SAMPLE_COUNT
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
