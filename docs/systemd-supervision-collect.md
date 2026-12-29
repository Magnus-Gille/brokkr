# Systemd supervision collector (BROKKR-176)

`scripts/systemd-supervision-collect.mjs` is the read-only producer for the
three v1 input documents consumed by `scripts/systemd-supervision-audit.mjs`:

1. `registry.json` (`docs/grimnir-systemd-registry-input-v1.schema.json`) —
   sanitized projection of the Grimnir registry (`name`, optional
   `target_node_id`, and normalized `systemd_units`).
2. `declarations.json` (`docs/systemd-unit-declarations-v1.schema.json`) —
   allowlisted unit directives, normalized durations, finite
   `failure_handler_role`, `heartbeat`, and `readiness`.
3. `observations.json` (`docs/systemd-supervision-observations-v1.schema.json`) —
   content-blind state, restart-window, watchdog, OOM, timer, and per-node
   notifier observations.

## Usage

```sh
# Local manager collection (real UTC clock)
node scripts/systemd-supervision-collect.mjs \
  --registry /path/to/registry.json \
  --out-dir /path/to/out

# Multi-node collection over SSH (read-only `systemctl show` only)
node scripts/systemd-supervision-collect.mjs \
  --registry /path/to/registry.json \
  --out-dir /path/to/out \
  --mode ssh \
  --node-map /path/to/node-map.json

# Pipe collected documents directly into the audit
node scripts/systemd-supervision-audit.mjs \
  --baseline docs/systemd-supervision-baseline-v1.json \
  --registry /path/to/out/registry.json \
  --declarations /path/to/out/declarations.json \
  --observations /path/to/out/observations.json
```

### Node map format (`--mode ssh`)

Map each `target_node_id` referenced by the registry to either `"local"` or an
SSH target string (no leading `-`, whitespace, or shell metacharacters):

```json
{
  "control-node-01": "local",
  "storage-node-01": "operator@storage-node-01.example"
}
```

### Deterministic replay (`--now`)

Passing `--now <YYYY-MM-DDTHH:MM:SSZ>` is rejected unless
`BROKKR_SYSTEMD_COLLECT_ALLOW_REPLAY=1` is set in the environment. Production
runs omit `--now` and use the current UTC clock truncated to whole seconds.

## Safety and contract guarantees

- **Strictly read-only:** invokes `execFileSync` directly with no shell
  interpolation. Only `systemctl show` is executed (with `--user` for user
  scope). No mutating unit commands and no log queries are ever issued.
- **Allowlisted properties only:** only the explicit service, timer, and
  notifier `LoadState` properties required by the v1 schemas are requested and
  retained. Unit command lines, environment entries, file paths, and status
  text are never queried or emitted.
- **Honest unknowns:** unloaded or unreachable units are omitted from
  `declarations.json` and recorded with `unknown` state in `observations.json`.
  `heartbeat` and `readiness` are `"not-applicable"` for oneshot services and
  timers, and `"unknown"` for long-running services. Calendar `missed_runs` is
  left `null` when systemd does not report it, and monotonic timer
  `next_run_at` is `null` (monotonic offsets are boot-relative, not UTC
  wall-clock instants).
- **Notifier probes:** only nodes with at least one `system`-scope unit are
  probed via the instantiated unit `brokkr-systemd-failure@brokkr-probe.service`
  (which resolves the `brokkr-systemd-failure@.service` template read-only
  without starting it; `loaded` -> `available`, `not-found`/`masked` ->
  `absent`, otherwise `unknown`).
- **Template restoration:** expanded `brokkr-systemd-failure@<unit>.service`
  targets are restored to canonical `brokkr-systemd-failure@%n.service`.
- **Fail-closed atomic output:** all three JSON artifacts are validated against
  their v1 schemas before `--out-dir` is created or written. Writes use
  temporary files plus rename. Any contract, schema, or input error exits `2`
  with the constant stderr line `systemd-supervision-collect: rejected` and
  leaves no partial output files.
