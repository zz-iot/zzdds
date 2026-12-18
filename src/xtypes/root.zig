//! DDS-XTypes type metadata: registration, and the TypeLookup service's
//! wire format.

pub const wire = @import("wire.zig");
pub const metadata = @import("metadata.zig");
pub const type_lookup = @import("type_lookup.zig");

pub const Registry = metadata.Registry;
pub const TypeKey = wire.TypeKey;

test {
    @import("std").testing.refAllDecls(@This());
}
