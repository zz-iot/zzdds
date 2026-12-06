//! Rust language binding for Zenzen DDS (`zzdds`).
//!
//! - [`DDS`]: OMG DDS DCPS entities, QoS, listeners, status types, and constants.
//! - [`ext`]: Zenzen DDS vendor extensions (`DomainParticipantFactory`, `DomainParticipantConfig`,
//!   `ExecutionRuntime`, `DataReaderListenerEx`, `DataWriterListenerEx`, etc.).
//! - [`runtime`]: Typed topic wrappers (`TopicType`, `TypedDataWriter`, `TypedDataReader`),
//!   zero-copy borrow-checked loans (`RawLoanGuard`, `WriterLoanGuard`), WaitSet leased
//!   attachments, ContentFilteredTopic matching, extension narrowing, and `ZidlAllocator`.

#![allow(non_snake_case)]

pub mod dcps;
#[doc(hidden)]
pub mod ext_gen;
pub mod runtime;

pub use dcps::DDS;
pub use ext_gen::zzdds as ext;
