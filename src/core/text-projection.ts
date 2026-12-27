/**
 * Text projection engine.
 *
 * Every Viewport node has a well-defined text projection rule.
 * This module computes the text representation of a render tree,
 * matching the rules from viewport-design.md §4.7.
 */

import type { RenderNode, RenderTree } from './types.js';
import { words, type DataSchema } from './data.js';
import { textOf, shownValue } from './text-runs.js';

export interface TextProjectionOptions {
  /** Separator between box children. Defaults to '\n' for column, '\t' for row. */
  boxSeparator?: { row: string; column: string };
  /** Whether to include scroll content beyond the visible range. */
  fullScrollContent?: boolean;
  /** Maximum width for wrapping (0 = no wrap). */
  maxWidth?: number;
  /** Indent depth per level for nested boxes. */
  indentSize?: number;
}

const DEFAULT_OPTIONS: TextProjectionOptions = {
  boxSeparator: { row: '\t', column: '\n' },
  fullScrollContent: true,
  maxWidth: 0,
  indentSize: 0,
};

/** Compute the text projection of an entire render tree. */
export function textProjection(tree: RenderTree, options?: TextProjectionOptions): string {
  if (!tree.root) return '';
  const opts = { ...DEFAULT_OPTIONS, ...options };
  return projectNode(tree.root, tree, opts, 0);
}

/** Compute the text projection of a single node. */
export function projectNode(
  node: RenderNode,
  tree: RenderTree,
  options: TextProjectionOptions,
  depth: number
): string {
  // Check for explicit text_alt override
  if (node.props.textAlt !== undefined) {
    return String(node.props.textAlt);
  }

  const indent = options.indentSize ? ' '.repeat(depth * (options.indentSize ?? 0)) : '';

  switch (node.type) {
    case 'text':
      return indent + textOf(node.props);

    case 'box': {
      const dir = node.props.direction ?? 'column';
      const sep = dir === 'row'
        ? (options.boxSeparator?.row ?? '\t')
        : (options.boxSeparator?.column ?? '\n');

      const childTexts = node.children
        .map((c) => projectNode(c, tree, options, depth + 1))
        .filter((t) => t.length > 0);

      return childTexts.join(sep);
    }

    case 'scroll': {
      // Scroll regions project their children content
      const childTexts = node.children
        .map((c) => projectNode(c, tree, options, depth + 1))
        .filter((t) => t.length > 0);

      // If the scroll has a schema ref and data rows, project those too
      if (node.props.schema !== undefined) {
        const schemaSlot = node.props.schema as number;
        const rows = tree.dataRows.get(schemaSlot);
        const schema = tree.schemas.get(schemaSlot);
        if (rows && schema) {
          const dataText = projectDataRows(rows, schema);
          if (dataText) childTexts.push(dataText);
        }
      }

      return childTexts.join('\n');
    }

    case 'input':
      return indent + (shownValue(node.props) ?? node.props.placeholder ?? '');

    case 'image':
    case 'canvas':
      return indent + (node.props.name ?? '[image]');

    case 'separator':
      return indent + '────────────────';

    default:
      return '';
  }
}

/** Project data rows as a TSV-like table. */
function projectDataRows(rows: unknown[][], schema: DataSchema): string {
  if (rows.length === 0) return '';
  const shown = schema.fields.map((f, i) => [f, i] as const).filter(([f]) => !f.hidden);
  return [
    shown.map(([f]) => f.title ?? f.name).join('\t'),
    ...rows.map((row) => shown.map(([f, i]) => words(row[i], f)).join('\t')),
  ].join('\n');
}

/**
 * Compare two text projections and return differences.
 * Useful for quality checks in the test harness.
 */
export function diffTextProjection(
  expected: string,
  actual: string
): { match: boolean; differences: TextDiff[] } {
  const expectedLines = expected.split('\n');
  const actualLines = actual.split('\n');
  const differences: TextDiff[] = [];

  const maxLines = Math.max(expectedLines.length, actualLines.length);
  for (let i = 0; i < maxLines; i++) {
    const exp = expectedLines[i] ?? '';
    const act = actualLines[i] ?? '';
    if (exp !== act) {
      differences.push({ line: i + 1, expected: exp, actual: act });
    }
  }

  return { match: differences.length === 0, differences };
}

export interface TextDiff {
  line: number;
  expected: string;
  actual: string;
}
