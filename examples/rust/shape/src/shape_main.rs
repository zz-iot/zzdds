//! Rust port of the OMG DDS-Interoperability Shapes demo app.

use std::collections::HashMap;
use std::ffi::c_int;
use std::process::ExitCode;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::Arc;
use std::thread;
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

use zidl_cdr::XcdrVersion;
use zzdds::{ext, runtime, DDS};

#[path = "../build/gen/shape.rs"]
#[allow(dead_code)]
mod shape;
#[path = "../build/gen/shape_zzdds.rs"]
mod shape_zzdds;
use shape_zzdds::{
    ShapeType, ShapeTypeDataReader, ShapeTypeDataWriter, ShapeTypeSample, ShapeTypeTypeSupport,
};

const MAX_TOPICS: usize = 16;
const MAX_SAMPLES_PER_READ: i32 = 256;

static ALL_DONE: AtomicBool = AtomicBool::new(false);

extern "C" fn handle_signal(_sig: c_int) {
    ALL_DONE.store(true, Ordering::SeqCst);
}

fn install_signal_handlers() {
    extern "C" {
        fn signal(sig: c_int, handler: extern "C" fn(c_int)) -> usize;
    }
    const SIGINT: c_int = 2;
    const SIGTERM: c_int = 15;
    unsafe {
        signal(SIGINT, handle_signal);
        signal(SIGTERM, handle_signal);
    }
}

fn wait_interruptible(total: Duration) {
    let deadline = Instant::now() + total;
    while !ALL_DONE.load(Ordering::SeqCst) {
        let now = Instant::now();
        if now >= deadline {
            break;
        }
        let step = (deadline - now).min(Duration::from_millis(20));
        thread::sleep(step);
    }
}

struct Rng(u64);

impl Rng {
    fn new() -> Self {
        let nanos = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap_or_default()
            .as_nanos() as u64;
        let pid = std::process::id() as u64;
        let seed = nanos ^ pid.wrapping_mul(0x9E37_79B9_7F4A_7C15);
        Self(if seed == 0 { 0xCAFE_BABE_DEAD_BEEF } else { seed })
    }

    fn next_u64(&mut self) -> u64 {
        let mut x = self.0;
        x ^= x << 13;
        x ^= x >> 7;
        x ^= x << 17;
        self.0 = x;
        x
    }

    fn randrange(&mut self, bound: i32) -> i32 {
        (self.next_u64() % (bound as u64)) as i32
    }
}

struct Options {
    publish: bool,
    subscribe: bool,
    domain_id: DDS::DomainId_t,
    best_effort: bool,
    reliable: bool,
    history_depth: i32,
    deadline_ms: i64,
    lifespan_ms: i64,
    ownership_strength: i32,
    topic_name: String,
    color: Option<String>,
    partition: Option<String>,
    durability: char,
    data_representation: i32,
    print_writer_samples: bool,
    shapesize: i32,
    write_period_ms: u64,
    read_period_ms: u64,
    num_iterations: i64,
    num_instances: usize,
    additional_payload: usize,
    size_modulo: i32,
    cft_expression: Option<String>,
    time_filter_ms: i64,
    final_instance_state: Option<char>,
    access_scope: char,
    ordered_access: bool,
    coherent_access: bool,
    num_topics: usize,
    take_read: bool,
    read_only: bool,
    coherent_sample_count: usize,
    periodic_announcement_ms: u32,
    config_path: Option<String>,
    datafrag_size: u16,
}

impl Default for Options {
    fn default() -> Self {
        Self {
            publish: false,
            subscribe: false,
            domain_id: 0,
            best_effort: false,
            reliable: false,
            history_depth: -1,
            deadline_ms: 0,
            lifespan_ms: 0,
            ownership_strength: -1,
            topic_name: "Square".into(),
            color: None,
            partition: None,
            durability: 'v',
            data_representation: 1,
            print_writer_samples: false,
            shapesize: 20,
            write_period_ms: 33,
            read_period_ms: 100,
            num_iterations: -1,
            num_instances: 1,
            additional_payload: 0,
            size_modulo: 0,
            cft_expression: None,
            time_filter_ms: 0,
            final_instance_state: None,
            access_scope: 'i',
            ordered_access: false,
            coherent_access: false,
            num_topics: 1,
            take_read: false,
            read_only: false,
            coherent_sample_count: 0,
            periodic_announcement_ms: 0,
            config_path: None,
            datafrag_size: 0,
        }
    }
}

