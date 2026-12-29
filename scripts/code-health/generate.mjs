#!/usr/bin/env node
/**
 * Generates an objective v1 Code Health artifact bundle for Magnus-Gille/brokkr
 * using zero external npm dependencies (Node.js built-ins only).
 *
 * Usage:
 *   node scripts/code-health/generate.mjs --out dist/code-health [--skip-ci]
 */

import fs from 'node:fs';
import path from 'node:path';
import crypto from 'node:crypto';
import { execFileSync } from 'node:child_process';
import { fileURLToPath } from 'node:url';

const __filename = fileURLToPath(import.meta.url);
const __dirname = path.dirname(__filename);
const REPO_ROOT = path.resolve(__dirname, '../..');
const SLOTS_PATH = path.join(__dirname, 'slots.json');
const CI_WORKFLOW_REL = '.github/workflows/ci.yml';
const COMPLEXITY_THRESHOLD = 15;
const METRIC_VERSION = 'objective-metrics-v1';
const TOOL_VERSION = '1.1.0';
const WINDOW_DAYS = 28;
const DAY_MS = 24 * 60 * 60 * 1000;

export const CI_PRIORITY = [
  'failure',
  'infra_failure',
  'unknown',
  'pending',
  'cancelled',
  'skipped',
  'success',
];

function sha256(input) {
  return crypto.createHash('sha256').update(input).digest('hex');
}

function isoSeconds(date = new Date()) {
  return new Date(date).toISOString().replace(/\.\d{3}Z$/, 'Z');
}

function parseArgs(argv) {
  let outDir = path.join(REPO_ROOT, 'dist', 'code-health');
  let skipCi = false;
  for (let i = 0; i < argv.length; i += 1) {
    if (argv[i] === '--out') {
      if (!argv[i + 1]) throw new Error('--out requires a directory path');
      outDir = path.resolve(argv[i + 1]);
      i += 1;
    } else if (argv[i] === '--skip-ci') {
      skipCi = true;
    } else {
      throw new Error(`Unknown argument: ${argv[i]}`);
    }
  }
  return { outDir, skipCi };
}

export function listSourceFiles(rootDir) {
  const scriptsRoot = path.join(rootDir, 'scripts');
  const files = [];
  function walk(dir) {
    for (const entry of fs.readdirSync(dir, { withFileTypes: true })) {
      const full = path.join(dir, entry.name);
      const rel = path.relative(rootDir, full).split(path.sep).join('/');
      if (rel === 'scripts/test' || rel.startsWith('scripts/test/')) continue;
      if (rel === 'scripts/code-health' || rel.startsWith('scripts/code-health/')) continue;
      if (entry.isDirectory()) walk(full);
      else if (entry.isFile() && (entry.name.endsWith('.mjs') || entry.name.endsWith('.js'))) {
        files.push(rel);
      }
    }
  }
  if (fs.existsSync(scriptsRoot)) walk(scriptsRoot);
  return files.sort();
}

function resolveCommitSha() {
  const fromEnv = (process.env.GITHUB_SHA || '').trim();
  if (/^[a-f0-9]{40}$/.test(fromEnv)) return fromEnv;
  return execFileSync('git', ['rev-parse', 'HEAD'], { cwd: REPO_ROOT, encoding: 'utf8' }).trim();
}

const REGEX_PREV_KEYWORDS = new Set([
  'return', 'case', 'throw', 'typeof', 'void', 'delete', 'in', 'instanceof', 'of', 'await', 'yield', 'new', 'else', 'do',
]);
const REGEX_PREV_PUNCTS = new Set([
  '(', '[', '{', '${', ',', ';', ':', '=', '!', '?', '&', '|', '^', '~', '+', '-', '*', '/', '%', '<', '>', '=>',
  '&&', '||', '??', '==', '!=', '===', '!==', '<=', '>=',
]);

/**
 * Lightweight, deterministic JS/ESM lexer that strips comments, strings,
 * template literal text, and regex literals so branch keywords inside literals
 * never inflate cyclomatic complexity.
 */
