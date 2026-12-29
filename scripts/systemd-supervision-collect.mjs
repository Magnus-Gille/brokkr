#!/usr/bin/env node
// Read-only systemd supervision producer for BROKKR-176.
//
// Collects bounded, sanitized unit declarations and content-blind observations
// via read-only `systemctl show` queries and validates all three emitted JSON
// artifacts against the pinned v1 schemas before atomically writing them.
import { execFileSync } from "node:child_process";
import fs from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";
import { checkSchema, schemaErrors, strictUtc } from "./lib/maintenance-policy-contract.mjs";

const ROOT = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "..");
const REPLAY_OPT_IN = "BROKKR_SYSTEMD_COLLECT_ALLOW_REPLAY";
const MAX_REGISTRY_BYTES = 1024 * 1024;
const MAX_NODE_MAP_BYTES = 64 * 1024;
const MAX_TOTAL_UNITS = 512;
const MAX_INTERVAL_SECONDS = 31536000;
const MAX_COUNT = 100000;
const CANONICAL_NOTIFIER_PROBE = "brokkr-systemd-failure@brokkr-probe.service";
const CANONICAL_FAILURE_TARGET = "brokkr-systemd-failure@%n.service";

const ID_RE = /^[a-z][a-z0-9-]{2,62}$/;
const UNIT_BASE_RE = /^(?!.*[\r\n])[A-Za-z0-9:_.@-]+$/;
const UNIT_NAME_RE = /^(?!.*[\r\n])[A-Za-z0-9:_.@-]+\.(?:service|timer)$/;
const SUB_STATE_RE = /^[A-Za-z0-9_-]{1,32}$/;
const SSH_TARGET_RE = /^[A-Za-z0-9][A-Za-z0-9._@:-]{0,127}$/;
const DURATION_PART_RE = /^(\d+(?:\.\d+)?)(usec|us|msec|ms|seconds|second|sec|s|minutes|minute|min|m|hours|hour|hr|h|days|day|d|weeks|week|w|months|month|M|years|year|y)?$/;
const CALENDAR_EXTRACT_RE = /OnCalendar=([^;}]+)/;
const MONOTONIC_EXTRACT_RE = /(On(?:Boot|Startup|UnitActive|UnitInactive))(?:U)?Sec=([^;}]+)/g;
const SYSTEMD_UTC_RE = /^(?:[A-Za-z]{3}\s+)?(\d{4}-\d{2}-\d{2})\s+(\d{2}:\d{2}:\d{2})\s+UTC$/;

const SCOPES = new Set(["system", "user"]);
const ACTIVE_STATES = new Set(["active", "inactive", "failed", "activating", "deactivating", "unknown"]);
const UNIT_RESULTS = new Set([
  "success", "exit-code", "signal", "core-dump", "watchdog", "oom-kill",
  "timeout", "start-limit-hit", "resources", "protocol", "condition", "unknown",
]);
const UNIT_MS_FACTORS = Object.freeze({
  usec: 0.001, us: 0.001,
  msec: 1, ms: 1,
  seconds: 1000, second: 1000, sec: 1000, s: 1000,
  minutes: 60000, minute: 60000, min: 60000, m: 60000,
  hours: 3600000, hour: 3600000, hr: 3600000, h: 3600000,
  days: 86400000, day: 86400000, d: 86400000,
  weeks: 604800000, week: 604800000, w: 604800000,
  months: 2629800000, month: 2629800000, M: 2629800000,
  years: 31557600000, year: 31557600000, y: 31557600000,
});
const DURATION_DIVISORS = [
  [86400000, "d"],
  [3600000, "h"],
  [60000, "m"],
  [1000, "s"],
];
const SERVICE_PROPERTIES = [
  "LoadState", "ActiveState", "SubState", "Result", "NRestarts", "Type",
  "Restart", "RestartUSec", "StartLimitIntervalUSec", "StartLimitBurst",
  "TimeoutStartUSec", "TimeoutStopUSec", "RuntimeMaxUSec", "OOMPolicy",
  "OnFailure", "WatchdogUSec",
];
const TIMER_PROPERTIES = [
  "LoadState", "ActiveState", "SubState", "Result",
  "StartLimitIntervalUSec", "StartLimitBurst", "OnFailure", "Unit",
  "TimersCalendar", "TimersMonotonic", "Persistent", "AccuracyUSec",
  "LastTriggerUSec", "NextElapseUSecRealtime",
];
const SERVICE_ALLOWSET = new Set(SERVICE_PROPERTIES);
const TIMER_ALLOWSET = new Set(TIMER_PROPERTIES);
const NOTIFIER_ALLOWSET = new Set(["LoadState"]);
const SCHEMA_FILES = Object.freeze({
  registry: "docs/grimnir-systemd-registry-input-v1.schema.json",
  declarations: "docs/systemd-unit-declarations-v1.schema.json",
  observations: "docs/systemd-supervision-observations-v1.schema.json",
});

