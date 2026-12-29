#!/usr/bin/env bash
# Hermetic regression for the read-only systemd supervision collector (BROKKR-176).
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
COLLECT="$ROOT/scripts/systemd-supervision-collect.mjs"
AUDIT="$ROOT/scripts/systemd-supervision-audit.mjs"
BASELINE="$ROOT/docs/systemd-supervision-baseline-v1.json"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

NOW="2026-08-02T12:00:00Z"
PASS=0
FAIL=0
ok() { PASS=$((PASS + 1)); printf '  PASS  %s\n' "$1"; }
bad() { FAIL=$((FAIL + 1)); printf '  FAIL  %s\n' "$1" >&2; }
check() { if eval "$2"; then ok "$1"; else bad "$1"; fi; }

mkdir -p "$TMP/bin"

cat >"$TMP/bin/systemctl" <<'MOCK'
#!/usr/bin/env bash
set -euo pipefail
if [ -n "${MOCK_SYSTEMCTL_LOG:-}" ]; then
  printf '%s\n' "$*" >>"$MOCK_SYSTEMCTL_LOG"
fi
scope="system"
unit=""
for arg in "$@"; do
  case "$arg" in
    --user) scope="user" ;;
    --*) ;;
    show) ;;
    *) unit="$arg" ;;
  esac
done

# Real systemd D-Bus LoadUnit rejects uninstantiated template units (*@.service).
case "$unit" in
  *@.service)
    echo "Failed to get properties: Unit name $unit is missing the instance name." >&2
    exit 1
    ;;
esac

case "${MOCK_SCENARIO:-full}:${scope}:${unit}" in
  *:system:brokkr-systemd-failure@brokkr-probe.service)
    case "${MOCK_NOTIFIER:-loaded}" in
      fail) exit 1 ;;
      *) printf 'LoadState=%s\n' "${MOCK_NOTIFIER:-loaded}" ;;
    esac
    ;;
  *:system:api.service)
    cat <<'EOF'
LoadState=loaded
ActiveState=active
SubState=running
Result=success
NRestarts=0
Type=notify
Restart=on-failure
RestartUSec=5s
StartLimitIntervalUSec=1min 30s
StartLimitBurst=5
TimeoutStartUSec=30s
TimeoutStopUSec=30s
RuntimeMaxUSec=1h
OOMPolicy=stop
OnFailure=brokkr-systemd-failure@api.service.service
WatchdogUSec=30s
ExecStart=/should/not/appear
Environment=SECRET=nope
FragmentPath=/etc/systemd/system/api.service
DropInPaths=/etc/systemd/system/api.service.d/override.conf
StatusText=should-not-appear
EOF
    ;;
  *:system:job.service)
    cat <<'EOF'
LoadState=loaded
ActiveState=inactive
SubState=dead
Result=success
NRestarts=0
Type=oneshot
Restart=no
RestartUSec=100ms
StartLimitIntervalUSec=1min
StartLimitBurst=3
TimeoutStartUSec=2min
TimeoutStopUSec=30s
RuntimeMaxUSec=10min
OOMPolicy=stop
OnFailure=brokkr-systemd-failure@job.service.service
WatchdogUSec=0
EOF
    ;;
  *:system:job.timer)
    cat <<'EOF'
LoadState=loaded
ActiveState=active
SubState=waiting
Result=success
StartLimitIntervalUSec=1min
StartLimitBurst=3
OnFailure=brokkr-systemd-failure@job.timer.service
Unit=job.service
TimersCalendar={ OnCalendar=*:0/5 ; next_elapse=Sun 2026-08-02 12:05:00 UTC }
TimersMonotonic=
Persistent=yes
AccuracyUSec=30s
LastTriggerUSec=Sun 2026-08-02 11:55:00 UTC
NextElapseUSecRealtime=Sun 2026-08-02 12:05:00 UTC
EOF
    ;;
  *:user:agent.service)
    cat <<'EOF'
