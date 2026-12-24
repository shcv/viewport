//! Error types for the tagged wire format's structural layer (spec §9).

/// A rejection of malformed input, per spec §9 ("Error taxonomy"). Variant
/// names match the spec's error categories exactly, so implementations and
/// conformance tooling can refer to them by a shared vocabulary.
pub const Malformed = error{
    /// A varint, length prefix, or payload runs past the extent.
    Truncated,
    /// A varint was not encoded with the fewest possible bytes.
    VarintNonMinimal,
    /// A varint exceeds its role's value range or maximum width.
    VarintRange,
    /// Field ID `0`, which is reserved and never valid.
    IdZero,
    /// A field ID is not strictly greater than the previous record's ID
    /// (covers duplicates as well as out-of-order IDs).
    IdOrder,
    /// Wire hint `7`, which is reserved.
    HintReserved,
    /// A present field's wire hint differs from the schema descriptor's hint
    /// for that field ID.
    HintMismatch,
    /// A field ID not present in the schema, under the (default) reject
    /// policy for unknown fields.
    UnknownField,
    /// A required field was absent at the end of the record scan.
    RequiredMissing,
    /// A fixed-width repetition's payload length is not divisible by the
    /// element width.
    RepDivisibility,
    /// A blob-element repetition's walk overran or underran the payload.
    RepWalk,
    /// The extent exceeds `Budgets.max_message_size`.
    BudgetSize,
    /// The record count exceeds `Budgets.max_fields`.
    BudgetFields,
    /// Message nesting exceeds `Budgets.max_depth`.
    BudgetDepth,
    /// A repetition's element count exceeds `Budgets.max_count`.
    BudgetCount,
    /// Size, offset, or count arithmetic overflowed.
    Overflow,
};

/// The exact spec §9 category string for `err`, as used by conformance
/// vectors and tooling.
pub fn category(err: Malformed) []const u8 {
    return switch (err) {
        error.Truncated => "Truncated",
        error.VarintNonMinimal => "VarintNonMinimal",
        error.VarintRange => "VarintRange",
        error.IdZero => "IdZero",
        error.IdOrder => "IdOrder",
        error.HintReserved => "HintReserved",
        error.HintMismatch => "HintMismatch",
        error.UnknownField => "UnknownField",
        error.RequiredMissing => "RequiredMissing",
        error.RepDivisibility => "RepDivisibility",
        error.RepWalk => "RepWalk",
        error.BudgetSize => "BudgetSize",
        error.BudgetFields => "BudgetFields",
        error.BudgetDepth => "BudgetDepth",
        error.BudgetCount => "BudgetCount",
        error.Overflow => "Overflow",
    };
}

/// Writer misuse: a caller asked `TaggedWriter` to emit something the
/// canonical grammar cannot represent. Distinct from `Malformed`, which is
/// about rejecting untrusted *input*; `EncodeErr` is about rejecting invalid
/// *calls* to a trusted encoder.
pub const EncodeErr = error{
    /// A field ID is not strictly greater than the previously written ID.
    IdNotAscending,
    /// A field ID is `0` or exceeds `2^29 - 1`.
    IdOutOfRange,
    /// `fieldFixed` was called with a byte slice whose length is not one of
    /// `{1, 2, 4, 8}`.
    BadFixedWidth,
    /// A blob's byte length does not fit in the chosen length prefix width.
    LengthTooLarge,
    /// `endBlob` or `finish` was called with mismatched `beginBlob` frames.
    UnbalancedNesting,
};

const testing = @import("std").testing;

test "category strings match spec §9 exactly" {
    try testing.expectEqualStrings("Truncated", category(error.Truncated));
    try testing.expectEqualStrings("VarintNonMinimal", category(error.VarintNonMinimal));
    try testing.expectEqualStrings("VarintRange", category(error.VarintRange));
    try testing.expectEqualStrings("IdZero", category(error.IdZero));
    try testing.expectEqualStrings("IdOrder", category(error.IdOrder));
    try testing.expectEqualStrings("HintReserved", category(error.HintReserved));
    try testing.expectEqualStrings("HintMismatch", category(error.HintMismatch));
    try testing.expectEqualStrings("UnknownField", category(error.UnknownField));
    try testing.expectEqualStrings("RequiredMissing", category(error.RequiredMissing));
    try testing.expectEqualStrings("RepDivisibility", category(error.RepDivisibility));
    try testing.expectEqualStrings("RepWalk", category(error.RepWalk));
    try testing.expectEqualStrings("BudgetSize", category(error.BudgetSize));
    try testing.expectEqualStrings("BudgetFields", category(error.BudgetFields));
    try testing.expectEqualStrings("BudgetDepth", category(error.BudgetDepth));
    try testing.expectEqualStrings("BudgetCount", category(error.BudgetCount));
    try testing.expectEqualStrings("Overflow", category(error.Overflow));
}
