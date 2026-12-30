#!/usr/bin/env node
"use strict";
const fs = require('node:fs'), path = require('node:path'), crypto = require('node:crypto'), assert = require('node:assert/strict');
const repo = path.resolve(__dirname, '..'), sha = bytes => crypto.createHash('sha256').update(bytes).digest('hex');
const {generatedLibraryFile} = require('./example-library-package.cjs');
const roots = ['Examples/RetailStatsFrom/swift-lib-core',
  'Examples/Conformance/swift-lib-core', 'Examples/SchoolManagement/swift-lib-core', 'Examples/FacetTrace/swift-lib-core',
  'Examples/TraceChain/swift-lib-core', 'Examples/TraceChain/standard-order/swift-lib-core', 'Examples/OrderManagement/swift-lib-core',
  'Examples/QueryGrouping/swift-lib-core'];
let files = 0;
for (const relative of roots) {
  const root = path.join(repo, relative), manifest = JSON.parse(fs.readFileSync(path.join(root, 'fixture-manifest.json')));
  assert.equal(manifest.schema, 'teaql.retained-example-fixture/v1');
  assert.equal(manifest.evaluatedScope, 'swift-lib-core'); assert.equal(manifest.evaluationErrors, 0);
  assert.equal(typeof manifest.applicationManifestsPreserved, 'boolean');
  if (!manifest.applicationManifestsPreserved) {
    assert(relative.endsWith('/swift-lib-core'));
    assert(manifest.files['Package.swift'], 'Exact native library manifest must be hash-bound');
  }
  const model = path.resolve(repo, manifest.modelSource); assert(model.startsWith(repo + path.sep));
  assert.equal(sha(fs.readFileSync(model)), manifest.modelSha256, 'model changed: ' + relative);
  const generated = Object.entries(manifest.files); assert(generated.length > 0);
  for (const [file, expected] of generated) {
    const passive = ['Package.swift', 'README.md', 'teaql-i18n.json', 'teaql/checker-model.json', 'teaql/model-provenance.json'];
    assert((file.startsWith('Sources/GeneratedTeaQL/') || (!manifest.applicationManifestsPreserved && passive.includes(file)))
      && !file.split(/[\\/]/).includes('..'));
    const source = path.join(root, file);
    assert(fs.lstatSync(source).isFile() && !fs.lstatSync(source).isSymbolicLink());
    assert.equal(sha(generatedLibraryFile(root, file, repo)), expected, 'generated library changed: ' + relative + '/' + file);
    files++;
  }
}
console.log('PASS Swift retained validated generation: ' + roots.length + ' libraries, ' + files + ' byte-exact sources and original model hashes');
