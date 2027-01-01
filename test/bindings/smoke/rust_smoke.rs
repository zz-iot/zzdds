//! End-to-end Rust binding smoke test for zzdds.
//!
//! Exercises:
//! 0. C-vs-Rust sizeof/offsetof ABI layout probe for dcps.h, zzdds.h, zidl_allocator.h
//! 1. Real two-participant UDP discovery, DataReaderListenerEx on background thread,
//!    typed TypeSupport/DataWriter/DataReader wrappers, register/lookup/get_key_value
//! 2. WaitSet + GuardCondition leased attachments
//! 3. Zero-copy WriterLoanGuard (FixedOutput in-place serialization, failed publish retry)
//!    and RawLoanGuard (borrow-checked zero-copy payload slices, return_loan)
//! 4. >4 KiB key get_key_value + Blob key projection
//! 5. ContentFilteredTopic automatic reader-side filtering + cft_match_sample
//! 6. Panicking child listener through notify_datareaders -> RETCODE_ERROR
//! 7. Custom ZidlAllocator injection on stable Rust
//! 8. Clean teardown + handle retirement (ALREADY_DELETED)

use std::alloc::{alloc as rust_alloc, dealloc as rust_dealloc, Layout};
use std::ffi::c_void;
use std::mem::{offset_of, size_of};
use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
use std::sync::{Arc, Condvar, Mutex};
use std::thread;
use std::time::{Duration, Instant};

use zidl_cdr::{ByteOrder, CdrReader, CdrWriter, FilterFieldValue, XcdrVersion};
use zzdds::dcps::__zidl_ffi as dcps_ffi;
use zzdds::ext_gen::__zidl_ffi as ext_ffi;
use zzdds::{ext, runtime, DDS};

#[allow(dead_code)]
mod binding_smoke;
mod binding_smoke_zzdds;
use binding_smoke_zzdds::{
    BindingSmokeBigKey, BindingSmokeBigKeyDataWriter, BindingSmokeBigKeyTypeSupport,
    BindingSmokeBlob, BindingSmokeBlobDataWriter, BindingSmokeBlobTypeSupport, BindingSmokeInner,
    BindingSmokeMutable,
    BindingSmokeMutableDataReader, BindingSmokeMutableDataWriter, BindingSmokeMutableKeyless,
    BindingSmokeMutableKeylessDataReader, BindingSmokeMutableKeylessDataWriter,
    BindingSmokeMutableKeylessTypeSupport, BindingSmokeMutableTypeSupport, BindingSmokeNested,
    BindingSmokeNestedDataReader, BindingSmokeNestedDataWriter, BindingSmokeNestedTypeSupport,
    BindingSmokeStatus,
    BindingSmokeStatusDataReader, BindingSmokeStatusDataWriter, BindingSmokeStatusTypeSupport,
};

#[repr(C)]
#[derive(Default)]
struct RustLayoutInfo {
    sz_time: usize,
    off_time_nsec: usize,
    sz_duration: usize,
    sz_sample_info: usize,
    off_si_source_ts: usize,
    off_si_instance_handle: usize,
    off_si_valid_data: usize,
    sz_dw_qos: usize,
    off_dw_reliability: usize,
    off_dw_history: usize,
    off_dw_resource_limits: usize,
    sz_dr_qos: usize,
    off_dr_reliability: usize,
    off_dr_history: usize,
    sz_dp_qos: usize,
    sz_dr_listener: usize,
    off_drl_release: usize,
    off_drl_identity: usize,
    off_drl_retain: usize,
    sz_dr_listener_ex: usize,
    off_drlex_release: usize,
    sz_dp_config: usize,
    off_dpc_transport: usize,
    off_dpc_discovery: usize,
    sz_udp_config: usize,
    off_udp_present: usize,
    sz_zidl_allocator: usize,
    off_za_free: usize,
}

extern "C" {
    fn zzdds_rust_get_c_layout(out: *mut RustLayoutInfo);
}

fn check_c_abi_layout() {
    let mut c = RustLayoutInfo::default();
    unsafe { zzdds_rust_get_c_layout(&mut c); }

    assert_eq!(size_of::<dcps_ffi::C_DDS_Time_t>(), c.sz_time, "DDS_Time_t size");
    assert_eq!(offset_of!(dcps_ffi::C_DDS_Time_t, nanosec), c.off_time_nsec, "DDS_Time_t.nanosec");
    assert_eq!(size_of::<dcps_ffi::C_DDS_Duration_t>(), c.sz_duration, "DDS_Duration_t size");
    assert_eq!(size_of::<dcps_ffi::C_DDS_SampleInfo>(), c.sz_sample_info, "DDS_SampleInfo size");
    assert_eq!(offset_of!(dcps_ffi::C_DDS_SampleInfo, source_timestamp), c.off_si_source_ts);
    assert_eq!(offset_of!(dcps_ffi::C_DDS_SampleInfo, instance_handle), c.off_si_instance_handle);
    assert_eq!(offset_of!(dcps_ffi::C_DDS_SampleInfo, valid_data), c.off_si_valid_data);
    assert_eq!(size_of::<dcps_ffi::C_DDS_DataWriterQos>(), c.sz_dw_qos, "DDS_DataWriterQos size");
    assert_eq!(offset_of!(dcps_ffi::C_DDS_DataWriterQos, reliability), c.off_dw_reliability);
    assert_eq!(offset_of!(dcps_ffi::C_DDS_DataWriterQos, history), c.off_dw_history);
    assert_eq!(offset_of!(dcps_ffi::C_DDS_DataWriterQos, resource_limits), c.off_dw_resource_limits);
    assert_eq!(size_of::<dcps_ffi::C_DDS_DataReaderQos>(), c.sz_dr_qos, "DDS_DataReaderQos size");
    assert_eq!(offset_of!(dcps_ffi::C_DDS_DataReaderQos, reliability), c.off_dr_reliability);
    assert_eq!(offset_of!(dcps_ffi::C_DDS_DataReaderQos, history), c.off_dr_history);
    assert_eq!(size_of::<dcps_ffi::C_DDS_DomainParticipantQos>(), c.sz_dp_qos, "DDS_DomainParticipantQos size");
    assert_eq!(size_of::<dcps_ffi::C_DDS_DataReaderListener>(), c.sz_dr_listener, "DDS_DataReaderListener size");
    assert_eq!(offset_of!(dcps_ffi::C_DDS_DataReaderListener, release_listener_data), c.off_drl_release);
    assert_eq!(offset_of!(dcps_ffi::C_DDS_DataReaderListener, listener_identity), c.off_drl_identity);
    assert_eq!(offset_of!(dcps_ffi::C_DDS_DataReaderListener, retain_listener_data), c.off_drl_retain);
    assert_eq!(size_of::<ext_ffi::C_zzdds_DataReaderListenerEx>(), c.sz_dr_listener_ex, "zzdds_DataReaderListenerEx size");
    assert_eq!(offset_of!(ext_ffi::C_zzdds_DataReaderListenerEx, release_listener_data), c.off_drlex_release);
    assert_eq!(size_of::<ext_ffi::C_zzdds_DomainParticipantConfig>(), c.sz_dp_config, "zzdds_DomainParticipantConfig size");
    assert_eq!(offset_of!(ext_ffi::C_zzdds_DomainParticipantConfig, transport), c.off_dpc_transport);
    assert_eq!(offset_of!(ext_ffi::C_zzdds_DomainParticipantConfig, discovery), c.off_dpc_discovery);
    assert_eq!(size_of::<ext_ffi::C_zzdds_UdpConfig>(), c.sz_udp_config, "zzdds_UdpConfig size");
    assert_eq!(offset_of!(ext_ffi::C_zzdds_UdpConfig, _present), c.off_udp_present);
    assert_eq!(size_of::<runtime::ZidlAllocator>(), c.sz_zidl_allocator, "ZidlAllocator size");
    assert_eq!(offset_of!(runtime::ZidlAllocator, free), c.off_za_free);
    println!("  [0] C-vs-Rust dcps.h/zzdds.h/zidl_allocator.h ABI layout probe OK");
}