LoadState=loaded
ActiveState=active
SubState=running
Result=success
NRestarts=1
Type=simple
Restart=on-failure
RestartUSec=10s
StartLimitIntervalUSec=2min
StartLimitBurst=4
TimeoutStartUSec=1min
TimeoutStopUSec=1min
RuntimeMaxUSec=infinity
OOMPolicy=kill
OnFailure=agent-failure.service
WatchdogUSec=0
EOF
    ;;
  *:user:agent.timer)
    cat <<'EOF'
LoadState=loaded
ActiveState=active
SubState=waiting
Result=success
StartLimitIntervalUSec=1min
StartLimitBurst=3
OnFailure=agent-failure.service
TimersCalendar=
TimersMonotonic={ OnUnitActiveUSec=10min ; next_elapse=10min }
Persistent=no
AccuracyUSec=30s
LastTriggerUSec=Sun 2026-08-02 11:50:00 UTC
NextElapseUSecRealtime=
EOF
    ;;
  *:user:agent-failure.service)
    cat <<'EOF'
LoadState=loaded
ActiveState=inactive
SubState=dead
Result=success
NRestarts=0
Type=oneshot
Restart=no
RestartUSec=100ms
StartLimitIntervalUSec=1min
StartLimitBurst=3
TimeoutStartUSec=2min
TimeoutStopUSec=30s
RuntimeMaxUSec=10min
OOMPolicy=stop
WatchdogUSec=0
EOF
    ;;
  *:system:edge.service)
    cat <<'EOF'
LoadState=loaded
ActiveState=active
SubState=running
Result=success
NRestarts=2
Type=simple
Restart=on-failure
RestartUSec=1.500s
StartLimitIntervalUSec=1min 0.5s
StartLimitBurst=5
TimeoutStartUSec=0
TimeoutStopUSec=30s
RuntimeMaxUSec=1month
OOMPolicy=stop
OnFailure=brokkr-systemd-failure@edge.service.service
WatchdogUSec=0
EOF
    ;;
  *:system:oom-oneshot.service)
    cat <<'EOF'
LoadState=loaded
ActiveState=failed
SubState=failed
Result=oom-kill
NRestarts=0
Type=oneshot
Restart=no
StartLimitIntervalUSec=1min
StartLimitBurst=3
TimeoutStartUSec=2min
TimeoutStopUSec=30s
RuntimeMaxUSec=10min
OOMPolicy=stop
OnFailure=brokkr-systemd-failure@oom-oneshot.service.service
WatchdogUSec=0
EOF
    ;;
  *:system:multi-mono.timer)
    cat <<'EOF'
LoadState=loaded
ActiveState=active
SubState=waiting
Result=success
StartLimitIntervalUSec=1min
StartLimitBurst=3
OnFailure=brokkr-systemd-failure@multi-mono.timer.service
Unit=edge.service
TimersCalendar=
TimersMonotonic={ OnBootUSec=5min ; OnUnitActiveUSec=10min ; next_elapse=10min }
Persistent=yes
AccuracyUSec=1us
LastTriggerUSec=Sun 2026-08-02 11:55:00 UTC
NextElapseUSecRealtime=
EOF
    ;;
  *:system:missing.service|*:system:missing.timer)
    cat <<'EOF'
LoadState=not-found
ActiveState=inactive
SubState=dead
Result=success
EOF
    ;;
  *)
    cat <<'EOF'
LoadState=not-found
ActiveState=inactive
SubState=dead
Result=success
EOF
    ;;
esac
MOCK
chmod +x "$TMP/bin/systemctl"

cat >"$TMP/bin/ssh" <<'MOCK'
#!/usr/bin/env bash
set -euo pipefail
printf 'RAW:%s\n' "$*" >>"${MOCK_SSH_LOG:?}"
while [ "$#" -gt 0 ]; do
  case "$1" in
    -o) shift 2 ;;
    --) shift; break ;;
    *) shift ;;
  esac
done
target="$1"
shift
printf '%s %s\n' "$target" "$*" >>"${MOCK_SSH_LOG:?}"
exec "$@"
MOCK
chmod +x "$TMP/bin/ssh"

