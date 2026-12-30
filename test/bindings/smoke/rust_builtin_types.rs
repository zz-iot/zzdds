//! Rust binding: the built-in types of DDS-XTypes 1.3 §7.6.5 and Annex E.
//!
//! Every participant has them registered; `zzdds::builtin_types` writes and
//! reads them, and its `*DataWriterOps` traits add Annex E's operations.

use std::thread;
use std::time::{Duration, Instant};

use zzdds::builtin_types::DDS::*;
use zzdds::{ext, runtime, DDS};

/// The next sample `take` returns within ten seconds.
fn take_within<T>(take: impl Fn() -> Option<runtime::Sample<T>>) -> runtime::Sample<T> {
    let deadline = Instant::now() + Duration::from_secs(10);
    while Instant::now() < deadline {
        if let Some(s) = take() {
            return s;
        }
        thread::sleep(Duration::from_millis(20));
    }
    panic!("no sample within ten seconds");
}

fn await_match(writer: &DDS::DataWriter) {
    let deadline = Instant::now() + Duration::from_secs(10);
    while Instant::now() < deadline {
        let mut st = DDS::PublicationMatchedStatus::default();
        assert_eq!(writer.get_publication_matched_status(&mut st), DDS::RETCODE_OK);
        if st.current_count > 0 {
            return;
        }
        thread::sleep(Duration::from_millis(20));
    }
    panic!("writer never matched");
}

fn ts(sec: i32) -> DDS::Time_t {
    DDS::Time_t { sec, nanosec: 0 }
}

