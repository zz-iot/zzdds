use std::io::Write;
use std::process::ExitCode;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
use std::thread;
use std::time::{Duration, Instant};

use zzdds::{ext, runtime, DDS};

#[path = "../build/gen/status_event.rs"]
#[allow(dead_code)]
mod status_event;
#[path = "../build/gen/status_event_zzdds.rs"]
mod status_event_zzdds;
use status_event_zzdds::{StatusEvent, StatusEventDataWriter, StatusEventTypeSupport};

const READER_READY_TIMEOUT: Duration = Duration::from_secs(10);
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

struct MatchCounts {
    ever_matched: bool,
    matched_count: i32,
}

struct WriterSyncState {
    reader_ready: AtomicBool,
    counts: Mutex<MatchCounts>,
}

impl WriterSyncState {
    fn new() -> Arc<Self> {
        Arc::new(Self {
            reader_ready: AtomicBool::new(false),
            counts: Mutex::new(MatchCounts {
                ever_matched: false,
                matched_count: 0,
            }),
        })
    }
}

struct WriterListener {
    state: Arc<WriterSyncState>,
}

impl ext::DataWriterListenerEx for WriterListener {
    fn on_publication_matched(
        &self,
        _w: Option<DDS::DataWriter>,
        s: DDS::PublicationMatchedStatus,
    ) {
        let mut g = self.state.counts.lock().unwrap();
        g.matched_count = s.current_count;
        if s.current_count > 0 {
            g.ever_matched = true;
        }
    }

    fn on_reliable_reader_ready(&self, _reader_handle: DDS::InstanceHandle_t, is_ready: bool) {
        if is_ready {
            self.state.reader_ready.store(true, Ordering::SeqCst);
        }
    }
}