fn policy_name(pid: DDS::QosPolicyId_t) -> &'static str {
    match pid {
        2 => "DURABILITY",
        4 => "DEADLINE",
        5 => "LATENCYBUDGET",
        6 => "OWNERSHIP",
        8 => "LIVELINESS",
        10 => "PARTITION",
        11 => "RELIABILITY",
        12 => "DESTINATIONORDER",
        23 => "DATAREPRESENTATION",
        _ => "UNKNOWN",
    }
}

fn reliability_kind(opts: &Options) -> DDS::ReliabilityQosPolicyKind {
    if opts.best_effort && !opts.reliable {
        DDS::ReliabilityQosPolicyKind::BEST_EFFORT_RELIABILITY_QOS
    } else {
        DDS::ReliabilityQosPolicyKind::RELIABLE_RELIABILITY_QOS
    }
}

fn durability_kind(d: char) -> DDS::DurabilityQosPolicyKind {
    match d {
        'l' => DDS::DurabilityQosPolicyKind::TRANSIENT_LOCAL_DURABILITY_QOS,
        't' => DDS::DurabilityQosPolicyKind::TRANSIENT_DURABILITY_QOS,
        'p' => DDS::DurabilityQosPolicyKind::PERSISTENT_DURABILITY_QOS,
        _ => DDS::DurabilityQosPolicyKind::VOLATILE_DURABILITY_QOS,
    }
}

fn access_scope_kind(c: char) -> DDS::PresentationQosPolicyAccessScopeKind {
    match c {
        't' => DDS::PresentationQosPolicyAccessScopeKind::TOPIC_PRESENTATION_QOS,
        'g' => DDS::PresentationQosPolicyAccessScopeKind::GROUP_PRESENTATION_QOS,
        _ => DDS::PresentationQosPolicyAccessScopeKind::INSTANCE_PRESENTATION_QOS,
    }
}

fn duration_from_ms(ms: i64) -> DDS::Duration_t {
    DDS::Duration_t {
        sec: (ms / 1000) as i32,
        nanosec: ((ms % 1000) * 1_000_000) as u32,
    }
}

fn set_representation(repr_policy: &mut DDS::DataRepresentationQosPolicy, rep: i32) {
    repr_policy.value = vec![if rep == 2 {
        DDS::XCDR2_DATA_REPRESENTATION
    } else {
        DDS::XCDR_DATA_REPRESENTATION
    }];
}

fn build_writer_qos(pub_: &DDS::Publisher, opts: &Options) -> Result<DDS::DataWriterQos, String> {
    let mut qos = DDS::DataWriterQos::default();
    if pub_.get_default_datawriter_qos(&mut qos) != DDS::RETCODE_OK {
        return Err("get_default_datawriter_qos() failed".into());
    }
    qos.reliability.kind = reliability_kind(opts);
    if opts.history_depth == 0 {
        qos.history.kind = DDS::HistoryQosPolicyKind::KEEP_ALL_HISTORY_QOS;
    } else if opts.history_depth > 0 {
        qos.history.kind = DDS::HistoryQosPolicyKind::KEEP_LAST_HISTORY_QOS;
        qos.history.depth = opts.history_depth;
    }
    if opts.deadline_ms > 0 {
        qos.deadline.period = duration_from_ms(opts.deadline_ms);
    }
    if opts.lifespan_ms > 0 {
        qos.lifespan.duration = duration_from_ms(opts.lifespan_ms);
    }
    if opts.ownership_strength >= 0 {
        qos.ownership.kind = DDS::OwnershipQosPolicyKind::EXCLUSIVE_OWNERSHIP_QOS;
        qos.ownership_strength.value = opts.ownership_strength;
    }
    if opts.final_instance_state == Some('u') {
        qos.writer_data_lifecycle.autodispose_unregistered_instances = false;
    }
    qos.durability.kind = durability_kind(opts.durability);
    set_representation(&mut qos.data_representation, opts.data_representation);
    Ok(qos)
}

