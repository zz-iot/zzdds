//! Zenzen DDS — Zig-native OMG DDS v1.4 implementation.
//!
//! Public API surface. Import this module to use Zenzen DDS:
//!
//!   const zzdds = @import("zzdds");
//!
//! See CLAUDE.md for architecture overview and implementation status.

const std = @import("std");
const builtin = @import("builtin");

/// Override logFn so tests can suppress expected warnings via std.testing.log_level.
/// std.log.logEnabled is comptime; only a runtime logFn gate can suppress output
/// per-test. Library users who provide their own std_options override this entirely.
pub const std_options: std.Options = .{
    .logFn = logFn,
    // libzzdds is embedded in runtimes such as ASan that may already own the
    // calling thread's alternate signal stack.  Replacing that stack from a
    // shared library breaks the host runtime's thread-teardown bookkeeping.
    .signal_stack_size = null,
};

fn logFn(
    comptime level: std.log.Level,
    comptime scope: @EnumLiteral(),
    comptime format: []const u8,
    args: anytype,
) void {
    if (@backingInt(level) > @backingInt(std.testing.log_level)) return;
    std.log.defaultLog(level, scope, format, args);
}

pub const transport = @import("transport/interface.zig");
pub const udp_transport = @import("transport/udp.zig");
pub const tcp_transport = @import("transport/tcp.zig");
pub const shmem_transport = @import("transport/shmem/transport.zig");
pub const composite_transport = @import("transport/composite.zig");
pub const mock_transport = @import("transport/mock.zig");
pub const memory_transport = @import("transport/memory.zig");
pub const lossy_transport = @import("transport/lossy.zig");
pub const monitor_polling = @import("transport/monitor/polling.zig");
pub const discovery = @import("discovery/interface.zig");
/// zidl-generated PL_CDR codec for SPDP/SEDP discovery data (idl/rtps_discovery.idl).
pub const disc_wire = @import("zzdds_disc_generated");
/// Canonical codec and binding support, shared with generated modules.
pub const zidl_cdr = @import("zidl_cdr");
pub const zidl_bindings = @import("zidl_bindings");
pub const spdp_discovery = @import("discovery/spdp.zig");
pub const sedp_discovery = @import("discovery/sedp.zig");
pub const disc_qos_adapter = @import("discovery/qos_adapter.zig");
pub const wlp_discovery = @import("discovery/wlp.zig");
pub const type_lookup_discovery = @import("discovery/type_lookup.zig");
/// DDS-XTypes type metadata: registration and the TypeLookup wire format.
pub const xtypes = @import("xtypes/root.zig");
pub const combined_discovery = @import("discovery/combined.zig");
pub const direct_discovery = @import("discovery/direct.zig");
/// Broker discovery, for tests that run a broker beside a participant.
pub const broker = struct {
    pub const service = @import("broker/service.zig");
    pub const wire = @import("broker/wire.zig");
    pub const introduction = @import("broker/introduction.zig");
    pub const server_admission = @import("broker/server_admission.zig");
    pub const bootstrap_rtps = @import("broker/bootstrap_rtps.zig");
    pub const bootstrap_driver = @import("broker/bootstrap_driver.zig");
    pub const established = @import("broker/established.zig");
    pub const origin_record = @import("broker/origin_record.zig");
    pub const inventory = @import("broker/inventory.zig");
    pub const origin_store = @import("broker/origin_store.zig");
    pub const origin_upload = @import("broker/origin_upload.zig");
    pub const view_feed = @import("broker/view_feed.zig");
    pub const view_stage = @import("broker/view_stage.zig");
    pub const participant_client = @import("broker/participant_client.zig");
    pub const discovery_status = @import("broker/discovery_status.zig");
};
pub const protocol = @import("protocol/interface.zig");
pub const security = @import("security/interface.zig");
pub const noop_security = @import("security/noop.zig");
pub const intraprocess = @import("delivery/intraprocess.zig");
pub const toml = @import("config/toml.zig");
pub const config = @import("config/schema.zig");
pub const generated_config = @import("config/generated.zig");
pub const resolve_config = @import("config/resolve.zig");
pub const process_config = @import("config/process.zig");
pub const factory = @import("factory.zig");
pub const rtps = @import("rtps/root.zig");
pub const dcps = @import("dcps/root.zig");
pub const runtime = @import("runtime/root.zig");
pub const c_abi = @import("c_abi/root.zig");

// Force c_abi files to be compiled into the binary so their pub export
// functions appear in libzzdds.  A pub const alias is not enough — Zig only
// emits code for an imported file if it is reachable from a comptime block
// or a runtime code path.
comptime {
    if (builtin.os.tag != .freestanding) {
        _ = c_abi.typesupport;
        _ = c_abi.bootstrap;
        _ = c_abi.extensions;
        _ = c_abi.allocator_adapter;
        // A ThreadSanitizer libzzdds compiles the codec's C ABI in itself rather
        // than linking the separately built archive (see build.zig).
        if (@import("build_options").cdr_exports_in_library) _ = @import("zidl_cdr_exports");
    }
}
/// What zidl's generated code needs from zzdds: the C exports get it from
/// `exportCAbi`, and the generated Zig statics and constructors
/// (`DDS.DomainParticipantFactory.get_instance()`, `DDS.WaitSet.create(...)`)
/// from here, through the "zzdds_provider" import (see build.zig's gen_dcps).
pub const zidl_provider = c_abi.extensions.CAbiProvider;

