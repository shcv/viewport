/**
 * Protocol module — canonical encoding and comparison variants.
 *
 * The canonical encoding is Isoform's tagged form, described by
 * specs/schema/viewport.json. Comparison variants in CBOR (tree-patch,
 * slot-graph, opcodes) are preserved under variants/ for benchmarking.
 */

export { CanonicalBackend, createCanonicalBackend } from './encoding.js';

// Comparison variants
export { createTreePatchBackend } from './variants/tree-patch/index.js';
export { createSlotGraphBackend } from './variants/slot-graph/index.js';
export { createOpcodeBackend } from './variants/opcodes/index.js';
