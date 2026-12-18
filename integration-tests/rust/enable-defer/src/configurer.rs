use std::io::Write;
use std::process::ExitCode;
use std::sync::{Arc, Condvar, Mutex};
use std::thread;
use std::time::{Duration, Instant};

use zzdds::{ext, runtime, DDS};

#[path = "../build/gen/config_event.rs"]
#[allow(dead_code)]
mod config_event;
#[path = "../build/gen/config_event_zzdds.rs"]
mod config_event_zzdds;
use config_event_zzdds::{ConfigEvent, ConfigEventDataWriter, ConfigEventTypeSupport};

const SAMPLE_COUNT: i32 = 5;
const PRE_ENABLE_DELAY: Duration = Duration::from_secs(4);
const READER_READY_TIMEOUT: Duration = Duration::from_secs(20);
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

struct ReadyEvent {
    flag: Mutex<bool>,
    cv: Condvar,
}

impl ReadyEvent {
    fn new() -> Self {
        Self {
            flag: Mutex::new(false),
            cv: Condvar::new(),
        }
    }

    fn set(&self) {
        let mut g = self.flag.lock().unwrap();
        *g = true;
        self.cv.notify_all();
    }

    fn wait(&self, timeout: Duration) -> bool {
        let deadline = Instant::now() + timeout;
        let mut g = self.flag.lock().unwrap();
        while !*g {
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

struct MatchCounts {
    ever_matched: bool,
    matched_count: i32,
}

struct WriterSyncState {
    reader_ready: ReadyEvent,
    counts: Mutex<MatchCounts>,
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
            self.state.reader_ready.set();
        }
    }
}

fn main() -> ExitCode {
    let domain_id = parse_domain();

    let Some(factory) = ext::DomainParticipantFactory::create() else {
        eprintln!("FAIL: DomainParticipantFactory::create() failed");
        return ExitCode::FAILURE;
    };
    let mut dp_qos = DDS::DomainParticipantQos::default();
    let Some(dp) = factory.create_participant(domain_id, &dp_qos, None, 0) else {
        eprintln!("FAIL: create_participant() failed on domain {}", domain_id);
        return ExitCode::FAILURE;
    };

    if dp.get_qos(&mut dp_qos) != DDS::RETCODE_OK {
        eprintln!("FAIL: get_qos(participant) failed");
        return ExitCode::FAILURE;
    }
    dp_qos.entity_factory.autoenable_created_entities = false;
    if dp.set_qos(&dp_qos) != DDS::RETCODE_OK {
        eprintln!("FAIL: set_qos(participant, autoenable=false) failed");
        return ExitCode::FAILURE;
    }

    if ConfigEventTypeSupport::register_as(&dp, "ConfigEvent") != DDS::RETCODE_OK {
        eprintln!("FAIL: register ConfigEventTypeSupport failed");
        return ExitCode::FAILURE;
    }

    let topic_qos = DDS::TopicQos::default();
    let Some(topic) = dp.create_topic("ConfigTopic", "ConfigEvent", &topic_qos, None, 0) else {
        eprintln!("FAIL: create_topic(ConfigTopic) failed");
        return ExitCode::FAILURE;
    };
    println!("Create topic: ConfigTopic");

    let mut pub_qos = DDS::PublisherQos::default();
    let Some(pub_) = dp.create_publisher(&pub_qos, None, 0) else {
        eprintln!("FAIL: create_publisher() failed");
        return ExitCode::FAILURE;
    };

    if pub_.get_qos(&mut pub_qos) != DDS::RETCODE_OK {
        eprintln!("FAIL: get_qos(publisher) failed");
        return ExitCode::FAILURE;
    }
    pub_qos.entity_factory.autoenable_created_entities = false;
    if pub_.set_qos(&pub_qos) != DDS::RETCODE_OK {
        eprintln!("FAIL: set_qos(publisher, autoenable=false) failed");
        return ExitCode::FAILURE;
    }

    let mut dw_qos = DDS::DataWriterQos::default();
    pub_.get_default_datawriter_qos(&mut dw_qos);
    dw_qos.reliability.kind = DDS::ReliabilityQosPolicyKind::RELIABLE_RELIABILITY_QOS;
    dw_qos.history.kind = DDS::HistoryQosPolicyKind::KEEP_ALL_HISTORY_QOS;

    let Some(dw) = pub_.create_datawriter(&topic, &dw_qos, None, 0) else {
        eprintln!("FAIL: create_datawriter() failed");
        return ExitCode::FAILURE;
    };
    println!("Create writer for topic: ConfigTopic");

    let state = Arc::new(WriterSyncState {
        reader_ready: ReadyEvent::new(),
        counts: Mutex::new(MatchCounts {
            ever_matched: false,
            matched_count: 0,
        }),
    });

    let Some(z_dw) = runtime::as_zzdds_data_writer(&dw) else {
        eprintln!("FAIL: as_zzdds_data_writer() failed");
        return ExitCode::FAILURE;
    };

    if z_dw.set_listener_ex(
        Some(Arc::new(WriterListener {
            state: Arc::clone(&state),
        })),
        DDS::PUBLICATION_MATCHED_STATUS,
    ) != DDS::RETCODE_OK
    {
        eprintln!("FAIL: set_listener_ex() failed");
        return ExitCode::FAILURE;
    }

    let writer = ConfigEventDataWriter::new(dw.clone());

    let probe_rc = writer.write(&ConfigEvent { seq: -1 }, DDS::HANDLE_NIL);
    if probe_rc != DDS::RETCODE_NOT_ENABLED {
        eprintln!(
            "FAIL: write() on disabled writer returned {}, expected RETCODE_NOT_ENABLED",
            probe_rc
        );
        return ExitCode::FAILURE;
    }
    println!("Configurer: write on disabled writer correctly returned NOT_ENABLED.");

    thread::sleep(PRE_ENABLE_DELAY);

    let rc = dw.enable();
    if rc != DDS::RETCODE_PRECONDITION_NOT_MET {
        eprintln!(
            "FAIL: writer.enable() before publisher.enable() returned {}, expected PRECONDITION_NOT_MET",
            rc
        );
        return ExitCode::FAILURE;
    }
    println!("Configurer: enabling writer before publisher correctly returned PRECONDITION_NOT_MET.");

    if pub_.enable() != DDS::RETCODE_OK || dw.enable() != DDS::RETCODE_OK {
        eprintln!("FAIL: publisher/writer enable() failed");
        return ExitCode::FAILURE;
    }
    println!("Configurer: enabled publisher then writer.");

    if !state.reader_ready.wait(READER_READY_TIMEOUT) {
        eprintln!(
            "FAIL: no reliable reader became ready within {}s of enabling",
            READER_READY_TIMEOUT.as_secs()
        );
        return ExitCode::FAILURE;
    }

    for seq in 0..SAMPLE_COUNT {
        if writer.write(&ConfigEvent { seq }, DDS::HANDLE_NIL) != DDS::RETCODE_OK {
            eprintln!("FAIL: write() failed at seq={} after enabling", seq);
            return ExitCode::FAILURE;
        }
    }
    println!("Configurer: wrote {} samples after enabling.", SAMPLE_COUNT);

    let deadline = Instant::now() + DRAIN_TIMEOUT;
    loop {
        let done = {
            let g = state.counts.lock().unwrap();
            g.ever_matched && g.matched_count == 0
        };
        if done {
            break;
        }
        if Instant::now() > deadline {
            eprintln!(
                "FAIL: subscriber did not disconnect within {}s",
                DRAIN_TIMEOUT.as_secs()
            );
            return ExitCode::FAILURE;
        }
        thread::sleep(POLL_PERIOD);
    }

    println!("Configurer: done.");
    let _ = std::io::stdout().flush();
    let _ = dp.delete_contained_entities();
    let _ = factory.delete_participant(&dp);
    let _ = factory.destroy();
    ExitCode::SUCCESS
}
