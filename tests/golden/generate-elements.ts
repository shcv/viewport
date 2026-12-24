/**
 * The trees and patches of payloads.json in Isoform's form (elements.json).
 * Run after generate.ts: `npx tsx tests/golden/generate-elements.ts`. Needs
 * Isoform beside this checkout, or at ISOFORM_DIR.
 */
import { readFileSync, writeFileSync } from 'node:fs';
import { resolve } from 'node:path';
import { MessageType, type ProtocolMessage } from '../../src/core/types.js';
import { createIsoformBackend } from '../../src/protocol/variants/isoform/index.js';

const runtime = await import(resolve(process.env.ISOFORM_DIR ?? '../isoform', 'ts/src/index.ts'));
const read = (path: string) => JSON.parse(readFileSync(new URL(path, import.meta.url), 'utf8'));
const schema = read('../../specs/schema/elements.json');
const vectors = (read('payloads.json').vectors as { name: string; message: ProtocolMessage }[])
  .filter((v) => v.message.type === MessageType.TREE || v.message.type === MessageType.PATCH)
  .map((v) => ({ name: v.name, isoform: Buffer.from(createIsoformBackend(runtime, schema).encode(v.message)).toString('hex') }));
const description = 'Messages of payloads.json as specs/schema/elements.json describes them, each on a new connection. Made by generate-elements.ts.';
writeFileSync(new URL('elements.json', import.meta.url), JSON.stringify({ description, vectors }, null, 2) + '\n');
