const std = @import("std");
const discovery = @import("../discovery/interface.zig");
const spdp = @import("../discovery/spdp.zig");
const intro = @import("introduction.zig");
const wire = @import("wire.zig");
const schema = wire.schema;

/// Canonical broker offer for the three views served by ServerDriver.
/// The caller owns the encoded sample.
pub fn sample(alloc: std.mem.Allocator, domain: u32, tag: []const u8, prefix: discovery.GuidPrefix) ![]u8 {
    var caps: schema.ServiceCapabilities = .{ .descriptor_version = intro.descriptor_version };
    var service: schema.ServiceDescriptor = .{
        .service_kind = intro.broker_discovery,
        .roles = schema.ROLE_SERVER,
        .introduction_writer = intro.introduction_writer,
        .introduction_reader = intro.introduction_reader,
    };
    service.versions.appendAssumeCapacity(.{ .major_version = wire.major_version, .minimum_minor = 0, .maximum_minor = wire.baseline_minor });
    service.encodings.appendAssumeCapacity(wire.body_encoding);
    service.supported_features.appendAssumeCapacity(schema.FEATURE_TOPIC_CANDIDATES);
    service.supported_features.appendAssumeCapacity(schema.FEATURE_TOPIC_PARTITION_CANDIDATES);
    caps.services.appendAssumeCapacity(service);
    var param_buf: [128]u8 = undefined;
    const param = try intro.writeParameter(&param_buf, .little, intro.pid_capabilities, caps);
    const ann: discovery.ParticipantAnnouncement = .{
        .guid = .{ .prefix = prefix, .entity_id = discovery.EntityIds.participant },
        .domain_id = domain,
        .domain_tag = tag,
        .name = "broker",
        .metatraffic_unicast_locators = &.{},
        .metatraffic_multicast_locators = &.{},
        .default_unicast_locators = &.{},
        .default_multicast_locators = &.{},
        .lease_duration_ms = 10_000,
        .builtin_endpoint_set = 0,
        .service_parameters = param,
    };
    return spdp.encodeSpdpParticipant(alloc, &ann);
}
