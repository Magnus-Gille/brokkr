#!/usr/bin/env node
/**
 * workstation-client-drift.mjs — Detect version drift in globally installed
 * owner-workstation CLIs and emit one deduplicated, actionable nudge with
 * exact upgrade and rollback-pin commands (BROKKR-129).
 *
 * Detection and reporting only (maintenance-policy-contract v1); never applies
 * updates automatically.
 *
 * Usage:
 *   node scripts/workstation-client-drift.mjs \
 *     --inventory /path/to/workstation-clients.json \
 *     --observations /path/to/observations.json \
 *     [--state-dir /path/to/state] [--dry-run]
 */

import fs from 'node:fs';
import path from 'node:path';
import crypto from 'node:crypto';
import { fileURLToPath } from 'node:url';

const __filename = fileURLToPath(import.meta.url);
const ID_RE = /^[a-z0-9][a-z0-9._-]{0,63}$/;
const MAX_JSON_BYTES = 1_000_000;

// Strict SemVer 2.0.0 (optional leading 'v'): no leading zeros on numeric
// core or numeric prerelease identifiers, no empty dot-separated segments.
const SEMVER_RE = /^v?(0|[1-9]\d*)\.(0|[1-9]\d*)\.(0|[1-9]\d*)(?:-((?:0|[1-9]\d*|\d*[A-Za-z-][0-9A-Za-z-]*)(?:\.(?:0|[1-9]\d*|\d*[A-Za-z-][0-9A-Za-z-]*))*))?(?:\+([0-9A-Za-z-]+(?:\.[0-9A-Za-z-]+)*))?$/;
const NUMERIC_ID_RE = /^(0|[1-9]\d*)$/;

export function parseSemver(raw) {
  if (typeof raw !== 'string') return null;
  const m = SEMVER_RE.exec(raw.trim());
  if (!m) return null;
  const major = Number(m[1]);
  const minor = Number(m[2]);
  const patch = Number(m[3]);
  if (!Number.isSafeInteger(major) || !Number.isSafeInteger(minor) || !Number.isSafeInteger(patch)) {
    return null;
  }
  const prerelease = m[4] ? m[4].split('.') : [];
  for (const id of prerelease) {
    if (NUMERIC_ID_RE.test(id) && !Number.isSafeInteger(Number(id))) return null;
  }
  return {
    major,
    minor,
    patch,
    prerelease,
    normalized: `${major}.${minor}.${patch}${prerelease.length ? `-${prerelease.join('.')}` : ''}`,
  };
}

function normalizeSemverArg(v) {
  if (typeof v === 'string') return parseSemver(v);
  if (v && typeof v === 'object'
    && Number.isSafeInteger(v.major) && v.major >= 0
    && Number.isSafeInteger(v.minor) && v.minor >= 0
    && Number.isSafeInteger(v.patch) && v.patch >= 0
    && Array.isArray(v.prerelease) && v.prerelease.every((id) => typeof id === 'string')) {
    return v;
  }
  return null;
}

export function compareSemver(a, b) {
  const pa = normalizeSemverArg(a);
  const pb = normalizeSemverArg(b);
  if (!pa || !pb) return null;
  if (pa.major !== pb.major) return pa.major < pb.major ? -1 : 1;
  if (pa.minor !== pb.minor) return pa.minor < pb.minor ? -1 : 1;
  if (pa.patch !== pb.patch) return pa.patch < pb.patch ? -1 : 1;
  const aPre = pa.prerelease;
  const bPre = pb.prerelease;
  if (aPre.length === 0 && bPre.length === 0) return 0;
  if (aPre.length === 0) return 1;
  if (bPre.length === 0) return -1;
  const len = Math.min(aPre.length, bPre.length);
  for (let i = 0; i < len; i += 1) {
    const ai = aPre[i];
    const bi = bPre[i];
    if (ai === bi) continue;
    const aNum = NUMERIC_ID_RE.test(ai);
    const bNum = NUMERIC_ID_RE.test(bi);
    if (aNum && bNum) return Number(ai) < Number(bi) ? -1 : 1;
    if (aNum !== bNum) return aNum ? -1 : 1; // SemVer 2.0.0 §11.4.3: numeric < alphanumeric
    return ai < bi ? -1 : 1;
  }
  if (aPre.length === bPre.length) return 0;
  return aPre.length < bPre.length ? -1 : 1;
}