export function tokenizeJs(source) {
  const tokens = [];
  const len = source.length;
  let i = 0;
  let line = 1;
  const tplBraceStack = [];

  const prevAllowsRegex = () => {
    if (tokens.length === 0) return true;
    const prev = tokens[tokens.length - 1];
    if (prev.type === 'id') return REGEX_PREV_KEYWORDS.has(prev.value);
    if (prev.type === 'punct') return REGEX_PREV_PUNCTS.has(prev.value);
    return false;
  };

  while (i < len) {
    const ch = source[i];
    const next = source[i + 1] || '';

    if (ch === '\n') { line += 1; i += 1; continue; }
    if (ch === ' ' || ch === '\t' || ch === '\r' || ch === '\f' || ch === '\v') { i += 1; continue; }

    // Shebang on line 1
    if (i === 0 && ch === '#' && next === '!') {
      while (i < len && source[i] !== '\n') i += 1;
      continue;
    }

    // Line comment
    if (ch === '/' && next === '/') {
      i += 2;
      while (i < len && source[i] !== '\n') i += 1;
      continue;
    }

    // Block comment
    if (ch === '/' && next === '*') {
      i += 2;
      while (i < len && !(source[i] === '*' && source[i + 1] === '/')) {
        if (source[i] === '\n') line += 1;
        i += 1;
      }
      i += 2;
      continue;
    }

    // Single or double quoted string
    if (ch === '\'' || ch === '"') {
      const quote = ch;
      const startLine = line;
      i += 1;
      while (i < len && source[i] !== quote) {
        if (source[i] === '\\') { i += 2; continue; }
        if (source[i] === '\n') line += 1;
        i += 1;
      }
      i += 1;
      tokens.push({ type: 'str', value: '""', line: startLine });
      continue;
    }

    // Template literal
    if (ch === '`') {
      const startLine = line;
      i += 1;
      tokens.push({ type: 'str', value: '``', line: startLine });
      while (i < len) {
        if (source[i] === '\\') { i += 2; continue; }
        if (source[i] === '\n') { line += 1; i += 1; continue; }
        if (source[i] === '`') { i += 1; break; }
        if (source[i] === '$' && source[i + 1] === '{') {
          tokens.push({ type: 'punct', value: '${', line });
          i += 2;
          tplBraceStack.push(1);
          break;
        }
        i += 1;
      }
      continue;
    }

    // Track closing brace of template expression `${...}`
    if (ch === '}' && tplBraceStack.length > 0 && tplBraceStack[tplBraceStack.length - 1] === 1) {
      tplBraceStack.pop();
      tokens.push({ type: 'punct', value: '}', line });
      i += 1;
      while (i < len) {
        if (source[i] === '\\') { i += 2; continue; }
        if (source[i] === '\n') { line += 1; i += 1; continue; }
        if (source[i] === '`') { i += 1; break; }
        if (source[i] === '$' && source[i + 1] === '{') {
          tokens.push({ type: 'punct', value: '${', line });
          i += 2;
          tplBraceStack.push(1);
          break;
        }
        i += 1;
      }
      continue;
    }

    if (tplBraceStack.length > 0) {
      if (ch === '{') tplBraceStack[tplBraceStack.length - 1] += 1;
      else if (ch === '}') tplBraceStack[tplBraceStack.length - 1] -= 1;
    }

    // Regex literal
    if (ch === '/' && prevAllowsRegex()) {
      const startLine = line;
      i += 1;
      let inClass = false;
      while (i < len) {
        const rc = source[i];
        if (rc === '\\') { i += 2; continue; }
        if (rc === '\n') { line += 1; i += 1; break; }
        if (rc === '[') { inClass = true; i += 1; continue; }
        if (rc === ']') { inClass = false; i += 1; continue; }
        if (rc === '/' && !inClass) {
          i += 1;
          while (i < len && /[a-z]/i.test(source[i])) i += 1;
          break;
        }
        i += 1;
      }
      tokens.push({ type: 'regex', value: '//', line: startLine });
      continue;
    }

    // Identifier / keyword
    if (/[A-Za-z_$]/.test(ch)) {
      const start = i;
      while (i < len && /[A-Za-z0-9_$]/.test(source[i])) i += 1;
      tokens.push({ type: 'id', value: source.slice(start, i), line });
      continue;
    }

    // Number
    if (/[0-9]/.test(ch)) {
      const start = i;
      while (i < len && /[0-9a-fA-FxXoObBn._]/.test(source[i])) i += 1;
      tokens.push({ type: 'num', value: source.slice(start, i), line });
      continue;
    }

    // Multi-char operators
    const three = source.slice(i, i + 3);
    if (three === '===' || three === '!==' || three === '...') {
      tokens.push({ type: 'punct', value: three, line });
      i += 3;
      continue;
    }
    const two = source.slice(i, i + 2);
    if (['=>', '&&', '||', '??', '?.', '==', '!=', '<=', '>='].includes(two)) {
      tokens.push({ type: 'punct', value: two, line });
      i += 2;
      continue;
    }

    tokens.push({ type: 'punct', value: ch, line });
    i += 1;
  }

  return tokens;
}