fn build_reader_qos(sub: &DDS::Subscriber, opts: &Options) -> Result<DDS::DataReaderQos, String> {
    let mut qos = DDS::DataReaderQos::default();
    if sub.get_default_datareader_qos(&mut qos) != DDS::RETCODE_OK {
        return Err("get_default_datareader_qos() failed".into());
    }
    qos.reliability.kind = reliability_kind(opts);
    if opts.history_depth == 0 {
        qos.history.kind = DDS::HistoryQosPolicyKind::KEEP_ALL_HISTORY_QOS;
    } else if opts.history_depth > 0 {
        qos.history.kind = DDS::HistoryQosPolicyKind::KEEP_LAST_HISTORY_QOS;
        qos.history.depth = opts.history_depth;
    }
    if opts.deadline_ms > 0 {
        qos.deadline.period = duration_from_ms(opts.deadline_ms);
    }
    if opts.ownership_strength >= 0 {
        qos.ownership.kind = DDS::OwnershipQosPolicyKind::EXCLUSIVE_OWNERSHIP_QOS;
    }
    if opts.time_filter_ms > 0 {
        qos.time_based_filter.minimum_separation = duration_from_ms(opts.time_filter_ms);
    }
    qos.durability.kind = durability_kind(opts.durability);
    set_representation(&mut qos.data_representation, opts.data_representation);
    Ok(qos)
}

fn create_topics(
    dp: &DDS::DomainParticipant,
    base_topic: DDS::Topic,
    opts: &Options,
) -> Option<(Vec<DDS::Topic>, Vec<String>)> {
    let mut topics = vec![base_topic];
    let mut names = vec![opts.topic_name.clone()];
    let topic_qos = DDS::TopicQos::default();
    for i in 1..opts.num_topics {
        let name = format!("{}{}", opts.topic_name, i);
        println!("Create topic: {}", name);
        let t = dp.create_topic(&name, "ShapeType", &topic_qos, None, 0)?;
        topics.push(t);
        names.push(name);
    }
    Some((topics, names))
}

fn instance_color(base: &str, inst: usize) -> String {
    if inst == 0 {
        base.to_string()
    } else {
        format!("{}{}", base, inst)
    }
}

struct WriterListener {
    topic_name: String,
}

impl DDS::DataWriterListener for WriterListener {
    fn on_offered_deadline_missed(
        &self,
        _w: Option<DDS::DataWriter>,
        status: DDS::OfferedDeadlineMissedStatus,
    ) {
        println!(
            "on_offered_deadline_missed() topic: '{}'  type: 'ShapeType' : (total = {}, change = {})",
            self.topic_name, status.total_count, status.total_count_change
        );
    }

    fn on_offered_incompatible_qos(
        &self,
        _w: Option<DDS::DataWriter>,
        status: DDS::OfferedIncompatibleQosStatus,
    ) {
        println!(
            "on_offered_incompatible_qos() topic: '{}'  type: 'ShapeType' : {} ({})",
            self.topic_name,
            status.last_policy_id,
            policy_name(status.last_policy_id)
        );
    }
}

struct ReaderListener {
    topic_name: String,
}

impl DDS::DataReaderListener for ReaderListener {
    fn on_requested_deadline_missed(
        &self,
        _r: Option<DDS::DataReader>,
        status: DDS::RequestedDeadlineMissedStatus,
    ) {
        println!(
            "on_requested_deadline_missed() topic: '{}'  type: 'ShapeType' : (total = {}, change = {})",
            self.topic_name, status.total_count, status.total_count_change
        );
    }

    fn on_requested_incompatible_qos(
        &self,
        _r: Option<DDS::DataReader>,
        status: DDS::RequestedIncompatibleQosStatus,
    ) {
        println!(
            "on_requested_incompatible_qos() topic: '{}'  type: 'ShapeType' : {} ({})",
            self.topic_name,
            status.last_policy_id,
            policy_name(status.last_policy_id)
        );
    }
}

