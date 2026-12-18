use std::process::ExitCode;
use std::sync::{Arc, Condvar, Mutex};
use std::thread;
use std::time::{Duration, Instant};

use zzdds::{ext, runtime, DDS};

#[path = "../build/gen/config_ping.rs"]
#[allow(dead_code)]
mod config_ping;
#[path = "../build/gen/config_ping_zzdds.rs"]
mod config_ping_zzdds;
use config_ping_zzdds::{ConfigPing, ConfigPingDataWriter, ConfigPingTypeSupport};

const SAMPLE_COUNT: i32 = 3;
const READER_READY_TIMEOUT: Duration = Duration::from_secs(10);
const DRAIN_TIMEOUT: Duration = Duration::from_secs(15);
const POLL_PERIOD: Duration = Duration::from_millis(20);
const CONFIG_PARTICIPANT_NAME: &str = "participant-config-example";
const CONFIG_FRAGMENT_SIZE: u16 = 9000;

fn parse_args() -> (DDS::DomainId_t, Option<String>) {
    let args: Vec<String> = std::env::args().skip(1).collect();
    let mut domain_id: DDS::DomainId_t = 0;
    let mut config_path: Option<String> = None;
    let mut i = 0;
    while i < args.len() {
        if (args[i] == "-d" || args[i] == "--domain") && i + 1 < args.len() {
            if let Ok(d) = args[i + 1].parse() {
                domain_id = d;
            }
            i += 2;
        } else if args[i] == "--config" && i + 1 < args.len() {
            config_path = Some(args[i + 1].clone());
            i += 2;
        } else {
            i += 1;
        }
    }
    (domain_id, config_path)
}

struct ReadyEvent {
    flag: Mutex<bool>,
    cv: Condvar,
}