cat >"$TMP/registry.json" <<'JSON'
{
  "extra_ignored": true,
  "components": [
    {
      "name": "api",
      "description": "must be stripped",
      "target_node_id": "control-node-01",
      "systemd_units": [
        { "name": "api.service", "type": "service", "scope": "system" }
      ]
    },
    {
      "name": "job",
      "target_node_id": "control-node-01",
      "systemd_units": [
        { "name": "job", "type": "service" },
        { "name": "job", "type": "timer", "scope": "system" }
      ]
    },
    {
      "name": "agent",
      "target_node_id": "storage-node-01",
      "systemd_units": [
        { "name": "agent.service", "type": "service", "scope": "user" },
        { "name": "agent.timer", "type": "timer", "scope": "user" },
        { "name": "agent-failure.service", "type": "service", "scope": "user" }
      ]
    },
    {
      "name": "ghost",
      "target_node_id": "control-node-01",
      "systemd_units": [
        { "name": "missing.service", "type": "service", "scope": "system" },
        { "name": "missing.timer", "type": "timer", "scope": "system" }
      ]
    }
  ]
}
JSON

cat >"$TMP/registry-edge.json" <<'JSON'
{
  "components": [
    {
      "name": "edge",
      "target_node_id": "control-node-01",
      "systemd_units": [
        { "name": "edge.service", "type": "service", "scope": "system" },
        { "name": "oom-oneshot.service", "type": "service", "scope": "system" },
        { "name": "multi-mono.timer", "type": "timer", "scope": "system" }
      ]
    }
  ]
}
JSON

cat >"$TMP/node-map.json" <<'JSON'
{
  "control-node-01": "local",
  "storage-node-01": "operator@storage-node-01.example"
}
JSON

cat >"$TMP/registry-user-only.json" <<'JSON'
{
  "components": [
    {
      "name": "agent",
      "target_node_id": "storage-node-01",
      "systemd_units": [
        { "name": "agent.service", "type": "service", "scope": "user" },
        { "name": "agent-failure.service", "type": "service", "scope": "user" }
      ]
    }
  ]
}
JSON

echo "systemd-supervision-collect.test.sh"

# 1. Local collection with full scenario
: >"$TMP/systemctl.log"
PATH="$TMP/bin:$PATH" MOCK_SYSTEMCTL_LOG="$TMP/systemctl.log" MOCK_NOTIFIER=loaded BROKKR_SYSTEMD_COLLECT_ALLOW_REPLAY=1 \
  node "$COLLECT" --registry "$TMP/registry.json" --out-dir "$TMP/out-local" --mode local --now "$NOW" \
  >"$TMP/local.stdout" 2>"$TMP/local.stderr"
# shellcheck disable=SC2034 # consumed by the fixed check expression below.
LOCAL_RC=$?
check "local collect succeeds with exit 0" '[[ "$LOCAL_RC" -eq 0 ]]'
check "local collect probes instantiated notifier and never uninstantiated template" 'grep -q "brokkr-systemd-failure@brokkr-probe.service" "$TMP/systemctl.log" && ! grep -q "brokkr-systemd-failure@\.service" "$TMP/systemctl.log"'
check "local collect writes all three JSON files" '[[ -s "$TMP/out-local/registry.json" && -s "$TMP/out-local/declarations.json" && -s "$TMP/out-local/observations.json" ]]'
check "no extra/forbidden fields leak into emitted JSON" '! grep -Eq "ExecStart|Environment|FragmentPath|DropInPaths|StatusText|extra_ignored|must be stripped|SECRET=nope" "$TMP/out-local/registry.json" "$TMP/out-local/declarations.json" "$TMP/out-local/observations.json"'

check "sanitized registry normalizes bare names and strips extra fields" 'node --input-type=module - "$TMP/out-local/registry.json" <<'"'"'NODE'"'"'
import fs from "node:fs";
const r = JSON.parse(fs.readFileSync(process.argv[2], "utf8"));
if (Object.hasOwn(r, "extra_ignored")) process.exit(1);
const job = r.components.find((c) => c.name === "job");
if (!job || job.systemd_units[0].name !== "job.service" || job.systemd_units[0].scope !== "system") process.exit(1);
if (job.systemd_units[1].name !== "job.timer") process.exit(1);
NODE'