const NON_METHOD_KEYWORDS = new Set([
  'if', 'for', 'while', 'switch', 'catch', 'with', 'return', 'throw', 'typeof', 'delete', 'new', 'super', 'else',
]);
const DECISION_KEYWORDS = new Set(['if', 'for', 'while', 'case', 'catch']);
const DECISION_PUNCTS = new Set(['&&', '||', '??', '?']);

/**
 * Computes cyclomatic complexity (base 1 + branch points) for every function
 * body (block-bodied functions/methods/arrows AND expression-bodied arrows)
 * in a JS/ESM source string. Nested functions are scored independently.
 */
export function analyzeFileComplexity(source) {
  const tokens = tokenizeJs(source);
  const functions = [];
  const fnStack = [];
  let braceDepth = 0;
  let parenDepth = 0;
  let bracketDepth = 0;

  const findMatchingParen = (openIdx) => {
    let depth = 0;
    for (let j = openIdx; j < tokens.length; j += 1) {
      if (tokens[j].type === 'punct' && tokens[j].value === '(') depth += 1;
      else if (tokens[j].type === 'punct' && tokens[j].value === ')') {
        depth -= 1;
        if (depth === 0) return j;
      }
    }
    return -1;
  };

  // Map opening-brace token index -> function start line
  const fnBodyOpenIndices = new Map();

  for (let i = 0; i < tokens.length; i += 1) {
    const t = tokens[i];

    // 1. `function [name](...) {`
    if (t.type === 'id' && t.value === 'function') {
      let j = i + 1;
      if (tokens[j]?.type === 'punct' && tokens[j].value === '*') j += 1;
      if (tokens[j]?.type === 'id') j += 1;
      if (tokens[j]?.type === 'punct' && tokens[j].value === '(') {
        const close = findMatchingParen(j);
        if (close !== -1 && tokens[close + 1]?.type === 'punct' && tokens[close + 1].value === '{') {
          fnBodyOpenIndices.set(close + 1, t.line);
        }
      }
      continue;
    }

    // 2. Block-bodied arrow function `=> {`
    if (t.type === 'punct' && t.value === '=>' && tokens[i + 1]?.type === 'punct' && tokens[i + 1].value === '{') {
      fnBodyOpenIndices.set(i + 1, t.line);
      continue;
    }

    // 3. Class/object method `name(...) {` (including `*m()`, `#m()`, `async m()`)
    if (t.type === 'id' && !NON_METHOD_KEYWORDS.has(t.value) && t.value !== 'function'
      && tokens[i + 1]?.type === 'punct' && tokens[i + 1].value === '(') {
      const prev = tokens[i - 1];
      const looksLikeMethod = !prev
        || (prev.type === 'punct' && ['{', ';', '}', ',', '*', '#'].includes(prev.value))
        || (prev.type === 'id' && ['async', 'static', 'get', 'set'].includes(prev.value));
      if (looksLikeMethod) {
        const close = findMatchingParen(i + 1);
        if (close !== -1 && tokens[close + 1]?.type === 'punct' && tokens[close + 1].value === '{') {
          fnBodyOpenIndices.set(close + 1, t.line);
        }
      }
    }
  }

  const popFinishedExprArrows = (closingDelim) => {
    while (fnStack.length > 0) {
      const top = fnStack[fnStack.length - 1];
      if (top.kind !== 'expr') break;
      const atStart = braceDepth === top.braceDepth && parenDepth === top.parenDepth && bracketDepth === top.bracketDepth;
      const belowStart = braceDepth < top.braceDepth || parenDepth < top.parenDepth || bracketDepth < top.bracketDepth;
      if (belowStart || (atStart && (closingDelim === ',' || closingDelim === ';'))) {
        const done = fnStack.pop();
        functions.push({ line: done.line, complexity: done.complexity });
      } else {
        break;
      }
    }
  };

  for (let i = 0; i < tokens.length; i += 1) {
    const t = tokens[i];

    // Expression-bodied arrow function `=> expr` (next token is NOT `{`)
    if (t.type === 'punct' && t.value === '=>' && !(tokens[i + 1]?.type === 'punct' && tokens[i + 1].value === '{')) {
      fnStack.push({
        kind: 'expr',
        line: t.line,
        braceDepth,
        parenDepth,
        bracketDepth,
        complexity: 1,
      });
      continue;
    }

    if (t.type === 'punct' && (t.value === '{' || t.value === '${')) {
      braceDepth += 1;
      if (t.value === '{' && fnBodyOpenIndices.has(i)) {
        fnStack.push({ kind: 'block', line: fnBodyOpenIndices.get(i), startDepth: braceDepth, complexity: 1 });
      }
      continue;
    }
    if (t.type === 'punct' && t.value === '}') {
      braceDepth = Math.max(0, braceDepth - 1);
      popFinishedExprArrows('}');
      if (fnStack.length > 0 && fnStack[fnStack.length - 1].kind === 'block'
        && fnStack[fnStack.length - 1].startDepth === braceDepth + 1) {
        const done = fnStack.pop();
        functions.push({ line: done.line, complexity: done.complexity });
      }
      continue;
    }
    if (t.type === 'punct' && t.value === '(') { parenDepth += 1; continue; }
    if (t.type === 'punct' && t.value === ')') {
      parenDepth = Math.max(0, parenDepth - 1);
      popFinishedExprArrows(')');
      continue;
    }
    if (t.type === 'punct' && t.value === '[') { bracketDepth += 1; continue; }
    if (t.type === 'punct' && t.value === ']') {
      bracketDepth = Math.max(0, bracketDepth - 1);
      popFinishedExprArrows(']');
      continue;
    }
    if (t.type === 'punct' && (t.value === ',' || t.value === ';')) {
      popFinishedExprArrows(t.value);
      continue;
    }

    if (fnStack.length === 0) continue;
    const current = fnStack[fnStack.length - 1];
    if (t.type === 'id' && DECISION_KEYWORDS.has(t.value)) {
      // Ignore property accesses (`.catch(...)`, `?.catch(...)`) and object keys (`{ case: 1 }`)
      const prev = tokens[i - 1];
      const next = tokens[i + 1];
      const isMember = prev?.type === 'punct' && (prev.value === '.' || prev.value === '?.');
      const isObjKey = t.value !== 'case' && next?.type === 'punct' && next.value === ':';
      if (!isMember && !isObjKey) {
        current.complexity += 1;
      }
    } else if (t.type === 'punct' && DECISION_PUNCTS.has(t.value)) {
      current.complexity += 1;
    }
  }

  // Flush any trailing top-level expression-bodied arrow at EOF
  while (fnStack.length > 0) {
    const done = fnStack.pop();
    if (done.kind === 'expr') functions.push({ line: done.line, complexity: done.complexity });
  }

  return functions;
}

