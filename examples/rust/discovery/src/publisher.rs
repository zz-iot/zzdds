use std::process::ExitCode;
use std::sync::{Arc, Condvar, Mutex};
use std::thread;
use std::time::{Duration, Instant};

use zzdds::{ext, runtime, DDS};

#[path = "../build/gen/discovery_ping.rs"]
#[allow(dead_code)]
mod discovery_ping;
#[path = "../build/gen/discovery_ping_zzdds.rs"]
mod discovery_ping_zzdds;
use discovery_ping_zzdds::{DiscoveryPing, DiscoveryPingDataWriter, DiscoveryPingTypeSupport};

const SAMPLE_COUNT: i32 = 3;
const READER_READY_TIMEOUT: Duration = Duration::from_secs(10);
const DRAIN_TIMEOUT: Duration = Duration::from_secs(15);
const POLL_PERIOD: Duration = Duration::from_millis(20);
const TOPIC_NAME: &str = "DiscoveryPing";
const TYPE_NAME: &str = "DiscoveryPing";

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

    if DiscoveryPingTypeSupport::register_as(&dp, TOPIC_NAME) != DDS::RETCODE_OK {
        eprintln!("FAIL: register_type_support failed");
        return ExitCode::FAILURE;
    }

    let topic_qos = DDS::TopicQos::default();
    let Some(topic) = dp.create_topic(TOPIC_NAME, TYPE_NAME, &topic_qos, None, 0) else {
        eprintln!("FAIL: create_topic() failed");
        return ExitCode::FAILURE;
    };
    println!("Create topic: {}", TOPIC_NAME);

    let mut handles: DDS::InstanceHandleSeq = Vec::new();
    if dp.get_discovered_topics(&mut handles) != DDS::RETCODE_OK {
        eprintln!("FAIL: get_discovered_topics() failed");
        return ExitCode::FAILURE;
    }
    let mut found = false;
    let mut topic_data = DDS::TopicBuiltinTopicData::default();
    for h in handles {
        if dp.get_discovered_topic_data(&mut topic_data, h) != DDS::RETCODE_OK {
            continue;
        }
        if topic_data.name == TOPIC_NAME {
            found = true;
            break;
        }
    }
    if !found {
        eprintln!(
            "FAIL: get_discovered_topic_data() never returned '{}'",
            TOPIC_NAME
        );
        return ExitCode::FAILURE;
    }
    if topic_data.type_name != TYPE_NAME {
        eprintln!(
            "FAIL: discovered topic type_name mismatch: expected '{}', got '{}'",
            TYPE_NAME, topic_data.type_name
        );
        return ExitCode::FAILURE;
    }
    println!(
        "Discovery OK (participant): topic.name='{}' topic.type_name='{}'",
        topic_data.name, topic_data.type_name
    );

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

    let Some(raw_writer) =
        zd_pub.create_datawriter_ex(&topic, &dw_qos, Some(listener), DDS::PUBLICATION_MATCHED_STATUS)
    else {
        eprintln!("FAIL: create_datawriter_ex() failed");
        return ExitCode::FAILURE;
    };
    println!("Create writer for topic: {}", TOPIC_NAME);

    let writer = DiscoveryPingDataWriter::new(raw_writer.clone());

    if !reader_ready.wait(READER_READY_TIMEOUT) {
        eprintln!(
            "FAIL: no reliable reader became ready within {}s",
            READER_READY_TIMEOUT.as_secs()
        );
        return ExitCode::FAILURE;
    }

    let mut sub_handles: DDS::InstanceHandleSeq = Vec::new();
    if raw_writer.get_matched_subscriptions(&mut sub_handles) != DDS::RETCODE_OK {
        eprintln!("FAIL: get_matched_subscriptions() failed");
        return ExitCode::FAILURE;
    }
    if sub_handles.is_empty() {
        eprintln!("FAIL: get_matched_subscriptions() returned no matches");
        return ExitCode::FAILURE;
    }
    let mut sub_data = DDS::SubscriptionBuiltinTopicData::default();
    if raw_writer.get_matched_subscription_data(&mut sub_data, sub_handles[0]) != DDS::RETCODE_OK {
        eprintln!("FAIL: get_matched_subscription_data() failed");
        return ExitCode::FAILURE;
    }
    if sub_data.topic_name != TOPIC_NAME || sub_data.type_name != TYPE_NAME {
        eprintln!(
            "FAIL: matched subscription topic_name/type_name mismatch: got '{}'/'{}'",
            sub_data.topic_name, sub_data.type_name
        );
        return ExitCode::FAILURE;
    }
    println!(
        "Discovery OK (writer): matched_subscription.topic_name='{}' type_name='{}'",
        sub_data.topic_name, sub_data.type_name
    );

    for i in 0..SAMPLE_COUNT {
        if writer.write(&DiscoveryPing { count: i }, DDS::HANDLE_NIL) != DDS::RETCODE_OK {
            eprintln!("FAIL: write() failed at count={}", i);
            return ExitCode::FAILURE;
        }
        println!("Publisher: wrote count={}", i);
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