fn run_publisher(dp: &DDS::DomainParticipant, base_topic: DDS::Topic, opts: &Options) -> ExitCode {
    let base_color = opts.color.as_deref().unwrap_or("BLUE");
    let Some((topics, topic_names)) = create_topics(dp, base_topic, opts) else {
        eprintln!("FAIL: failed to create extra topics");
        return ExitCode::FAILURE;
    };
    let n = opts.num_topics;

    let mut pub_qos = DDS::PublisherQos::default();
    pub_qos.presentation.access_scope = access_scope_kind(opts.access_scope);
    pub_qos.presentation.coherent_access = opts.coherent_access;
    pub_qos.presentation.ordered_access = opts.ordered_access;
    if let Some(ref p) = opts.partition {
        pub_qos.partition.name = vec![p.clone()];
    }

    let Some(pub_) = dp.create_publisher(&pub_qos, None, 0) else {
        eprintln!("FAIL: create_publisher returned None");
        return ExitCode::FAILURE;
    };

    let dw_qos = match build_writer_qos(&pub_, opts) {
        Ok(q) => q,
        Err(e) => {
            eprintln!("FAIL: {}", e);
            return ExitCode::FAILURE;
        }
    };
    let xcdr_version = if opts.data_representation == 2 {
        XcdrVersion::Xcdr2
    } else {
        XcdrVersion::Xcdr1
    };
    let dw_mask = DDS::OFFERED_INCOMPATIBLE_QOS_STATUS | DDS::OFFERED_DEADLINE_MISSED_STATUS;

    let mut writers = Vec::with_capacity(n);
    let mut typed_writers = Vec::with_capacity(n);

    for i in 0..n {
        let tn = &topic_names[i];
        let listener = Arc::new(WriterListener {
            topic_name: tn.clone(),
        });
        let Some(dw) = pub_.create_datawriter(&topics[i], &dw_qos, Some(listener), dw_mask) else {
            eprintln!("FAIL: create_datawriter returned None");
            return ExitCode::FAILURE;
        };
        typed_writers.push(ShapeTypeDataWriter::with_xcdr_version(
            dw.clone(),
            xcdr_version,
        ));
        writers.push(dw);
        println!("Create writer for topic: {} color: {}", tn, base_color);
    }

    let mut extra_payload = Vec::new();
    if opts.additional_payload > 0 {
        extra_payload.resize(opts.additional_payload, 0u8);
        if let Some(last) = extra_payload.last_mut() {
            *last = 0xff;
        }
    }

    let mut shape = ShapeType {
        color: base_color.to_string(),
        x: 0,
        y: 0,
        shapesize: if opts.shapesize == 0 {
            1
        } else {
            opts.shapesize
        },
        additional_payload_size: extra_payload,
    };

    let mut rng = Rng::new();
    let match_deadline = Instant::now() + Duration::from_secs(10);
    let mut printed_matched = false;
    let sc = if opts.coherent_sample_count > 0 {
        opts.coherent_sample_count
    } else {
        1
    };
    let use_coherent_gating = opts.coherent_access || opts.ordered_access;
    let write_period = Duration::from_millis(opts.write_period_ms);

    let mut iteration: i64 = 0;
    while !ALL_DONE.load(Ordering::SeqCst) {
        if opts.num_iterations >= 0 && iteration >= opts.num_iterations {
            break;
        }

        if !printed_matched {
            let mut status = DDS::PublicationMatchedStatus::default();
            let _ = writers[0].get_publication_matched_status(&mut status);
            if status.current_count > 0 {
                println!(
                    "on_publication_matched() topic: '{}'  type: 'ShapeType' : matched readers {} (change = 1)",
                    topic_names[0], status.current_count
                );
                printed_matched = true;
            } else if Instant::now() > match_deadline {
                return ExitCode::SUCCESS;
            }
        }

        if use_coherent_gating && !printed_matched {
            wait_interruptible(write_period);
            continue;
        }

        if use_coherent_gating {
            let _ = pub_.begin_coherent_changes();
            for ti in 0..n {
                for inst in 0..opts.num_instances {
                    shape.color = instance_color(base_color, inst);
                    for _ in 0..sc {
                        shape.x = rng.randrange(320);
                        shape.y = rng.randrange(240);
                        let rc = typed_writers[ti].write(&shape, DDS::HANDLE_NIL);
                        if rc != DDS::RETCODE_OK {
                            eprintln!("FAIL: DataWriter::write rc={}", rc);
                            return ExitCode::FAILURE;
                        }
                        if opts.print_writer_samples {
                            println!(
                                "{:<10} {:<10} {:03} {:03} [{}]",
                                topic_names[ti], shape.color, shape.x, shape.y, shape.shapesize
                            );
                        }
                        if opts.shapesize == 0 {
                            shape.shapesize += 1;
                            if opts.size_modulo > 0 && shape.shapesize > opts.size_modulo {
                                shape.shapesize = 1;
                            }
                        }
                    }
                }
            }
            let _ = pub_.end_coherent_changes();
        } else {
            shape.x = rng.randrange(320);
            shape.y = rng.randrange(240);
            for ti in 0..n {
                for inst in 0..opts.num_instances {
                    shape.color = instance_color(base_color, inst);
                    let rc = typed_writers[ti].write(&shape, DDS::HANDLE_NIL);
                    if rc != DDS::RETCODE_OK {
                        eprintln!("FAIL: DataWriter::write rc={}", rc);
                        return ExitCode::FAILURE;
                    }
                    if opts.print_writer_samples {
                        println!(
                            "{:<10} {:<10} {:03} {:03} [{}]",
                            topic_names[ti], shape.color, shape.x, shape.y, shape.shapesize
                        );
                    }
                }
            }
            if opts.shapesize == 0 {
                shape.shapesize += 1;
                if opts.size_modulo > 0 && shape.shapesize > opts.size_modulo {
                    shape.shapesize = 1;
                }
            }
        }

        iteration += 1;
        wait_interruptible(write_period);
    }

    if opts.num_iterations >= 0 {
        let do_dispose = opts.final_instance_state == Some('d');
        for ti in 0..n {
            for inst in 0..opts.num_instances {
                let key = ShapeType {
                    color: instance_color(base_color, inst),
                    ..Default::default()
                };
                let rc = if do_dispose {
                    typed_writers[ti].dispose(&key, DDS::HANDLE_NIL)
                } else {
                    typed_writers[ti].unregister(&key, DDS::HANDLE_NIL)
                };
                if rc != DDS::RETCODE_OK {
                    let op = if do_dispose {
                        "dispose"
                    } else {
                        "unregister_instance"
                    };
                    eprintln!("FAIL: {}() failed: {}", op, rc);
                    return ExitCode::FAILURE;
                }
            }
        }
        let ack_timeout = DDS::Duration_t { sec: 5, nanosec: 0 };
        for dw in &writers {
            let ack_rc = dw.wait_for_acknowledgments(&ack_timeout);
            if ack_rc != DDS::RETCODE_OK && ack_rc != DDS::RETCODE_TIMEOUT {
                eprintln!("FAIL: wait_for_acknowledgments() failed: {}", ack_rc);
                return ExitCode::FAILURE;
            }
        }
    }
    ExitCode::SUCCESS
}