impl ReadyEvent {
    fn new() -> Arc<Self> {
        Arc::new(Self {
            flag: Mutex::new(false),
            cv: Condvar::new(),
        })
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

struct MatchState {
    ever_matched: bool,
    current_count: i32,
}

struct WriterListener {
    reader_ready: Arc<ReadyEvent>,
    matched: Arc<Mutex<MatchState>>,
}

impl ext::DataWriterListenerEx for WriterListener {
    fn on_publication_matched(
        &self,
        _w: Option<DDS::DataWriter>,
        s: DDS::PublicationMatchedStatus,
    ) {
        let mut g = self.matched.lock().unwrap();
        g.current_count = s.current_count;
        if s.current_count > 0 {
            g.ever_matched = true;
        }
        println!("on_publication_matched() current_count={}", s.current_count);
    }

    fn on_reliable_reader_ready(&self, _reader_handle: DDS::InstanceHandle_t, is_ready: bool) {
        if is_ready {
            self.reader_ready.set();
        }
        println!("on_reliable_reader_ready() is_ready={}", is_ready);
    }
}

fn main() -> ExitCode {
    let (domain_id, config_path) = parse_args();

    if let Some(ref path) = config_path {
        let cfg_rc = runtime::configure_from_file(path);
        if cfg_rc != DDS::RETCODE_OK {
            eprintln!("FAIL: failed to load config file '{}' (rc={})", path, cfg_rc);
            return ExitCode::FAILURE;
        }
    }

    let Some(factory) = ext::DomainParticipantFactory::create() else {
        eprintln!("FAIL: DomainParticipantFactory::create() failed");
        return ExitCode::FAILURE;
    };

    let dp_qos = DDS::DomainParticipantQos::default();
    let dp = if config_path.is_none() {
        let mut cfg = ext::DomainParticipantConfig::default();
        cfg.participant.name = CONFIG_PARTICIPANT_NAME.into();
        cfg.rtps.fragment_size = CONFIG_FRAGMENT_SIZE;

        if factory.set_default_participant_config(&cfg) != DDS::RETCODE_OK {
            eprintln!("FAIL: set_default_participant_config() failed");
            return ExitCode::FAILURE;
        }

        let mut readback = ext::DomainParticipantConfig::default();
        if factory.get_default_participant_config(&mut readback) != DDS::RETCODE_OK {
            eprintln!("FAIL: get_default_participant_config() failed");
            return ExitCode::FAILURE;
        }

        if readback.participant.name != CONFIG_PARTICIPANT_NAME {
            eprintln!(
                "FAIL: participant.name round-trip mismatch: expected '{}', got '{}'",
                CONFIG_PARTICIPANT_NAME, readback.participant.name
            );
            return ExitCode::FAILURE;
        }
        if readback.rtps.fragment_size != CONFIG_FRAGMENT_SIZE {
            eprintln!(
                "FAIL: rtps.fragment_size round-trip mismatch: expected {}, got {}",
                CONFIG_FRAGMENT_SIZE, readback.rtps.fragment_size
            );
            return ExitCode::FAILURE;
        }
        println!(
            "Config round-trip OK: participant.name='{}' rtps.fragment_size={}",
            readback.participant.name, readback.rtps.fragment_size
        );
        factory.create_participant_ex(domain_id, &dp_qos, None, 0, &cfg)
    } else {
        factory.create_participant(domain_id, &dp_qos, None, 0)
    };

    let Some(dp) = dp else {
        eprintln!("FAIL: create_participant() failed on domain {}", domain_id);
        return ExitCode::FAILURE;
    };

    if ConfigPingTypeSupport::register_as(&dp, "ConfigPing") != DDS::RETCODE_OK {
        eprintln!("FAIL: register_type_support failed");
        return ExitCode::FAILURE;
    }

    let topic_qos = DDS::TopicQos::default();
    let Some(topic) = dp.create_topic("ConfigPing", "ConfigPing", &topic_qos, None, 0) else {
        eprintln!("FAIL: create_topic() failed");
        return ExitCode::FAILURE;
    };
    println!("Create topic: ConfigPing");

    let pub_qos = DDS::PublisherQos::default();
    let Some(pub_) = dp.create_publisher(&pub_qos, None, 0) else {
        eprintln!("FAIL: create_publisher() failed");
        return ExitCode::FAILURE;
    };

    let mut dw_qos = DDS::DataWriterQos::default();
    pub_.get_default_datawriter_qos(&mut dw_qos);
    dw_qos.reliability.kind = DDS::ReliabilityQosPolicyKind::RELIABLE_RELIABILITY_QOS;
    dw_qos.history.kind = DDS::HistoryQosPolicyKind::KEEP_ALL_HISTORY_QOS;

    let Some(zd_pub) = runtime::as_zzdds_publisher(&pub_) else {
        eprintln!("FAIL: as_zzdds_publisher() failed");
        return ExitCode::FAILURE;
    };

    let reader_ready = ReadyEvent::new();
    let matched = Arc::new(Mutex::new(MatchState {
        ever_matched: false,
        current_count: 0,
    }));
    let listener = Arc::new(WriterListener {
        reader_ready: Arc::clone(&reader_ready),
        matched: Arc::clone(&matched),
    });

    let Some(raw_writer) = zd_pub.create_datawriter_ex(
        &topic,
        &dw_qos,
        Some(listener),
        DDS::PUBLICATION_MATCHED_STATUS,
    ) else {
        eprintln!("FAIL: create_datawriter_ex() failed");
        return ExitCode::FAILURE;
    };
    println!("Create writer for topic: ConfigPing");

    let writer = ConfigPingDataWriter::new(raw_writer);

    if !reader_ready.wait(READER_READY_TIMEOUT) {
        eprintln!(
            "FAIL: no reliable reader became ready within {}s",
            READER_READY_TIMEOUT.as_secs()
        );
        return ExitCode::FAILURE;
    }

    for i in 0..SAMPLE_COUNT {
        let sample = ConfigPing { count: i };
        if writer.write(&sample, DDS::HANDLE_NIL) != DDS::RETCODE_OK {
            eprintln!("FAIL: write() failed at count={}", i);
            return ExitCode::FAILURE;
        }
        println!("Publisher: wrote count={}", i);
    }

    let deadline = Instant::now() + DRAIN_TIMEOUT;
    loop {
        {
            let g = matched.lock().unwrap();
            if g.ever_matched && g.current_count == 0 {
                break;
            }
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

    println!("Publisher: done.");
    if dp.delete_contained_entities() != DDS::RETCODE_OK
        || factory.delete_participant(&dp) != DDS::RETCODE_OK
        || factory.destroy() != DDS::RETCODE_OK
    {
        eprintln!("FAIL: deleting the participant or the factory failed");
        return ExitCode::FAILURE;
    }
    ExitCode::SUCCESS
}
