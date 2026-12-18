use std::io::{self, Write};
use std::process::ExitCode;
use std::sync::{Arc, Mutex};
use std::thread;
use std::time::{Duration, Instant};

use zzdds::DDS;

#[path = "../build/gen/cft_event.rs"]
#[allow(dead_code)]
mod cft_event;
#[path = "../build/gen/cft_event_zzdds.rs"]
mod cft_event_zzdds;
use cft_event_zzdds::{CftEvent, CftEventDataReader, CftEventDataWriter, CftEventTypeSupport};

const TOTAL_COUNT: usize = 10;
const PHASE1_COUNT: usize = 5;
const PHASE2_COUNT: usize = 5;
const WITNESS_TIMEOUT: Duration = Duration::from_secs(45);
const SETTLE_WINDOW: Duration = Duration::from_secs(3);
const FINAL_TIMEOUT: Duration = Duration::from_secs(20);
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

fn writer_matched(dw: &DDS::DataWriter) -> i32 {
    let mut s = DDS::PublicationMatchedStatus::default();
    if dw.get_publication_matched_status(&mut s) == DDS::RETCODE_OK {
        s.current_count
    } else {
        -1
    }
}

struct ReaderState {
    received: [bool; TOTAL_COUNT],
    count: usize,
    failed: bool,
}

impl ReaderState {
    fn new() -> Self {
        Self {
            received: [false; TOTAL_COUNT],
            count: 0,
            failed: false,
        }
    }
}

struct SubListener {
    reader: CftEventDataReader,
    state: Arc<Mutex<ReaderState>>,
}

