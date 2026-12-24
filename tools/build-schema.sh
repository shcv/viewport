#!/bin/sh
# Compile specs/schema/viewport.json, the source of the wire format, and copy
# it to where TypeScript can import it. Needs Isoform's `isoc`, by default from
# a checkout beside this one; set ISOC to use another.
set -eu
cd "$(dirname "$0")/.."
"${ISOC:-../isoform/rust/target/release/isoc}" from-json specs/schema/viewport.json -o specs/schema/viewport.isf
node - > src/protocol/schema.ts <<'J'
const schema = JSON.parse(require('fs').readFileSync('specs/schema/viewport.json', 'utf8'), (k, v) => (['doc', 'unknown_policy', 'signed', 'open'].includes(k) ? undefined : v));
console.log(`// Made from specs/schema/viewport.json by tools/build-schema.sh. Do not edit.
import type { Schema } from './encoding.js';

export const SCHEMA: Schema = {
  messages: [
${schema.messages.map((m) => `    ${JSON.stringify(m)},`).join('\n')}
  ],
  profile: ${JSON.stringify({ enums: Object.fromEntries(Object.entries(schema.profile.enums).map(([k, { variants }]) => [k, { variants }])), fields: schema.profile.fields })},
};`);
J