export function measureComplexity(rootDir, sourceFiles) {
  let eligibleFunctions = 0;
  let aboveThreshold = 0;
  const highFunctions = [];

  for (const rel of sourceFiles) {
    const source = fs.readFileSync(path.join(rootDir, rel), 'utf8');
    const fns = analyzeFileComplexity(source);
    for (const fn of fns) {
      eligibleFunctions += 1;
      if (fn.complexity > COMPLEXITY_THRESHOLD) {
        aboveThreshold += 1;
        highFunctions.push({ file: rel, line: fn.line, complexity: fn.complexity });
      }
    }
  }

  highFunctions.sort((a, b) => b.complexity - a.complexity || a.file.localeCompare(b.file) || a.line - b.line);

  return {
    tool: { name: 'brokkr-js-complexity', version: TOOL_VERSION },
    configDigest: sha256(JSON.stringify({ algorithm: 'cyclomatic-complexity-v1', threshold: COMPLEXITY_THRESHOLD, tool: 'brokkr-js-complexity', version: TOOL_VERSION })),
    payload: {
      algorithm: 'cyclomatic-complexity-v1',
      threshold: COMPLEXITY_THRESHOLD,
      eligible_functions: eligibleFunctions,
      above_threshold_functions: aboveThreshold,
    },
    evidence: {
      threshold: COMPLEXITY_THRESHOLD,
      eligible_functions: eligibleFunctions,
      above_threshold_functions: aboveThreshold,
      top: highFunctions.slice(0, 30),
    },
  };
}

