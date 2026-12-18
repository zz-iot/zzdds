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
use waitset_sample_zzdds::{WaitsetSampleDataReader, WaitsetSampleTypeSupport};

const EXPECTED_SAMPLES: i32 = 10;
const HIGH_PRIORITY_THRESHOLD: &str = "4";
const WAIT_STEP_SEC: i32 = 1;
const OVERALL_DEADLINE: Duration = Duration::from_secs(30);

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

    let sub_qos = DDS::SubscriberQos::default();
    let Some(sub) = dp.create_subscriber(&sub_qos, None, 0) else {
        eprintln!("FAIL: create_subscriber() failed");
        return ExitCode::FAILURE;
    };

    let mut dr_qos = DDS::DataReaderQos::default();
    sub.get_default_datareader_qos(&mut dr_qos);
    dr_qos.reliability.kind = DDS::ReliabilityQosPolicyKind::RELIABLE_RELIABILITY_QOS;
    dr_qos.history.kind = DDS::HistoryQosPolicyKind::KEEP_ALL_HISTORY_QOS;

    let Some(dr) = sub.create_datareader(&topic, &dr_qos, None, 0) else {
        eprintln!("FAIL: create_datareader() failed");
        return ExitCode::FAILURE;
    };
    println!("Create reader for topic: WaitsetSample");

    let Some(ws) = DDS::WaitSet::create() else {
        eprintln!("FAIL: WaitSet::create() failed");
        return ExitCode::FAILURE;
    };

    let Some(sc) = dr.get_statuscondition() else {
        eprintln!("FAIL: get_statuscondition() failed");
        return ExitCode::FAILURE;
    };
    if sc.set_enabled_statuses(DDS::SUBSCRIPTION_MATCHED_STATUS) != DDS::RETCODE_OK {
        eprintln!("FAIL: set_enabled_statuses() failed");
        return ExitCode::FAILURE;
    }

    let Some(rc_cond) = dr.create_readcondition(
        DDS::ANY_SAMPLE_STATE,
        DDS::ANY_VIEW_STATE,
        DDS::ANY_INSTANCE_STATE,
    ) else {
        eprintln!("FAIL: create_readcondition() failed");
        return ExitCode::FAILURE;
    };

    let query_params = vec![HIGH_PRIORITY_THRESHOLD.to_string()];
    let Some(qc_cond) = dr.create_querycondition(
        DDS::ANY_SAMPLE_STATE,
        DDS::ANY_VIEW_STATE,
        DDS::ANY_INSTANCE_STATE,
        "priority > %0",
        &query_params,
    ) else {
        eprintln!("FAIL: create_querycondition() failed");
        return ExitCode::FAILURE;
    };

    let Some(gc) = DDS::GuardCondition::create() else {
        eprintln!("FAIL: GuardCondition::create() failed");
        return ExitCode::FAILURE;
    };

    if runtime::waitset_attach_condition(&ws, &sc) != DDS::RETCODE_OK
        || runtime::waitset_attach_condition(&ws, &rc_cond) != DDS::RETCODE_OK
        || runtime::waitset_attach_condition(&ws, &qc_cond) != DDS::RETCODE_OK
        || runtime::waitset_attach_condition(&ws, &gc) != DDS::RETCODE_OK
    {
        eprintln!("FAIL: attach_condition() failed");
        return ExitCode::FAILURE;
    }

    let attached = match runtime::waitset_get_conditions(&ws) {
        Ok(list) => list,
        Err(_) => {
            eprintln!("FAIL: WaitSet::get_conditions() failed");
            return ExitCode::FAILURE;
        }
    };
    if attached.len() != 4 {
        eprintln!(
            "FAIL: WaitSet::get_conditions() returned {} conditions, expected 4",
            attached.len()
        );
        return ExitCode::FAILURE;
    }

    let sc_raw = sc.as_Condition().unwrap().raw_handle();
    let rc_raw = rc_cond.as_Condition().unwrap().raw_handle();
    let qc_raw = qc_cond.as_Condition().unwrap().raw_handle();
    let gc_raw = gc.as_Condition().unwrap().raw_handle();

    let stop = StopFlag::new();
    let watchdog_th = start_watchdog(gc.clone(), Arc::clone(&stop));

    let reader = WaitsetSampleDataReader::new(dr.clone());
    let wait_step = DDS::Duration_t {
        sec: WAIT_STEP_SEC,
        nanosec: 0,
    };

    let mut received: i32 = 0;
    let mut matched_logged = false;
    while received < EXPECTED_SAMPLES {
        let active = match runtime::waitset_wait(&ws, wait_step.clone()) {
            Err(rc) if rc == DDS::RETCODE_TIMEOUT => continue,
            Err(rc) => {
                eprintln!("FAIL: WaitSet::wait() returned {}", rc);
                stop.set();
                let _ = watchdog_th.join();
                return ExitCode::FAILURE;
            }
            Ok(a) => a,
        };
        if active.iter().any(|c| c.raw_handle() == gc_raw) {
            eprintln!(
                "FAIL: watchdog fired -- only received {}/{} samples",
                received, EXPECTED_SAMPLES
            );
            stop.set();
            let _ = watchdog_th.join();
            return ExitCode::FAILURE;
        }
        if !matched_logged && active.iter().any(|c| c.raw_handle() == sc_raw) {
            let mut status = DDS::SubscriptionMatchedStatus::default();
            let _ = dr.get_subscription_matched_status(&mut status);
            if status.current_count > 0 {
                println!("Subscriber: writer matched");
                matched_logged = true;
            }
        }
        if !active
            .iter()
            .any(|c| c.raw_handle() == qc_raw || c.raw_handle() == rc_raw)
        {
            continue;
        }

        let high_samples = reader
            .take_w_condition(&qc_cond, EXPECTED_SAMPLES)
            .unwrap_or_default();
        let low_samples = reader
            .take_n(
                EXPECTED_SAMPLES,
                DDS::ANY_SAMPLE_STATE,
                DDS::ANY_VIEW_STATE,
                DDS::ANY_INSTANCE_STATE,
            )
            .unwrap_or_default();

        for s in high_samples.into_iter().chain(low_samples.into_iter()) {
            if !s.valid_data {
                continue;
            }
            if s.data.priority > 4 {
                println!(
                    "Subscriber: high-priority count={} priority={}",
                    s.data.count, s.data.priority
                );
            } else {
                println!(
                    "Subscriber: low-priority count={} priority={}",
                    s.data.count, s.data.priority
                );
            }
            received += 1;
        }
    }

    println!("Subscriber: received all {} samples.", EXPECTED_SAMPLES);

    stop.set();
    let _ = watchdog_th.join();

    let _ = ws.detach_condition(&sc);
    let _ = ws.detach_condition(&rc_cond);
    let _ = ws.detach_condition(&qc_cond);
    let _ = ws.detach_condition(&gc);
    let _ = dr.delete_readcondition(&rc_cond);
    let _ = dr.delete_readcondition(&qc_cond);
    let _ = sub.delete_datareader(&dr);

    let _ = gc.destroy();
    let _ = ws.destroy();

    println!("Subscriber: done.");
    if dp.delete_contained_entities() != DDS::RETCODE_OK
        || factory.delete_participant(&dp) != DDS::RETCODE_OK
        || DDS::DomainParticipantFactory::delete_instance() != DDS::RETCODE_OK
    {
        eprintln!("FAIL: deleting the participant or the factory failed");
        return ExitCode::FAILURE;
    }
    ExitCode::SUCCESS
}