impl DDS::DataReaderListener for SubListener {
    fn on_data_available(&self, _r: Option<DDS::DataReader>) {
        loop {
            match self.reader.take() {
                Ok(Some(sample)) => {
                    if !sample.valid_data {
                        continue;
                    }
                    let seq = sample.data.seq;
                    if seq < 0 || (seq as usize) >= TOTAL_COUNT {
                        eprintln!("FAIL: unexpected seq={}", seq);
                        self.state.lock().unwrap().failed = true;
                        return;
                    }
                    let idx = seq as usize;
                    let mut st = self.state.lock().unwrap();
                    if !st.received[idx] {
                        st.received[idx] = true;
                        st.count += 1;
                    }
                }
                Ok(None) => break,
                Err(e) => {
                    eprintln!("FAIL: take() CDR error: {}", e);
                    self.state.lock().unwrap().failed = true;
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

    if CftEventTypeSupport::register_as(&dp, "CftEvent") != DDS::RETCODE_OK {
        eprintln!("FAIL: register_type_support failed");
        return ExitCode::FAILURE;
    }

    let topic_qos = DDS::TopicQos::default();
    let Some(topic) = dp.create_topic("CftEvent", "CftEvent", &topic_qos, None, 0) else {
        eprintln!("FAIL: create_topic(CftEvent) failed");
        return ExitCode::FAILURE;
    };
    let Some(go_topic) = dp.create_topic("GoTopic", "CftEvent", &topic_qos, None, 0) else {
        eprintln!("FAIL: create_topic(GoTopic) failed");
        return ExitCode::FAILURE;
    };
    log_line("Create topic: CftEvent");
    log_line("Create topic: GoTopic");

    let sub_qos = DDS::SubscriberQos::default();
    let pub_qos = DDS::PublisherQos::default();
    let (Some(sub), Some(pub_)) = (
        dp.create_subscriber(&sub_qos, None, 0),
        dp.create_publisher(&pub_qos, None, 0),
    ) else {
        eprintln!("FAIL: create_subscriber()/create_publisher() failed");
        return ExitCode::FAILURE;
    };

    let mut dr_qos = DDS::DataReaderQos::default();
    sub.get_default_datareader_qos(&mut dr_qos);
    dr_qos.reliability.kind = DDS::ReliabilityQosPolicyKind::RELIABLE_RELIABILITY_QOS;
    dr_qos.history.kind = DDS::HistoryQosPolicyKind::KEEP_ALL_HISTORY_QOS;

    let Some(witness_dr) = sub.create_datareader(&topic, &dr_qos, None, 0) else {
        eprintln!("FAIL: create_datareader(witness) failed");
        return ExitCode::FAILURE;
    };
    log_line("Create reader for topic: CftEvent (witness)");

    let initial_params: DDS::StringSeq = vec!["1000".to_string()];
    let Some(cft) =
        dp.create_contentfilteredtopic("CftEvent_Filtered", &topic, "seq >= %0", &initial_params)
    else {
        eprintln!("FAIL: create_contentfilteredtopic() failed");
        return ExitCode::FAILURE;
    };

    let filter_expr = cft.get_filter_expression();
    if filter_expr != "seq >= %0" {
        eprintln!(
            "FAIL: get_filter_expression() returned \"{}\", expected \"seq >= %0\"",
            filter_expr
        );
        return ExitCode::FAILURE;
    }
    let mut readback_params: DDS::StringSeq = Vec::new();
    if cft.get_expression_parameters(&mut readback_params) != DDS::RETCODE_OK
        || readback_params != vec!["1000".to_string()]
    {
        eprintln!(
            "FAIL: get_expression_parameters() at creation returned {:?}, expected [\"1000\"]",
            readback_params
        );
        return ExitCode::FAILURE;
    }
    let related = cft.get_related_topic();
    if related.as_ref().map(|t| t.get_name()).as_deref() != Some("CftEvent") {
        eprintln!("FAIL: get_related_topic() did not return the CftEvent topic");
        return ExitCode::FAILURE;
    }
    log_line("Subscriber: CFT introspection (filter_expression/expression_parameters/related_topic) verified at creation.");

    let Some(filtered_dr) = sub.create_datareader(&cft, &dr_qos, None, 0) else {
        eprintln!("FAIL: create_datareader(filtered) failed");
        return ExitCode::FAILURE;
    };
    log_line("Create reader for topic: CftEvent_Filtered");

    let mut dw_qos = DDS::DataWriterQos::default();
    pub_.get_default_datawriter_qos(&mut dw_qos);
    dw_qos.reliability.kind = DDS::ReliabilityQosPolicyKind::RELIABLE_RELIABILITY_QOS;
    dw_qos.history.kind = DDS::HistoryQosPolicyKind::KEEP_ALL_HISTORY_QOS;
    let Some(go_dw) = pub_.create_datawriter(&go_topic, &dw_qos, None, 0) else {
        eprintln!("FAIL: create_datawriter(GoTopic) failed");
        return ExitCode::FAILURE;
    };
    log_line("Create writer for topic: GoTopic");

    let witness_state = Arc::new(Mutex::new(ReaderState::new()));
    let filtered_state = Arc::new(Mutex::new(ReaderState::new()));

    let witness_listener = Arc::new(SubListener {
        reader: CftEventDataReader::new(witness_dr.clone()),
        state: Arc::clone(&witness_state),
    });
    let filtered_listener = Arc::new(SubListener {
        reader: CftEventDataReader::new(filtered_dr.clone()),
        state: Arc::clone(&filtered_state),
    });

    if witness_dr.set_listener(Some(witness_listener), DDS::DATA_AVAILABLE_STATUS) != DDS::RETCODE_OK
        || filtered_dr.set_listener(Some(filtered_listener), DDS::DATA_AVAILABLE_STATUS)
            != DDS::RETCODE_OK
    {
        eprintln!("FAIL: set_listener() failed");
        return ExitCode::FAILURE;
    }

    let go_writer = CftEventDataWriter::new(go_dw.clone());
    log_line("Subscriber: ready.");

    let deadline = Instant::now() + WITNESS_TIMEOUT;
    loop {
        let (w_count, failed) = {
            let ws = witness_state.lock().unwrap();
            let fs = filtered_state.lock().unwrap();
            (ws.count, ws.failed || fs.failed)
        };
        if failed {
            return ExitCode::FAILURE;
        }
        if w_count >= PHASE1_COUNT {
            break;
        }
        if Instant::now() > deadline {
            eprintln!(
                "  matched: witness={} filtered={} GoTopic_writer={}",
                reader_matched(&witness_dr),
                reader_matched(&filtered_dr),
                writer_matched(&go_dw)
            );
            eprintln!(
                "FAIL: witness reader only saw {}/{} phase1 samples within {}s",
                w_count,
                PHASE1_COUNT,
                WITNESS_TIMEOUT.as_secs()
            );
            return ExitCode::FAILURE;
        }
        thread::sleep(POLL_PERIOD);
    }
    log_line(&format!(
        "Subscriber: witnessed all {} phase1 samples via unfiltered reader.",
        PHASE1_COUNT
    ));

    thread::sleep(SETTLE_WINDOW);
    let filtered_after_phase1 = filtered_state.lock().unwrap().count;
    if filtered_after_phase1 != 0 {
        eprintln!(
            "FAIL: filtered reader received {} phase1 samples despite threshold=1000",
            filtered_after_phase1
        );
        return ExitCode::FAILURE;
    }
    log_line("Subscriber: filtered reader correctly received zero phase1 samples (threshold=1000).");

    let new_params: DDS::StringSeq = vec!["3".to_string()];
    if cft.set_expression_parameters(&new_params) != DDS::RETCODE_OK {
        eprintln!("FAIL: set_expression_parameters() failed");
        return ExitCode::FAILURE;
    }
    let mut readback2: DDS::StringSeq = Vec::new();
    if cft.get_expression_parameters(&mut readback2) != DDS::RETCODE_OK
        || readback2 != vec!["3".to_string()]
    {
        eprintln!(
            "FAIL: get_expression_parameters() after reconfigure returned {:?}, expected [\"3\"]",
            readback2
        );
        return ExitCode::FAILURE;
    }
    log_line("Subscriber: set_expression_parameters() reconfigured threshold to 3, read-back verified.");

    if go_writer.write(&CftEvent { seq: 0 }, DDS::HANDLE_NIL) != DDS::RETCODE_OK {
        eprintln!("FAIL: write(GoTopic) failed");
        return ExitCode::FAILURE;
    }
    log_line("Subscriber: sent go-ahead signal.");

    let deadline = Instant::now() + FINAL_TIMEOUT;
    loop {
        let (w_count, failed) = {
            let ws = witness_state.lock().unwrap();
            let fs = filtered_state.lock().unwrap();
            (ws.count, ws.failed || fs.failed)
        };
        if failed {
            return ExitCode::FAILURE;
        }
        if w_count >= TOTAL_COUNT {
            break;
        }
        if Instant::now() > deadline {
            eprintln!(
                "  matched: witness={} filtered={} GoTopic_writer={}",
                reader_matched(&witness_dr),
                reader_matched(&filtered_dr),
                writer_matched(&go_dw)
            );
            eprintln!(
                "FAIL: witness reader only saw {}/{} total samples within {}s",
                w_count,
                TOTAL_COUNT,
                FINAL_TIMEOUT.as_secs()
            );
            return ExitCode::FAILURE;
        }
        thread::sleep(POLL_PERIOD);
    }
    log_line(&format!(
        "Subscriber: witnessed all {} total samples via unfiltered reader.",
        TOTAL_COUNT
    ));

    let deadline = Instant::now() + FINAL_TIMEOUT;
    loop {
        let (f_count, failed) = {
            let fs = filtered_state.lock().unwrap();
            (fs.count, fs.failed)
        };
        if failed {
            return ExitCode::FAILURE;
        }
        if f_count >= PHASE2_COUNT {
            break;
        }
        if Instant::now() > deadline {
            eprintln!(
                "  matched: witness={} filtered={} GoTopic_writer={}",
                reader_matched(&witness_dr),
                reader_matched(&filtered_dr),
                writer_matched(&go_dw)
            );
            eprintln!(
                "FAIL: filtered reader only saw {}/{} phase2 samples within {}s",
                f_count,
                PHASE2_COUNT,
                FINAL_TIMEOUT.as_secs()
            );
            return ExitCode::FAILURE;
        }
        thread::sleep(POLL_PERIOD);
    }

    {
        let fs = filtered_state.lock().unwrap();
        for seq in 0..PHASE1_COUNT {
            if fs.received[seq] {
                eprintln!(
                    "FAIL: filtered reader retroactively received phase1 seq={} after reconfigure",
                    seq
                );
                return ExitCode::FAILURE;
            }
        }
        for seq in PHASE1_COUNT..TOTAL_COUNT {
            if !fs.received[seq] {
                eprintln!(
                    "FAIL: filtered reader never received phase2 seq={} despite threshold=3",
                    seq
                );
                return ExitCode::FAILURE;
            }
        }
        if fs.count != PHASE2_COUNT {
            eprintln!(
                "FAIL: filtered reader received {} samples total, expected exactly {}",
                fs.count, PHASE2_COUNT
            );
            return ExitCode::FAILURE;
        }
    }

    log_line("Subscriber: filtered reader received exactly the post-reconfigure samples {5..9}, confirming live re-filtering without CFT recreation.");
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
