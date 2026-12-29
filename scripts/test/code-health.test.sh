#!/usr/bin/env bash
# Hermetic tests for scripts/code-health/{slots.json,generate.mjs} (BROKKR-199).
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
TMP_OUT="$(mktemp -d "${TMPDIR:-/tmp}/brokkr-code-health-test.XXXXXX")"
trap 'rm -rf "$TMP_OUT"' EXIT

echo "1. Generate objective v1 bundle (--skip-ci, zero network) and clean stale files"
mkdir -p "$TMP_OUT/bundle/evidence"
printf '{"stale":true}\n' >"$TMP_OUT/bundle/evidence/stale.json"
GITHUB_RUN_ID=123456 GITHUB_RUN_ATTEMPT=1 \
  node "$REPO_ROOT/scripts/code-health/generate.mjs" --out "$TMP_OUT/bundle" --skip-ci

echo "2. Validate bundle layout, closed archive membership, ref resolution, CI_PRIORITY, and complexity parser"
REPO_ROOT="$REPO_ROOT" BUNDLE_DIR="$TMP_OUT/bundle" node --input-type=module - <<'EOF'
import assert from 'node:assert/strict';
import fs from 'node:fs';
import path from 'node:path';
import { pathToFileURL } from 'node:url';

const repoRoot = process.env.REPO_ROOT;
const bundleDir = process.env.BUNDLE_DIR;
const genMod = await import(pathToFileURL(path.join(repoRoot, 'scripts/code-health/generate.mjs')).href);

// 1. Validate slots.json
const slots = JSON.parse(fs.readFileSync(path.join(repoRoot, 'scripts/code-health/slots.json'), 'utf8'));
assert.equal(slots.contract_version, '1.0');
assert.deepEqual(slots.repository, { owner: 'Magnus-Gille', name: 'brokkr' });
assert.equal(slots.slots.length, 5);
const expectedMetrics = ['complex_functions', 'unused_candidates', 'coverage', 'ci_first_attempt', 'confirmed_regressions'];
assert.deepEqual(slots.slots.map((s) => s.metric), expectedMetrics);

// 2. Validate manifest.json
const manifest = JSON.parse(fs.readFileSync(path.join(bundleDir, 'manifest.json'), 'utf8'));
assert.equal(manifest.contract_version, '1.0');
assert.equal(manifest.repo_owner, 'Magnus-Gille');
assert.equal(manifest.repo_name, 'brokkr');
assert.match(manifest.commit_sha, /^[a-f0-9]{40}$/);
assert.deepEqual(manifest.snapshots, ['snapshots/brokkr.json']);
assert.equal(manifest.evidence_index, 'evidence-index.json');

// 3. Validate evidence-index.json, closed archive membership (stale.json removed), and ref resolution
const evidenceIndex = JSON.parse(fs.readFileSync(path.join(bundleDir, 'evidence-index.json'), 'utf8'));
assert.equal(evidenceIndex.version, '1.0');
const validKinds = new Set(['artifact-file', 'source', 'github-run']);
const expectedFiles = new Set(['manifest.json', 'evidence-index.json', ...manifest.snapshots]);
for (const [ref, entry] of Object.entries(evidenceIndex.refs)) {
  assert.match(ref, /^ref:/);
  assert.ok(validKinds.has(entry.kind), `invalid kind ${entry.kind} for ${ref}`);
  if (entry.kind === 'artifact-file') {
    assert.ok(fs.existsSync(path.join(bundleDir, entry.path)), `missing artifact file ${entry.path}`);
    expectedFiles.add(entry.path);
  }
}

const actualFiles = [];
function walkBundle(dir) {
  for (const entry of fs.readdirSync(dir, { withFileTypes: true })) {
    const full = path.join(dir, entry.name);
    if (entry.isDirectory()) walkBundle(full);
    else actualFiles.push(path.relative(bundleDir, full).split(path.sep).join('/'));
  }
}
walkBundle(bundleDir);
assert.deepEqual(actualFiles.sort(), [...expectedFiles].sort(), 'bundle must contain no stale/unknown files');

const snapshot = JSON.parse(fs.readFileSync(path.join(bundleDir, 'snapshots/brokkr.json'), 'utf8'));
assert.equal(snapshot.contract_version, '1.0');
assert.deepEqual(snapshot.repository, { owner: 'Magnus-Gille', name: 'brokkr' });
assert.equal(snapshot.commit, manifest.commit_sha);

