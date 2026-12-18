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
use catchup_sample_zzdds::{HistoryEvent, HistoryEventDataWriter, HistoryEventTypeSupport};

const HISTORICAL_COUNT: i32 = 10;
const LIVE_COUNT: i32 = 5;
const MATCH_TIMEOUT: Duration = Duration::from_secs(15);
const DRAIN_TIMEOUT: Duration = Duration::from_secs(15);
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

struct MatchState {
    ever_matched: bool,
    current_count: i32,
}

struct WriterListener {
    matched: Arc<Mutex<MatchState>>,
    cv: Arc<Condvar>,
}

impl DDS::DataWriterListener for WriterListener {
    fn on_publication_matched(
        &self,
        _w: Option<DDS::DataWriter>,
        s: DDS::PublicationMatchedStatus,
    ) {
        let mut g = self.matched.lock().unwrap();
        g.current_count = s.current_count;
        if s.current_count > 0 {
            g.ever_matched = true;
            self.cv.notify_all();
        }
        println!("on_publication_matched() current_count={}", s.current_count);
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

    let pub_qos = DDS::PublisherQos::default();
    let Some(pub_) = dp.create_publisher(&pub_qos, None, 0) else {
        eprintln!("FAIL: create_publisher() failed");
        return ExitCode::FAILURE;
    };

    let mut dw_qos = DDS::DataWriterQos::default();
    pub_.get_default_datawriter_qos(&mut dw_qos);
    dw_qos.reliability.kind = DDS::ReliabilityQosPolicyKind::RELIABLE_RELIABILITY_QOS;
    dw_qos.durability.kind = DDS::DurabilityQosPolicyKind::TRANSIENT_LOCAL_DURABILITY_QOS;
    dw_qos.history.kind = DDS::HistoryQosPolicyKind::KEEP_ALL_HISTORY_QOS;

    let matched = Arc::new(Mutex::new(MatchState {
        ever_matched: false,
        current_count: 0,
    }));
    let cv = Arc::new(Condvar::new());
    let listener = Arc::new(WriterListener {
        matched: Arc::clone(&matched),
        cv: Arc::clone(&cv),
    });

    let Some(raw_writer) =
        pub_.create_datawriter(&topic, &dw_qos, Some(listener), DDS::PUBLICATION_MATCHED_STATUS)
    else {
        eprintln!("FAIL: create_datawriter() failed");
        return ExitCode::FAILURE;
    };
    println!("Create writer for topic: HistoryEvent");

    let writer = HistoryEventDataWriter::new(raw_writer);

    for seq in 0..HISTORICAL_COUNT {
        if writer.write(&HistoryEvent { seq_num: seq }, DDS::HANDLE_NIL) != DDS::RETCODE_OK {
            eprintln!("FAIL: write() failed at seq_num={}", seq);
            return ExitCode::FAILURE;
        }
        println!("Publisher: wrote historical seq_num={}", seq);
    }

    let match_deadline = Instant::now() + MATCH_TIMEOUT;
    {
        let mut g = matched.lock().unwrap();
        while !g.ever_matched {
            let now = Instant::now();
            if now >= match_deadline {
                eprintln!(
                    "FAIL: no reader matched within {}s",
                    MATCH_TIMEOUT.as_secs()
                );
                return ExitCode::FAILURE;
            }
            let (ng, _) = cv.wait_timeout(g, match_deadline - now).unwrap();
            g = ng;
        }
    }
    println!("Publisher: reader matched, writing live batch");

    for seq in HISTORICAL_COUNT..(HISTORICAL_COUNT + LIVE_COUNT) {
        if writer.write(&HistoryEvent { seq_num: seq }, DDS::HANDLE_NIL) != DDS::RETCODE_OK {
            eprintln!("FAIL: write() failed at seq_num={}", seq);
            return ExitCode::FAILURE;
        }
        println!("Publisher: wrote live seq_num={}", seq);
    }

    let drain_deadline = Instant::now() + DRAIN_TIMEOUT;
    loop {
        {
            let g = matched.lock().unwrap();
            if g.ever_matched && g.current_count == 0 {
                break;
            }
        }
        if Instant::now() > drain_deadline {
            eprintln!(
                "FAIL: subscriber did not disconnect within {}s",
                DRAIN_TIMEOUT.as_secs()
            );
            return ExitCode::FAILURE;
        }
        thread::sleep(POLL_PERIOD);
    }

    println!("Publisher: done.");
    let _ = dp.delete_contained_entities();
    let _ = factory.delete_participant(&dp);
    let _ = factory.destroy();
    ExitCode::SUCCESS
}