const plain = (v) => v !== null && typeof v === "object" && !Array.isArray(v);
const has = (v, k) => plain(v) && Object.hasOwn(v, k);
const die = () => { throw new Error("rejected"); };
const unitKey = (nodeId, scope, name) => `${nodeId}\u0000${scope}\u0000${name}`;
const formatUtc = (ms) => new Date(Math.floor(ms / 1000) * 1000).toISOString().replace(".000Z", "Z");
const clockNow = () => formatUtc(Date.now());
const unknownHeartbeat = () => ({ app_heartbeat: "unknown", live_lock_fixture: "unknown" });
const naHeartbeat = () => ({ app_heartbeat: "not-applicable", live_lock_fixture: "not-applicable" });

function parseArgMap(argv) {
  const allowed = new Set(["--registry", "--out-dir", "--mode", "--node-map", "--now"]);
  const map = {};
  for (let i = 0; i < argv.length; i += 1) {
    const flag = argv[i];
    if (!allowed.has(flag) || has(map, flag.slice(2))) die();
    const val = argv[i + 1];
    if (!val || val.startsWith("--")) die();
    map[flag.slice(2)] = val;
    i += 1;
  }
  return map;
}

function validateModeAndTime(map) {
  const mode = map.mode ?? "local";
  if (mode !== "local" && mode !== "ssh") die();
  if (mode === "ssh" && !has(map, "node-map")) die();
  if (has(map, "now") && (process.env[REPLAY_OPT_IN] !== "1" || !strictUtc(map.now))) die();
  return mode;
}

function parseArgs(argv) {
  const map = parseArgMap(argv);
  if (!has(map, "registry") || !has(map, "out-dir")) die();
  const mode = validateModeAndTime(map);
  return {
    registryPath: map.registry,
    outDir: map["out-dir"],
    mode,
    nodeMapPath: map["node-map"] ?? null,
    observedAt: map.now ?? clockNow(),
  };
}

function readJsonBounded(filePath, maxBytes) {
  let stat;
  try { stat = fs.statSync(filePath); } catch { die(); }
  if (!stat.isFile() || stat.size < 2 || stat.size > maxBytes) die();
  try { return JSON.parse(fs.readFileSync(filePath, "utf8")); } catch { die(); }
}

function loadSchemas() {
  const schemas = {};
  for (const [key, rel] of Object.entries(SCHEMA_FILES)) {
    try {
      schemas[key] = JSON.parse(fs.readFileSync(path.join(ROOT, rel), "utf8"));
      checkSchema(schemas[key]);
    } catch { die(); }
  }
  return schemas;
}

function loadNodeMap(filePath) {
  const raw = readJsonBounded(filePath, MAX_NODE_MAP_BYTES);
  if (!plain(raw)) die();
  const map = new Map();
  for (const [nodeId, target] of Object.entries(raw)) {
    if (!ID_RE.test(nodeId) || typeof target !== "string") die();
    if (target !== "local" && !SSH_TARGET_RE.test(target)) die();
    map.set(nodeId, target);
  }
  return map;
}

function detectUnitSuffix(rawName) {
  if (rawName.endsWith(".service")) return ".service";
  return rawName.endsWith(".timer") ? ".timer" : null;
}