function collectRefs(obj, pathKey = '') {
  const found = [];
  if (typeof obj === 'string' && obj.startsWith('ref:') && pathKey !== 'snapshot_id') {
    found.push(obj);
  } else if (Array.isArray(obj)) {
    for (const item of obj) found.push(...collectRefs(item, pathKey));
  } else if (obj && typeof obj === 'object') {
    for (const [k, v] of Object.entries(obj)) found.push(...collectRefs(v, k));
  }
  return found;
}
for (const ref of collectRefs(snapshot)) {
  assert.ok(Object.hasOwn(evidenceIndex.refs, ref), `unresolved ref in snapshot: ${ref}`);
}

// 4. Validate complex_functions measured slot
const cf = snapshot.metrics.complex_functions;
assert.equal(cf.status, 'measured');
assert.equal(cf.reason, null);
assert.equal(cf.source.run_ref, 'ref:github-run-123456-attempt-1');
assert.equal(cf.source.language, 'javascript');
assert.equal(cf.source.platform, 'linux-x64');
assert.match(cf.source.config_digest.value, /^[a-f0-9]{64}$/);
assert.match(cf.source.scope_digest.value, /^[a-f0-9]{64}$/);
assert.ok(cf.population.included_refs.length >= 1);
assert.equal(cf.payload.algorithm, 'cyclomatic-complexity-v1');
assert.equal(cf.payload.threshold, 15);
assert.ok(cf.payload.eligible_functions > 50, `expected >50 eligible JS functions, got ${cf.payload.eligible_functions}`);

// 5. Validate unmeasured slots
for (const m of ['unused_candidates', 'coverage', 'ci_first_attempt', 'confirmed_regressions']) {
  assert.equal(snapshot.metrics[m].status, 'unknown');
  assert.equal(snapshot.metrics[m].reason, 'not-collected');
}

// 6. Validate CI_PRIORITY exact contract derivation
assert.equal(genMod.aggregateConclusions(['success', 'skipped']), 'skipped');
assert.equal(genMod.aggregateConclusions(['skipped', 'skipped']), 'skipped');
assert.equal(genMod.aggregateConclusions(['unknown', 'cancelled']), 'unknown');
assert.equal(genMod.aggregateConclusions(['pending', 'cancelled']), 'pending');
assert.equal(genMod.aggregateConclusions(['infra_failure', 'unknown']), 'infra_failure');
assert.equal(genMod.aggregateConclusions(['failure', 'infra_failure']), 'failure');
assert.equal(genMod.aggregateConclusions(['success', 'success']), 'success');

// 7. Unit test complexity parser on synthetic JS (strings, comments, regexes, template regex, .catch(), expr arrows)
const sample = `
function simple(a) {
  const s = "if (x) { for (;;) {} } && || ?? ?";
  const t = \`\${/if|for\\?/.test(s)}\`;
  // while (true) catch (e) {}
  /* case 1: if (y) */
  const re = /if|for|while\\?/;
  Promise.resolve().catch(() => undefined);
  return a + s.length + t.length + re.source.length;
}
const branchy = (x, y) => {
  if (x && y || x ?? false) {
    for (let i = 0; i < 3; i += 1) {
      switch (i) {
        case 1: return x ? 1 : 2;
        default: break;
      }
    }
  }
  try { return 0; } catch (e) { return -1; }
};
function outer(items) {
  const filtered = items.filter((e) => e.a && e.b && e.c);
  return filtered.length > 0 ? filtered : [];
}
`;
const parsed = genMod.analyzeFileComplexity(sample);
// Functions: () => undefined (1), simple (1), branchy (9), (e) => e.a && e.b && e.c (3), outer (2)
assert.equal(parsed.length, 5, `expected 5 functions including expression arrows, got ${parsed.length}`);
assert.equal(parsed[0].complexity, 1, 'inner arrow () => undefined has complexity 1');
assert.equal(parsed[1].complexity, 1, 'simple() ignoring strings/comments/regex/.catch() has complexity 1');
assert.equal(parsed[2].complexity, 9, 'branchy() has complexity 9');
assert.equal(parsed[3].complexity, 3, 'expression arrow (e) => e.a && e.b && e.c has complexity 3');
assert.equal(parsed[4].complexity, 2, 'outer() has complexity 2 (inner arrow branches do NOT leak)');

console.log(`PASS: all code-health bundle, CI_PRIORITY & complexity assertions passed (${cf.payload.above_threshold_functions}/${cf.payload.eligible_functions} above threshold)`);
EOF