fn process_sample(
    sample: &ShapeTypeSample,
    topic_name: &str,
    ih_cache: &mut HashMap<DDS::InstanceHandle_t, String>,
) -> Result<bool, String> {
    if !sample.valid_data {
        let color = if !sample.data.color.is_empty() {
            sample.data.color.as_str()
        } else {
            ih_cache
                .get(&sample.instance_handle)
                .map(|s| s.as_str())
                .unwrap_or("")
        };
        let disposed = sample.instance_state == DDS::NOT_ALIVE_DISPOSED_INSTANCE_STATE;
        let state_str = if disposed {
            "NOT_ALIVE_DISPOSED_INSTANCE_STATE"
        } else {
            "NOT_ALIVE_NO_WRITERS_INSTANCE_STATE"
        };
        println!("{:<10} {:<10} {}", topic_name, color, state_str);
        return Ok(false);
    }

    if let Some(cached) = ih_cache.get(&sample.instance_handle) {
        if cached != &sample.data.color {
            return Err(format!(
                "instance {} color changed from '{}' to '{}'",
                sample.instance_handle, cached, sample.data.color
            ));
        }
    }
    if !(0 <= sample.data.x
        && sample.data.x < 320
        && 0 <= sample.data.y
        && sample.data.y < 240
        && sample.data.shapesize >= 1)
    {
        return Err(format!(
            "sample out of bounds: x={} y={} shapesize={}",
            sample.data.x, sample.data.y, sample.data.shapesize
        ));
    }
    ih_cache.insert(sample.instance_handle, sample.data.color.clone());

    if let Some(&last_byte) = sample.data.additional_payload_size.last() {
        println!(
            "{:<10} {:<10} {:03} {:03} [{}] {{{}}}",
            topic_name,
            sample.data.color,
            sample.data.x,
            sample.data.y,
            sample.data.shapesize,
            last_byte
        );
    } else {
        println!(
            "{:<10} {:<10} {:03} {:03} [{}]",
            topic_name, sample.data.color, sample.data.x, sample.data.y, sample.data.shapesize
        );
    }
    Ok(true)
}

