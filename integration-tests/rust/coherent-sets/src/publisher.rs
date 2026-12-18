use std::io::Write;
use std::process::ExitCode;
use std::sync::{Arc, Condvar, Mutex};
use std::thread;
use std::time::{Duration, Instant};

use zzdds::{ext, runtime, DDS};

#[path = "../build/gen/pose_group.rs"]
#[allow(dead_code)]
mod pose_group;
#[path = "../build/gen/pose_group_zzdds.rs"]
mod pose_group_zzdds;
use pose_group_zzdds::{
    Position, PositionDataWriter, PositionTypeSupport, Velocity, VelocityDataWriter,
    VelocityTypeSupport,
};

const GROUP_COUNT: i32 = 20;
const WRITE_GAP: Duration = Duration::from_millis(8);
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

struct MatchState {
    ever_matched: bool,
    matched_count: i32,
}

struct WriterSyncState {
    reader_ready: ReadyEvent,
    matched: Mutex<MatchState>,
}

impl WriterSyncState {
    fn new() -> Arc<Self> {
        Arc::new(Self {
            reader_ready: ReadyEvent::new(),
            matched: Mutex::new(MatchState {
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
        let mut g = self.state.matched.lock().unwrap();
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

    let dp_qos = DDS::DomainParticipantQos::default();
    let Some(dp) = factory.create_participant(domain_id, &dp_qos, None, 0) else {
        eprintln!("FAIL: create_participant() failed on domain {}", domain_id);
        return ExitCode::FAILURE;
    };

    if PositionTypeSupport::register_as(&dp, "Position") != DDS::RETCODE_OK
        || VelocityTypeSupport::register_as(&dp, "Velocity") != DDS::RETCODE_OK
    {
        eprintln!("FAIL: register TypeSupport failed");
        return ExitCode::FAILURE;
    }

    let topic_qos = DDS::TopicQos::default();
    let Some(pos_topic) = dp.create_topic("Position", "Position", &topic_qos, None, 0) else {
        eprintln!("FAIL: create_topic() failed");
        return ExitCode::FAILURE;
    };
    let Some(vel_topic) = dp.create_topic("Velocity", "Velocity", &topic_qos, None, 0) else {
        eprintln!("FAIL: create_topic() failed");
        return ExitCode::FAILURE;
    };
    println!("Create topic: Position");
    println!("Create topic: Velocity");

    let mut pub_qos = DDS::PublisherQos::default();
    pub_qos.presentation.access_scope =
        DDS::PresentationQosPolicyAccessScopeKind::GROUP_PRESENTATION_QOS;
    pub_qos.presentation.coherent_access = true;
    pub_qos.presentation.ordered_access = true;

    let Some(pub_) = dp.create_publisher(&pub_qos, None, 0) else {
        eprintln!("FAIL: create_publisher() failed");
        return ExitCode::FAILURE;
    };

    let mut dw_qos = DDS::DataWriterQos::default();
    pub_.get_default_datawriter_qos(&mut dw_qos);
    dw_qos.reliability.kind = DDS::ReliabilityQosPolicyKind::RELIABLE_RELIABILITY_QOS;
    dw_qos.history.kind = DDS::HistoryQosPolicyKind::KEEP_ALL_HISTORY_QOS;

    let Some(z_pub) = runtime::as_zzdds_publisher(&pub_) else {
        eprintln!("FAIL: as_zzdds_publisher() failed");
        return ExitCode::FAILURE;
    };

    let pos_state = WriterSyncState::new();
    let vel_state = WriterSyncState::new();
    let Some(pos_dw) = z_pub.create_datawriter_ex(
        &pos_topic,
        &dw_qos,
        Some(Arc::new(WriterListener {
            state: Arc::clone(&pos_state),
        })),
        DDS::PUBLICATION_MATCHED_STATUS,
    ) else {
        eprintln!("FAIL: create_datawriter_ex() failed");
        return ExitCode::FAILURE;
    };
    let Some(vel_dw) = z_pub.create_datawriter_ex(
        &vel_topic,
        &dw_qos,
        Some(Arc::new(WriterListener {
            state: Arc::clone(&vel_state),
        })),
        DDS::PUBLICATION_MATCHED_STATUS,
    ) else {
        eprintln!("FAIL: create_datawriter_ex() failed");
        return ExitCode::FAILURE;
    };
    println!("Create writer for topic: Position");
    println!("Create writer for topic: Velocity");

    if !pos_state.reader_ready.wait(READER_READY_TIMEOUT)
        || !vel_state.reader_ready.wait(READER_READY_TIMEOUT)
    {
        eprintln!(
            "FAIL: no reliable reader became ready within {}s",
            READER_READY_TIMEOUT.as_secs()
        );
        return ExitCode::FAILURE;
    }

    let pos_writer = PositionDataWriter::new(pos_dw.clone());
    let vel_writer = VelocityDataWriter::new(vel_dw.clone());

    for gid in 0..GROUP_COUNT {
        if pub_.begin_coherent_changes() != DDS::RETCODE_OK {
            eprintln!("FAIL: begin_coherent_changes() failed at group={}", gid);
            return ExitCode::FAILURE;
        }
        let pos = Position {
            group_id: gid,
            x: gid as f64,
            y: (gid as f64) * 2.0,
        };
        if pos_writer.write(&pos, DDS::HANDLE_NIL) != DDS::RETCODE_OK {
            eprintln!("FAIL: Position write() failed at group={}", gid);
            return ExitCode::FAILURE;
        }
        thread::sleep(WRITE_GAP);
        let vel = Velocity {
            group_id: gid,
            vx: (gid as f64) * 0.5,
            vy: (gid as f64) * 1.5,
        };
        if vel_writer.write(&vel, DDS::HANDLE_NIL) != DDS::RETCODE_OK {
            eprintln!("FAIL: Velocity write() failed at group={}", gid);
            return ExitCode::FAILURE;
        }
        if pub_.end_coherent_changes() != DDS::RETCODE_OK {
            eprintln!("FAIL: end_coherent_changes() failed at group={}", gid);
            return ExitCode::FAILURE;
        }
        println!("Publisher: wrote group {}", gid);
    }

    println!("Publisher: done.");
    let _ = std::io::stdout().flush();

    let deadline = Instant::now() + DRAIN_TIMEOUT;
    loop {
        let done = {
            let pg = pos_state.matched.lock().unwrap();
            let vg = vel_state.matched.lock().unwrap();
            pg.ever_matched && pg.matched_count == 0 && vg.ever_matched && vg.matched_count == 0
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

    if pub_.delete_datawriter(&pos_dw) != DDS::RETCODE_OK
        || pub_.delete_datawriter(&vel_dw) != DDS::RETCODE_OK
    {
        eprintln!("FAIL: delete_datawriter() did not return RETCODE_OK");
        return ExitCode::FAILURE;
    }

    let _ = dp.delete_contained_entities();
    let _ = factory.delete_participant(&dp);
    let _ = factory.destroy();
    ExitCode::SUCCESS
}