function normalizeUnitName(rawName, type) {
  const expected = `.${type}`;
  if (rawName.startsWith("-") || rawName.endsWith(`${expected}${expected}`)) die();
  const actual = detectUnitSuffix(rawName);
  if (actual !== null && actual !== expected) die();
  const base = actual === null ? rawName : rawName.slice(0, -actual.length);
  if (!base || !UNIT_BASE_RE.test(base) || detectUnitSuffix(base) !== null) die();
  return `${base}${expected}`;
}

function sanitizeUnitEntry(unit, targetNodeId, owner, seenKeys) {
  if (!plain(unit) || typeof unit.name !== "string") die();
  if (unit.type !== "service" && unit.type !== "timer") die();
  const scope = unit.scope ?? "system";
  if (!SCOPES.has(scope)) die();
  const effective = normalizeUnitName(unit.name, unit.type);
  if (effective.length > 128 || !UNIT_NAME_RE.test(effective)) die();
  const key = unitKey(targetNodeId, scope, effective);
  if (seenKeys.has(key)) die();
  seenKeys.add(key);
  return {
    clean: { name: effective, type: unit.type, scope },
    record: { key, target_node_id: targetNodeId, scope, name: effective, owner, type: unit.type },
  };
}

function sanitizeComponentUnits(component, seenKeys) {
  const declared = component.systemd_units ?? [];
  if (!Array.isArray(declared) || declared.length > 32) die();
  if (declared.length > 0 && (typeof component.target_node_id !== "string" || !ID_RE.test(component.target_node_id))) die();
  const cleanUnits = [];
  const records = [];
  for (const unit of declared) {
    const { clean, record } = sanitizeUnitEntry(unit, component.target_node_id, component.name, seenKeys);
    cleanUnits.push(clean);
    records.push(record);
  }
  return { cleanUnits, records };
}

function sanitizeComponent(comp, seenComponents, seenKeys) {
  if (!plain(comp) || typeof comp.name !== "string" || !ID_RE.test(comp.name)) die();
  if (seenComponents.has(comp.name)) die();
  seenComponents.add(comp.name);
  const { cleanUnits, records } = sanitizeComponentUnits(comp, seenKeys);
  const projected = { name: comp.name };
  if (typeof comp.target_node_id === "string") projected.target_node_id = comp.target_node_id;
  if (has(comp, "systemd_units")) projected.systemd_units = cleanUnits;
  return { projected, records };
}

function sanitizeRegistry(raw) {
  if (!plain(raw) || !Array.isArray(raw.components)) die();
  if (raw.components.length === 0 || raw.components.length > 128) die();
  const seenComponents = new Set();
  const seenKeys = new Set();
  const components = [];
  const units = [];
  for (const comp of raw.components) {
    const { projected, records } = sanitizeComponent(comp, seenComponents, seenKeys);
    components.push(projected);
    units.push(...records);
    if (units.length > MAX_TOTAL_UNITS) die();
  }
  if (units.length === 0) die();
  return { sanitized: { components }, units };
}

function parseShowOutput(raw, allowset) {
  const props = Object.create(null);
  if (typeof raw !== "string") return props;
  for (const line of raw.split("\n")) {
    const eq = line.indexOf("=");
    if (eq <= 0) continue;
    const key = line.slice(0, eq);
    if (!allowset.has(key)) continue;
    props[key] = line.slice(eq + 1).replace(/\r$/, "").trim();
  }
  return props;
}

function formatMsDuration(totalMs) {
  if (totalMs === 0) return "0s";
  for (const [divisor, suffix] of DURATION_DIVISORS) {
    if (totalMs % divisor === 0) return `${totalMs / divisor}${suffix}`;
  }
  return `${totalMs}ms`;
}

function sumDurationParts(parts) {
  let totalMs = 0;
  for (const part of parts) {
    const match = DURATION_PART_RE.exec(part);
    if (!match) return null;
    const amount = Number(match[1]);
    if (!Number.isFinite(amount)) return null;
    totalMs += amount * UNIT_MS_FACTORS[match[2] ?? "s"];
  }
  const rounded = Math.round(totalMs);
  return Number.isSafeInteger(rounded) && rounded >= 0 ? rounded : null;
}

