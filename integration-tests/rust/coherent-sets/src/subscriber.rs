use std::io::Write;
use std::process::ExitCode;
use std::time::{Duration, Instant};

use zzdds::{ext, runtime, DDS};

#[path = "../build/gen/pose_group.rs"]
#[allow(dead_code)]
mod pose_group;
#[path = "../build/gen/pose_group_zzdds.rs"]
mod pose_group_zzdds;
use pose_group_zzdds::{
    PositionDataReader, PositionTypeSupport, VelocityDataReader, VelocityTypeSupport,
};

const GROUP_COUNT: usize = 20;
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

    let mut sub_qos = DDS::SubscriberQos::default();
    sub_qos.presentation.access_scope =
        DDS::PresentationQosPolicyAccessScopeKind::GROUP_PRESENTATION_QOS;
    sub_qos.presentation.coherent_access = true;
    sub_qos.presentation.ordered_access = true;

    let Some(sub) = dp.create_subscriber(&sub_qos, None, 0) else {
        eprintln!("FAIL: create_subscriber() failed");
        return ExitCode::FAILURE;
    };

    let mut dr_qos = DDS::DataReaderQos::default();
    sub.get_default_datareader_qos(&mut dr_qos);
    dr_qos.reliability.kind = DDS::ReliabilityQosPolicyKind::RELIABLE_RELIABILITY_QOS;
    dr_qos.history.kind = DDS::HistoryQosPolicyKind::KEEP_ALL_HISTORY_QOS;

    let Some(pos_dr) = sub.create_datareader(&pos_topic, &dr_qos, None, 0) else {
        eprintln!("FAIL: create_datareader() failed");
        return ExitCode::FAILURE;
    };
    let Some(vel_dr) = sub.create_datareader(&vel_topic, &dr_qos, None, 0) else {
        eprintln!("FAIL: create_datareader() failed");
        return ExitCode::FAILURE;
    };
    println!("Create reader for topic: Position");
    println!("Create reader for topic: Velocity");

    let pos_reader = PositionDataReader::new(pos_dr.clone());
    let vel_reader = VelocityDataReader::new(vel_dr.clone());

    let Some(ws) = DDS::WaitSet::create() else {
        eprintln!("FAIL: WaitSet/ReadCondition creation failed");
        return ExitCode::FAILURE;
    };
    let Some(pos_rc) = pos_dr.create_readcondition(
        DDS::ANY_SAMPLE_STATE,
        DDS::ANY_VIEW_STATE,
        DDS::ANY_INSTANCE_STATE,
    ) else {
        eprintln!("FAIL: WaitSet/ReadCondition creation failed");
        return ExitCode::FAILURE;
    };
    let Some(vel_rc) = vel_dr.create_readcondition(
        DDS::ANY_SAMPLE_STATE,
        DDS::ANY_VIEW_STATE,
        DDS::ANY_INSTANCE_STATE,
    ) else {
        eprintln!("FAIL: WaitSet/ReadCondition creation failed");
        return ExitCode::FAILURE;
    };

    if runtime::waitset_attach_condition(&ws, &pos_rc) != DDS::RETCODE_OK
        || runtime::waitset_attach_condition(&ws, &vel_rc) != DDS::RETCODE_OK
    {
        eprintln!("FAIL: attach_condition() failed");
        return ExitCode::FAILURE;
    }

    let mut pos_order: Vec<i32> = Vec::with_capacity(GROUP_COUNT);
    let mut vel_order: Vec<i32> = Vec::with_capacity(GROUP_COUNT);
    let wait_step = DDS::Duration_t {
        sec: WAIT_STEP_SEC,
        nanosec: 0,
    };
    let deadline = Instant::now() + OVERALL_DEADLINE;

    while pos_order.len() < GROUP_COUNT || vel_order.len() < GROUP_COUNT {
        if Instant::now() > deadline {
            eprintln!(
                "FAIL: only received position={} velocity={}/{}",
                pos_order.len(),
                vel_order.len(),
                GROUP_COUNT
            );
            return ExitCode::FAILURE;
        }
        match runtime::waitset_wait(&ws, wait_step.clone()) {
            Ok(_active) => {}
            Err(rc) if rc == DDS::RETCODE_TIMEOUT => continue,
            Err(rc) => {
                eprintln!("FAIL: WaitSet.wait() returned {}", rc);
                return ExitCode::FAILURE;
            }
        }

        if sub.begin_access() != DDS::RETCODE_OK {
            eprintln!("FAIL: begin_access() failed");
            return ExitCode::FAILURE;
        }
        match pos_reader.take_n(
            GROUP_COUNT as i32,
            DDS::ANY_SAMPLE_STATE,
            DDS::ANY_VIEW_STATE,
            DDS::ANY_INSTANCE_STATE,
        ) {
            Ok(samples) => {
                for s in samples {
                    if s.valid_data {
                        pos_order.push(s.data.group_id);
                    }
                }
            }
            Err(e) => {
                eprintln!("FAIL: Position take_n() failed: {}", e);
                return ExitCode::FAILURE;
            }
        }
        match vel_reader.take_n(
            GROUP_COUNT as i32,
            DDS::ANY_SAMPLE_STATE,
            DDS::ANY_VIEW_STATE,
            DDS::ANY_INSTANCE_STATE,
        ) {
            Ok(samples) => {
                for s in samples {
                    if s.valid_data {
                        vel_order.push(s.data.group_id);
                    }
                }
            }
            Err(e) => {
                eprintln!("FAIL: Velocity take_n() failed: {}", e);
                return ExitCode::FAILURE;
            }
        }
        if sub.end_access() != DDS::RETCODE_OK {
            eprintln!("FAIL: end_access() failed");
            return ExitCode::FAILURE;
        }

        if pos_order.len() != vel_order.len() {
            eprintln!(
                "FAIL: atomicity violated -- position count={} velocity count={}",
                pos_order.len(),
                vel_order.len()
            );
            return ExitCode::FAILURE;
        }
        for i in 0..pos_order.len() {
            if pos_order[i] != vel_order[i] {
                eprintln!(
                    "FAIL: atomicity violated at index {} -- position={} velocity={}",
                    i, pos_order[i], vel_order[i]
                );
                return ExitCode::FAILURE;
            }
        }
        if let Some(&last) = pos_order.last() {
            println!("Subscriber: group {} paired (position+velocity).", last);
        }
    }

    for i in 0..GROUP_COUNT {
        if pos_order[i] != i as i32 || vel_order[i] != i as i32 {
            eprintln!("FAIL: ordered_access violated at index {}", i);
            return ExitCode::FAILURE;
        }
    }

    println!(
        "Subscriber: received all {} groups, atomic and ordered.",
        GROUP_COUNT
    );
    let _ = std::io::stdout().flush();

    let _ = ws.detach_condition(&pos_rc);
    let _ = ws.detach_condition(&vel_rc);
    let _ = pos_dr.delete_readcondition(&pos_rc);
    let _ = vel_dr.delete_readcondition(&vel_rc);
    let _ = sub.delete_datareader(&pos_dr);
    let _ = sub.delete_datareader(&vel_dr);
    let _ = ws.destroy();
    let _ = dp.delete_contained_entities();
    let _ = factory.delete_participant(&dp);
    let _ = factory.destroy();
    ExitCode::SUCCESS
}