fn run_subscriber(dp: &DDS::DomainParticipant, base_topic: DDS::Topic, opts: &Options) -> ExitCode {
    let Some((topics, topic_names)) = create_topics(dp, base_topic, opts) else {
        eprintln!("FAIL: failed to create extra topics");
        return ExitCode::FAILURE;
    };
    let n = opts.num_topics;

    let effective_cft = opts
        .cft_expression
        .clone()
        .or_else(|| opts.color.as_ref().map(|c| format!("color = '{}'", c)));
    let cft = if let Some(ref expr) = effective_cft {
        let cft_name = format!("{}_cft", opts.topic_name);
        let Some(c) = dp.create_contentfilteredtopic(&cft_name, &topics[0], expr, &Vec::new())
        else {
            eprintln!("FAIL: create_contentfilteredtopic returned None");
            return ExitCode::FAILURE;
        };
        Some(c)
    } else {
        None
    };

    let mut sub_qos = DDS::SubscriberQos::default();
    sub_qos.presentation.access_scope = access_scope_kind(opts.access_scope);
    sub_qos.presentation.coherent_access = opts.coherent_access;
    sub_qos.presentation.ordered_access = opts.ordered_access;
    if let Some(ref p) = opts.partition {
        sub_qos.partition.name = vec![p.clone()];
    }

    let Some(sub) = dp.create_subscriber(&sub_qos, None, 0) else {
        eprintln!("FAIL: create_subscriber returned None");
        return ExitCode::FAILURE;
    };

    let dr_qos = match build_reader_qos(&sub, opts) {
        Ok(q) => q,
        Err(e) => {
            eprintln!("FAIL: {}", e);
            return ExitCode::FAILURE;
        }
    };
    let dr_mask = DDS::REQUESTED_INCOMPATIBLE_QOS_STATUS | DDS::REQUESTED_DEADLINE_MISSED_STATUS;

    let mut typed_readers = Vec::with_capacity(n);
    for i in 0..n {
        let tn = &topic_names[i];
        let listener = Arc::new(ReaderListener {
            topic_name: tn.clone(),
        });
        println!("Create reader for topic: {}", tn);
        let dr = if i == 0 {
            if let Some(ref c) = cft {
                sub.create_datareader(c, &dr_qos, Some(listener), dr_mask)
            } else {
                let Some(td) = dp.lookup_topicdescription(tn) else {
                    eprintln!("FAIL: lookup_topicdescription returned None for '{}'", tn);
                    return ExitCode::FAILURE;
                };
                sub.create_datareader(&td, &dr_qos, Some(listener), dr_mask)
            }
        } else {
            let Some(td) = dp.lookup_topicdescription(tn) else {
                eprintln!("FAIL: lookup_topicdescription returned None for '{}'", tn);
                return ExitCode::FAILURE;
            };
            sub.create_datareader(&td, &dr_qos, Some(listener), dr_mask)
        };
        let Some(dr) = dr else {
            eprintln!("FAIL: create_datareader returned None");
            return ExitCode::FAILURE;
        };
        typed_readers.push(ShapeTypeDataReader::new(dr));
    }

    let mut ih_cache: HashMap<DDS::InstanceHandle_t, String> = HashMap::new();
    let use_access = opts.coherent_access || opts.ordered_access;
    let read_period = Duration::from_millis(opts.read_period_ms);

    let mut iteration: i64 = 0;
    while !ALL_DONE.load(Ordering::SeqCst) {
        if opts.num_iterations >= 0 && iteration >= opts.num_iterations {
            break;
        }

        if use_access {
            if opts.coherent_access {
                println!("Reading coherent sets, iteration {}", iteration);
            }
            if opts.ordered_access {
                println!("Reading with ordered access, iteration {}", iteration);
            }
            let _ = sub.begin_access();
        }

        for ti in 0..n {
            let tn = &topic_names[ti];
            let reader = &typed_readers[ti];
            if opts.read_only {
                let mut samples = reader
                    .read_n(
                        MAX_SAMPLES_PER_READ,
                        DDS::NOT_READ_SAMPLE_STATE,
                        DDS::ANY_VIEW_STATE,
                        DDS::ANY_INSTANCE_STATE,
                    )
                    .unwrap_or_default();
                if !opts.take_read {
                    samples.sort_by_key(|s| s.instance_handle);
                }
                for sample in &samples {
                    if let Err(e) = process_sample(sample, tn, &mut ih_cache) {
                        eprintln!("FAIL: {}", e);
                        return ExitCode::FAILURE;
                    }
                }
            } else if opts.take_read {
                while let Ok(Some(sample)) = reader.take() {
                    if let Err(e) = process_sample(&sample, tn, &mut ih_cache) {
                        eprintln!("FAIL: {}", e);
                        return ExitCode::FAILURE;
                    }
                }
            } else {
                while let Ok(Some(sample)) = reader.take_next_instance(DDS::HANDLE_NIL) {
                    if let Err(e) = process_sample(&sample, tn, &mut ih_cache) {
                        eprintln!("FAIL: {}", e);
                        return ExitCode::FAILURE;
                    }
                }
            }
        }

        if use_access {
            let _ = sub.end_access();
        }

        iteration += 1;
        wait_interruptible(read_period);
    }

    ExitCode::SUCCESS
}