function normalizeDuration(raw) {
  if (typeof raw !== "string") return null;
  const trimmed = raw.trim();
  if (!trimmed || trimmed === "[not set]" || trimmed === "n/a" || trimmed === "unset") return null;
  if (trimmed === "infinity") return "infinity";
  const totalMs = sumDurationParts(trimmed.split(/\s+/));
  if (totalMs === null) return null;
  return formatMsDuration(totalMs);
}

function durationToMs(normalized) {
  if (!normalized || normalized === "infinity") return null;
  const totalMs = sumDurationParts([normalized]);
  if (totalMs === null || totalMs <= 0) return null;
  return totalMs <= MAX_INTERVAL_SECONDS * 1000 ? totalMs : null;
}

function parseBoolean(raw) {
  if (raw === "yes" || raw === "true") return true;
  if (raw === "no" || raw === "false") return false;
  return null;
}

function parseCount(raw) {
  if (typeof raw !== "string" || !/^\d+$/.test(raw)) return null;
  const n = Number(raw);
  return Number.isSafeInteger(n) && n >= 0 && n <= MAX_COUNT ? n : null;
}

function parseUtcTimestamp(raw) {
  if (typeof raw !== "string") return null;
  const trimmed = raw.trim();
  if (!trimmed || trimmed === "n/a" || trimmed === "0" || trimmed === "infinity") return null;
  if (strictUtc(trimmed)) return trimmed;
  const match = SYSTEMD_UTC_RE.exec(trimmed);
  if (match) {
    const candidate = `${match[1]}T${match[2]}Z`;
    return strictUtc(candidate) ? candidate : null;
  }
  return null;
}

function extractCalendarDirective(raw) {
  if (typeof raw !== "string" || !raw.trim()) return null;
  const match = CALENDAR_EXTRACT_RE.exec(raw);
  if (!match) return null;
  const value = match[1].trim();
  return value && value.length <= 256 ? value : null;
}

function extractMonotonicDirectives(raw) {
  if (typeof raw !== "string" || !raw.trim()) return [];
  const entries = [];
  for (const match of raw.matchAll(MONOTONIC_EXTRACT_RE)) {
    const directive = `${match[1]}Sec`;
    const duration = normalizeDuration(match[2]);
    if (duration !== null && duration !== "infinity") {
      entries.push({ directive, duration });
    }
  }
  return entries;
}

function normalizeFailureTarget(token, unitName) {
  if (token === CANONICAL_FAILURE_TARGET) return token;
  if (token === `brokkr-systemd-failure@${unitName}.service`) return CANONICAL_FAILURE_TARGET;
  return token;
}

function parseOnFailure(raw, unitName) {
  if (typeof raw !== "string" || !raw.trim()) return undefined;
  const tokens = raw.trim().split(/\s+/).filter(Boolean).map((t) => normalizeFailureTarget(t, unitName));
  if (tokens.length === 0) return undefined;
  return tokens.length === 1 ? tokens[0] : tokens;
}

function runSystemctl(mode, nodeMap, targetNodeId, args) {
  if (mode === "ssh") {
    const target = nodeMap.get(targetNodeId);
    if (!target) die();
    if (target !== "local") {
      return execFileSync(
        "ssh",
        ["-o", "BatchMode=yes", "-o", "ConnectTimeout=10", "--", target, "systemctl", ...args],
        { encoding: "utf8", timeout: 20000, stdio: ["ignore", "pipe", "ignore"] },
      );
    }
  }
  return execFileSync(
    "systemctl",
    args,
    { encoding: "utf8", timeout: 15000, stdio: ["ignore", "pipe", "ignore"] },
  );
}

function probeNotifier(mode, nodeMap, targetNodeId) {
  let raw;
  try {
    raw = runSystemctl(mode, nodeMap, targetNodeId, ["show", "--property=LoadState", "--", CANONICAL_NOTIFIER_PROBE]);
  } catch {
    return "unknown";
  }
  const loadState = parseShowOutput(raw, NOTIFIER_ALLOWSET).LoadState;
  if (loadState === "loaded") return "available";
  if (loadState === "not-found" || loadState === "masked") return "absent";
  return "unknown";
}