check "declarations normalize durations, restore %n, handle oneshot/timers/terminal role, omit unloaded" 'node --input-type=module - "$TMP/out-local/declarations.json" <<'"'"'NODE'"'"'
import fs from "node:fs";
const d = JSON.parse(fs.readFileSync(process.argv[2], "utf8"));
if (d.kind !== "systemd-unit-declarations" || d.schema_version !== "v1" || d.topology_authority !== "grimnir-service-registry") process.exit(1);
if (d.units.some((u) => u.name === "missing.service" || u.name === "missing.timer")) process.exit(1);
const api = d.units.find((u) => u.name === "api.service");
if (!api || api.directives.StartLimitIntervalSec !== "90s" || api.directives.OnFailure !== "brokkr-systemd-failure@%n.service" || api.directives.WatchdogSec !== "30s" || api.readiness !== "unknown" || api.heartbeat.app_heartbeat !== "unknown") process.exit(1);
const job = d.units.find((u) => u.name === "job.service");
if (!job || job.directives.Type !== "oneshot" || Object.hasOwn(job.directives, "RestartSec") || Object.hasOwn(job.directives, "WatchdogSec") || job.readiness !== "not-applicable" || job.heartbeat.app_heartbeat !== "not-applicable") process.exit(1);
const cal = d.units.find((u) => u.name === "job.timer");
if (!cal || cal.directives.OnCalendar !== "*:0/5" || cal.directives.Persistent !== true || cal.directives.AccuracySec !== "30s" || cal.directives.OnFailure !== "brokkr-systemd-failure@%n.service" || cal.readiness !== "not-applicable") process.exit(1);
const mono = d.units.find((u) => u.name === "agent.timer");
if (!mono || mono.directives.OnUnitActiveSec !== "10m" || Object.hasOwn(mono.directives, "Persistent") || mono.directives.OnFailure !== "agent-failure.service") process.exit(1);
const term = d.units.find((u) => u.name === "agent-failure.service");
if (!term || term.failure_handler_role !== "terminal" || term.scope !== "user" || term.readiness !== "not-applicable") process.exit(1);
NODE'

check "observations cover system/user, calendar/monotonic, unloaded service/timer, and system-only notifier" 'node --input-type=module - "$TMP/out-local/observations.json" <<'"'"'NODE'"'"'
import fs from "node:fs";
const o = JSON.parse(fs.readFileSync(process.argv[2], "utf8"));
if (o.kind !== "systemd-supervision-observations" || o.schema_version !== "v1" || o.observed_at !== "2026-08-02T12:00:00Z") process.exit(1);
if (o.notifiers.length !== 1 || o.notifiers[0].target_node_id !== "control-node-01" || o.notifiers[0].status !== "available") process.exit(1);
const api = o.units.find((u) => u.name === "api.service");
if (!api || api.watchdog.result !== "ok" || api.oom.result !== "none" || api.restart.count !== 0 || api.restart.window_start !== "2026-08-02T11:58:30Z" || api.restart.window_end !== "2026-08-02T12:00:00Z") process.exit(1);
const cal = o.units.find((u) => u.name === "job.timer");
if (!cal || cal.restart !== null || cal.timer.last_run_at !== "2026-08-02T11:55:00Z" || cal.timer.next_run_at !== "2026-08-02T12:05:00Z" || cal.timer.persistent !== true || cal.timer.missed_runs !== null || cal.timer.last_result !== "success") process.exit(1);
const mono = o.units.find((u) => u.name === "agent.timer");
if (!mono || mono.timer.persistent !== null || mono.timer.missed_runs !== null || mono.timer.next_run_at !== null) process.exit(1);
const missingSvc = o.units.find((u) => u.name === "missing.service");
if (!missingSvc || missingSvc.result.active_state !== "unknown" || missingSvc.result.result !== "unknown" || missingSvc.restart !== null || missingSvc.watchdog.result !== "unknown") process.exit(1);
const missingTmr = o.units.find((u) => u.name === "missing.timer");
if (!missingTmr || missingTmr.result.active_state !== "unknown" || missingTmr.watchdog.result !== "not-requested" || missingTmr.oom.result !== "not-applicable") process.exit(1);
NODE'

