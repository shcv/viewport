//! Parse budgets (spec §7).
//!
//! Budgets are conformance requirements, not implementation advice: they
//! MUST be checked before any allocation or recursion they bound, and a
//! conforming API MUST NOT offer a way to disable them. There is
//! deliberately no "unlimited" constructor.

/// Limits enforced during structural and schema-aware parsing.
///
/// The default field values are the spec §7 defaults. `max_message_size` has
/// no safe universal default (it depends on the deployment), so the default
/// here is a conservative 1 MiB rather than unbounded; callers handling
/// larger messages MUST set it explicitly.
pub const Budgets = struct {
    /// Maximum extent (in bytes) of a top-level message.
    max_message_size: usize = 1_048_576,
    /// Maximum number of records per message, per nesting level.
    max_fields: u32 = 65_536,
    /// Maximum schema-declared message nesting depth.
    max_depth: u32 = 64,
    /// Maximum number of elements in a single repetition field.
    max_count: u64 = 16_777_216,
};

const testing = @import("std").testing;

test "defaults match spec §7" {
    const b = Budgets{};
    try testing.expectEqual(@as(usize, 1_048_576), b.max_message_size);
    try testing.expectEqual(@as(u32, 65_536), b.max_fields);
    try testing.expectEqual(@as(u32, 64), b.max_depth);
    try testing.expectEqual(@as(u64, 16_777_216), b.max_count);
}