function collectUnitProps(mode, nodeMap, unit) {
  const properties = unit.type === "timer" ? TIMER_PROPERTIES : SERVICE_PROPERTIES;
  const allowset = unit.type === "timer" ? TIMER_ALLOWSET : SERVICE_ALLOWSET;
  const args = ["show", "--timestamp=utc"];
  if (unit.scope === "user") args.push("--user");
  for (const prop of properties) args.push(`--property=${prop}`);
  args.push("--", unit.name);
  try {
    return parseShowOutput(runSystemctl(mode, nodeMap, unit.target_node_id, args), allowset);
  } catch {
    return null;
  }
}

function assignDuration(directives, key, raw, allowZero = true) {
  const value = normalizeDuration(raw);
  if (value === null) return;
  if (!allowZero && value === "0s") return;
  directives[key] = value;
}

function assignSmallString(directives, key, raw) {
  if (typeof raw === "string" && raw.length > 0 && raw.length <= 32) {
    directives[key] = raw;
  }
}

function assignCommonDirectives(directives, props, unitName) {
  const interval = normalizeDuration(props.StartLimitIntervalUSec);
  if (interval !== null) directives.StartLimitIntervalSec = interval;
  const burst = parseCount(props.StartLimitBurst);
  if (burst !== null) directives.StartLimitBurst = String(burst);
  const onFailure = parseOnFailure(props.OnFailure, unitName);
  if (onFailure !== undefined) directives.OnFailure = onFailure;
}

function buildServiceDirectives(props, unitName) {
  const directives = {};
  assignSmallString(directives, "Type", props.Type);
  assignSmallString(directives, "Restart", props.Restart);
  if (props.Restart !== "no") assignDuration(directives, "RestartSec", props.RestartUSec);
  assignCommonDirectives(directives, props, unitName);
  assignDuration(directives, "TimeoutStartSec", props.TimeoutStartUSec);
  assignDuration(directives, "TimeoutStopSec", props.TimeoutStopUSec);
  assignDuration(directives, "RuntimeMaxSec", props.RuntimeMaxUSec);
  assignSmallString(directives, "OOMPolicy", props.OOMPolicy);
  const watchdog = normalizeDuration(props.WatchdogUSec);
  if (watchdog !== null && watchdog !== "0s" && watchdog !== "infinity") {
    directives.WatchdogSec = watchdog;
  }
  return directives;
}

function buildTimerDirectives(props, unitName) {
  const directives = {};
  assignCommonDirectives(directives, props, unitName);
  if (typeof props.Unit === "string" && UNIT_BASE_RE.test(props.Unit)) directives.Unit = props.Unit;
  const calendar = extractCalendarDirective(props.TimersCalendar);
  if (calendar !== null) directives.OnCalendar = calendar;
  const monotonic = extractMonotonicDirectives(props.TimersMonotonic);
  for (const entry of monotonic) directives[entry.directive] = entry.duration;
  const persistent = parseBoolean(props.Persistent);
  if (persistent === true || (persistent !== null && calendar !== null)) directives.Persistent = persistent;
  assignDuration(directives, "AccuracySec", props.AccuracyUSec);
  return { directives, timerClass: classifyTimer(calendar, monotonic.length > 0) };
}

function classifyTimer(calendar, hasMonotonic) {
  if (calendar !== null && !hasMonotonic) return "calendar";
  if (hasMonotonic && calendar === null) return "monotonic";
  return null;
}

function buildDeclaration(unit, props) {
  if (!props || props.LoadState !== "loaded") return null;
  if (unit.type === "timer") {
    const { directives, timerClass } = buildTimerDirectives(props, unit.name);
    return {
      declaration: {
        target_node_id: unit.target_node_id,
        scope: unit.scope,
        name: unit.name,
        failure_handler_role: "none",
        directives,
        heartbeat: naHeartbeat(),
        readiness: "not-applicable",
      },
      timerClass,
    };
  }
  const directives = buildServiceDirectives(props, unit.name);
  const isOneshot = directives.Type === "oneshot";
  return {
    declaration: {
      target_node_id: unit.target_node_id,
      scope: unit.scope,
      name: unit.name,
      failure_handler_role: "none",
      directives,
      heartbeat: isOneshot ? naHeartbeat() : unknownHeartbeat(),
      readiness: isOneshot ? "not-applicable" : "unknown",
    },
    timerClass: null,
  };
}