# 2. End-to-end integration with systemd-supervision-audit.mjs + per-unit finding checks
BROKKR_SYSTEMD_AUDIT_ALLOW_REPLAY=1 node "$AUDIT" \
  --baseline "$BASELINE" \
  --registry "$TMP/out-local/registry.json" \
  --declarations "$TMP/out-local/declarations.json" \
  --observations "$TMP/out-local/observations.json" \
  --now "$NOW" >"$TMP/audit.json" 2>"$TMP/audit.stderr"
# shellcheck disable=SC2034 # consumed by the fixed check expression below.
AUDIT_RC=$?
check "collector outputs pass into audit with expected per-unit status and finding codes" '[[ "$AUDIT_RC" -eq 1 ]] && node --input-type=module - "$TMP/audit.json" <<'"'"'NODE'"'"'
import fs from "node:fs";
const a = JSON.parse(fs.readFileSync(process.argv[2], "utf8"));
const byName = (n) => a.units.find((u) => u.unit === n);
const codes = (n) => new Set((byName(n)?.findings ?? []).map((f) => f.code));
if (byName("agent-failure.service")?.status !== "pass") process.exit(1);
if (byName("job.service")?.status !== "pass") process.exit(1);
if (!codes("api.service").has("readiness_missing") || !codes("api.service").has("heartbeat_missing") || !codes("api.service").has("watchdog_heartbeat_unverified")) process.exit(1);
if (!codes("job.timer").has("timer_missed_runs_evidence_missing")) process.exit(1);
if (codes("agent.timer").has("timer_persistence_forbidden")) process.exit(1);
if (!codes("missing.service").has("declaration_missing") || !codes("missing.service").has("unit_result_unhealthy")) process.exit(1);
if (!codes("missing.timer").has("declaration_missing") || codes("missing.timer").has("watchdog_observation_contradiction")) process.exit(1);
NODE'

# 3. Edge-case regressions (P1-1 durations, P1-2 multi-directive monotonic + Persistent=yes, P1-3 oneshot OOM)
PATH="$TMP/bin:$PATH" MOCK_NOTIFIER=loaded BROKKR_SYSTEMD_COLLECT_ALLOW_REPLAY=1 \
  node "$COLLECT" --registry "$TMP/registry-edge.json" --out-dir "$TMP/out-edge" --mode local --now "$NOW" \
  >"$TMP/edge.stdout" 2>"$TMP/edge.stderr"
# shellcheck disable=SC2034 # consumed by the fixed check expression below.
EDGE_RC=$?
check "edge durations (1.500s, 0, 1month, 1us), multi-mono + Persistent=yes, and oneshot OOM project accurately" '[[ "$EDGE_RC" -eq 0 ]] && node --input-type=module - "$TMP/out-edge/declarations.json" "$TMP/out-edge/observations.json" <<'"'"'NODE'"'"'
import fs from "node:fs";
const d = JSON.parse(fs.readFileSync(process.argv[2], "utf8"));
const o = JSON.parse(fs.readFileSync(process.argv[3], "utf8"));
const edgeDecl = d.units.find((u) => u.name === "edge.service");
if (!edgeDecl || edgeDecl.directives.RestartSec !== "1500ms" || edgeDecl.directives.StartLimitIntervalSec !== "60500ms" || edgeDecl.directives.TimeoutStartSec !== "0s" || edgeDecl.directives.RuntimeMaxSec !== "43830m") process.exit(1);
const edgeObs = o.units.find((u) => u.name === "edge.service");
if (!edgeObs || !edgeObs.restart || edgeObs.restart.count !== 2 || edgeObs.restart.window_start !== "2026-08-02T11:58:59Z" || edgeObs.restart.window_end !== "2026-08-02T12:00:00Z") process.exit(1);
const oomObs = o.units.find((u) => u.name === "oom-oneshot.service");
if (!oomObs || oomObs.oom.result !== "killed") process.exit(1);
const mmDecl = d.units.find((u) => u.name === "multi-mono.timer");
if (!mmDecl || mmDecl.directives.OnBootSec !== "5m" || mmDecl.directives.OnUnitActiveSec !== "10m" || mmDecl.directives.Persistent !== true || mmDecl.directives.AccuracySec !== "0s") process.exit(1);
const mmObs = o.units.find((u) => u.name === "multi-mono.timer");
if (!mmObs || mmObs.timer.persistent !== null) process.exit(1);
NODE'

