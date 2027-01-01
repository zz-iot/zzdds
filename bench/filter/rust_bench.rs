//! Filter benchmarks (docs/design/dynamic-data.md, section 6), from Rust: the
//! generated getter against the type's TypeObjects, over samples with a
//! small and a large member skipped before the target, matching and rejected
//! by the filter's first comparison. Each run also checks that the TypeObject
//! path calls no generated getter. `--quick` runs few iterations, for the
//! checks alone. Run by `zig build bench-filter -Drust-binding=true`.

#![allow(non_snake_case)]

use std::sync::atomic::{AtomicUsize, Ordering};
use std::time::Instant;

use zidl_cdr::{ByteOrder, CdrOutput, CdrReader, CdrWriter, Extensibility, FilterFieldValue, XcdrVersion};
use zzdds::runtime::{self, CdrFilter, FieldAccess, FieldProjection, FilterField, TopicType};
use zzdds::{ext, DDS};

#[allow(dead_code)]
mod bench_filter;
#[allow(dead_code)]
mod bench_filter_zzdds;
use bench_filter_zzdds::BenchFilter::{Large, Small};

const LARGE_SKIP: usize = 4096;
const EXPRESSION: &str = "a = 1 AND target = 7";

/// Calls of the generated getters, which the TypeObject path must not make.
static GENERATED_CALLS: AtomicUsize = AtomicUsize::new(0);

fn check(cond: bool, msg: &str) {
    if !cond {
        eprintln!("bench-filter rust: check failed: {msg}");
        std::process::exit(1);
    }
}

/// `T`'s generated support, its getters counted.
#[derive(Default)]
struct Counted<T: TopicType>(T);

