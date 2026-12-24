/**
 * Error taxonomy, parse budgets, and protocol constants for Isoform L1.
 */

export const MAX_FIELD_ID = 0x1fff_ffff; // (1 << 29) - 1 = 536_870_911

export const DEFAULT_MAX_DEPTH = 64;
export const DEFAULT_MAX_MESSAGE_SIZE = 64 * 1024 * 1024; // 64 MiB
export const DEFAULT_MAX_FIELDS = 65_536;
export const DEFAULT_MAX_COUNT = 16_777_216; // 2^24

export const ErrorCategories = [
  // Tagged structural & schema-aware (16 categories, spec/tagged.md §9)
  "Truncated",
  "VarintNonMinimal",
  "VarintRange",
  "IdZero",
  "IdOrder",
  "HintReserved",
  "HintMismatch",
  "UnknownField",
  "RequiredMissing",
  "RepDivisibility",
  "RepWalk",
  "BudgetSize",
  "BudgetFields",
  "BudgetDepth",
  "BudgetCount",
  "Overflow",
  // Positioned (5 categories, spec/positioned.md §6)
  "OffsetInvalid",
  "BitmapMismatch",
  "ZeroFillViolation",
  "ExtentTrailing",
  "HintOverflow",
  // Schema artifact validity (spec/schema.md §3)
  "BadVersion",
  "BadEnum",
  "BadPresence",
  "BadRef",
  "BadOrder",
  "NameMissing",
  "BadUtf8",
  "IdOutOfRange",
  "NameDup",
  // Encode / misuse
  "IdNotAscending",
  "LengthTooLarge",
  "BadWidth",
  "UnknownType",
  "UnknownRetained",
  "PrefixOverflow",
  "InvalidArgument",
  // Snapshot profile 1 (spec/snapshot.org)
  "SnapshotProfile",
  "SnapshotFormat",
] as const;

export type ErrorCategory = (typeof ErrorCategories)[number];

/**
 * Single typed error class for every Isoform failure mode.
 */
export class IsoformError extends Error {
  readonly category: ErrorCategory;

  constructor(category: ErrorCategory, message?: string) {
    super(message ?? category);
    this.name = "IsoformError";
    this.category = category;
  }
}

/**
 * Mandatory parse and encode budgets (spec/tagged.md §7).
 * Budgets are always active and cannot be disabled.
 */
export interface Budgets {
  readonly maxDepth: number;
  readonly maxMessageSize: number;
  readonly maxFields: number;
  readonly maxCount: number | bigint;
}

export function defaultBudgets(): Budgets {
  return {
    maxDepth: DEFAULT_MAX_DEPTH,
    maxMessageSize: DEFAULT_MAX_MESSAGE_SIZE,
    maxFields: DEFAULT_MAX_FIELDS,
    maxCount: DEFAULT_MAX_COUNT,
  };
}

export function resolveBudgets(overrides?: Partial<Budgets>): Budgets {
  const base = defaultBudgets();
  if (!overrides) return base;
  const maxDepth = overrides.maxDepth ?? base.maxDepth;
  const maxMessageSize = overrides.maxMessageSize ?? base.maxMessageSize;
  const maxFields = overrides.maxFields ?? base.maxFields;
  const maxCount = overrides.maxCount ?? base.maxCount;

  if (!Number.isSafeInteger(maxDepth) || maxDepth < 0) {
    throw new IsoformError("InvalidArgument", "maxDepth must be a non-negative safe integer");
  }
  if (!Number.isSafeInteger(maxMessageSize) || maxMessageSize < 0) {
    throw new IsoformError("InvalidArgument", "maxMessageSize must be a non-negative safe integer");
  }
  if (!Number.isSafeInteger(maxFields) || maxFields < 0) {
    throw new IsoformError("InvalidArgument", "maxFields must be a non-negative safe integer");
  }
  if (typeof maxCount === "bigint") {
    if (maxCount < 0n || maxCount > 0xffff_ffff_ffff_ffffn) {
      throw new IsoformError("InvalidArgument", "maxCount must be a non-negative u64");
    }
  } else if (!Number.isSafeInteger(maxCount) || maxCount < 0) {
    throw new IsoformError("InvalidArgument", "maxCount must be a non-negative safe integer");
  }

  return { maxDepth, maxMessageSize, maxFields, maxCount };
}
