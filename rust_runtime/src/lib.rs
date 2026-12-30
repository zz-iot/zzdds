//! Rust language binding for Zenzen DDS (`zzdds`).
//!
//! - [`DDS`]: OMG DDS DCPS entities, QoS, listeners, status types, and constants.
//! - [`ext`]: Zenzen DDS vendor extensions (`DomainParticipantFactory`, `DomainParticipantConfig`,
//!   `ExecutionRuntime`, `DataReaderListenerEx`, `DataWriterListenerEx`, etc.).
//! - [`runtime`]: Typed topic wrappers (`TopicType`, `TypedDataWriter`, `TypedDataReader`),
//!   zero-copy borrow-checked loans (`RawLoanGuard`, `WriterLoanGuard`), WaitSet leased
//!   attachments, ContentFilteredTopic matching, extension narrowing, and `ZidlAllocator`.
//! - [`builtin_types`]: the built-in types of DDS-XTypes 1.3 §7.6.5, with Annex E's writer
//!   operations.

#![allow(non_snake_case)]

// Generated companions name the crate as `::zzdds`, as they do in users' crates.
extern crate self as zzdds;

pub mod builtin_types;
pub mod dcps;
#[doc(hidden)]
pub mod ext_gen;
pub mod runtime;

pub use dcps::DDS;
pub use ext_gen::zzdds as ext;