export function mapConclusion(conclusion, status) {
  if (status && status !== 'completed') return 'pending';
  if (conclusion === 'success') return 'success';
  if (conclusion === 'failure' || conclusion === 'timed_out' || conclusion === 'action_required') return 'failure';
  if (conclusion === 'cancelled') return 'cancelled';
  if (conclusion === 'skipped' || conclusion === 'neutral') return 'skipped';
  if (conclusion === 'startup_failure' || conclusion === 'stale') return 'infra_failure';
  return 'unknown';
}

/**
 * Derives overall run conclusion using Heimdall's exact frozen v1 CI_PRIORITY order.
 */
export function aggregateConclusions(conclusions) {
  return CI_PRIORITY.find((c) => conclusions.includes(c)) ?? 'unknown';
}

async function ghGet(url, token) {
  const res = await fetch(url, {
    signal: AbortSignal.timeout(15_000),
    headers: {
      Authorization: `Bearer ${token}`,
      Accept: 'application/vnd.github+json',
      'X-GitHub-Api-Version': '2022-11-28',
      'User-Agent': 'brokkr-code-health-producer/1.0',
    },
  });
  if (!res.ok) throw new Error(`GitHub API ${res.status} for ${url}`);
  return res.json();
}

async function measureCiFirstAttempt(owner, repo, observedAtDate) {
  const token = process.env.GH_TOKEN || process.env.GITHUB_TOKEN || '';
  if (!token) return null;

  const workflowBytes = fs.readFileSync(path.join(REPO_ROOT, CI_WORKFLOW_REL));
  const workflowConfigDigest = sha256(workflowBytes);
  const windowEndMs = Date.UTC(
    observedAtDate.getUTCFullYear(),
    observedAtDate.getUTCMonth(),
    observedAtDate.getUTCDate()
  );
  const windowStartMs = windowEndMs - WINDOW_DAYS * DAY_MS;
  const windowStart = isoSeconds(windowStartMs);
  const windowEnd = isoSeconds(windowEndMs);

  const rawById = new Map();
  for (let page = 1; page <= 5; page += 1) {
    const url = `https://api.github.com/repos/${owner}/${repo}/actions/workflows/ci.yml/runs?branch=main&event=push&per_page=100&page=${page}`;
    const body = await ghGet(url, token);
    const items = Array.isArray(body.workflow_runs) ? body.workflow_runs : [];
    for (const run of items) {
      const createdMs = Date.parse(run.created_at);
      if (!Number.isFinite(createdMs)) continue;
      if (createdMs >= windowStartMs && createdMs < windowEndMs && !rawById.has(run.id)) {
        rawById.set(run.id, run);
      }
    }
    if (items.length < 100) break;
    const oldest = Date.parse(items[items.length - 1].created_at);
    if (Number.isFinite(oldest) && oldest < windowStartMs) break;
  }

  const rawRuns = [...rawById.values()].sort((a, b) => Date.parse(a.created_at) - Date.parse(b.created_at) || a.id - b.id);
  const runs = [];
  const runEvidenceRefs = {};
  const expectedJobs = [
    { name: 'shellcheck', ref: 'ref:job-shellcheck' },
    { name: 'operational-tests', ref: 'ref:job-operational-tests' },
  ];

  for (const run of rawRuns) {
    const jobsBody = await ghGet(`https://api.github.com/repos/${owner}/${repo}/actions/runs/${run.id}/attempts/1/jobs?per_page=50`, token);
    const ghJobs = Array.isArray(jobsBody.jobs) ? jobsBody.jobs : [];
    const latestAttempt = Math.max(1, Number(run.run_attempt) || 1);
    const mappedJobs = expectedJobs.map((expected) => {
      const found = ghJobs.find((j) => String(j.name || '').toLowerCase() === expected.name);
      let conclusion;
      if (found) {
        conclusion = mapConclusion(found.conclusion, found.status);
      } else if (ghJobs.length === 0 && latestAttempt === 1) {
        // Attempt-1 startup_failure before job creation; never borrow latest_attempt > 1 conclusion.
        conclusion = mapConclusion(run.conclusion, run.status);
      } else {
        conclusion = 'unknown';
      }
      return { job_ref: expected.ref, conclusion };
    });
    const runRef = `ref:ci-run-${run.id}`;
    runEvidenceRefs[runRef] = { kind: 'github-run', run_id: run.id, attempt: 1 };
    runs.push({
      run_ref: runRef,
      commit: run.head_sha,
      created_at: isoSeconds(run.created_at),
      attempt: 1,
      latest_attempt: latestAttempt,
      jobs: mappedJobs,
      overall_conclusion: aggregateConclusions(mappedJobs.map((j) => j.conclusion)),
    });
  }

  return {
    tool: { name: 'github-actions-api', version: '2022-11-28' },
    configDigest: workflowConfigDigest,
    scopeDigest: sha256(JSON.stringify({ branch: 'main', event: 'push', workflow: CI_WORKFLOW_REL, expected_jobs: expectedJobs.map((j) => j.name) })),
    runEvidenceRefs,
    payload: {
      branch: 'main',
      event: 'push',
      workflow_ref: 'ref:workflow-ci-main',
      workflow_config_digest: { algorithm: 'sha256', value: workflowConfigDigest },
      expected_job_refs: expectedJobs.map((j) => j.ref),
      window_start: windowStart,
      window_end: windowEnd,
      runs,
      expected_run_count: runs.length,
      run_inventory_ref: 'ref:ci-run-inventory',
    },
    evidence: { window_start: windowStart, window_end: windowEnd, run_count: runs.length, run_ids: rawRuns.map((r) => r.id) },
  };
}