function readRegularJson(filePath, label, { rejectGroupWorldWritable = false } = {}) {
  let fd;
  let stat;
  try {
    fd = fs.openSync(filePath, fs.constants.O_RDONLY | fs.constants.O_NOFOLLOW);
    stat = fs.fstatSync(fd);
  } catch (err) {
    if (err && err.code === 'ELOOP') throw new Error(`${label} must not be a symlink: ${filePath}`);
    if (err && err.code === 'ENOENT') throw new Error(`${label} not found: ${filePath}`);
    throw new Error(`${label} cannot be opened safely: ${filePath}`);
  }
  try {
    if (!stat.isFile()) throw new Error(`${label} must be a regular non-symlink file`);
    if (stat.size > MAX_JSON_BYTES) throw new Error(`${label} exceeds ${MAX_JSON_BYTES} byte safety cap`);
    if (rejectGroupWorldWritable && (stat.mode & 0o022) !== 0) {
      throw new Error(`${label} must not be group- or world-writable`);
    }
    const raw = fs.readFileSync(fd, 'utf8');
    return JSON.parse(raw);
  } finally {
    fs.closeSync(fd);
  }
}

export function validateInventory(inv) {
  if (!inv || typeof inv !== 'object' || Array.isArray(inv) || inv.schema_version !== 'v1' || !Array.isArray(inv.clients)) {
    throw new Error('inventory must be a v1 object with a clients array');
  }
  const seen = new Set();
  for (const c of inv.clients) {
    if (!c || typeof c !== 'object' || Array.isArray(c)) throw new Error('invalid client entry');
    if (typeof c.id !== 'string' || !ID_RE.test(c.id)) throw new Error(`invalid client id: ${String(c.id)}`);
    if (seen.has(c.id)) throw new Error(`duplicate client id: ${c.id}`);
    seen.add(c.id);
    for (const field of ['package', 'expected_source', 'host', 'upgrade_command', 'rollback_pin_template']) {
      if (typeof c[field] !== 'string' || c[field].trim() === '' || /[\r\n]/.test(c[field])) {
        throw new Error(`client ${c.id} missing or invalid ${field}`);
      }
    }
    if (!c.rollback_pin_template.includes('{installed}')) {
      throw new Error(`client ${c.id} rollback_pin_template must include {installed}`);
    }
  }
  return inv;
}

function validateObservations(obs) {
  if (!obs || typeof obs !== 'object' || Array.isArray(obs)
    || !obs.clients || typeof obs.clients !== 'object' || Array.isArray(obs.clients)) {
    throw new Error('observations must be an object with a clients map');
  }
  return obs.clients;
}

function fingerprintFor(finding) {
  const material = JSON.stringify([
    finding.id,
    finding.package,
    finding.host,
    finding.status,
    finding.installed ?? null,
    finding.published ?? null,
    finding.gateway_required ?? null,
    finding.upgrade_command,
    finding.rollback_pin ?? null,
  ]);
  return crypto.createHash('sha256').update(material).digest('hex').slice(0, 16);
}

