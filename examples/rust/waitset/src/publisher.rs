use std::process::ExitCode;
use std::sync::{Arc, Condvar, Mutex};
use std::thread;
use std::time::{Duration, Instant};

use zzdds::{runtime, DDS};

#[path = "../build/gen/waitset_sample.rs"]
#[allow(dead_code)]
mod waitset_sample;
#[path = "../build/gen/waitset_sample_zzdds.rs"]
mod waitset_sample_zzdds;
use waitset_sample_zzdds::{WaitsetSample, WaitsetSampleDataWriter, WaitsetSampleTypeSupport};

const SAMPLE_COUNT: i32 = 10;
const WAIT_STEP_SEC: i32 = 1;
const OVERALL_DEADLINE: Duration = Duration::from_secs(25);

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

struct StopFlag {
    stopped: Mutex<bool>,
    cv: Condvar,
}

impl StopFlag {
    fn new() -> Arc<Self> {
        Arc::new(Self {
            stopped: Mutex::new(false),
            cv: Condvar::new(),
        })
    }

    fn set(&self) {
        let mut g = self.stopped.lock().unwrap();
        *g = true;
        self.cv.notify_all();
    }

    fn wait_timeout(&self, timeout: Duration) -> bool {
        let deadline = Instant::now() + timeout;
        let mut g = self.stopped.lock().unwrap();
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

fn start_watchdog(gc: DDS::GuardCondition, stop: Arc<StopFlag>) -> thread::JoinHandle<()> {
    thread::spawn(move || {
        if !stop.wait_timeout(OVERALL_DEADLINE) {
            println!("Watchdog: overall deadline exceeded, triggering GuardCondition");
            let _ = gc.set_trigger_value(true);
        }
    })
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

    if WaitsetSampleTypeSupport::register_as(&dp, "WaitsetSample") != DDS::RETCODE_OK {
        eprintln!("FAIL: register_type_support failed");
        return ExitCode::FAILURE;
    }

    let topic_qos = DDS::TopicQos::default();
    let Some(topic) = dp.create_topic("WaitsetSample", "WaitsetSample", &topic_qos, None, 0) else {
        eprintln!("FAIL: create_topic() failed");
        return ExitCode::FAILURE;
    };
    println!("Create topic: WaitsetSample");

    let pub_qos = DDS::PublisherQos::default();
    let Some(pub_) = dp.create_publisher(&pub_qos, None, 0) else {
        eprintln!("FAIL: create_publisher() failed");
        return ExitCode::FAILURE;
    };

    let mut dw_qos = DDS::DataWriterQos::default();
    pub_.get_default_datawriter_qos(&mut dw_qos);
    dw_qos.reliability.kind = DDS::ReliabilityQosPolicyKind::RELIABLE_RELIABILITY_QOS;
    dw_qos.history.kind = DDS::HistoryQosPolicyKind::KEEP_ALL_HISTORY_QOS;

    let Some(dw) = pub_.create_datawriter(&topic, &dw_qos, None, 0) else {
        eprintln!("FAIL: create_datawriter() failed");
        return ExitCode::FAILURE;
    };
    println!("Create writer for topic: WaitsetSample");

    let Some(ws) = DDS::WaitSet::create() else {
        eprintln!("FAIL: WaitSet::create() failed");
        return ExitCode::FAILURE;
    };

    let Some(sc) = dw.get_statuscondition() else {
        eprintln!("FAIL: get_statuscondition() failed");
        return ExitCode::FAILURE;
    };
    if sc.set_enabled_statuses(DDS::PUBLICATION_MATCHED_STATUS) != DDS::RETCODE_OK {
        eprintln!("FAIL: set_enabled_statuses() failed");
        return ExitCode::FAILURE;
    }
    if runtime::waitset_attach_condition(&ws, &sc) != DDS::RETCODE_OK {
        eprintln!("FAIL: attach_condition(StatusCondition) failed");
        return ExitCode::FAILURE;
    }

    let Some(gc) = DDS::GuardCondition::create() else {
        eprintln!("FAIL: GuardCondition::create() failed");
        return ExitCode::FAILURE;
    };
    if runtime::waitset_attach_condition(&ws, &gc) != DDS::RETCODE_OK {
        eprintln!("FAIL: attach_condition(GuardCondition) failed");
        return ExitCode::FAILURE;
    }

    let sc_raw = sc.as_Condition().unwrap().raw_handle();
    let gc_raw = gc.as_Condition().unwrap().raw_handle();

    let stop = StopFlag::new();
    let watchdog_th = start_watchdog(gc.clone(), Arc::clone(&stop));

    let wait_step = DDS::Duration_t {
        sec: WAIT_STEP_SEC,
        nanosec: 0,
    };

    let mut matched = false;
    while !matched {
        match runtime::waitset_wait(&ws, wait_step.clone()) {
            Err(rc) if rc == DDS::RETCODE_TIMEOUT => continue,
            Err(rc) => {
                eprintln!("FAIL: WaitSet::wait() returned {}", rc);
                stop.set();
                let _ = watchdog_th.join();
                return ExitCode::FAILURE;
            }
            Ok(active) => {
                if active.iter().any(|c| c.raw_handle() == gc_raw) {
                    eprintln!("FAIL: watchdog fired before any reader matched");
                    stop.set();
                    let _ = watchdog_th.join();
                    return ExitCode::FAILURE;
                }
                if active.iter().any(|c| c.raw_handle() == sc_raw) {
                    let mut status = DDS::PublicationMatchedStatus::default();
                    let _ = dw.get_publication_matched_status(&mut status);
                    if status.current_count > 0 {
                        println!("Publisher: reader matched");
                        matched = true;
                    }
                }
            }
        }
    }

    let writer = WaitsetSampleDataWriter::new(dw.clone());
    for i in 0..SAMPLE_COUNT {
        let sample = WaitsetSample {
            count: i,
            priority: i,
            message: "Hello waitset!".into(),
        };
        if writer.write(&sample, DDS::HANDLE_NIL) != DDS::RETCODE_OK {
            eprintln!("FAIL: write() failed at count={}", i);
            stop.set();
            let _ = watchdog_th.join();
            return ExitCode::FAILURE;
        }
        println!("Publisher: wrote count={} priority={}", i, i);
    }

    let mut disconnected = false;
    while !disconnected {
        match runtime::waitset_wait(&ws, wait_step.clone()) {
            Err(rc) if rc == DDS::RETCODE_TIMEOUT => continue,
            Err(rc) => {
                eprintln!("FAIL: WaitSet::wait() returned {}", rc);
                stop.set();
                let _ = watchdog_th.join();
                return ExitCode::FAILURE;
            }
            Ok(active) => {
                if active.iter().any(|c| c.raw_handle() == gc_raw) {
                    eprintln!("FAIL: watchdog fired before the reader disconnected");
                    stop.set();
                    let _ = watchdog_th.join();
                    return ExitCode::FAILURE;
                }
                if active.iter().any(|c| c.raw_handle() == sc_raw) {
                    let mut status = DDS::PublicationMatchedStatus::default();
                    let _ = dw.get_publication_matched_status(&mut status);
                    if status.current_count == 0 {
                        println!("Publisher: reader disconnected");
                        disconnected = true;
                    }
                }
            }
        }
    }

    stop.set();
    let _ = watchdog_th.join();

    let _ = ws.detach_condition(&gc);
    println!("Publisher: StatusCondition remained attached through delete_datawriter (safe).");
    let _ = pub_.delete_datawriter(&dw);

    let _ = gc.destroy();
    let _ = ws.destroy();

    println!("Publisher: done.");
    if dp.delete_contained_entities() != DDS::RETCODE_OK
        || factory.delete_participant(&dp) != DDS::RETCODE_OK
        || DDS::DomainParticipantFactory::delete_instance() != DDS::RETCODE_OK
    {
        eprintln!("FAIL: deleting the participant or the factory failed");
        return ExitCode::FAILURE;
    }
    ExitCode::SUCCESS
}