BROKKR_SYSTEMD_AUDIT_ALLOW_REPLAY=1 node "$AUDIT" \
  --baseline "$BASELINE" \
  --registry "$TMP/out-edge/registry.json" \
  --declarations "$TMP/out-edge/declarations.json" \
  --observations "$TMP/out-edge/observations.json" \
  --now "$NOW" >"$TMP/audit-edge.json" 2>"$TMP/audit-edge.stderr"
# shellcheck disable=SC2034 # consumed by the fixed check expression below.
AUDIT_EDGE_RC=$?
check "edge outputs trigger timer_persistence_forbidden, timer_accuracy_unsafe, and oom_kill_observed in audit" '[[ "$AUDIT_EDGE_RC" -eq 1 ]] && node --input-type=module - "$TMP/audit-edge.json" <<'"'"'NODE'"'"'
import fs from "node:fs";
const a = JSON.parse(fs.readFileSync(process.argv[2], "utf8"));
const codes = (n) => new Set((a.units.find((u) => u.unit === n)?.findings ?? []).map((f) => f.code));
if (!codes("multi-mono.timer").has("timer_persistence_forbidden")) process.exit(1);
if (!codes("multi-mono.timer").has("timer_accuracy_unsafe")) process.exit(1);
if (!codes("oom-oneshot.service").has("oom_kill_observed")) process.exit(1);
if (!codes("edge.service").has("timeout_start_unsafe")) process.exit(1);
NODE'

# 4. Notifier absent and unknown states
PATH="$TMP/bin:$PATH" MOCK_NOTIFIER=not-found BROKKR_SYSTEMD_COLLECT_ALLOW_REPLAY=1 \
  node "$COLLECT" --registry "$TMP/registry.json" --out-dir "$TMP/out-absent" --now "$NOW" >/dev/null 2>&1
check "notifier not-found maps to absent" 'node --input-type=module - "$TMP/out-absent/observations.json" <<'"'"'NODE'"'"'
import fs from "node:fs";
const o = JSON.parse(fs.readFileSync(process.argv[2], "utf8"));
if (o.notifiers[0].status !== "absent") process.exit(1);
NODE'

PATH="$TMP/bin:$PATH" MOCK_NOTIFIER=fail BROKKR_SYSTEMD_COLLECT_ALLOW_REPLAY=1 \
  node "$COLLECT" --registry "$TMP/registry.json" --out-dir "$TMP/out-unknown" --now "$NOW" >/dev/null 2>&1
check "notifier probe error maps to unknown" 'node --input-type=module - "$TMP/out-unknown/observations.json" <<'"'"'NODE'"'"'
import fs from "node:fs";
const o = JSON.parse(fs.readFileSync(process.argv[2], "utf8"));
if (o.notifiers[0].status !== "unknown") process.exit(1);
NODE'

# 5. User-only registry emits empty notifiers[]
PATH="$TMP/bin:$PATH" BROKKR_SYSTEMD_COLLECT_ALLOW_REPLAY=1 \
  node "$COLLECT" --registry "$TMP/registry-user-only.json" --out-dir "$TMP/out-user-only" --now "$NOW" >/dev/null 2>&1
check "user-only registry emits empty notifiers array" 'node --input-type=module - "$TMP/out-user-only/observations.json" <<'"'"'NODE'"'"'
import fs from "node:fs";
const o = JSON.parse(fs.readFileSync(process.argv[2], "utf8"));
if (!Array.isArray(o.notifiers) || o.notifiers.length !== 0) process.exit(1);
NODE'

