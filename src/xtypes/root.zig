//! DDS-XTypes type metadata: registration, the TypeLookup service's wire
//! format, type assignability, and the TypeObjects fetched from peers,
//! minimal ones derived from complete ones where a peer sends those, and
//! the dynamic type model that reads fields from serialized samples.

pub const wire = @import("wire.zig");
pub const metadata = @import("metadata.zig");
pub const type_lookup = @import("type_lookup.zig");
pub const type_object = @import("type_object.zig");
pub const assignability = @import("assignability.zig");
pub const remote_types = @import("remote_types.zig");
pub const minimize = @import("minimize.zig");
pub const dynamic_type = @import("dynamic_type.zig");
pub const dynamic_view = @import("dynamic_view.zig");

pub const Registry = metadata.Registry;
pub const TypeKey = wire.TypeKey;

test {
    @import("std").testing.refAllDecls(@This());
}