function unknownMetric(slotRef, unit, observedAt) {
  return {
    slot_ref: slotRef,
    status: 'unknown',
    reason: 'not-collected',
    observed_at: observedAt,
    unit,
    source: null,
    population: null,
    payload: null,
  };
}

async function main() {
  const { outDir, skipCi } = parseArgs(process.argv.slice(2));
  const registry = JSON.parse(fs.readFileSync(SLOTS_PATH, 'utf8'));
  const owner = registry.repository.owner;
  const repo = registry.repository.name;
  const commit = resolveCommitSha();
  const observedDate = new Date();
  const observedAt = isoSeconds(observedDate);
  const runId = Math.max(1, Number.parseInt(process.env.GITHUB_RUN_ID || '1', 10) || 1);
  const attempt = Math.max(1, Number.parseInt(process.env.GITHUB_RUN_ATTEMPT || '1', 10) || 1);
  const runRef = `ref:github-run-${runId}-attempt-${attempt}`;

  const slotsByMetric = new Map(registry.slots.map((s) => [s.metric, s]));
  const sourceFiles = listSourceFiles(REPO_ROOT);
  const srcScopeDigest = sha256(JSON.stringify(sourceFiles));

  // Clear stale bundle entries so unknown files can never leak into a closed archive.
  fs.rmSync(path.join(outDir, 'snapshots'), { recursive: true, force: true });
  fs.rmSync(path.join(outDir, 'evidence'), { recursive: true, force: true });
  fs.rmSync(path.join(outDir, 'manifest.json'), { force: true });
  fs.rmSync(path.join(outDir, 'evidence-index.json'), { force: true });
  fs.mkdirSync(path.join(outDir, 'snapshots'), { recursive: true });
  fs.mkdirSync(path.join(outDir, 'evidence'), { recursive: true });

  const writeJson = (relPath, data) => {
    const full = path.join(outDir, relPath);
    fs.mkdirSync(path.dirname(full), { recursive: true });
    fs.writeFileSync(full, `${JSON.stringify(data, null, 2)}\n`, 'utf8');
  };

  writeJson('evidence/slots.json', registry);
  writeJson('evidence/inventory.json', { files: sourceFiles, sha256: srcScopeDigest });

  const refs = {
    [runRef]: { kind: 'github-run', run_id: runId, attempt },
    'ref:inventory-src': { kind: 'artifact-file', path: 'evidence/inventory.json' },
  };
  for (const slot of registry.slots) {
    refs[slot.slot_ref] = { kind: 'artifact-file', path: 'evidence/slots.json' };
  }

  const complexity = measureComplexity(REPO_ROOT, sourceFiles);
  writeJson('evidence/complexity.json', complexity.evidence);
  refs['ref:complexity-summary'] = { kind: 'artifact-file', path: 'evidence/complexity.json' };
  const complexSlot = slotsByMetric.get('complex_functions');

  let ciMetric = unknownMetric(slotsByMetric.get('ci_first_attempt').slot_ref, 'runs', observedAt);
  if (!skipCi) {
    const ci = await measureCiFirstAttempt(owner, repo, observedDate);
    if (ci) {
      writeJson('evidence/ci.json', ci.evidence);
      refs['ref:workflow-ci-main'] = { kind: 'source', path: CI_WORKFLOW_REL, line: 1 };
      refs['ref:job-shellcheck'] = { kind: 'source', path: CI_WORKFLOW_REL, line: 12 };
      refs['ref:job-operational-tests'] = { kind: 'source', path: CI_WORKFLOW_REL, line: 20 };
      refs['ref:ci-run-inventory'] = { kind: 'artifact-file', path: 'evidence/ci.json' };
      Object.assign(refs, ci.runEvidenceRefs);
      const ciSlot = slotsByMetric.get('ci_first_attempt');
      ciMetric = {
        slot_ref: ciSlot.slot_ref,
        status: 'measured',
        reason: null,
        observed_at: observedAt,
        unit: 'runs',
        source: {
          run_ref: runRef,
          attempt,
          tool: ci.tool,
          language: ciSlot.language,
          platform: ciSlot.platform,
          feature_refs: [],
          metric_version: METRIC_VERSION,
          scope_version: ciSlot.scope_version,
          config_digest: { algorithm: 'sha256', value: ci.configDigest },
          scope_digest: { algorithm: 'sha256', value: ci.scopeDigest },
        },
        population: { included_refs: ['ref:ci-run-inventory'], excluded_refs: [] },
        payload: ci.payload,
      };
    }
  }

  const snapshot = {
    contract_version: '1.0',
    snapshot_id: `ref:brokkr-objective-${commit.slice(0, 12)}-${runId}-${attempt}`,
    supersedes_ref: null,
    correction_ref: null,
    repository: { owner, name: repo },
    commit,
    observed_at: observedAt,
    metrics: {
      complex_functions: {
        slot_ref: complexSlot.slot_ref,
        status: 'measured',
        reason: null,
        observed_at: observedAt,
        unit: 'functions',
        source: {
          run_ref: runRef,
          attempt,
          tool: complexity.tool,
          language: complexSlot.language,
          platform: complexSlot.platform,
          feature_refs: [],
          metric_version: METRIC_VERSION,
          scope_version: complexSlot.scope_version,
          config_digest: { algorithm: 'sha256', value: complexity.configDigest },
          scope_digest: { algorithm: 'sha256', value: srcScopeDigest },
        },
        population: { included_refs: ['ref:inventory-src', 'ref:complexity-summary'], excluded_refs: [] },
        payload: complexity.payload,
      },
      unused_candidates: unknownMetric(slotsByMetric.get('unused_candidates').slot_ref, 'candidates', observedAt),
      coverage: unknownMetric(slotsByMetric.get('coverage').slot_ref, 'lines', observedAt),
      ci_first_attempt: ciMetric,
      confirmed_regressions: unknownMetric(slotsByMetric.get('confirmed_regressions').slot_ref, 'regressions', observedAt),
    },
  };

  writeJson('snapshots/brokkr.json', snapshot);
  writeJson('evidence-index.json', { version: '1.0', refs });
  writeJson('manifest.json', {
    contract_version: '1.0',
    repo_owner: owner,
    repo_name: repo,
    commit_sha: commit,
    snapshots: ['snapshots/brokkr.json'],
    evidence_index: 'evidence-index.json',
  });

  console.log(`Generated objective code-health bundle in ${outDir}:`);
  console.log(`  complex_functions: ${complexity.payload.above_threshold_functions}/${complexity.payload.eligible_functions} above ${COMPLEXITY_THRESHOLD} across ${sourceFiles.length} files`);
  console.log(`  ci_first_attempt: ${ciMetric.status === 'measured' ? `${ciMetric.payload.runs.length} runs` : ciMetric.status}`);
}

const isMain = (() => {
  if (!process.argv[1]) return false;
  try {
    return fs.realpathSync(process.argv[1]) === fs.realpathSync(__filename);
  } catch {
    return false;
  }
})();

if (isMain) {
  main().catch((err) => {
    console.error(err);
    process.exit(1);
  });
}