struct Event {
    flag: Mutex<bool>,
    cv: Condvar,
}

impl Event {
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

    fn clear(&self) {
        let mut g = self.flag.lock().unwrap();
        *g = false;
    }

    fn wait_timeout(&self, timeout: Duration) -> bool {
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

struct StatusListener {
    ready: Arc<Event>,
    data_ev: Arc<Event>,
    received: Arc<Mutex<Vec<BindingSmokeStatus>>>,
    cb_threads: Arc<Mutex<Vec<thread::ThreadId>>>,
}

impl ext::DataReaderListenerEx for StatusListener {
    fn on_reliable_writer_ready(&self, _writer_handle: DDS::InstanceHandle_t, is_ready: bool) {
        if is_ready {
            self.ready.set();
        }
    }

    fn on_data_available(&self, reader_arg: Option<DDS::DataReader>) {
        self.cb_threads.lock().unwrap().push(thread::current().id());
        let reader = reader_arg.expect("non-null reader in on_data_available");
        let tr = BindingSmokeStatusDataReader::new(reader);
        while let Ok(Some(s)) = tr.take() {
            if s.valid_data {
                self.received.lock().unwrap().push(s.data);
                self.data_ev.set();
            }
        }
    }
}

struct DiscoveryListener {
    called: Arc<Event>,
    first: Mutex<Option<(ext::DiscoveryStatus, bool)>>,
}

impl ext::DiscoveryStatusListener for DiscoveryListener {
    fn on_discovery_status(&self, participant: Option<DDS::DomainParticipant>, status: ext::DiscoveryStatus) {
        let mut first = self.first.lock().unwrap();
        if first.is_none() {
            *first = Some((status, participant.is_some()));
        }
        self.called.set();
    }
}

struct CftListener {
    ready: Arc<Event>,
    got: Arc<Event>,
    items: Arc<Mutex<Vec<BindingSmokeStatus>>>,
}

impl ext::DataReaderListenerEx for CftListener {
    fn on_reliable_writer_ready(&self, _writer_handle: DDS::InstanceHandle_t, is_ready: bool) {
        if is_ready {
            self.ready.set();
        }
    }

    fn on_data_available(&self, reader_arg: Option<DDS::DataReader>) {
        let reader = reader_arg.expect("non-null CFT reader");
        let tr = BindingSmokeStatusDataReader::new(reader);
        if let Ok(samples) = tr.take_n(
            16,
            DDS::ANY_SAMPLE_STATE,
            DDS::ANY_VIEW_STATE,
            DDS::ANY_INSTANCE_STATE,
        ) {
            for s in samples {
                if s.valid_data {
                    self.items.lock().unwrap().push(s.data);
                    self.got.set();
                }
            }
        }
    }
}

struct FailSubListener {
    notified: Arc<Event>,
    notify_rc: Arc<Mutex<DDS::ReturnCode_t>>,
}

impl DDS::SubscriberListener for FailSubListener {
    fn on_data_on_readers(&self, sub_arg: Option<DDS::Subscriber>) {
        if *self.notified.flag.lock().unwrap() {
            return;
        }
        if let Some(sub) = sub_arg {
            let rc = sub.notify_datareaders();
            *self.notify_rc.lock().unwrap() = rc;
            self.notified.set();
        }
    }
}

struct FailReaderListener {
    invoked: Arc<AtomicUsize>,
}

impl DDS::DataReaderListener for FailReaderListener {
    fn on_data_available(&self, _reader_arg: Option<DDS::DataReader>) {
        self.invoked.fetch_add(1, Ordering::SeqCst);
        panic!("intentional Rust child listener panic");
    }
}

// Counting ZidlAllocator backed by Rust's global allocator (stable Rust)
struct CountingAllocCtx {
    allocs: AtomicUsize,
    frees: AtomicUsize,
}

unsafe extern "C" fn counting_alloc(ctx: *mut c_void, len: usize, alignment: usize) -> *mut c_void {
    let c = &*(ctx as *const CountingAllocCtx);
    c.allocs.fetch_add(1, Ordering::Relaxed);
    let align = alignment.max(8);
    let size = len.max(1);
    let Ok(layout) = Layout::from_size_align(size, align) else {
        return std::ptr::null_mut();
    };
    rust_alloc(layout) as *mut c_void
}

unsafe extern "C" fn counting_resize(
    _ctx: *mut c_void,
    _ptr: *mut c_void,
    _old_len: usize,
    _new_len: usize,
    _alignment: usize,
) -> bool {
    false
}

unsafe extern "C" fn counting_free(ctx: *mut c_void, ptr: *mut c_void, len: usize, alignment: usize) {
    if ptr.is_null() {
        return;
    }
    let c = &*(ctx as *const CountingAllocCtx);
    c.frees.fetch_add(1, Ordering::Relaxed);
    let align = alignment.max(8);
    let size = len.max(1);
    if let Ok(layout) = Layout::from_size_align(size, align) {
        rust_dealloc(ptr as *mut u8, layout);
    }
}

/// The next valid sample `take` returns within ten seconds.
fn take_within<T>(mut take: impl FnMut() -> Option<runtime::Sample<T>>) -> T {
    let deadline = Instant::now() + Duration::from_secs(10);
    while Instant::now() < deadline {
        match take() {
            Some(s) if s.valid_data => return s.data,
            Some(_) => {}
            None => thread::sleep(Duration::from_millis(20)),
        }
    }
    panic!("no sample within ten seconds");
}

fn main() {
    println!("Rust zzdds binding smoke test:");
    check_c_abi_layout();

    let domain_id: DDS::DomainId_t = std::env::var("ZZDDS_TEST_DOMAIN_BASE")
        .ok()
        .and_then(|v| v.parse().ok())
        .unwrap_or(43);

    let factory = ext::DomainParticipantFactory::create().expect("factory create");
    let dp_qos = DDS::DomainParticipantQos::default();
    let dp_w = factory
        .create_participant(domain_id, &dp_qos, None, 0)
        .expect("dp_w");
    let dp_r = factory
        .create_participant(domain_id, &dp_qos, None, 0)
        .expect("dp_r");

    for dp in [&dp_w, &dp_r] {
        assert_eq!(BindingSmokeStatusTypeSupport::register(dp), DDS::RETCODE_OK);
        assert_eq!(BindingSmokeBlobTypeSupport::register(dp), DDS::RETCODE_OK);
        assert_eq!(BindingSmokeBigKeyTypeSupport::register(dp), DDS::RETCODE_OK);
        assert_eq!(BindingSmokeMutableTypeSupport::register(dp), DDS::RETCODE_OK);
        assert_eq!(BindingSmokeMutableKeylessTypeSupport::register(dp), DDS::RETCODE_OK);
        assert_eq!(BindingSmokeNestedTypeSupport::register(dp), DDS::RETCODE_OK);
    }
    // Type metadata reaches zzdds, which refuses bytes that don't parse.
    assert_eq!(
        runtime::register_type_metadata(&dp_w, "RsSmokeMetadata", &[1, 2, 3], &[4, 5, 6]),
        DDS::RETCODE_BAD_PARAMETER
    );
    // register also registered each type's metadata: other bytes now conflict.
    assert_eq!(
        runtime::register_type_metadata(&dp_w, "BindingSmokeStatus", &[0], &[0]),
        DDS::RETCODE_PRECONDITION_NOT_MET
    );

    // ── Discovery status & DiscoveryStatusListener (no broker) ───────────────
    {
        let zdp = runtime::as_zzdds_participant(&dp_w).expect("dp_w ext");
        let mut status = ext::DiscoveryStatus::default();
        assert_eq!(zdp.get_discovery_status(&mut status), DDS::RETCODE_OK);
        assert_eq!(status.phase, ext::DiscoveryPhase::DISCOVERY_DISABLED);
        let called = Event::new();
        let listener = Arc::new(DiscoveryListener {
            called: Arc::clone(&called),
            first: Mutex::new(None),
        });
        assert_eq!(zdp.set_discovery_listener(Some(listener.clone())), DDS::RETCODE_OK);
        assert!(called.wait_timeout(Duration::from_secs(20)), "discovery listener told the status");
        {
            let first = listener.first.lock().unwrap();
            let (seen, named) = first.as_ref().expect("first status");
            assert_eq!(seen.phase, ext::DiscoveryPhase::DISCOVERY_DISABLED);
            assert_eq!(seen.revision, 0);
            assert!(*named, "discovery listener named the participant");
        }
        let got = zdp.get_discovery_listener().expect("get_discovery_listener");
        assert_eq!(Arc::as_ptr(&got) as *const (), Arc::as_ptr(&listener) as *const ());
        drop(got);
        assert_eq!(zdp.set_discovery_listener(None), DDS::RETCODE_OK);
        assert!(zdp.get_discovery_listener().is_none());
        println!("  [0b] Discovery status & DiscoveryStatusListener OK");
    }

    let pub_qos = DDS::PublisherQos::default();
    let sub_qos = DDS::SubscriberQos::default();
    let topic_qos = DDS::TopicQos::default();
    let pub_ = dp_w.create_publisher(&pub_qos, None, 0).expect("publisher");
    let sub = dp_r.create_subscriber(&sub_qos, None, 0).expect("subscriber");

    // ── 1. Real discovery + listener upcall + typed write/take ────────────────
    let topic_w = dp_w
        .create_topic("RsSmokeStatus", "BindingSmokeStatus", &topic_qos, None, 0)
        .expect("topic_w");
    let topic_r = dp_r
        .create_topic("RsSmokeStatus", "BindingSmokeStatus", &topic_qos, None, 0)
        .expect("topic_r");

    let mut wq = DDS::DataWriterQos::default();
    assert_eq!(pub_.get_default_datawriter_qos(&mut wq), DDS::RETCODE_OK);
    wq.reliability.kind = DDS::ReliabilityQosPolicyKind::RELIABLE_RELIABILITY_QOS;
    wq.durability.kind = DDS::DurabilityQosPolicyKind::TRANSIENT_LOCAL_DURABILITY_QOS;

    let mut rq = DDS::DataReaderQos::default();
    assert_eq!(sub.get_default_datareader_qos(&mut rq), DDS::RETCODE_OK);
    rq.reliability.kind = DDS::ReliabilityQosPolicyKind::RELIABLE_RELIABILITY_QOS;
    rq.durability.kind = DDS::DurabilityQosPolicyKind::TRANSIENT_LOCAL_DURABILITY_QOS;

    let raw_writer = pub_.create_datawriter(&topic_w, &wq, None, 0).expect("raw_writer");
    let writer = BindingSmokeStatusDataWriter::new(raw_writer.clone());

    let ready_ev = Event::new();
    let data_ev = Event::new();
    let received = Arc::new(Mutex::new(Vec::new()));
    let cb_threads = Arc::new(Mutex::new(Vec::new()));
    let listener = Arc::new(StatusListener {
        ready: Arc::clone(&ready_ev),
        data_ev: Arc::clone(&data_ev),
        received: Arc::clone(&received),
        cb_threads: Arc::clone(&cb_threads),
    });

    let zd_sub = runtime::as_zzdds_subscriber(&sub).expect("as_zzdds_subscriber");
    let _raw_reader = zd_sub
        .create_datareader_ex(&topic_r, &rq, Some(listener), 0xFFFF_FFFF)
        .expect("create_datareader_ex");

    assert!(ready_ev.wait_timeout(Duration::from_secs(15)), "reader became reliable-ready");

    let sample = BindingSmokeStatus {
        id: 7,
        count: 42,
        label: "hello-rust".into(),
    };
    let ih = writer.register_instance(&sample);
    assert_ne!(ih, DDS::HANDLE_NIL, "register_instance non-nil");
    assert_eq!(writer.lookup_instance(&sample), ih, "lookup_instance matches");
    assert_eq!(writer.write(&sample, ih), DDS::RETCODE_OK, "writer.write OK");

    assert!(data_ev.wait_timeout(Duration::from_secs(10)), "on_data_available fired");
    {
        let got = received.lock().unwrap();
        assert_eq!(got.len(), 1);
        assert_eq!(got[0], sample);
    }
    assert_ne!(
        cb_threads.lock().unwrap()[0],
        thread::current().id(),
        "listener ran on background thread"
    );

    let mut kh = BindingSmokeStatus {
        id: 0,
        count: 999,
        label: "keep".into(),
    };
    assert_eq!(writer.get_key_value(&mut kh, ih), DDS::RETCODE_OK);
    assert_eq!(kh.id, 7);
    assert_eq!(kh.count, 999);
    assert_eq!(kh.label, "keep");
    println!("  [1] Real UDP discovery, DataReaderListenerEx & typed write/take OK");

    // ── 2. WaitSet + GuardCondition leased attachments ────────────────────────
    {
        let ws = DDS::WaitSet::create().expect("WaitSet::create");
        let guard = DDS::GuardCondition::create().expect("GuardCondition::create");
        assert_eq!(runtime::waitset_attach_condition(&ws, &guard), DDS::RETCODE_OK);
        let attached = runtime::waitset_get_conditions(&ws).expect("get_conditions");
        assert_eq!(attached.len(), 1);
        assert_eq!(attached[0].raw_handle(), guard.as_Condition().unwrap().raw_handle());

        let guard_clone = guard.clone();
        let triggered = Arc::new(AtomicBool::new(false));
        let trig2 = Arc::clone(&triggered);
        let th = thread::spawn(move || {
            thread::sleep(Duration::from_millis(50));
            let _ = guard_clone.set_trigger_value(true);
            trig2.store(true, Ordering::Release);
        });
        let active = runtime::waitset_wait(&ws, DDS::Duration_t { sec: 5, nanosec: 0 })
            .expect("waitset_wait");
        th.join().unwrap();
        assert!(triggered.load(Ordering::Acquire));
        assert_eq!(active.len(), 1);
        assert_eq!(active[0].raw_handle(), guard.as_Condition().unwrap().raw_handle());
        assert_eq!(ws.detach_condition(&guard), DDS::RETCODE_OK);
        assert_eq!(guard.destroy(), DDS::RETCODE_OK);
        assert_eq!(ws.destroy(), DDS::RETCODE_OK);
    }
    println!("  [2] WaitSet + GuardCondition leased attachments OK");

    // ── 3. Zero-copy WriterLoanGuard (FixedOutput) & RawLoanGuard ─────────────
    data_ev.clear();
    let sample2 = BindingSmokeStatus {
        id: 8,
        count: 100,
        label: "zero-copy-loan".into(),
    };
    // Exercise the companion trait directly for both encodings.
    for version in [XcdrVersion::Xcdr1, XcdrVersion::Xcdr2] {
        let payload = sample2.to_cdr(version, ByteOrder::Little).unwrap();
        let field = |name| <BindingSmokeStatus as runtime::TopicType>::get_field_from_cdr(&payload, name);
        assert_eq!(field("id").unwrap(), Some(FilterFieldValue::Uint(8)));
        assert_eq!(field("label").unwrap(), Some(FilterFieldValue::String(sample2.label.clone())));
        assert_eq!(field("missing").unwrap(), None);
        assert!(<BindingSmokeStatus as runtime::TopicType>::get_field_from_cdr(&payload[..1], "id").is_err());
        // Invalid UTF-8 is skippable for projection, but never for admission.
        let mut bad = payload.clone();
        let label = sample2.label.as_bytes();
        let pos = bad.windows(label.len()).position(|w| w == label).unwrap();
        bad[pos] = 0xff;
        type Status = BindingSmokeStatus;
        let project = <Status as runtime::TopicType>::GET_FIELDS_FROM_CDR.unwrap();
        let mut fields = ["label", "missing", "id", "count"]
            .map(|name| runtime::FilterField { name, value: None });
        project(&payload, &mut fields).unwrap();
        for f in &fields {
            assert_eq!(f.value, field(f.name).unwrap());
        }
        assert!(project(&bad, &mut fields).is_err());
        project(&bad, &mut fields[2..]).unwrap();
        assert_eq!(fields[2].value, Some(FilterFieldValue::Uint(8)));
        assert_eq!(fields[3].value, Some(FilterFieldValue::Uint(100)));
        assert_eq!(<Status as runtime::TopicType>::get_field_from_cdr(&bad, "id").unwrap(),
                   Some(FilterFieldValue::Uint(8)));
        assert!(<Status as runtime::TopicType>::get_field_from_cdr(&bad, "label").is_err());
        assert!(<Status as runtime::TopicType>::process_sample_from_cdr(&bad, false).is_err());
        let mut reader = CdrReader::from_bytes(&bad).unwrap();
        let keys = <Status as runtime::TopicType>::deserialize_keys_from_sample(&mut reader).unwrap();
        assert_eq!((keys.id, keys.count, keys.label.as_str()), (8, 0, ""));
    }
    let exact_len = sample2.cdr_size(XcdrVersion::Xcdr1, ByteOrder::Little).unwrap();
    let mut loan = runtime::loan_raw(&raw_writer, exact_len).expect("loan_raw");
    assert_eq!(loan.len(), exact_len);
    {
        let mut fw = CdrWriter::new_fixed(loan.payload_mut(), XcdrVersion::Xcdr1, ByteOrder::Little);
        fw.write_encap(BindingSmokeStatus::EXTENSIBILITY).unwrap();
        sample2.serialize(&mut fw).unwrap();
        assert_eq!(fw.len(), exact_len);
    }
    let kh2 = sample2.compute_key_hash().unwrap();
    // Invalid write kind should reject without consuming loan so retry succeeds!
    let (bad_rc, returned_loan) = loan
        .publish(Some(kh2), DDS::HANDLE_NIL, DDS::WriteKind::from_raw(99), runtime::TIME_INVALID)
        .expect_err("invalid kind rejected");
    assert_ne!(bad_rc, DDS::RETCODE_OK);
    let loan_retry = returned_loan.expect("unconsumed loan returned for retry");
    loan_retry
        .publish_alive(Some(kh2), DDS::HANDLE_NIL)
        .expect("retry publish_alive succeeded");

    assert!(data_ev.wait_timeout(Duration::from_secs(10)), "loaned sample arrived");
    {
        let got = received.lock().unwrap();
        assert_eq!(got.len(), 2);
        assert_eq!(got[1], sample2);
    }

    // Check both outcomes of a query on a second registered name.
    for dp in [&dp_w, &dp_r] {
        assert_eq!(
            BindingSmokeStatusTypeSupport::register_as(dp, "RsSmokeLoanStatus"),
            DDS::RETCODE_OK
        );
    }
    // RawLoanGuard direct zero-copy read
    let rl_topic_w = dp_w
        .create_topic("RsSmokeReaderLoan", "RsSmokeLoanStatus", &topic_qos, None, 0)
        .expect("rl_topic_w");
    let rl_topic_r = dp_r
        .create_topic("RsSmokeReaderLoan", "RsSmokeLoanStatus", &topic_qos, None, 0)
        .expect("rl_topic_r");
    let rl_w_raw = pub_.create_datawriter(&rl_topic_w, &wq, None, 0).expect("rl_w_raw");
    let rl_r_raw = sub.create_datareader(&rl_topic_r, &rq, None, 0).expect("rl_r_raw");
    let rl_w = BindingSmokeStatusDataWriter::new(rl_w_raw.clone());
    let rl_sample = BindingSmokeStatus {
        id: 77,
        count: 3,
        label: "loan-bounds".into(),
    };
    assert_eq!(rl_w.write(&rl_sample, DDS::HANDLE_NIL), DDS::RETCODE_OK);

    let query = |expr: &str| rl_r_raw.create_querycondition(
        DDS::ANY_SAMPLE_STATE, DDS::ANY_VIEW_STATE, DDS::ANY_INSTANCE_STATE,
        expr, &Vec::new(),
    ).expect("query");
    let yes = query("id = 77 AND label = 'loan-bounds' AND id > count");
    let no = query("id = 77 AND label = 'other'");
    for _ in 0..100 {
        if yes.get_trigger_value() { break; }
        thread::sleep(Duration::from_millis(50));
    }
    assert!(yes.get_trigger_value());
    assert!(!no.get_trigger_value());
    assert_eq!(rl_r_raw.delete_readcondition(&yes), DDS::RETCODE_OK);
    assert_eq!(rl_r_raw.delete_readcondition(&no), DDS::RETCODE_OK);

    let mut decoded_loan = None;
    for _ in 0..100 {
        if let Ok(rloan) = runtime::take_raw_loan(
            &rl_r_raw,
            DDS::HANDLE_NIL,
            None::<&DDS::ReadCondition>,
            DDS::ANY_SAMPLE_STATE,
            DDS::ANY_VIEW_STATE,
            DDS::ANY_INSTANCE_STATE,
            4,
            false,
            false,
        ) {
            if !rloan.is_empty() {
                assert!(rloan.payload(rloan.len()).is_none());
                assert!(rloan.key_hash(rloan.len()).is_none());
                assert!(rloan.info(rloan.len()).is_none());
                let slice = rloan.payload(0).unwrap();
                let mut reader = CdrReader::from_bytes(slice).unwrap();
                let v = BindingSmokeStatus::deserialize(&mut reader).unwrap();
                let info = rloan.info(0).unwrap();
                assert!(info.valid_data);
                assert_eq!(rloan.return_loan(), DDS::RETCODE_OK);
                decoded_loan = Some(v);
                break;
            }
            let _ = rloan.return_loan();
        }
        thread::sleep(Duration::from_millis(50));
    }
    assert_eq!(decoded_loan, Some(rl_sample));
    assert_eq!(pub_.delete_datawriter(&rl_w_raw), DDS::RETCODE_OK);
    assert_eq!(sub.delete_datareader(&rl_r_raw), DDS::RETCODE_OK);

    // Batch partial decode failure must preserve valid samples AND expose decode errors.
    {
        let dp_w_ext = runtime::as_zzdds_participant(&dp_w).expect("dp_w ext");
        let dp_r_ext = runtime::as_zzdds_participant(&dp_r).expect("dp_r ext");
        assert_eq!(dp_w_ext.register_type_support("UncheckedBatchStatus"), DDS::RETCODE_OK);
        assert_eq!(dp_r_ext.register_type_support("UncheckedBatchStatus"), DDS::RETCODE_OK);

        let b_topic_w = dp_w
            .create_topic("RsSmokePartialBatch", "UncheckedBatchStatus", &topic_qos, None, 0)
            .expect("b_topic_w");
        let b_topic_r = dp_r
            .create_topic("RsSmokePartialBatch", "UncheckedBatchStatus", &topic_qos, None, 0)
            .expect("b_topic_r");
        let mut b_wq = wq.clone();
        b_wq.history.kind = DDS::HistoryQosPolicyKind::KEEP_ALL_HISTORY_QOS;
        let mut b_rq = rq.clone();
        b_rq.history.kind = DDS::HistoryQosPolicyKind::KEEP_ALL_HISTORY_QOS;
        let b_w_raw = pub_.create_datawriter(&b_topic_w, &b_wq, None, 0).expect("b_w_raw");
        let b_r_raw = sub.create_datareader(&b_topic_r, &b_rq, None, 0).expect("b_r_raw");

        for _ in 0..100 {
            let mut st = DDS::PublicationMatchedStatus::default();
            if b_w_raw.get_publication_matched_status(&mut st) == DDS::RETCODE_OK && st.current_count >= 1 {
                break;
            }
            thread::sleep(Duration::from_millis(50));
        }

        let good = BindingSmokeStatus {
            id: 501,
            count: 9,
            label: "valid-in-batch".into(),
        };
        let good_cdr = {
            let mut cw = CdrWriter::new(XcdrVersion::Xcdr1, ByteOrder::Little);
            cw.write_encap(BindingSmokeStatus::EXTENSIBILITY).unwrap();
            good.serialize(&mut cw).unwrap();
            cw.into_bytes()
        };
        let good_kh = good.compute_key_hash().unwrap();
        let bad_kh = [0xEEu8; 16];
        // Valid encapsulation header followed by a truncated payload (impossible to decode).
        let bad_cdr = [0x00u8, 0x01, 0x00, 0x00, 0x7F];
        assert_eq!(
            runtime::write_raw(
                &b_w_raw,
                Some(good_kh),
                DDS::HANDLE_NIL,
                &good_cdr,
                DDS::WriteKind::ALIVE_WRITE_KIND,
                runtime::TIME_INVALID,
            ),
            DDS::RETCODE_OK
        );
        assert_eq!(
            runtime::write_raw(
                &b_w_raw,
                Some(bad_kh),
                DDS::HANDLE_NIL,
                &bad_cdr,
                DDS::WriteKind::ALIVE_WRITE_KIND,
                runtime::TIME_INVALID,
            ),
            DDS::RETCODE_OK
        );

        let mut queued = 0usize;
        for _ in 0..100 {
            if let Ok(peek) = runtime::take_raw_loan(
                &b_r_raw,
                DDS::HANDLE_NIL,
                None::<&DDS::ReadCondition>,
                DDS::ANY_SAMPLE_STATE,
                DDS::ANY_VIEW_STATE,
                DDS::ANY_INSTANCE_STATE,
                10,
                false,
                true,
            ) {
                queued = peek.len();
                let _ = peek.return_loan();
                if queued >= 2 {
                    break;
                }
            }
            thread::sleep(Duration::from_millis(50));
        }
        assert_eq!(queued, 2, "expected both valid and malformed raw samples to arrive");

        let b_reader = BindingSmokeStatusDataReader::new(b_r_raw.clone());
        match b_reader.take_n(10, DDS::ANY_SAMPLE_STATE, DDS::ANY_VIEW_STATE, DDS::ANY_INSTANCE_STATE) {
            Err(runtime::BatchReadError::PartialDecode { samples, failures }) => {
                assert_eq!(samples.len(), 1);
                assert_eq!(samples[0].data, good);
                assert_eq!(failures.len(), 1);
                assert_eq!(failures[0].index, 1);
            }
            other => panic!("expected PartialDecode with 1 valid sample and 1 failure, got {:?}", other),
        }

        assert_eq!(pub_.delete_datawriter(&b_w_raw), DDS::RETCODE_OK);
        assert_eq!(sub.delete_datareader(&b_r_raw), DDS::RETCODE_OK);
    }
    println!("  [3] Zero-copy WriterLoanGuard & RawLoanGuard OK");

    // Registrations are immutable: an identical repeat is accepted, another
    // type under the same name is refused.
    assert_eq!(
        BindingSmokeStatusTypeSupport::register_as(&dp_w, "RsSmokeCheckedOnly"),
        DDS::RETCODE_OK
    );
    assert_eq!(
        BindingSmokeStatusTypeSupport::register_as(&dp_w, "RsSmokeCheckedOnly"),
        DDS::RETCODE_OK
    );
    assert_ne!(
        BindingSmokeBlobTypeSupport::register_as(&dp_w, "RsSmokeCheckedOnly"),
        DDS::RETCODE_OK
    );
    assert_eq!(
        runtime::register_type_metadata(&dp_w, "RsSmokeCheckedOnly", &[0], &[0]),
        DDS::RETCODE_PRECONDITION_NOT_MET
    );

    // ── 4. Big key (>4 KiB) + Blob key projection ─────────────────────────────
    let big_topic = dp_w
        .create_topic("RsSmokeBigKey", "BindingSmokeBigKey", &topic_qos, None, 0)
        .expect("big_topic");
    let big_w_raw = pub_.create_datawriter(&big_topic, &wq, None, 0).expect("big_w_raw");
    let big_w = BindingSmokeBigKeyDataWriter::new(big_w_raw);
    let big_name: String = "k".repeat(5000);
    let big_val = BindingSmokeBigKey {
        name: big_name.clone(),
        value: 123,
    };
    let big_h = big_w.register_instance(&big_val);
    assert_ne!(big_h, DDS::HANDLE_NIL);
    let mut big_out = BindingSmokeBigKey {
        name: String::new(),
        value: 777,
    };
    assert_eq!(big_w.get_key_value(&mut big_out, big_h), DDS::RETCODE_OK);
    assert_eq!(big_out.name, big_name);
    assert_eq!(big_out.value, 777);

    let blob_topic = dp_w
        .create_topic("RsSmokeBlob", "BindingSmokeBlob", &topic_qos, None, 0)
        .expect("blob_topic");
    let blob_w_raw = pub_.create_datawriter(&blob_topic, &wq, None, 0).expect("blob_w_raw");
    let blob_w = BindingSmokeBlobDataWriter::new(blob_w_raw);
    let blob_data: Vec<u8> = (0u8..=255).cycle().take(256 * 64).collect();
    let blob = BindingSmokeBlob {
        id: 55,
        data: blob_data,
    };
    let payload = blob.to_cdr(XcdrVersion::Xcdr2, ByteOrder::Big).unwrap();
    let mut reader = CdrReader::from_bytes(&payload).unwrap();
    let keys = <BindingSmokeBlob as runtime::TopicType>::deserialize_keys_from_sample(&mut reader).unwrap();
    assert_eq!(keys.id, blob.id);
    assert!(keys.data.is_empty());
    let project = <BindingSmokeBlob as runtime::TopicType>::GET_FIELDS_FROM_CDR.unwrap();
    let mut fields = ["data", "id"].map(|name| runtime::FilterField { name, value: None });
    project(&payload, &mut fields).unwrap();
    assert_eq!(fields[0].value, None);
    assert_eq!(fields[1].value, Some(FilterFieldValue::Uint(55)));
    assert_eq!(blob_w.write(&blob, DDS::HANDLE_NIL), DDS::RETCODE_OK);
    let blob_h = blob_w.lookup_instance(&blob);
    assert_ne!(blob_h, DDS::HANDLE_NIL);
    let mut blob_out = BindingSmokeBlob {
        id: 0,
        data: b"keep".to_vec(),
    };
    assert_eq!(blob_w.get_key_value(&mut blob_out, blob_h), DDS::RETCODE_OK);
    assert_eq!(blob_out.id, 55);
    assert_eq!(blob_out.data, b"keep");
    println!("  [4] >4 KiB key get_key_value & Blob key projection OK");

    // ── 4b. Mutable topics: PL_CDR in XCDR1, PL_CDR2 in XCDR2 ─────────────────
    // XTypes 1.3 §7.4.1.2, §7.4.3.5.3: in samples, in the key-only form that
    // register_instance sends, and in the key a written instance keeps.
    let mutable_names = [("RsSmokeMutable", "BindingSmokeMutable"), ("RsSmokeMutableKeyless", "BindingSmokeMutableKeyless")];
    let [(m_tw, m_r), (k_tw, k_r)] = mutable_names.map(|(name, type_name)| {
        let tw = dp_w.create_topic(name, type_name, &topic_qos, None, 0).expect("mutable topic_w");
        let tr = dp_r.create_topic(name, type_name, &topic_qos, None, 0).expect("mutable topic_r");
        (tw, sub.create_datareader(&tr, &rq, None, 0).expect("mutable reader"))
    });
    let m_reader = BindingSmokeMutableDataReader::new(m_r);
    let k_reader = BindingSmokeMutableKeylessDataReader::new(k_r);
    for (version, encap, empty) in [
        (XcdrVersion::Xcdr1, 0x03u8, [0x00u8, 0x03, 0x00, 0x00, 0x02, 0x7f, 0x00, 0x00]),
        (XcdrVersion::Xcdr2, 0x0b, [0x00, 0x0b, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00]),
    ] {
        // Writers whose DATA_REPRESENTATION is this version alone: the
        // wrappers write what they offer.
        let mut v_wq = wq.clone();
        let offer = if version == XcdrVersion::Xcdr2 { DDS::XCDR2_DATA_REPRESENTATION } else { DDS::XCDR_DATA_REPRESENTATION };
        v_wq.data_representation.value = vec![offer];
        let m_w = pub_.create_datawriter(&m_tw, &v_wq, None, 0).expect("mutable writer");
        assert_eq!(m_w.get_data_representation(), offer);
        let writer = BindingSmokeMutableDataWriter::new(m_w.clone());
        assert_eq!(writer.xcdr_version(), version);
        let key = BindingSmokeMutable { id: 20 + encap as u32, label: String::new() };
        let h = writer.register_instance(&key);
        assert_ne!(h, DDS::HANDLE_NIL);
        let (kept, key_only) = runtime::get_key_value_writer_raw(&m_w, h).expect("mutable key");
        assert!(key_only && kept[1] == encap, "mutable key-only encapsulation {kept:02x?}");
        if version == XcdrVersion::Xcdr1 {
            assert_eq!(&kept[kept.len() - 4..], &[0x02, 0x7f, 0x00, 0x00], "XCDR1 key ends with PID_LIST_END");
        }
        let sample = BindingSmokeMutable { id: 30 + encap as u32, label: format!("mutable-{encap:02x}") };
        assert_eq!(writer.write(&sample, DDS::HANDLE_NIL), DDS::RETCODE_OK);
        let got = take_within(|| m_reader.take().expect("mutable take"));
        assert_eq!((got.id, got.label.as_str()), (sample.id, sample.label.as_str()));
        let mut holder = BindingSmokeMutable { id: 0, label: "kept".into() };
        assert_eq!(writer.get_key_value(&mut holder, writer.lookup_instance(&sample)), DDS::RETCODE_OK);
        assert_eq!((holder.id, holder.label.as_str()), (sample.id, "kept"));

        // A keyless writer's one instance keeps its first key: a writer each.
        let k_w = pub_.create_datawriter(&k_tw, &v_wq, None, 0).expect("keyless writer");
        let keyless = BindingSmokeMutableKeylessDataWriter::new(k_w.clone());
        assert_eq!(keyless.xcdr_version(), version);
        let h = keyless.register_instance(&BindingSmokeMutableKeyless::default());
        assert_ne!(h, DDS::HANDLE_NIL);
        assert_eq!(runtime::get_key_value_writer_raw(&k_w, h).expect("keyless key"), (empty.to_vec(), true));
        assert_eq!(keyless.write(&BindingSmokeMutableKeyless { count: encap as u32 }, DDS::HANDLE_NIL), DDS::RETCODE_OK);
        assert_eq!(take_within(|| k_reader.take().expect("keyless take")).count, encap as u32);
    }
    println!("  mutable topics, XCDR1 and XCDR2: OK");

    // A ContentFilteredTopic on a nested member: generated getters don't
    // reach it, so the reader's participant reads it through the type's
    // TypeObjects.
    {
        let tw = dp_w.create_topic("RsSmokeNested", "BindingSmokeNested", &topic_qos, None, 0).expect("nested topic_w");
        let tr = dp_r.create_topic("RsSmokeNested", "BindingSmokeNested", &topic_qos, None, 0).expect("nested topic_r");
        let cft = dp_r
            .create_contentfilteredtopic("RsSmokeNestedCft", &tr, "inner.x = 7", &Vec::new())
            .expect("nested cft");
        let reader = BindingSmokeNestedDataReader::new(sub.create_datareader(&cft, &rq, None, 0).expect("nested reader"));
        let writer = BindingSmokeNestedDataWriter::new(pub_.create_datawriter(&tw, &wq, None, 0).expect("nested writer"));
        for (id, x, tag) in [(1u32, 8i32, "out"), (2, 7, "in")] {
            let sample = BindingSmokeNested { id, inner: BindingSmokeInner { x, tag: tag.into() } };
            assert_eq!(writer.write(&sample, DDS::HANDLE_NIL), DDS::RETCODE_OK);
        }
        let got = take_within(|| reader.take().expect("nested take"));
        assert_eq!((got.id, got.inner.x, got.inner.tag.as_str()), (2, 7, "in"));
        assert!(reader.take().expect("nested take").is_none(), "the nested filter passed nothing else");
    }
    println!("  ContentFilteredTopic on a nested member: OK");

    // ── 5. ContentFilteredTopic automatic filtering + cft_match_sample ────────
    let cft = dp_r
        .create_contentfilteredtopic("RsSmokeCft", &topic_r, "id > 50 AND label = 'passes-filter'", &Vec::new())
        .expect("cft");
    let cft_ready = Event::new();
    let cft_got = Event::new();
    let cft_items = Arc::new(Mutex::new(Vec::new()));
    let cft_listener = Arc::new(CftListener {
        ready: Arc::clone(&cft_ready),
        got: Arc::clone(&cft_got),
        items: Arc::clone(&cft_items),
    });
    let _cft_reader = zd_sub
        .create_datareader_ex(&cft, &rq, Some(cft_listener), 0xFFFF_FFFF)
        .expect("cft_reader");
    assert!(cft_ready.wait_timeout(Duration::from_secs(15)), "CFT reader ready");

    assert_eq!(
        writer.write(
            &BindingSmokeStatus { id: 98, count: 2, label: "wrong-label".into() },
            DDS::HANDLE_NIL,
        ),
        DDS::RETCODE_OK
    );
    assert_eq!(
        writer.write(
            &BindingSmokeStatus {
                id: 10,
                count: 1,
                label: "filtered-out".into()
            },
            DDS::HANDLE_NIL
        ),
        DDS::RETCODE_OK
    );
    assert_eq!(
        writer.write(
            &BindingSmokeStatus {
                id: 99,
                count: 2,
                label: "passes-filter".into()
            },
            DDS::HANDLE_NIL
        ),
        DDS::RETCODE_OK
    );
    assert!(cft_got.wait_timeout(Duration::from_secs(10)), "CFT matching sample arrived");
    {
        let items = cft_items.lock().unwrap();
        assert!(items.iter().all(|s| s.id > 50 && s.label == "passes-filter"), "CFT leaked non-matching sample: {:?}", *items);
        assert!(items.iter().any(|s| s.id == 99 && s.label == "passes-filter"));
    }

    assert!(runtime::cft_match_sample(&cft, |f| {
        match f {
            "id" => Some(FilterFieldValue::Int(100)),
            "label" => Some(FilterFieldValue::String("passes-filter".into())),
            _ => None,
        }
    }));
    assert!(!runtime::cft_match_sample(&cft, |f| {
        if f == "id" { Some(FilterFieldValue::Int(5)) } else { None }
    }));
    let cft_str = dp_r
        .create_contentfilteredtopic("RsSmokeCftStr", &topic_r, "a = b", &Vec::new())
        .expect("cft_str");
    assert!(runtime::cft_match_sample(&cft_str, |f| {
        if f == "a" || f == "b" {
            Some(FilterFieldValue::String("match-dyn".into()))
        } else {
            None
        }
    }));
    assert!(!runtime::cft_match_sample(&cft_str, |f| {
        if f == "a" {
            Some(FilterFieldValue::String("left".into()))
        } else {
            Some(FilterFieldValue::String("right".into()))
        }
    }));
    let cft_types = dp_r
        .create_contentfilteredtopic(
            "RsSmokeCftTypes",
            &topic_r,
            "u = 18446744073709551615 AND f32 = 3.14159 AND ld > 1.0 AND w = 'café😀'",
            &Vec::new(),
        )
        .expect("cft_types");
    let one_plus_eps = zidl_cdr::Float128::from_bits((0x3fff_0000_0000_0000u128 << 64) | 1);
    let exact_one = zidl_cdr::Float128::from_bits(0x3fff_0000_0000_0000u128 << 64);
    assert!(runtime::cft_match_sample(&cft_types, |f| match f {
        "u" => Some(FilterFieldValue::Uint(u64::MAX)),
        "f32" => Some(FilterFieldValue::Float32(3.14159f32)),
        "ld" => Some(FilterFieldValue::Float128(one_plus_eps)),
        "w" => Some(FilterFieldValue::String("café😀".into())),
        _ => None,
    }));
    assert!(!runtime::cft_match_sample(&cft_types, |f| match f {
        "u" => Some(FilterFieldValue::Uint(u64::MAX)),
        "f32" => Some(FilterFieldValue::Float32(3.14159f32)),
        "ld" => Some(FilterFieldValue::Float128(exact_one)),
        "w" => Some(FilterFieldValue::String("café😀".into())),
        _ => None,
    }));
    println!("  [5] ContentFilteredTopic automatic filtering & cft_match_sample OK");

    // ── 6. Panicking child listener through notify_datareaders ────────────────
    let fc_w_topic = dp_w
        .create_topic("RsSmokeFailChild", "BindingSmokeStatus", &topic_qos, None, 0)
        .expect("fc_w_topic");
    let fc_r_topic = dp_r
        .create_topic("RsSmokeFailChild", "BindingSmokeStatus", &topic_qos, None, 0)
        .expect("fc_r_topic");
    let fc_w_raw = pub_.create_datawriter(&fc_w_topic, &wq, None, 0).expect("fc_w_raw");
    let fc_w = BindingSmokeStatusDataWriter::new(fc_w_raw);
    assert_eq!(
        fc_w.write(
            &BindingSmokeStatus {
                id: 11,
                count: 1,
                label: "fail".into()
            },
            DDS::HANDLE_NIL
        ),
        DDS::RETCODE_OK
    );

    let notified = Event::new();
    let notify_rc = Arc::new(Mutex::new(-1));
    let invoked = Arc::new(AtomicUsize::new(0));
    let fc_sub = dp_r
        .create_subscriber(
            &sub_qos,
            Some(Arc::new(FailSubListener {
                notified: Arc::clone(&notified),
                notify_rc: Arc::clone(&notify_rc),
            })),
            DDS::DATA_ON_READERS_STATUS,
        )
        .expect("fc_sub");
    let _fc_reader = fc_sub
        .create_datareader(
            &fc_r_topic,
            &rq,
            Some(Arc::new(FailReaderListener {
                invoked: Arc::clone(&invoked),
            })),
            DDS::DATA_AVAILABLE_STATUS,
        )
        .expect("fc_reader");
    assert!(notified.wait_timeout(Duration::from_secs(15)), "on_data_on_readers fired");
    assert!(invoked.load(Ordering::SeqCst) >= 1, "panicking child listener invoked");
    assert_eq!(*notify_rc.lock().unwrap(), DDS::RETCODE_ERROR);
    println!("  [6] Panicking child listener via notify_datareaders -> RETCODE_ERROR OK");

    // ── 7. Custom ZidlAllocator injection on stable Rust ──────────────────────
    {
        let ctx = Box::new(CountingAllocCtx {
            allocs: AtomicUsize::new(0),
            frees: AtomicUsize::new(0),
        });
        let zalloc = runtime::ZidlAllocator {
            ctx: (&*ctx as *const CountingAllocCtx) as *mut c_void,
            alloc: Some(counting_alloc),
            resize: Some(counting_resize),
            free: Some(counting_free),
        };
        let custom_fac = unsafe { runtime::create_factory_with_allocator(&zalloc) }
            .expect("create_factory_with_allocator");
        let custom_dp = custom_fac
            .create_participant(domain_id + 1, &dp_qos, None, 0)
            .expect("custom allocator participant");
        assert_eq!(custom_fac.delete_participant(&custom_dp), DDS::RETCODE_OK);
        assert_eq!(custom_fac.destroy(), DDS::RETCODE_OK);
        assert!(ctx.allocs.load(Ordering::Relaxed) > 0, "custom allocator saw allocations");
        assert!(ctx.frees.load(Ordering::Relaxed) > 0, "custom allocator saw frees");
    }
    println!("  [7] Custom ZidlAllocator factory bootstrap OK");

    // ── 8. Clean teardown + handle retirement ─────────────────────────────────
    assert_eq!(dp_r.delete_contained_entities(), DDS::RETCODE_OK);
    assert_eq!(dp_w.delete_contained_entities(), DDS::RETCODE_OK);
    assert!(raw_writer.is_retired());
    assert_eq!(raw_writer.enable(), DDS::RETCODE_ALREADY_DELETED);
    assert_eq!(writer.take_error_check(&raw_writer), DDS::RETCODE_ALREADY_DELETED);
    assert_eq!(factory.delete_participant(&dp_r), DDS::RETCODE_OK);
    assert_eq!(factory.delete_participant(&dp_w), DDS::RETCODE_OK);
    assert_eq!(factory.destroy(), DDS::RETCODE_OK);
    assert_eq!(factory.destroy(), DDS::RETCODE_ALREADY_DELETED);
    println!("  [8] Clean teardown & handle retirement OK");

    println!("All Rust zzdds binding smoke checks passed!");
}

trait RetiredWriteCheck {
    fn take_error_check(&self, w: &DDS::DataWriter) -> DDS::ReturnCode_t;
}

impl RetiredWriteCheck for BindingSmokeStatusDataWriter {
    fn take_error_check(&self, w: &DDS::DataWriter) -> DDS::ReturnCode_t {
        let tr = BindingSmokeStatusDataReader::new(DDS::DataReader::nil());
        assert_eq!(tr.take(), Err(runtime::ReadError::Dds(DDS::RETCODE_ALREADY_DELETED)));
        w.enable()
    }
}