fn parse_args(args: &[String], opts: &mut Options) -> Result<(), ()> {
    let mut i = 0;
    while i < args.len() {
        let arg = args[i].as_str();
        match arg {
            "-P" => opts.publish = true,
            "-S" => opts.subscribe = true,
            "-b" => opts.best_effort = true,
            "-r" => opts.reliable = true,
            "-w" => opts.print_writer_samples = true,
            "-R" => opts.read_only = true,
            "--ordered" => opts.ordered_access = true,
            "--coherent" => opts.coherent_access = true,
            "--take-read" => opts.take_read = true,
            "-h" | "--help" => {
                println!("Usage: shape_main -P|-S [options]");
                std::process::exit(0);
            }
            "-d" => {
                i += 1;
                opts.domain_id = args.get(i).and_then(|s| s.parse().ok()).ok_or(())?;
            }
            "-k" => {
                i += 1;
                opts.history_depth = args.get(i).and_then(|s| s.parse().ok()).ok_or(())?;
            }
            "-f" | "--deadline" => {
                i += 1;
                opts.deadline_ms = args.get(i).and_then(|s| s.parse().ok()).ok_or(())?;
            }
            "-s" => {
                i += 1;
                opts.ownership_strength = args.get(i).and_then(|s| s.parse().ok()).ok_or(())?;
            }
            "-t" => {
                i += 1;
                opts.topic_name = args.get(i).ok_or(())?.clone();
            }
            "-c" => {
                i += 1;
                opts.color = Some(args.get(i).ok_or(())?.clone());
            }
            "-p" => {
                i += 1;
                opts.partition = Some(args.get(i).ok_or(())?.clone());
            }
            "-D" => {
                i += 1;
                let s = args.get(i).ok_or(())?;
                opts.durability = s.chars().next().unwrap_or('v');
            }
            "-x" => {
                i += 1;
                let v: i32 = args.get(i).and_then(|s| s.parse().ok()).ok_or(())?;
                opts.data_representation = if v == 2 { 2 } else { 1 };
            }
            "-z" => {
                i += 1;
                opts.shapesize = args.get(i).and_then(|s| s.parse().ok()).ok_or(())?;
            }
            "-n" | "--num-instances" => {
                i += 1;
                opts.num_instances = args.get(i).and_then(|s| s.parse().ok()).ok_or(())?;
            }
            "--write-period" => {
                i += 1;
                opts.write_period_ms = args.get(i).and_then(|s| s.parse().ok()).ok_or(())?;
            }
            "--read-period" => {
                i += 1;
                opts.read_period_ms = args.get(i).and_then(|s| s.parse().ok()).ok_or(())?;
            }
            "-i" | "--num-iterations" => {
                i += 1;
                opts.num_iterations = args.get(i).and_then(|s| s.parse().ok()).ok_or(())?;
            }
            "--additional-payload" | "--additional-payload-size" => {
                i += 1;
                opts.additional_payload = args.get(i).and_then(|s| s.parse().ok()).ok_or(())?;
            }
            "--size-modulo" => {
                i += 1;
                opts.size_modulo = args.get(i).and_then(|s| s.parse().ok()).ok_or(())?;
            }
            "--cft" => {
                i += 1;
                opts.cft_expression = Some(args.get(i).ok_or(())?.clone());
            }
            "--time-filter" => {
                i += 1;
                opts.time_filter_ms = args.get(i).and_then(|s| s.parse().ok()).ok_or(())?;
            }
            "--lifespan" => {
                i += 1;
                opts.lifespan_ms = args.get(i).and_then(|s| s.parse().ok()).ok_or(())?;
            }
            "--final-instance-state" => {
                i += 1;
                let s = args.get(i).ok_or(())?;
                opts.final_instance_state = s.chars().next();
            }
            "--access-scope" => {
                i += 1;
                let s = args.get(i).ok_or(())?;
                opts.access_scope = s.chars().next().unwrap_or('i');
            }
            "--num-topics" => {
                i += 1;
                opts.num_topics = args.get(i).and_then(|s| s.parse().ok()).ok_or(())?;
            }
            "--coherent-sample-count" => {
                i += 1;
                opts.coherent_sample_count = args.get(i).and_then(|s| s.parse().ok()).ok_or(())?;
            }
            "--periodic-announcement" => {
                i += 1;
                opts.periodic_announcement_ms =
                    args.get(i).and_then(|s| s.parse().ok()).ok_or(())?;
            }
            "--config" => {
                i += 1;
                opts.config_path = Some(args.get(i).ok_or(())?.clone());
            }
            "-Z" | "--datafrag-size" => {
                i += 1;
                let Some(val_str) = args.get(i) else {
                    return Err(());
                };
                match val_str.parse::<i64>() {
                    Ok(v) if (0..=65535).contains(&v) => opts.datafrag_size = v as u16,
                    _ => {
                        eprintln!(
                            "incorrect value for datafrag-size, must be a non-negative integer <= 65535"
                        );
                        return Err(());
                    }
                }
            }
            "--publisher-matches" | "--subscriber-matches" => {
                i += 1;
                if i >= args.len() {
                    return Err(());
                }
            }
            _ => {
                eprintln!("warning: unrecognised option: {}", arg);
            }
        }
        i += 1;
    }

    if opts.publish && opts.color.is_none() {
        opts.color = Some("BLUE".into());
    }
    Ok(())
}

