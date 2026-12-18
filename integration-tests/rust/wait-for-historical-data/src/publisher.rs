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
use history_event_zzdds::{HistoryEvent, HistoryEventDataWriter, HistoryEventTypeSupport};

const HISTORICAL_COUNT: i32 = 8;
const LIVE_COUNT: i32 = 4;
const MATCH_TIMEOUT: Duration = Duration::from_secs(20);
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

fn writer_matched(dw: &DDS::DataWriter) -> i32 {
    let mut status = DDS::PublicationMatchedStatus::default();
    if dw.get_publication_matched_status(&mut status) == DDS::RETCODE_OK {
        status.current_count
    } else {
        -1
    }
}

struct MatchState {
    ever_matched: bool,
    matched_count: i32,
}

struct MatchSync {
    state: Mutex<MatchState>,
    cv: Condvar,
}

impl MatchSync {
    fn new() -> Arc<Self> {
        Arc::new(Self {
            state: Mutex::new(MatchState {
                ever_matched: false,
                matched_count: 0,
            }),
            cv: Condvar::new(),
        })
    }

    fn wait_ever_matched(&self, timeout: Duration) -> bool {
        let deadline = Instant::now() + timeout;
        let mut g = self.state.lock().unwrap();
        while !g.ever_matched {
            let now = Instant::now();
            if now >= deadline {
                return false;
            }
            let (ng, _) = self.cv.wait_timeout(g, deadline - now).unwrap();
            g = ng;
        }
        true
    }
}

struct WriterListener {
    sync: Arc<MatchSync>,
}

impl DDS::DataWriterListener for WriterListener {
    fn on_publication_matched(
        &self,
        _w: Option<DDS::DataWriter>,
        s: DDS::PublicationMatchedStatus,
    ) {
        {
            let mut g = self.sync.state.lock().unwrap();
            g.matched_count = s.current_count;
            if s.current_count > 0 {
                g.ever_matched = true;
                self.sync.cv.notify_all();
            }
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

    let sync = MatchSync::new();
    let Some(dw) = pub_.create_datawriter(
        &topic,
        &dw_qos,
        Some(Arc::new(WriterListener {
            sync: Arc::clone(&sync),
        })),
        DDS::PUBLICATION_MATCHED_STATUS,
    ) else {
        eprintln!("FAIL: create_datawriter() failed");
        return ExitCode::FAILURE;
    };
    println!("Create writer for topic: HistoryEvent");

    let writer = HistoryEventDataWriter::new(dw.clone());

    let mut seq: i32 = 0;
    for _ in 0..HISTORICAL_COUNT {
        if writer.write(&HistoryEvent { seq_num: seq }, DDS::HANDLE_NIL) != DDS::RETCODE_OK {
            eprintln!("FAIL: write() failed at seq_num={}", seq);
            return ExitCode::FAILURE;
        }
        println!("Publisher: wrote historical seq_num={}", seq);
        seq += 1;
    }

    let mc = sync.state.lock().unwrap().matched_count;
    if mc != 0 {
        eprintln!(
            "FAIL: reader matched before the historical batch finished writing -- not exercising late-join replay"
        );
        return ExitCode::FAILURE;
    }
    println!("Publisher: historical batch written.");
    let _ = std::io::stdout().flush();

    if !sync.wait_ever_matched(MATCH_TIMEOUT) {
        let mc = sync.state.lock().unwrap().matched_count;
        eprintln!(
            "  matched: writer listener={} status={}",
            mc,
            writer_matched(&dw)
        );
        eprintln!(
            "FAIL: no reader matched within {}s",
            MATCH_TIMEOUT.as_secs()
        );
        return ExitCode::FAILURE;
    }
    println!("Publisher: reader matched, writing live batch");
    let _ = std::io::stdout().flush();

    for _ in 0..LIVE_COUNT {
        if writer.write(&HistoryEvent { seq_num: seq }, DDS::HANDLE_NIL) != DDS::RETCODE_OK {
            eprintln!("FAIL: write() failed at seq_num={}", seq);
            return ExitCode::FAILURE;
        }
        println!("Publisher: wrote live seq_num={}", seq);
        seq += 1;
    }

    let deadline = Instant::now() + DRAIN_TIMEOUT;
    loop {
        let (ever, mc) = {
            let g = sync.state.lock().unwrap();
            (g.ever_matched, g.matched_count)
        };
        if ever && mc == 0 {
            break;
        }
        if Instant::now() > deadline {
            eprintln!(
                "  matched: writer listener={} ever={} status={}",
                mc,
                ever,
                writer_matched(&dw)
            );
            eprintln!(
                "FAIL: subscriber did not disconnect within {}s",
                DRAIN_TIMEOUT.as_secs()
            );
            return ExitCode::FAILURE;
        }
        thread::sleep(POLL_PERIOD);
    }

    println!("Publisher: done.");
    let _ = std::io::stdout().flush();
    let _ = dp.delete_contained_entities();
    let _ = factory.delete_participant(&dp);
    let _ = factory.destroy();
    ExitCode::SUCCESS
}
