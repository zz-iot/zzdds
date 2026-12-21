//! DDS-XTypes type metadata: registration, the TypeLookup service's wire
//! format, and type assignability.

pub const wire = @import("wire.zig");
pub const metadata = @import("metadata.zig");
pub const type_lookup = @import("type_lookup.zig");
pub const type_object = @import("type_object.zig");
pub const assignability = @import("assignability.zig");

pub const Registry = metadata.Registry;
pub const TypeKey = wire.TypeKey;

test {
    @import("std").testing.refAllDecls(@This());
}