export function evaluateClient(client, rawObs) {
  const obs = (rawObs && typeof rawObs === 'object' && !Array.isArray(rawObs)) ? rawObs : {};
  const installedRaw = Object.hasOwn(obs, 'installed_version') ? obs.installed_version : null;
  const publishedRaw = Object.hasOwn(obs, 'published_version') ? obs.published_version : null;
  const gatewayRaw = Object.hasOwn(obs, 'gateway_min_version') ? obs.gateway_min_version : null;

  const installed = installedRaw != null ? parseSemver(installedRaw) : null;
  const published = publishedRaw != null ? parseSemver(publishedRaw) : null;
  const gatewayMin = gatewayRaw != null ? parseSemver(gatewayRaw) : null;

  const badInstalled = installedRaw != null && !installed;
  const badPublished = publishedRaw != null && !published;
  const badGateway = gatewayRaw != null && !gatewayMin;

  let status = 'ok';
  let summary = 'up to date';

  if (badInstalled || badPublished || badGateway) {
    status = 'unknown';
    summary = 'unparseable version observation (fail-closed)';
  } else if (!installed) {
    status = 'missing';
    summary = 'not installed';
  } else if (gatewayMin && compareSemver(installed, gatewayMin) < 0) {
    status = 'incompatible';
    summary = `installed ${installed.normalized} is below gateway-required ${gatewayMin.normalized}`;
  } else if (published && compareSemver(installed, published) < 0) {
    status = 'drifted';
    summary = `installed ${installed.normalized} is behind published ${published.normalized}`;
  } else if (!published && !gatewayMin) {
    status = 'unknown';
    summary = 'no published or gateway-required version observed';
  }

  const rollbackPin = installed
    ? client.rollback_pin_template.replaceAll('{installed}', installed.normalized)
    : null;

  const finding = {
    id: client.id,
    package: client.package,
    host: client.host,
    expected_source: client.expected_source,
    status,
    installed: installed ? installed.normalized : installedRaw,
    published: published ? published.normalized : publishedRaw,
    gateway_required: gatewayMin ? gatewayMin.normalized : gatewayRaw,
    upgrade_command: client.upgrade_command,
    rollback_pin: rollbackPin,
    summary,
  };
  finding.fingerprint = fingerprintFor(finding);
  return finding;
}

export function formatNudge(finding) {
  const lines = [
    `[brokkr-deps] Global client ${finding.status.toUpperCase()}: ${finding.id} (${finding.package}) on ${finding.host}`,
    `  Status: ${finding.summary}`,
    `  Upgrade:  ${finding.upgrade_command}`,
  ];
  if (finding.rollback_pin) {
    lines.push(`  Rollback: ${finding.rollback_pin}`);
  }
  return lines.join('\n');
}

function assertSafeStateDir(stateDir, { create = false } = {}) {
  let stat;
  try {
    stat = fs.lstatSync(stateDir);
  } catch (err) {
    if (err && err.code === 'ENOENT') {
      if (!create) return false;
      fs.mkdirSync(stateDir, { recursive: true, mode: 0o700 });
      stat = fs.lstatSync(stateDir);
    } else {
      throw new Error(`cannot inspect state-dir: ${stateDir}`);
    }
  }
  if (stat.isSymbolicLink() || !stat.isDirectory()) {
    throw new Error('state-dir must be a regular non-symlink directory');
  }
  return true;
}

function loadDedupState(stateDir, stateFile) {
  if (!assertSafeStateDir(stateDir, { create: false })) return {};
  let stat;
  try {
    stat = fs.lstatSync(stateFile);
  } catch (err) {
    if (err && err.code === 'ENOENT') return {};
    throw new Error('cannot inspect dedup state file');
  }
  if (stat.isSymbolicLink() || !stat.isFile()) {
    throw new Error('dedup state file must be a regular non-symlink file');
  }
  const parsed = readRegularJson(stateFile, 'dedup state file');
  if (!parsed || typeof parsed !== 'object' || Array.isArray(parsed)) {
    throw new Error('corrupt dedup state file');
  }
  const clean = Object.create(null);
  for (const [k, v] of Object.entries(parsed)) {
    if (typeof v !== 'string') throw new Error(`corrupt dedup state entry for ${k}`);
    clean[k] = v;
  }
  return clean;
}

function saveDedupState(stateDir, stateFile, data) {
  assertSafeStateDir(stateDir, { create: true });
  try {
    const existing = fs.lstatSync(stateFile);
    if (existing.isSymbolicLink() || !existing.isFile()) {
      throw new Error('dedup state target must be a regular non-symlink file');
    }
  } catch (err) {
    if (!(err && err.code === 'ENOENT')) throw err;
  }
  const tmp = path.join(stateDir, `.client-drift-state.${crypto.randomBytes(8).toString('hex')}.tmp`);
  try {
    fs.writeFileSync(tmp, `${JSON.stringify(data, null, 2)}\n`, { mode: 0o600, flag: 'wx' });
    fs.renameSync(tmp, stateFile);
  } catch (err) {
    try { fs.unlinkSync(tmp); } catch { /* ignore cleanup error */ }
    throw err;
  }
}