fn main() -> ExitCode {
    install_signal_handlers();

    let args: Vec<String> = std::env::args().skip(1).collect();
    let mut opts = Options::default();
    if parse_args(&args, &mut opts).is_err() {
        eprintln!("argument error");
        return ExitCode::FAILURE;
    }
    if !opts.publish && !opts.subscribe {
        eprintln!("specify -P (publish) or -S (subscribe)");
        return ExitCode::FAILURE;
    }
    if opts.num_topics < 1 || opts.num_topics > MAX_TOPICS {
        eprintln!(
            "--num-topics must be between 1 and {} (got {})",
            MAX_TOPICS, opts.num_topics
        );
        return ExitCode::FAILURE;
    }

    if let Some(ref path) = opts.config_path {
        let cfg_rc = runtime::configure_from_file(path);
        if cfg_rc != DDS::RETCODE_OK {
            eprintln!("failed to load config file '{}' (rc={})", path, cfg_rc);
            return ExitCode::FAILURE;
        }
    }

    let Some(factory) = ext::DomainParticipantFactory::create() else {
        eprintln!("FAIL: DomainParticipantFactory::create() returned None");
        return ExitCode::FAILURE;
    };

    let dp_qos = DDS::DomainParticipantQos::default();
    let dp = if opts.datafrag_size > 0 || opts.periodic_announcement_ms > 0 {
        let mut cfg = ext::DomainParticipantConfig::default();
        if factory.get_default_participant_config(&mut cfg) != DDS::RETCODE_OK {
            eprintln!("FAIL: get_default_participant_config() failed");
            return ExitCode::FAILURE;
        }
        if opts.datafrag_size > 0 {
            cfg.rtps.fragment_size = opts.datafrag_size;
        }
        if opts.periodic_announcement_ms > 0 {
            cfg.participant.announcement_period_ms = opts.periodic_announcement_ms;
        }
        factory.create_participant_ex(opts.domain_id, &dp_qos, None, 0, &cfg)
    } else {
        factory.create_participant(opts.domain_id, &dp_qos, None, 0)
    };

    let Some(dp) = dp else {
        eprintln!("failed to create participant on domain {}", opts.domain_id);
        return ExitCode::FAILURE;
    };

    if ShapeTypeTypeSupport::register(&dp) != DDS::RETCODE_OK {
        eprintln!("FAIL: TypeSupport::register failed");
        return ExitCode::FAILURE;
    }

    let topic_qos = DDS::TopicQos::default();
    let Some(topic) = dp.create_topic(&opts.topic_name, "ShapeType", &topic_qos, None, 0) else {
        eprintln!("failed to create topic '{}'", opts.topic_name);
        return ExitCode::FAILURE;
    };
    println!("Create topic: {}", opts.topic_name);

    let rc = if opts.publish {
        run_publisher(&dp, topic, &opts)
    } else {
        run_subscriber(&dp, topic, &opts)
    };
    let _ = dp.delete_contained_entities();
    let _ = factory.delete_participant(&dp);
    let _ = factory.destroy();
    rc
}