function isUserFailureReference(sourceUnit, declaration, targetUnit) {
  if (sourceUnit.key === targetUnit.key || sourceUnit.scope !== "user") return false;
  if (sourceUnit.target_node_id !== targetUnit.target_node_id || sourceUnit.owner !== targetUnit.owner) return false;
  const target = declaration?.directives?.OnFailure;
  return target === targetUnit.name;
}

function markTerminalHandlers(declarationByKey, units) {
  for (const unit of units) {
    if (unit.scope !== "user" || unit.type !== "service") continue;
    const decl = declarationByKey.get(unit.key);
    if (!decl || decl.directives.Type !== "oneshot" || has(decl.directives, "OnFailure")) continue;
    const referenced = units.some((src) => isUserFailureReference(src, declarationByKey.get(src.key), unit));
    if (referenced) decl.failure_handler_role = "terminal";
  }
}

const mapActiveState = (raw) => (ACTIVE_STATES.has(raw) ? raw : "unknown");
const mapSubState = (raw) => (typeof raw === "string" && SUB_STATE_RE.test(raw) ? raw : "unknown");
const mapUnitResult = (raw) => (UNIT_RESULTS.has(raw) ? raw : "unknown");

function buildRestartWindow(props, observedMs, observedAt) {
  const count = parseCount(props.NRestarts);
  const intervalMs = durationToMs(normalizeDuration(props.StartLimitIntervalUSec));
  if (count === null || intervalMs === null) return null;
  return { count, window_start: formatUtc(observedMs - intervalMs), window_end: observedAt };
}

function buildWatchdogResult(props) {
  const configured = normalizeDuration(props.WatchdogUSec);
  if (configured === null || configured === "0s" || configured === "infinity") return "not-requested";
  if (props.Result === "watchdog") return "timeout";
  if (props.ActiveState === "active" && props.Result === "success") return "ok";
  return "unknown";
}

function buildOomResult(props, unitType) {
  if (unitType === "timer") return "not-applicable";
  if (props.Result === "oom-kill") return "killed";
  if (mapActiveState(props.ActiveState) === "unknown") return "unknown";
  if (props.Type === "oneshot") return "not-applicable";
  return "none";
}

function mapTimerLastResult(props, lastRunAt) {
  if (props.ActiveState === "unknown") return "unknown";
  if (props.Result === "success") return lastRunAt === null ? "not-run" : "success";
  return UNIT_RESULTS.has(props.Result) ? "failed" : "unknown";
}

function buildTimerObservation(props, timerClass) {
  const lastRunAt = parseUtcTimestamp(props.LastTriggerUSec);
  const nextRunAt = parseUtcTimestamp(props.NextElapseUSecRealtime);
  const lastResult = mapTimerLastResult(props, lastRunAt);
  const persistent = timerClass === "calendar" ? parseBoolean(props.Persistent) : null;
  return { last_run_at: lastRunAt, next_run_at: nextRunAt, last_result: lastResult, missed_runs: null, persistent };
}

function buildUnknownObservation(unit) {
  return {
    target_node_id: unit.target_node_id,
    scope: unit.scope,
    name: unit.name,
    result: { active_state: "unknown", sub_state: "unknown", result: "unknown" },
    restart: null,
    watchdog: { result: unit.type === "timer" ? "not-requested" : "unknown" },
    oom: { result: unit.type === "timer" ? "not-applicable" : "unknown" },
    timer: unit.type === "timer" ? { last_run_at: null, next_run_at: null, last_result: "unknown", missed_runs: null, persistent: null } : null,
  };
}

