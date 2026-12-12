'use strict';

const assert = require('node:assert/strict');
const {execFileSync} = require('node:child_process');
const {randomBytes} = require('node:crypto');
const path = require('node:path');

const repo = path.resolve(__dirname, '..');
const scratch = process.argv[2] || path.join(repo, '.build');
const env = {...process.env, TEAQL_SECURE_DOC_REF_KEY: randomBytes(32).toString('base64')};
function run(product, args, input) {
  return execFileSync('swift', ['run', '--package-path', repo, '--scratch-path', scratch, product, ...args],
    {cwd: repo, env, input, encoding: 'utf8', stdio: ['pipe', 'pipe', 'inherit']}).trim();
}

const lines = run('teaql-order-item-edit', ['9']).split(/\r?\n/);
function readStep(label, quantity) {
  const matched = lines.filter(line => line.startsWith(label + ': '));
  assert.equal(matched.length, 1, label);
  const row = JSON.parse(matched[0].slice(label.length + 2));
  assert.deepEqual(Object.keys(row).sort(), ['_secureDocRef', 'quantity']);
  assert.equal(row.quantity, quantity);
  return row._secureDocRef;
}

const loaded = readStep('Loaded', 2);
const submitted = readStep('Submitted', 9);
const saved = readStep('Saved', 9);
assert.ok(submitted === loaded, 'The client must return the original line reference');
assert.equal(run('teaql-object-reference-peer', ['restore', 'order_item'], loaded + '\n'), '8172 3');
assert.equal(run('teaql-object-reference-peer', ['restore', 'order_item'], saved + '\n'), '8172 4');
console.log('PASS Swift order-line edit');
