use std::io::{self, Write};
use std::process::ExitCode;
use std::thread;
use std::time::{Duration, Instant};

use zzdds::{ext, DDS};

#[path = "../build/gen/payload_frame.rs"]
#[allow(dead_code)]
mod payload_frame;
#[path = "../build/gen/payload_frame_zzdds.rs"]
mod payload_frame_zzdds;
use payload_frame_zzdds::{PayloadFrameDataReader, PayloadFrameTypeSupport};

const FRAME_BYTES: usize = 256 * 1024;
const LATE_MIN: usize = 10;
const BATCH: i32 = 64;
const RECEIVE_TIMEOUT: Duration = Duration::from_secs(60);
const HOLD_TIMEOUT: Duration = Duration::from_secs(120);
const POLL_PERIOD: Duration = Duration::from_millis(20);

fn log_line(msg: &str) {
    println!("{}", msg);
    let _ = io::stdout().flush();
}

fn reader_matched(dr: &DDS::DataReader) -> i32 {
    let mut status = DDS::SubscriptionMatchedStatus::default();
    if dr.get_subscription_matched_status(&mut status) == DDS::RETCODE_OK {
        status.current_count
    } else {
        -1
    }
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum Mode {
    Normal,
    Late,
    Hold,
    Outlive,
}

struct Frames {
    pattern: Vec<u8>,
    count: usize,
    seen: Vec<bool>,
    seen_n: usize,
    last_seq: i32,
}

impl Frames {
    fn new(count: usize) -> Self {
        let pattern = (0..(FRAME_BYTES + 251)).map(|idx| (idx % 251) as u8).collect();
        Self {
            pattern,
            count,
            seen: vec![false; count],
            seen_n: 0,
            last_seq: -1,
        }
    }

    fn check(&self, seq: i32, data: &[u8]) -> Result<(), String> {
        if seq < 0 || (seq as usize) >= self.count {
            return Err(format!("FAIL: unexpected seq={}", seq));
        }
        if data.len() != FRAME_BYTES {
            return Err(format!(
                "FAIL: seq={} is {} bytes, not {}",
                seq,
                data.len(),
                FRAME_BYTES
            ));
        }
        let start = (seq as usize) % 251;
        if data != &self.pattern[start..start + FRAME_BYTES] {
            return Err(format!("FAIL: seq={} differs from its pattern", seq));
        }
        Ok(())
    }

    fn add(&mut self, seq: i32) {
        self.last_seq = seq;
        let idx = seq as usize;
        if self.seen[idx] {
            return;
        }
        self.seen[idx] = true;
        self.seen_n += 1;
        log_line(&format!("Subscriber: received seq={} intact.", seq));
    }

    fn reset(&mut self) {
        self.seen.fill(false);
        self.seen_n = 0;
    }

    fn poll(&mut self, reader: &PayloadFrameDataReader, take: bool) -> Result<(), String> {
        let samples = if take {
            reader.take_n(
                BATCH,
                DDS::ANY_SAMPLE_STATE,
                DDS::ANY_VIEW_STATE,
                DDS::ANY_INSTANCE_STATE,
            )
        } else {
            reader.read_n(
                BATCH,
                DDS::NOT_READ_SAMPLE_STATE,
                DDS::ANY_VIEW_STATE,
                DDS::ANY_INSTANCE_STATE,
            )
        }
        .map_err(|e| format!("FAIL: read/take failed: {}", e))?;

        for s in samples {
            if !s.valid_data {
                continue;
            }
            self.check(s.data.seq, &s.data.data)?;
            self.add(s.data.seq);
        }
        Ok(())
    }
}

fn main() -> ExitCode {
    let args: Vec<String> = std::env::args().skip(1).collect();
    let mut domain_id: DDS::DomainId_t = 0;
    let mut count: usize = 20;
    let mut hold: usize = 5;
    let mut best_effort = false;
    let mut mode = Mode::Normal;

    let mut i = 0;
    while i < args.len() {
        match args[i].as_str() {
            "-d" | "--domain" if i + 1 < args.len() => {
                if let Ok(v) = args[i + 1].parse() {
                    domain_id = v;
                }
                i += 2;
            }
            "-n" if i + 1 < args.len() => {
                if let Ok(v) = args[i + 1].parse() {
                    count = v;
                }
                i += 2;
            }
            "--late" => {
                mode = Mode::Late;
                i += 1;
            }
            "--hold" if i + 1 < args.len() => {
                mode = Mode::Hold;
                if let Ok(v) = args[i + 1].parse() {
                    hold = v;
                }
                i += 2;
            }
            "--outlive" => {
                mode = Mode::Outlive;
                i += 1;
            }
            "-b" => {
                best_effort = true;
                i += 1;
            }
            _ => {
                i += 1;
            }
        }
    }

    let mut frames = Frames::new(count);

    let Some(factory) = ext::DomainParticipantFactory::create() else {
        eprintln!("FAIL: DomainParticipantFactory::create() failed");
        return ExitCode::FAILURE;
    };
    let dp_qos = DDS::DomainParticipantQos::default();
    let Some(dp) = factory.create_participant(domain_id, &dp_qos, None, 0) else {
        eprintln!("FAIL: create_participant() failed on domain {}", domain_id);
        factory.destroy();
        return ExitCode::FAILURE;
    };
    if PayloadFrameTypeSupport::register(&dp) != DDS::RETCODE_OK {
        eprintln!("FAIL: register_type_support failed");
        dp.delete_contained_entities();
        factory.delete_participant(&dp);
        factory.destroy();
        return ExitCode::FAILURE;
    }
    let topic_qos = DDS::TopicQos::default();
    let Some(topic) = dp.create_topic("PayloadFrame", "PayloadFrame", &topic_qos, None, 0) else {
        eprintln!("FAIL: create_topic() failed");
        dp.delete_contained_entities();
        factory.delete_participant(&dp);
        factory.destroy();
        return ExitCode::FAILURE;
    };
    let sub_qos = DDS::SubscriberQos::default();
    let Some(subscriber) = dp.create_subscriber(&sub_qos, None, 0) else {
        eprintln!("FAIL: create_subscriber() failed");
        dp.delete_contained_entities();
        factory.delete_participant(&dp);
        factory.destroy();
        return ExitCode::FAILURE;
    };

    let mut dr_qos = DDS::DataReaderQos::default();
    subscriber.get_default_datareader_qos(&mut dr_qos);
    dr_qos.reliability.kind = if best_effort {
        DDS::ReliabilityQosPolicyKind::BEST_EFFORT_RELIABILITY_QOS
    } else {
        DDS::ReliabilityQosPolicyKind::RELIABLE_RELIABILITY_QOS
    };
    dr_qos.history.kind = DDS::HistoryQosPolicyKind::KEEP_ALL_HISTORY_QOS;

    let Some(raw_reader) = subscriber.create_datareader(&topic, &dr_qos, None, 0) else {
        eprintln!("FAIL: create_datareader() failed");
        dp.delete_contained_entities();
        factory.delete_participant(&dp);
        factory.destroy();
        return ExitCode::FAILURE;
    };
    log_line("Create reader for topic: PayloadFrame");
    log_line("Subscriber: ready.");
    let reader = PayloadFrameDataReader::new(raw_reader.clone());

    let want = match mode {
        Mode::Late => LATE_MIN,
        Mode::Hold => hold,
        Mode::Normal | Mode::Outlive => count,
    };
    let take = matches!(mode, Mode::Normal | Mode::Late);
    let deadline = Instant::now() + RECEIVE_TIMEOUT;
    while frames.seen_n < want || (mode == Mode::Late && frames.last_seq != (count as i32) - 1) {
        if Instant::now() > deadline {
            eprintln!(
                "FAIL: received {}/{} frames within {}s (matched: {})",
                frames.seen_n,
                want,
                RECEIVE_TIMEOUT.as_secs(),
                reader_matched(&raw_reader)
            );
            dp.delete_contained_entities();
            factory.delete_participant(&dp);
            factory.destroy();
            return ExitCode::FAILURE;
        }
        if let Err(msg) = frames.poll(&reader, take) {
            eprintln!("{}", msg);
            dp.delete_contained_entities();
            factory.delete_participant(&dp);
            factory.destroy();
            return ExitCode::FAILURE;
        }
        thread::sleep(POLL_PERIOD);
    }

    if mode == Mode::Hold {
        log_line(&format!("Subscriber: holding {} frames.", frames.seen_n));
        thread::sleep(HOLD_TIMEOUT);
        eprintln!("FAIL: not killed within {}s", HOLD_TIMEOUT.as_secs());
        dp.delete_contained_entities();
        factory.delete_participant(&dp);
        factory.destroy();
        return ExitCode::FAILURE;
    }

    if mode == Mode::Outlive {
        log_line(&format!("Subscriber: holding {} frames.", frames.seen_n));
        let deadline = Instant::now() + RECEIVE_TIMEOUT;
        while reader_matched(&raw_reader) != 0 {
            if Instant::now() > deadline {
                eprintln!(
                    "FAIL: the writer was still matched after {}s",
                    RECEIVE_TIMEOUT.as_secs()
                );
                dp.delete_contained_entities();
                factory.delete_participant(&dp);
                factory.destroy();
                return ExitCode::FAILURE;
            }
            thread::sleep(POLL_PERIOD);
        }
        log_line("Subscriber: the writer is gone.");
        let held = frames.seen_n;
        frames.reset();
        if let Err(msg) = frames.poll(&reader, true) {
            eprintln!("{}", msg);
            dp.delete_contained_entities();
            factory.delete_participant(&dp);
            factory.destroy();
            return ExitCode::FAILURE;
        }
        if frames.seen_n != held {
            eprintln!("FAIL: took {} of the {} frames held", frames.seen_n, held);
            dp.delete_contained_entities();
            factory.delete_participant(&dp);
            factory.destroy();
            return ExitCode::FAILURE;
        }
        log_line(&format!(
            "Subscriber: took {} frames intact after the writer died.",
            frames.seen_n
        ));
    }

    log_line("Subscriber: done.");
    dp.delete_contained_entities();
    factory.delete_participant(&dp);
    factory.destroy();
    ExitCode::SUCCESS
}