fn writer_matched(dw: &DDS::DataWriter) -> i32 {
    let mut status = DDS::PublicationMatchedStatus::default();
    if dw.get_publication_matched_status(&mut status) == DDS::RETCODE_OK {
        status.current_count
    } else {
        -1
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

    if StatusEventTypeSupport::register_as(&dp, "StatusEvent") != DDS::RETCODE_OK {
        eprintln!("FAIL: register StatusEventTypeSupport failed");
        return ExitCode::FAILURE;
    }

    let topic_qos = DDS::TopicQos::default();
    let Some(rejected_topic) = dp.create_topic("RejectedTopic", "StatusEvent", &topic_qos, None, 0)
    else {
        eprintln!("FAIL: create_topic() failed");
        return ExitCode::FAILURE;
    };
    let Some(lost_topic) = dp.create_topic("LostTopic", "StatusEvent", &topic_qos, None, 0) else {
        eprintln!("FAIL: create_topic() failed");
        return ExitCode::FAILURE;
    };
    let Some(sync_topic) = dp.create_topic("SyncTopic", "StatusEvent", &topic_qos, None, 0) else {
        eprintln!("FAIL: create_topic() failed");
        return ExitCode::FAILURE;
    };
    println!("Create topic: RejectedTopic");
    println!("Create topic: LostTopic");
    println!("Create topic: SyncTopic");

    let pub_qos = DDS::PublisherQos::default();
    let Some(pub_) = dp.create_publisher(&pub_qos, None, 0) else {
        eprintln!("FAIL: create_publisher() failed");
        return ExitCode::FAILURE;
    };

    let mut lost_qos = DDS::DataWriterQos::default();
    pub_.get_default_datawriter_qos(&mut lost_qos);
    lost_qos.reliability.kind = DDS::ReliabilityQosPolicyKind::RELIABLE_RELIABILITY_QOS;
    lost_qos.history.kind = DDS::HistoryQosPolicyKind::KEEP_LAST_HISTORY_QOS;
    lost_qos.history.depth = 1;
    lost_qos.durability.kind = DDS::DurabilityQosPolicyKind::TRANSIENT_LOCAL_DURABILITY_QOS;

    let Some(z_pub) = runtime::as_zzdds_publisher(&pub_) else {
        eprintln!("FAIL: as_zzdds_publisher() failed");
        return ExitCode::FAILURE;
    };

    let rejected_state = WriterSyncState::new();
    let sync_state = WriterSyncState::new();
    let lost_state = WriterSyncState::new();

    let Some(lost_dw) = z_pub.create_datawriter_ex(
        &lost_topic,
        &lost_qos,
        Some(Arc::new(WriterListener {
            state: Arc::clone(&lost_state),
        })),
        DDS::PUBLICATION_MATCHED_STATUS,
    ) else {
        eprintln!("FAIL: create_datawriter(LostTopic) failed");
        return ExitCode::FAILURE;
    };
    println!("Create writer for topic: LostTopic");

    let lost_writer = StatusEventDataWriter::new(lost_dw.clone());
    for seq in 0..5 {
        if lost_writer.write(&StatusEvent { seq }, DDS::HANDLE_NIL) != DDS::RETCODE_OK {
            eprintln!("FAIL: LostTopic write() failed at seq={}", seq);
            return ExitCode::FAILURE;
        }
    }
    println!("Publisher: wrote 5 samples on LostTopic (KEEP_LAST depth=1, no reader matched yet).");

    let mut rejected_qos = DDS::DataWriterQos::default();
    pub_.get_default_datawriter_qos(&mut rejected_qos);
    rejected_qos.reliability.kind = DDS::ReliabilityQosPolicyKind::RELIABLE_RELIABILITY_QOS;
    rejected_qos.history.kind = DDS::HistoryQosPolicyKind::KEEP_ALL_HISTORY_QOS;
    let Some(rejected_dw) = z_pub.create_datawriter_ex(
        &rejected_topic,
        &rejected_qos,
        Some(Arc::new(WriterListener {
            state: Arc::clone(&rejected_state),
        })),
        DDS::PUBLICATION_MATCHED_STATUS,
    ) else {
        eprintln!("FAIL: create_datawriter(RejectedTopic) failed");
        return ExitCode::FAILURE;
    };
    println!("Create writer for topic: RejectedTopic");

    let mut sync_qos = DDS::DataWriterQos::default();
    pub_.get_default_datawriter_qos(&mut sync_qos);
    sync_qos.reliability.kind = DDS::ReliabilityQosPolicyKind::RELIABLE_RELIABILITY_QOS;
    let Some(sync_dw) = z_pub.create_datawriter_ex(
        &sync_topic,
        &sync_qos,
        Some(Arc::new(WriterListener {
            state: Arc::clone(&sync_state),
        })),
        DDS::PUBLICATION_MATCHED_STATUS,
    ) else {
        eprintln!("FAIL: create_datawriter(SyncTopic) failed");
        return ExitCode::FAILURE;
    };
    println!("Create writer for topic: SyncTopic");
    let _ = std::io::stdout().flush();

    let deadline = Instant::now() + READER_READY_TIMEOUT;
    while !(rejected_state.reader_ready.load(Ordering::SeqCst)
        && sync_state.reader_ready.load(Ordering::SeqCst))
    {
        if Instant::now() > deadline {
            eprintln!(
                "FAIL: no reliable reader became ready within {}s",
                READER_READY_TIMEOUT.as_secs()
            );
            return ExitCode::FAILURE;
        }
        thread::sleep(POLL_PERIOD);
    }

    let rejected_writer = StatusEventDataWriter::new(rejected_dw.clone());
    for seq in 0..5 {
        if rejected_writer.write(&StatusEvent { seq }, DDS::HANDLE_NIL) != DDS::RETCODE_OK {
            eprintln!("FAIL: RejectedTopic write() failed at seq={}", seq);
            return ExitCode::FAILURE;
        }
    }
    println!("Publisher: wrote 5 samples on RejectedTopic (up to 2 expected rejected).");

    let sync_writer = StatusEventDataWriter::new(sync_dw.clone());
    if sync_writer.write(&StatusEvent { seq: 0 }, DDS::HANDLE_NIL) != DDS::RETCODE_OK {
        eprintln!("FAIL: SyncTopic write() failed");
        return ExitCode::FAILURE;
    }
    println!("Publisher: sync sent.");
    println!("Publisher: done.");
    let _ = std::io::stdout().flush();

    let deadline = Instant::now() + DRAIN_TIMEOUT;
    loop {
        let (done, r_mc, r_ev, s_mc, s_ev, l_mc, l_ev) = {
            let rg = rejected_state.counts.lock().unwrap();
            let sg = sync_state.counts.lock().unwrap();
            let lg = lost_state.counts.lock().unwrap();
            let done = rg.ever_matched
                && rg.matched_count == 0
                && sg.ever_matched
                && sg.matched_count == 0
                && lg.ever_matched
                && lg.matched_count == 0;
            (
                done,
                rg.matched_count,
                rg.ever_matched,
                sg.matched_count,
                sg.ever_matched,
                lg.matched_count,
                lg.ever_matched,
            )
        };
        if done {
            break;
        }
        if Instant::now() > deadline {
            eprintln!(
                "  matched: Rejected listener={} ever={} status={}",
                r_mc,
                r_ev,
                writer_matched(&rejected_dw)
            );
            eprintln!(
                "  matched: Sync listener={} ever={} status={}",
                s_mc,
                s_ev,
                writer_matched(&sync_dw)
            );
            eprintln!(
                "  matched: Lost listener={} ever={} status={}",
                l_mc,
                l_ev,
                writer_matched(&lost_dw)
            );
            eprintln!(
                "FAIL: subscriber did not disconnect within {}s",
                DRAIN_TIMEOUT.as_secs()
            );
            return ExitCode::FAILURE;
        }
        thread::sleep(POLL_PERIOD);
    }

    if pub_.delete_datawriter(&rejected_dw) != DDS::RETCODE_OK
        || pub_.delete_datawriter(&lost_dw) != DDS::RETCODE_OK
        || pub_.delete_datawriter(&sync_dw) != DDS::RETCODE_OK
    {
        eprintln!("FAIL: delete_datawriter() did not return RETCODE_OK");
        return ExitCode::FAILURE;
    }

    let _ = dp.delete_contained_entities();
    let _ = factory.delete_participant(&dp);
    let _ = factory.destroy();
    ExitCode::SUCCESS
}