fn counted_gets<T: TopicType>(payload: &[u8], fields: &mut [FilterField<'_>]) -> zidl_cdr::Result<()> {
    GENERATED_CALLS.fetch_add(1, Ordering::Relaxed);
    (T::GET_FIELDS_FROM_CDR.expect("a batch getter"))(payload, fields)
}

impl<T: TopicType> TopicType for Counted<T> {
    const TYPE_NAME: &'static str = T::TYPE_NAME;
    const HAS_KEY: bool = T::HAS_KEY;
    const EXTENSIBILITY: Extensibility = T::EXTENSIBILITY;
    const GET_FIELDS_FROM_CDR: Option<FieldProjection> = match T::GET_FIELDS_FROM_CDR {
        Some(_) => Some(counted_gets::<T>),
        None => None,
    };
    fn serialize<O: CdrOutput>(&self, w: &mut CdrWriter<O>) -> zidl_cdr::Result<()> {
        self.0.serialize(w)
    }
    fn deserialize(r: &mut CdrReader<'_>) -> zidl_cdr::Result<Self> {
        T::deserialize(r).map(Counted)
    }
    fn serialize_key<O: CdrOutput>(&self, w: &mut CdrWriter<O>) -> zidl_cdr::Result<()> {
        self.0.serialize_key(w)
    }
    fn deserialize_key(r: &mut CdrReader<'_>) -> zidl_cdr::Result<Self> {
        T::deserialize_key(r).map(Counted)
    }
    fn copy_key_fields_from(&mut self, other: &Self) {
        self.0.copy_key_fields_from(&other.0)
    }
    fn compute_key_hash(&self) -> zidl_cdr::Result<[u8; 16]> {
        self.0.compute_key_hash()
    }
    fn project_key_from_cdr(payload: &[u8]) -> zidl_cdr::Result<Vec<u8>> {
        T::project_key_from_cdr(payload)
    }
    fn process_sample_from_cdr(payload: &[u8], key_only: bool) -> zidl_cdr::Result<[u8; 16]> {
        T::process_sample_from_cdr(payload, key_only)
    }
    fn get_field_from_cdr(payload: &[u8], field_name: &str) -> zidl_cdr::Result<Option<FilterFieldValue>> {
        GENERATED_CALLS.fetch_add(1, Ordering::Relaxed);
        T::get_field_from_cdr(payload, field_name)
    }
}

fn register<T: TopicType>(dp: &DDS::DomainParticipant, name: &str, ti: &[u8], to: &[u8], access: FieldAccess) {
    check(runtime::register_type_support::<T>(dp, name) == DDS::RETCODE_OK, &format!("register {name}"));
    check(runtime::register_type_metadata(dp, name, ti, to) == DDS::RETCODE_OK, &format!("register metadata of {name}"));
    check(runtime::set_type_field_access(dp, name, access) == DDS::RETCODE_OK, &format!("set field access of {name}"));
}

fn cdr_filter(dp: &DDS::DomainParticipant, name: &str, topic: &str) -> CdrFilter {
    let qos = DDS::TopicQos::default();
    let t = dp.create_topic(topic, name, &qos, None, 0).expect("topic");
    let cft = dp
        .create_contentfilteredtopic(&format!("{topic}Cft"), &t, EXPRESSION, &Vec::new())
        .expect("ContentFilteredTopic");
    CdrFilter::new(&cft).expect("filter")
}

fn encode<T: TopicType>(v: &T) -> Vec<u8> {
    let mut w = CdrWriter::new(XcdrVersion::Xcdr2, ByteOrder::Little);
    w.write_encap(T::EXTENSIBILITY).unwrap();
    v.serialize(&mut w).unwrap();
    w.into_bytes()
}

/// Median nanoseconds per match of `rounds` rounds of `iters`, after one
/// untimed round.
fn time_filter(f: &CdrFilter, payload: &[u8], expect: bool, rounds: usize, iters: usize) -> f64 {
    for _ in 0..iters {
        std::hint::black_box(f.matches(payload));
    }
    let mut per = Vec::with_capacity(rounds);
    for _ in 0..rounds {
        let t0 = Instant::now();
        let passed = (0..iters).filter(|_| f.matches(std::hint::black_box(payload))).count();
        per.push(t0.elapsed().as_nanos() as f64 / iters as f64);
        check(passed == if expect { iters } else { 0 }, "the filter's result");
    }
    per.sort_by(|a, b| a.partial_cmp(b).unwrap());
    per[rounds / 2]
}

fn main() {
    let quick = std::env::args().any(|a| a == "--quick");
    let (rounds, iters) = if quick { (3, 20) } else { (15, 20000) };
    let domain: DDS::DomainId_t = std::env::var("ZZDDS_TEST_DOMAIN_BASE")
        .ok()
        .and_then(|v| v.parse().ok())
        .unwrap_or(99);

    let factory = ext::DomainParticipantFactory::create().expect("factory");
    let dp = factory
        .create_participant(domain, &DDS::DomainParticipantQos::default(), None, 0)
        .expect("participant");

    let blob = vec![0x5au8; LARGE_SKIP];
    let payloads = [
        encode(&Small { a: 1, filler: 2, target: 7 }),
        encode(&Small { a: 2, filler: 2, target: 7 }),
        encode(&Large { a: 1, filler: blob.clone(), target: 7 }),
        encode(&Large { a: 2, filler: blob, target: 7 }),
    ];
    let labels = ["small skip, match", "small skip, early reject", "large skip, match", "large skip, early reject"];
    let accesses = [FieldAccess::Generated, FieldAccess::Dynamic];

    // Timed registrations, one of each type for each access; and counted
    // ones, whose counting stays out of the timings. These are left at auto,
    // which for types registered from Rust is the TypeObjects.
    let mut filters: Vec<Vec<CdrFilter>> = Vec::new();
    for (t, (type_name, ti, to)) in [
        ("BenchFilter::Small", Small::TYPE_INFORMATION, Small::TYPE_OBJECTS),
        ("BenchFilter::Large", Large::TYPE_INFORMATION, Large::TYPE_OBJECTS),
    ]
    .into_iter()
    .enumerate()
    {
        let mut row = Vec::new();
        for (a, access) in accesses.into_iter().enumerate() {
            let name = format!("{type_name}/{a}");
            if t == 0 {
                register::<Small>(&dp, &name, ti, to, access);
            } else {
                register::<Large>(&dp, &name, ti, to, access);
            }
            row.push(cdr_filter(&dp, &name, &format!("BenchFilter{t}{a}")));
        }
        let name = format!("{type_name}/counted");
        if t == 0 {
            register::<Counted<Small>>(&dp, &name, ti, to, FieldAccess::Auto);
        } else {
            register::<Counted<Large>>(&dp, &name, ti, to, FieldAccess::Auto);
        }
        row.push(cdr_filter(&dp, &name, &format!("BenchFilter{t}Counted")));
        filters.push(row);
    }

    let mut view_wins = 0;
    for (c, payload) in payloads.iter().enumerate() {
        let (t, expect) = (c / 2, c % 2 == 0);
        let ns: Vec<f64> = (0..2).map(|a| time_filter(&filters[t][a], payload, expect, rounds, iters)).collect();
        GENERATED_CALLS.store(0, Ordering::Relaxed);
        check(filters[t][2].matches(payload) == expect, "the counted filter's result");
        check(
            GENERATED_CALLS.load(Ordering::Relaxed) == 0,
            &format!("the TypeObject path called a generated getter ({})", labels[c]),
        );
        if ns[1] < ns[0] {
            view_wins += 1;
        }
        println!("bench-filter rust: {:<26} generated {:8.1} ns  dynamic {:8.1} ns", labels[c], ns[0], ns[1]);
    }
    println!(
        "bench-filter rust: the view is faster in {view_wins} of 4 cases: auto {}{}",
        if view_wins == 4 { "reads through the view" } else { "keeps the generated getter" },
        if quick { " (quick run: timings not meaningful)" } else { "" },
    );

    // The wrappers' edges.
    check(
        runtime::set_type_field_access(&dp, "Unregistered", FieldAccess::Auto) == DDS::RETCODE_BAD_PARAMETER,
        "the access of an unregistered type",
    );
    check(
        runtime::set_type_field_access(&dp, "Bad\0Name", FieldAccess::Auto) == DDS::RETCODE_BAD_PARAMETER,
        "the access of a name with a NUL",
    );
    check(
        runtime::set_type_field_access(&dp, "BenchFilter::Small/0", FieldAccess::Dynamic) == DDS::RETCODE_PRECONDITION_NOT_MET,
        "the access of a type in use",
    );

    drop(filters);
    check(dp.delete_contained_entities() == DDS::RETCODE_OK, "delete_contained_entities");
    check(factory.delete_participant(&dp) == DDS::RETCODE_OK, "delete_participant");
}