# 6. SSH mode routes remote nodes via ssh with BatchMode=yes and --
: >"$TMP/ssh.log"
PATH="$TMP/bin:$PATH" MOCK_SSH_LOG="$TMP/ssh.log" MOCK_NOTIFIER=loaded BROKKR_SYSTEMD_COLLECT_ALLOW_REPLAY=1 \
  node "$COLLECT" --registry "$TMP/registry.json" --out-dir "$TMP/out-ssh" --mode ssh --node-map "$TMP/node-map.json" --now "$NOW" \
  >"$TMP/ssh.stdout" 2>"$TMP/ssh.stderr"
# shellcheck disable=SC2034 # consumed by the fixed check expression below.
SSH_RC=$?
check "ssh mode uses BatchMode=yes and -- separator for remote node" '[[ "$SSH_RC" -eq 0 ]] && grep -q "^RAW:-o BatchMode=yes -o ConnectTimeout=10 -- operator@storage-node-01.example systemctl show" "$TMP/ssh.log" && grep -q -- "--user" "$TMP/ssh.log" && ! grep -q "control-node-01" "$TMP/ssh.log"'

# 7. SSH validation negative tests (exit 2, no partial files)
PATH="$TMP/bin:$PATH" BROKKR_SYSTEMD_COLLECT_ALLOW_REPLAY=1 \
  node "$COLLECT" --registry "$TMP/registry.json" --out-dir "$TMP/out-ssh-no-map" --mode ssh --now "$NOW" \
  >"$TMP/ssh-no-map.stdout" 2>"$TMP/ssh-no-map.stderr"
# shellcheck disable=SC2034 # consumed by the fixed check expression below.
SSH_NO_MAP_RC=$?
check "ssh mode without --node-map rejected with exit 2" '[[ "$SSH_NO_MAP_RC" -eq 2 && ! -e "$TMP/out-ssh-no-map" && "$(<"$TMP/ssh-no-map.stderr")" == "systemd-supervision-collect: rejected" ]]'

printf '{"control-node-01":"local","storage-node-01":"-oProxyCommand=bad"}\n' >"$TMP/node-map-dash.json"
PATH="$TMP/bin:$PATH" BROKKR_SYSTEMD_COLLECT_ALLOW_REPLAY=1 \
  node "$COLLECT" --registry "$TMP/registry.json" --out-dir "$TMP/out-ssh-dash" --mode ssh --node-map "$TMP/node-map-dash.json" --now "$NOW" \
  >"$TMP/ssh-dash.stdout" 2>"$TMP/ssh-dash.stderr"
# shellcheck disable=SC2034 # consumed by the fixed check expression below.
SSH_DASH_RC=$?
check "ssh target with leading dash rejected with exit 2" '[[ "$SSH_DASH_RC" -eq 2 && ! -e "$TMP/out-ssh-dash" && "$(<"$TMP/ssh-dash.stderr")" == "systemd-supervision-collect: rejected" ]]'

printf '{"control-node-01":"local","storage-node-01":"operator@host;id"}\n' >"$TMP/node-map-meta.json"
PATH="$TMP/bin:$PATH" BROKKR_SYSTEMD_COLLECT_ALLOW_REPLAY=1 \
  node "$COLLECT" --registry "$TMP/registry.json" --out-dir "$TMP/out-ssh-meta" --mode ssh --node-map "$TMP/node-map-meta.json" --now "$NOW" \
  >"$TMP/ssh-meta.stdout" 2>"$TMP/ssh-meta.stderr"
# shellcheck disable=SC2034 # consumed by the fixed check expression below.
SSH_META_RC=$?
check "ssh target with shell metacharacters rejected with exit 2" '[[ "$SSH_META_RC" -eq 2 && ! -e "$TMP/out-ssh-meta" && "$(<"$TMP/ssh-meta.stderr")" == "systemd-supervision-collect: rejected" ]]'