/// Re-export the generated DDS type definitions so generated code can do
///   const _zzdds = @import("zzdds");
///   const DDS = _zzdds.DDS;
pub const DDS = @import("zzdds_generated").DDS;
pub const ZZDDS = @import("zzdds_ext_generated").zzdds;
pub const DomainParticipantFactory = factory.DomainParticipantFactory;
pub const createFactory = factory.createFactory;
pub const createFactoryWithAllocator = factory.createFactoryWithAllocator;

/// Module-level raw operations called by zidl-generated typed wrappers.
pub const raw_ops = @import("raw_ops.zig");
/// Opt-in experimental loaded/static provider management and immutable registration.
pub const typesupport = if (@import("build_options").typesupport_library) @import("typesupport.zig") else struct {};
/// Shared OMG-aligned endpoint QoS model, single-base profile inheritance,
/// and DDS QoS conversion (reused by resource authoring, zzest, and future
/// OMG DDS-XML/JSON importers).
pub const qos_profiles = @import("resources/qos_profiles.zig");
/// The DDS-XTypes built-in types (§7.6.5): `DDS.String`, `DDS.KeyedString`,
/// `DDS.Bytes` and `DDS.KeyedBytes`, with their typed DataWriters and
/// DataReaders. Every participant registers them as it is created. Empty
/// with -Dbuiltin-types=false.
pub const builtin_types = if (@import("build_options").builtin_types) @import("zzdds_builtin_generated") else struct {};
/// Opt-in experimental owned resource plans and native entity construction.
pub const resources = if (@import("build_options").resource_construction) @import("resources/root.zig") else struct {};

// Flat re-exports from raw_ops so callers can write _zzdds.writeRaw(...) directly.
pub const writerUsesXcdr2 = raw_ops.writerUsesXcdr2;
pub const WriteKind = raw_ops.WriteKind;
pub const OwnedRawSample = raw_ops.OwnedRawSample;
pub const writeRaw = raw_ops.writeRaw;
pub const writeRawWithTimestamp = raw_ops.writeRawWithTimestamp;
pub const WriteLoan = raw_ops.WriteLoan;
pub const WriteLoanError = raw_ops.WriteLoanError;
pub const loanRaw = raw_ops.loanRaw;
pub const publishLoanRaw = raw_ops.publishLoanRaw;
pub const publishLoanRawWithTimestamp = raw_ops.publishLoanRawWithTimestamp;
pub const returnLoanRaw = raw_ops.returnLoanRaw;
pub const registerInstanceRaw = raw_ops.registerInstanceRaw;
pub const GetKeyValueError = raw_ops.GetKeyValueError;
pub const getKeyValueWriter = raw_ops.getKeyValueWriter;
pub const KeyValue = raw_ops.KeyValue;
pub const KeyProjection = @import("dcps/key_value.zig").KeyProjection;
pub const lookupInstanceWriter = raw_ops.lookupInstanceWriter;
pub const takeRaw = raw_ops.takeRaw;
pub const readNextSampleRaw = raw_ops.readNextSampleRaw;
pub const takeNextInstanceRaw = raw_ops.takeNextInstanceRaw;
pub const readNextInstanceRaw = raw_ops.readNextInstanceRaw;
pub const takeFilteredRaw = raw_ops.takeFilteredRaw;
pub const readFilteredRaw = raw_ops.readFilteredRaw;
pub const takeWithQueryConditionRaw = raw_ops.takeWithQueryConditionRaw;
pub const takeWithReadConditionRaw = raw_ops.takeWithReadConditionRaw;
pub const readWithReadConditionRaw = raw_ops.readWithReadConditionRaw;
pub const takeNextInstanceWithReadConditionRaw = raw_ops.takeNextInstanceWithReadConditionRaw;
pub const readNextInstanceWithReadConditionRaw = raw_ops.readNextInstanceWithReadConditionRaw;
pub const getKeyValueReader = raw_ops.getKeyValueReader;
pub const lookupInstanceReader = raw_ops.lookupInstanceReader;
pub const registerTypeSupport = raw_ops.registerTypeSupport;
pub const registerTypeMetadata = raw_ops.registerTypeMetadata;
pub const asZzddsDataWriter = raw_ops.asZzddsDataWriter;
pub const asZzddsDataReader = raw_ops.asZzddsDataReader;
pub const asZzddsTopic = raw_ops.asZzddsTopic;
pub const asZzddsDomainParticipant = raw_ops.asZzddsDomainParticipant;
pub const asZzddsPublisher = raw_ops.asZzddsPublisher;
pub const asZzddsSubscriber = raw_ops.asZzddsSubscriber;
pub const asZzddsContentFilteredTopic = raw_ops.asZzddsContentFilteredTopic;
pub const createWaitSet = raw_ops.createWaitSet;
pub const createGuardCondition = raw_ops.createGuardCondition;