fn main() {
    println!("Rust built-in types:");
    let domain_id: DDS::DomainId_t = std::env::var("ZZDDS_TEST_DOMAIN_BASE")
        .ok()
        .and_then(|v| v.parse().ok())
        .unwrap_or(43)
        + 3;
    let factory = ext::DomainParticipantFactory::create().expect("factory");
    let dp_qos = DDS::DomainParticipantQos::default();
    let dp_w = factory.create_participant(domain_id, &dp_qos, None, 0).expect("dp_w");
    let dp_r = factory.create_participant(domain_id, &dp_qos, None, 0).expect("dp_r");
    let pub_ = dp_w.create_publisher(&DDS::PublisherQos::default(), None, 0).expect("publisher");
    let sub = dp_r.create_subscriber(&DDS::SubscriberQos::default(), None, 0).expect("subscriber");

    let mut wq = DDS::DataWriterQos::default();
    assert_eq!(pub_.get_default_datawriter_qos(&mut wq), DDS::RETCODE_OK);
    wq.reliability.kind = DDS::ReliabilityQosPolicyKind::RELIABLE_RELIABILITY_QOS;
    wq.history.kind = DDS::HistoryQosPolicyKind::KEEP_ALL_HISTORY_QOS;
    let mut rq = DDS::DataReaderQos::default();
    assert_eq!(sub.get_default_datareader_qos(&mut rq), DDS::RETCODE_OK);
    rq.reliability.kind = DDS::ReliabilityQosPolicyKind::RELIABLE_RELIABILITY_QOS;
    rq.history.kind = DDS::HistoryQosPolicyKind::KEEP_ALL_HISTORY_QOS;

    // Topics of built-in types need no registration.
    let pair = |topic: &str, type_name: &str| {
        let topic_qos = DDS::TopicQos::default();
        let tw = dp_w.create_topic(topic, type_name, &topic_qos, None, 0).expect("writer topic");
        let tr = dp_r.create_topic(topic, type_name, &topic_qos, None, 0).expect("reader topic");
        let r = sub.create_datareader(&tr, &rq, None, 0).expect("reader");
        let w = pub_.create_datawriter(&tw, &wq, None, 0).expect("writer");
        await_match(&w);
        (w, r)
    };

    // DDS::String: the generated write, as Annex E adds nothing for it.
    {
        let (w, r) = pair("RsBuiltinString", "DDS::String");
        let (w, r) = (StringDataWriter::new(w), StringDataReader::new(r));
        assert_eq!(w.write(&String { value: "hello".into() }, DDS::HANDLE_NIL), DDS::RETCODE_OK);
        let s = take_within(|| r.take().expect("take"));
        assert!(s.valid_data);
        assert_eq!(s.data.value, "hello");
        println!("  DDS::String: OK");
    }

    // DDS::KeyedString and the keyed operations.
    {
        let (w, r) = pair("RsBuiltinKeyedString", "DDS::KeyedString");
        let (w, r) = (KeyedStringDataWriter::new(w), KeyedStringDataReader::new(r));
        let take = || take_within(|| r.take().expect("take"));
        let h = w.register_instance_w_key("k1");
        assert_ne!(h, DDS::HANDLE_NIL);
        assert_eq!(w.register_instance_w_key_w_timestamp("k1", ts(5)), h);
        assert_eq!(w.lookup_instance_w_key("k1"), h);
        assert_eq!(w.lookup_instance_w_key("absent"), DDS::HANDLE_NIL);
        let mut key = std::string::String::from("replaced");
        assert_eq!(w.get_key_value_w_key(&mut key, h), DDS::RETCODE_OK);
        assert_eq!(key, "k1");
        let mut untouched = std::string::String::from("kept");
        assert_ne!(w.get_key_value_w_key(&mut untouched, DDS::HANDLE_NIL), DDS::RETCODE_OK);
        assert_eq!(untouched, "kept");

        assert_eq!(w.write_string_w_key("k1", "v1", h), DDS::RETCODE_OK);
        let s = take();
        assert!(s.valid_data);
        assert_eq!((s.data.key.as_str(), s.data.value.as_str()), ("k1", "v1"));
        assert_eq!(
            w.write_string_w_key_w_timestamp("k1", "v2", DDS::HANDLE_NIL, DDS::Time_t { sec: 7, nanosec: 9 }),
            DDS::RETCODE_OK
        );
        let s = take();
        assert_eq!(s.data.value, "v2");
        assert_eq!((s.info.source_timestamp.sec, s.info.source_timestamp.nanosec), (7, 9));

        assert_eq!(w.dispose_w_key("k1"), DDS::RETCODE_OK);
        let s = take();
        assert!(!s.valid_data);
        assert_eq!(s.instance_state, DDS::NOT_ALIVE_DISPOSED_INSTANCE_STATE);
        assert_eq!(w.write_string_w_key("k2", "v", DDS::HANDLE_NIL), DDS::RETCODE_OK);
        take();
        assert_eq!(w.dispose_w_key_w_timestamp("k2", ts(8)), DDS::RETCODE_OK);
        let s = take();
        assert!(!s.valid_data);
        assert_eq!(s.info.source_timestamp.sec, 8);
        assert_eq!(w.write_string_w_key("k3", "v", DDS::HANDLE_NIL), DDS::RETCODE_OK);
        take();
        assert_eq!(w.unregister_instance_w_key("k3"), DDS::RETCODE_OK);
        assert!(!take().valid_data);
        assert_eq!(w.write_string_w_key("k4", "v", DDS::HANDLE_NIL), DDS::RETCODE_OK);
        take();
        assert_eq!(w.unregister_instance_w_key_w_timestamp("k4", ts(9)), DDS::RETCODE_OK);
        let s = take();
        assert!(!s.valid_data);
        assert_eq!(s.info.source_timestamp.sec, 9);
        println!("  DDS::KeyedString: OK");
    }

    // DDS::Bytes: write_w_bytes takes a window of the buffer.
    let data: Vec<u8> = (0..10).collect();
    {
        let (w, r) = pair("RsBuiltinBytes", "DDS::Bytes");
        let (w, r) = (BytesDataWriter::new(w), BytesDataReader::new(r));
        let take = || take_within(|| r.take().expect("take"));
        assert_eq!(w.write_w_bytes(&data, 2, 3, DDS::HANDLE_NIL), DDS::RETCODE_OK);
        assert_eq!(take().data.value, [2, 3, 4]);
        assert_eq!(w.write_w_bytes_w_timestamp(&data, 8, 2, DDS::HANDLE_NIL, ts(11)), DDS::RETCODE_OK);
        let s = take();
        assert_eq!(s.data.value, [8, 9]);
        assert_eq!(s.info.source_timestamp.sec, 11);
        assert_eq!(w.write_w_bytes(&data, 0, 0, DDS::HANDLE_NIL), DDS::RETCODE_OK);
        assert!(take().data.value.is_empty());
        for (offset, length) in [(-1, 1), (0, -1), (9, 2), (11, 0), (i32::MAX, i32::MAX)] {
            assert_eq!(
                w.write_w_bytes(&data, offset, length, DDS::HANDLE_NIL),
                DDS::RETCODE_BAD_PARAMETER,
                "write_w_bytes({offset}, {length})"
            );
        }
        println!("  DDS::Bytes: OK");
    }

    // DDS::KeyedBytes.
    {
        let (w, r) = pair("RsBuiltinKeyedBytes", "DDS::KeyedBytes");
        let (w, r) = (KeyedBytesDataWriter::new(w), KeyedBytesDataReader::new(r));
        let take = || take_within(|| r.take().expect("take"));
        assert_eq!(w.write_bytes_w_key("b1", &data, 4, 4, DDS::HANDLE_NIL), DDS::RETCODE_OK);
        let s = take();
        assert_eq!(s.data.key, "b1");
        assert_eq!(s.data.value, [4, 5, 6, 7]);
        assert_eq!(w.write_bytes_w_key_w_timestamp("b1", &data, 0, 1, DDS::HANDLE_NIL, ts(12)), DDS::RETCODE_OK);
        let s = take();
        assert_eq!(s.data.value, [0]);
        assert_eq!(s.info.source_timestamp.sec, 12);
        assert_eq!(w.write_bytes_w_key("b1", &data, 5, 6, DDS::HANDLE_NIL), DDS::RETCODE_BAD_PARAMETER);
        assert_ne!(w.lookup_instance_w_key("b1"), DDS::HANDLE_NIL);
        assert_eq!(w.dispose_w_key("b1"), DDS::RETCODE_OK);
        assert!(!take().valid_data);
        println!("  DDS::KeyedBytes: OK");
    }

    assert_eq!(dp_r.delete_contained_entities(), DDS::RETCODE_OK);
    assert_eq!(dp_w.delete_contained_entities(), DDS::RETCODE_OK);
    assert_eq!(factory.delete_participant(&dp_r), DDS::RETCODE_OK);
    assert_eq!(factory.delete_participant(&dp_w), DDS::RETCODE_OK);
    println!("Rust built-in types: PASS");
}