function buildObservation(unit, props, timerClass, observedMs, observedAt) {
  if (!props || props.LoadState !== "loaded") return buildUnknownObservation(unit);
  const isTimer = unit.type === "timer";
  return {
    target_node_id: unit.target_node_id,
    scope: unit.scope,
    name: unit.name,
    result: {
      active_state: mapActiveState(props.ActiveState),
      sub_state: mapSubState(props.SubState),
      result: mapUnitResult(props.Result),
    },
    restart: isTimer ? null : buildRestartWindow(props, observedMs, observedAt),
    watchdog: { result: isTimer ? "not-requested" : buildWatchdogResult(props) },
    oom: { result: buildOomResult(props, unit.type) },
    timer: isTimer ? buildTimerObservation(props, timerClass) : null,
  };
}

function collectNotifiers(mode, nodeMap, units) {
  const systemNodes = [...new Set(units.filter((u) => u.scope === "system").map((u) => u.target_node_id))].sort();
  return systemNodes.map((nodeId) => ({
    target_node_id: nodeId,
    status: probeNotifier(mode, nodeMap, nodeId),
  }));
}

function validateSchema(schema, value) {
  if (schemaErrors(schema, value).length > 0) die();
}

function prepareRegistry(args, registrySchema) {
  const rawRegistry = readJsonBounded(args.registryPath, MAX_REGISTRY_BYTES);
  validateSchema(registrySchema, rawRegistry);
  const { sanitized, units } = sanitizeRegistry(rawRegistry);
  validateSchema(registrySchema, sanitized);
  const nodeMap = args.mode === "ssh" ? loadNodeMap(args.nodeMapPath) : new Map();
  if (args.mode === "ssh") {
    for (const unit of units) if (!nodeMap.has(unit.target_node_id)) die();
  }
  return { sanitized, units, nodeMap };
}

function collectAll(args, schemas) {
  const { sanitized, units, nodeMap } = prepareRegistry(args, schemas.registry);
  const observedMs = Date.parse(args.observedAt);
  const declarationByKey = new Map();
  const observations = [];
  for (const unit of units) {
    const props = collectUnitProps(args.mode, nodeMap, unit);
    const built = buildDeclaration(unit, props);
    if (built) declarationByKey.set(unit.key, built.declaration);
    observations.push(buildObservation(unit, props, built?.timerClass ?? null, observedMs, args.observedAt));
  }
  markTerminalHandlers(declarationByKey, units);
  const artifacts = {
    registry: sanitized,
    declarations: {
      kind: "systemd-unit-declarations",
      schema_version: "v1",
      topology_authority: "grimnir-service-registry",
      units: units.filter((u) => declarationByKey.has(u.key)).map((u) => declarationByKey.get(u.key)),
    },
    observations: {
      kind: "systemd-supervision-observations",
      schema_version: "v1",
      observed_at: args.observedAt,
      notifiers: collectNotifiers(args.mode, nodeMap, units),
      units: observations,
    },
  };
  for (const key of ["registry", "declarations", "observations"]) {
    validateSchema(schemas[key], artifacts[key]);
  }
  return artifacts;
}

function writeArtifactsAtomic(outDir, artifacts) {
  fs.mkdirSync(outDir, { recursive: true });
  const files = ["registry.json", "declarations.json", "observations.json"];
  const suffix = `.tmp-${process.pid}-${Date.now()}`;
  const written = [];
  try {
    for (const name of files) {
      const key = name.slice(0, -5);
      const tmpPath = path.join(outDir, `${name}${suffix}`);
      written.push({ tmpPath, finalPath: path.join(outDir, name) });
      fs.writeFileSync(tmpPath, `${JSON.stringify(artifacts[key], null, 2)}\n`, "utf8");
    }
    for (const { tmpPath, finalPath } of written) {
      fs.renameSync(tmpPath, finalPath);
    }
  } catch (err) {
    for (const { tmpPath } of written) {
      try { fs.unlinkSync(tmpPath); } catch { /* ignore cleanup error */ }
    }
    throw err;
  }
}

function main() {
  const args = parseArgs(process.argv.slice(2));
  const schemas = loadSchemas();
  const artifacts = collectAll(args, schemas);
  writeArtifactsAtomic(args.outDir, artifacts);
  return 0;
}

try {
  process.exitCode = main();
} catch {
  process.stderr.write("systemd-supervision-collect: rejected\n");
  process.exitCode = 2;
}