pub const util = struct {
    pub const time = @import("util/time.zig");
    pub const guid_gen = @import("util/guid_gen.zig");
    pub const sock = @import("util/sock.zig");
    pub const mutex = @import("util/mutex.zig");
    pub const condvar = @import("util/condvar.zig");
    pub const listener_box = @import("util/listener_box.zig");
    pub const listener_identity = @import("util/listener_identity.zig");
    pub const wide_value = @import("util/wide_value.zig");
};

test {
    std.testing.log_level = .err;

    _ = @import("config/schema.zig");
    _ = @import("config/generated.zig");
    _ = @import("config/toml.zig");
    _ = @import("config/resolve.zig");
    _ = @import("config/process.zig");
    _ = @import("resources/qos_profiles.zig");
    _ = @import("factory.zig");
    _ = @import("xtypes/root.zig");
    _ = @import("discovery/type_lookup.zig");
    _ = @import("runtime/core.zig");
    _ = @import("transport/interface.zig");
    _ = @import("transport/channel_table.zig");
    _ = @import("transport/udp.zig");
    _ = @import("transport/tcp.zig");
    _ = @import("transport/mock.zig");
    _ = @import("transport/memory.zig");
    _ = @import("transport/lossy.zig");
    _ = @import("transport/queued_receive.zig");
    _ = @import("transport/ingress_budget.zig");
    _ = @import("transport/monitor/polling.zig");
    _ = @import("transport/shmem/platform.zig");
    _ = @import("transport/shmem/inbox.zig");
    _ = @import("transport/shmem/segment.zig");
    _ = @import("transport/shmem/payloads.zig");
    _ = @import("transport/shmem/transport.zig");
    _ = @import("transport/composite.zig");
    _ = @import("discovery/interface.zig");
    _ = @import("discovery/builtin_endpoint.zig");
    _ = @import("broker/wire.zig");
    _ = @import("broker/introduction.zig");
    _ = @import("broker/client_admission.zig");
    _ = @import("broker/server_admission.zig");
    _ = @import("broker/bootstrap_rtps.zig");
    _ = @import("broker/bootstrap_driver.zig");
    _ = @import("broker/established.zig");
    _ = @import("broker/origin_record.zig");
    _ = @import("broker/inventory.zig");
    _ = @import("broker/origin_store.zig");
    _ = @import("broker/origin_upload.zig");
    _ = @import("broker/view_feed.zig");
    _ = @import("broker/freshness.zig");
    _ = @import("broker/view_stage.zig");
    _ = @import("broker/participant_client.zig");
    _ = @import("broker/discovery_status.zig");
    _ = @import("security/interface.zig");
    _ = @import("security/noop.zig");
    _ = @import("rtps/guid.zig");
    _ = @import("rtps/locator.zig");
    _ = @import("rtps/sequence_number.zig");
    _ = @import("rtps/message/header.zig");
    _ = @import("rtps/message/submessage.zig");
    _ = @import("rtps/message/parser.zig");
    _ = @import("rtps/message/builder.zig");
    _ = @import("rtps/history.zig");
    _ = @import("rtps/payload.zig");
    _ = @import("rtps/writer_sm.zig");
    _ = @import("rtps/reader_sm.zig");
    _ = @import("rtps/reassembly.zig");
    _ = @import("rtps/unmatched_cache.zig");
    _ = @import("util/time.zig");
    _ = @import("util/guid_gen.zig");
    _ = @import("util/debug_gpa.zig");
    _ = @import("util/sock.zig");
    _ = @import("util/mutex.zig");
    _ = @import("util/listener_box.zig");
    _ = @import("util/listener_identity.zig");
    _ = @import("util/entity_quiesce.zig");
    _ = @import("util/drain_queue.zig");
    _ = @import("dcps/qos_match.zig");
    _ = @import("dcps/builtin_topic_data.zig");
    _ = @import("dcps/incompat_policies.zig");
    _ = @import("dcps/nil.zig");
    _ = @import("dcps/topic.zig");
    _ = @import("dcps/waitset.zig");
    _ = @import("dcps/handle_registry.zig");
    _ = @import("dcps/writer.zig");
    _ = @import("dcps/reader.zig");
    _ = @import("dcps/publisher.zig");
    _ = @import("dcps/subscriber.zig");
    _ = @import("dcps/participant.zig");
    _ = @import("dcps/factory.zig");
    _ = @import("dcps/listener_lane.zig");
    _ = @import("rtps/protocol_adapters.zig");
    _ = @import("discovery/spdp.zig");
    _ = @import("discovery/sedp.zig");
    _ = @import("discovery/origin.zig");
    _ = @import("discovery/evidence.zig");
    _ = @import("discovery/source_gate.zig");
    _ = @import("discovery/qos_adapter.zig");
    _ = @import("discovery/wlp.zig");
    _ = @import("discovery/combined.zig");
    _ = @import("discovery/direct.zig");
    _ = @import("delivery/intraprocess.zig");
    _ = @import("dcps/root.zig");
    _ = @import("raw_ops.zig");
    _ = @import("trace.zig");
}