export function reconcileDrift({ inventory, observations, stateDir = null, dryRun = false }) {
  validateInventory(inventory);
  const obsById = validateObservations(observations);

  const stateFile = stateDir ? path.join(stateDir, 'workstation-client-drift.json') : null;
  const prevState = stateFile ? loadDedupState(stateDir, stateFile) : Object.create(null);
  // Build nextState strictly from active inventory clients (pruning removed IDs).
  const nextState = {};

  const findings = [];
  const nudges = [];

  for (const client of inventory.clients) {
    const clientObs = Object.hasOwn(obsById, client.id) ? obsById[client.id] : {};
    const finding = evaluateClient(client, clientObs);
    const needsNudge = finding.status === 'incompatible' || finding.status === 'drifted' || finding.status === 'missing';
    const prevFp = Object.hasOwn(prevState, client.id) ? prevState[client.id] : null;

    if (needsNudge) {
      if (prevFp === finding.fingerprint) {
        finding.nudge_emitted = false;
        finding.deduplicated = true;
      } else {
        finding.nudge_emitted = true;
        finding.deduplicated = false;
        const message = formatNudge(finding);
        finding.nudge_message = message;
        nudges.push({ id: client.id, status: finding.status, fingerprint: finding.fingerprint, message });
      }
      nextState[client.id] = finding.fingerprint;
    } else {
      finding.nudge_emitted = false;
      finding.deduplicated = false;
      if (finding.status === 'unknown' && prevFp !== null) {
        // Preserve prior dedup state across transient unknown observations.
        nextState[client.id] = prevFp;
      }
    }
    findings.push(finding);
  }

  if (stateFile && !dryRun) {
    saveDedupState(stateDir, stateFile, nextState);
  }

  return {
    schema_version: 'v1',
    policy: 'detect-and-report-only',
    checked: findings.length,
    drifted: findings.filter((f) => f.status === 'drifted' || f.status === 'incompatible' || f.status === 'missing').length,
    unknown: findings.filter((f) => f.status === 'unknown').length,
    nudges_emitted: nudges.length,
    findings,
    nudges,
  };
}

function requireFlagValue(argv, idx, flag) {
  const val = argv[idx + 1];
  if (val === undefined || val === '' || val.startsWith('-')) {
    throw new Error(`${flag} requires a non-flag value`);
  }
  return val;
}

function parseArgs(argv) {
  const opts = {
    inventory: process.env.BROKKR_CLIENT_INVENTORY || '',
    observations: '',
    stateDir: process.env.BROKKR_STATE_DIR || '',
    dryRun: false,
  };
  for (let i = 0; i < argv.length; i += 1) {
    if (argv[i] === '--inventory') { opts.inventory = requireFlagValue(argv, i, '--inventory'); i += 1; }
    else if (argv[i] === '--observations') { opts.observations = requireFlagValue(argv, i, '--observations'); i += 1; }
    else if (argv[i] === '--state-dir') { opts.stateDir = requireFlagValue(argv, i, '--state-dir'); i += 1; }
    else if (argv[i] === '--dry-run') { opts.dryRun = true; }
    else { throw new Error(`Unknown argument: ${argv[i]}`); }
  }
  return opts;
}

const isMain = (() => {
  if (!process.argv[1]) return false;
  try { return fs.realpathSync(process.argv[1]) === fs.realpathSync(__filename); }
  catch { return false; }
})();

if (isMain) {
  try {
    const opts = parseArgs(process.argv.slice(2));
    if (!opts.inventory || !opts.observations) {
      throw new Error('--inventory and --observations are required');
    }
    const inventory = readRegularJson(opts.inventory, 'inventory', { rejectGroupWorldWritable: true });
    const observations = readRegularJson(opts.observations, 'observations');
    const report = reconcileDrift({
      inventory,
      observations,
      stateDir: opts.stateDir || null,
      dryRun: opts.dryRun,
    });
    process.stdout.write(`${JSON.stringify(report, null, 2)}\n`);
  } catch (err) {
    process.stderr.write(`brokkr workstation-client-drift: ${err.message}\n`);
    process.exit(2);
  }
}
