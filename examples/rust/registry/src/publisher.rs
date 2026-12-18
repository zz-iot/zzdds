use std::process::ExitCode;
use std::sync::{Arc, Condvar, Mutex};
use std::thread;
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

use zzdds::{ext, runtime, DDS};

#[path = "../build/gen/registry_sample.rs"]
#[allow(dead_code)]
mod registry_sample;
#[path = "../build/gen/registry_sample_zzdds.rs"]
mod registry_sample_zzdds;
use registry_sample_zzdds::{SensorReading, SensorReadingDataWriter, SensorReadingTypeSupport};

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

fn current_timestamp() -> DDS::Time_t {
    match SystemTime::now().duration_since(UNIX_EPOCH) {
        Ok(d) => DDS::Time_t {
            sec: d.as_secs() as i32,
            nanosec: d.subsec_nanos(),
        },
        Err(_) => DDS::Time_t { sec: 0, nanosec: 0 },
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

    if SensorReadingTypeSupport::register_as(&dp, "SensorReading") != DDS::RETCODE_OK {
        eprintln!("FAIL: register_type_support failed");
        return ExitCode::FAILURE;
    }

    let topic_qos = DDS::TopicQos::default();
    let Some(topic) = dp.create_topic("SensorReading", "SensorReading", &topic_qos, None, 0) else {
        eprintln!("FAIL: create_topic() failed");
        return ExitCode::FAILURE;
    };
    println!("Create topic: SensorReading");

    let pub_qos = DDS::PublisherQos::default();
    let Some(pub_) = dp.create_publisher(&pub_qos, None, 0) else {
        eprintln!("FAIL: create_publisher() failed");
        return ExitCode::FAILURE;
    };

    let mut dw_qos = DDS::DataWriterQos::default();
    pub_.get_default_datawriter_qos(&mut dw_qos);
    dw_qos.reliability.kind = DDS::ReliabilityQosPolicyKind::RELIABLE_RELIABILITY_QOS;
    dw_qos.history.kind = DDS::HistoryQosPolicyKind::KEEP_ALL_HISTORY_QOS;
    dw_qos.writer_data_lifecycle.autodispose_unregistered_instances = false;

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
    println!("Create writer for topic: SensorReading");

    let writer = SensorReadingDataWriter::new(raw_writer);

    if !reader_ready.wait(READER_READY_TIMEOUT) {
        eprintln!(
            "FAIL: no reliable reader became ready within {}s",
            READER_READY_TIMEOUT.as_secs()
        );
        return ExitCode::FAILURE;
    }

    // Instance A (sensor_id=1): register -> write x2 -> dispose
    let key_a = SensorReading {
        sensor_id: 1,
        value: 0,
    };
    let handle_a = writer.register_instance(&key_a);
    println!("Publisher: registered instance sensor_id=1");

    if writer.write(&SensorReading { sensor_id: 1, value: 100 }, handle_a) != DDS::RETCODE_OK {
        eprintln!("FAIL: write() failed for sensor_id=1");
        return ExitCode::FAILURE;
    }
    println!("Publisher: wrote sensor_id=1 value=100");

    if writer.write(&SensorReading { sensor_id: 1, value: 101 }, handle_a) != DDS::RETCODE_OK {
        eprintln!("FAIL: write() failed for sensor_id=1");
        return ExitCode::FAILURE;
    }
    println!("Publisher: wrote sensor_id=1 value=101");

    if writer.dispose(&key_a, handle_a) != DDS::RETCODE_OK {
        eprintln!("FAIL: dispose() failed for sensor_id=1");
        return ExitCode::FAILURE;
    }
    println!("Publisher: disposed sensor_id=1");

    // Instance B (sensor_id=2): register -> write_w_timestamp -> unregister
    let key_b = SensorReading {
        sensor_id: 2,
        value: 0,
    };
    let handle_b = writer.register_instance(&key_b);
    println!("Publisher: registered instance sensor_id=2");

    let ts = current_timestamp();
    if writer.write_w_timestamp(&SensorReading { sensor_id: 2, value: 200 }, handle_b, ts)
        != DDS::RETCODE_OK
    {
        eprintln!("FAIL: write_w_timestamp() failed for sensor_id=2");
        return ExitCode::FAILURE;
    }
    println!("Publisher: wrote sensor_id=2 value=200");

    if writer.unregister_instance(&key_b, handle_b) != DDS::RETCODE_OK {
        eprintln!("FAIL: unregister_instance() failed for sensor_id=2");
        return ExitCode::FAILURE;
    }
    println!("Publisher: unregistered sensor_id=2");

    // Instance C (sensor_id=3): register -> write, left alive
    let key_c = SensorReading {
        sensor_id: 3,
        value: 0,
    };
    let handle_c = writer.register_instance(&key_c);
    println!("Publisher: registered instance sensor_id=3");

    if writer.write(&SensorReading { sensor_id: 3, value: 300 }, handle_c) != DDS::RETCODE_OK {
        eprintln!("FAIL: write() failed for sensor_id=3");
        return ExitCode::FAILURE;
    }
    println!("Publisher: wrote sensor_id=3 value=300");

    let mut key_holder = SensorReading::default();
    let key_rc = writer.get_key_value(&mut key_holder, handle_a);
    if key_rc != DDS::RETCODE_OK {
        eprintln!("FAIL: get_key_value() failed for sensor_id=1: rc={}", key_rc);
        return ExitCode::FAILURE;
    }
    if key_holder.sensor_id != 1 {
        eprintln!(
            "FAIL: get_key_value() round-trip mismatch: expected sensor_id=1, got sensor_id={}",
            key_holder.sensor_id
        );
        return ExitCode::FAILURE;
    }
    println!("Publisher: get_key_value round-trip OK for sensor_id=1");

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