printf '{"control-node-01":"local"}\n' >"$TMP/node-map-missing.json"
PATH="$TMP/bin:$PATH" BROKKR_SYSTEMD_COLLECT_ALLOW_REPLAY=1 \
  node "$COLLECT" --registry "$TMP/registry.json" --out-dir "$TMP/out-ssh-missing" --mode ssh --node-map "$TMP/node-map-missing.json" --now "$NOW" \
  >"$TMP/ssh-missing.stdout" 2>"$TMP/ssh-missing.stderr"
# shellcheck disable=SC2034 # consumed by the fixed check expression below.
SSH_MISSING_RC=$?
check "unmapped target_node_id rejected with exit 2" '[[ "$SSH_MISSING_RC" -eq 2 && ! -e "$TMP/out-ssh-missing" && "$(<"$TMP/ssh-missing.stderr")" == "systemd-supervision-collect: rejected" ]]'

# 8. --now replay gate
PATH="$TMP/bin:$PATH" node "$COLLECT" --registry "$TMP/registry.json" --out-dir "$TMP/out-no-replay" --now "$NOW" \
  >"$TMP/no-replay.stdout" 2>"$TMP/no-replay.stderr"
# shellcheck disable=SC2034 # consumed by the fixed check expression below.
NO_REPLAY_RC=$?
check "--now is rejected without BROKKR_SYSTEMD_COLLECT_ALLOW_REPLAY=1" '[[ "$NO_REPLAY_RC" -eq 2 && ! -e "$TMP/out-no-replay" && "$(<"$TMP/no-replay.stderr")" == "systemd-supervision-collect: rejected" ]]'

# 9. Malformed registry rejected BEFORE spawning systemctl, exit 2, no partial files
: >"$TMP/bad-systemctl.log"
printf '{"components":[{"name":"bad","target_node_id":"control-node-01","systemd_units":[{"name":"%s.service","type":"service"}]}]}\n' "$(printf 'a%.0s' {1..130})" >"$TMP/bad-registry.json"
PATH="$TMP/bin:$PATH" MOCK_SYSTEMCTL_LOG="$TMP/bad-systemctl.log" BROKKR_SYSTEMD_COLLECT_ALLOW_REPLAY=1 \
  node "$COLLECT" --registry "$TMP/bad-registry.json" --out-dir "$TMP/out-bad" --now "$NOW" \
  >"$TMP/bad.stdout" 2>"$TMP/bad.stderr"
# shellcheck disable=SC2034 # consumed by the fixed check expression below.
BAD_RC=$?
check "oversized/malformed registry rejected before spawning systemctl with exit 2 and no partial files" '[[ "$BAD_RC" -eq 2 && ! -e "$TMP/out-bad" && ! -s "$TMP/bad-systemctl.log" && "$(<"$TMP/bad.stderr")" == "systemd-supervision-collect: rejected" ]]'

# 10. Static source scan for read-only and content-blind invariants
check "static source scan verifies read-only, allowlisted, no-network surface" 'SOURCE="$COLLECT" node --input-type=module <<'"'"'NODE'"'"'
import fs from "node:fs";
const src = fs.readFileSync(process.env.SOURCE, "utf8");
const forbidden = [
  /journalctl/,
  /\bexecSync\b/,
  /(?<!\.)\bexec\s*\(/,
  /systemctl[^;\n]*\b(?:start|stop|restart|reload|enable|disable|daemon-reload)\b/,
  /ExecStart|Environment|FragmentPath|DropInPaths|StatusText/,
  /node:https?|["\x27]https?["\x27]|\bfetch\s*\(/,
];
for (const re of forbidden) {
  if (re.test(src)) {
    console.error(`forbidden match: ${re}`);
    process.exit(1);
  }
}
const imports = [...src.matchAll(/from\s+"([^"]+)"/g)].map((m) => m[1]);
const allowed = new Set(["node:child_process", "node:fs", "node:path", "node:url", "./lib/maintenance-policy-contract.mjs"]);
if (imports.some((s) => !allowed.has(s))) process.exit(1);
NODE'

printf 'Results: %d passed, %d failed\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
