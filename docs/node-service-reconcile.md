# Bounded Node.js Service Reconciler

`scripts/node-service-reconcile.sh` reconciles active systemd services after an
unattended `nodejs` upgrade by restarting stale Node.js services one at a time,
with optional per-unit blackout windows and HTTP health verification.

## Why it exists

Unattended package upgrades replace the `node` binary on disk without restarting
long-running systemd services. Those services keep executing the unlinked
previous binary until restarted. Blindly restarting all services in parallel can
cause cascading outages or start units that were intentionally stopped.

## Safety invariants (fail-closed)

1. **Dry-run by default:** Without `--apply`, the script only inspects units
   and logs `would_restart`; it never invokes `systemctl restart`.
2. **Never start inactive services:** If `systemctl is-active <unit>` returns
   empty output or `ActiveState` is missing from `systemctl show`, the script
   fails closed (`action=failed`, exit `1`). Otherwise if the unit is not
   `active`, it is logged as `skipped_inactive` and never started or restarted.
3. **Explicit staleness detection:** An active unit is marked stale only when:
   - `${BROKKR_PROC_ROOT:-/proc}/<MainPID>/exe` resolves to a path ending in
     ` (deleted)` whose basename starts with `node` (`reason=deleted_exe`). If
     the symlink exists but cannot be read (for example `EACCES`), the script
     fails closed (`action=failed`, `reason=unreadable_proc_exe`, exit `1`).
   - OR the resolved `node` binary mtime (`stat -L`) is strictly greater than the
     unit's `ExecMainStartTimestamp` (queried with `TZ=UTC` so timestamps are
     unambiguous while blackout checks still use local time; strictly format-
     validated before calling `date`, giving `reason=newer_node_binary`).
   - If neither holds and start timestamp is missing or unparseable, the script
     fails closed (`action=failed`, exit `1`) instead of guessing.
4. **Per-unit blackout windows:** Windows use local `HH:MM-HH:MM` half-open
   intervals `[start, end)`, including midnight-crossing windows such as
   `23:30-01:00`. A deferred unit logs `action=deferred_blackout` while other
   units continue to be evaluated. When `BROKKR_NOW_HHMM` is unset, local time
   is refreshed before each unit is evaluated.
5. **Ordered serial restarts with health checks:** Under `--apply`, units are
   restarted strictly in the order specified. After restarting a unit, the
   script checks `systemctl is-active --quiet <unit>` and (when configured) polls
   the unit's HTTP(S) URL with `curl -fsSg --max-time 5` once per second up to
   `--health-timeout-sec`. Any failure logs `action=failed`, aborts immediately
   without restarting remaining units, and exits `1`.
6. **Strict input validation & audit logging:** Unit names (duplicates
   rejected), blackout windows, health URLs, timeouts, paths, required tools
   (`systemctl`, plus `curl` when `--health` is configured), and
   `BROKKR_NOW_HHMM` are validated before any service inspection. Symlinked
   `--log-file` targets, symlinked parent directories, and unwritable log files
   fail closed before any unit is inspected or restarted.

## CLI options and environment defaults

| CLI flag | Environment variable | Description |
| --- | --- | --- |
| `--unit <unit>` | `BROKKR_RECONCILE_UNITS` | Repeatable ordered `.service` unit to evaluate (space-separated in env). |
| `--blackout <unit=HH:MM-HH:MM>` | `BROKKR_RECONCILE_BLACKOUTS` | Repeatable local blackout window for `<unit>`. |
| `--health <unit=url>` | `BROKKR_RECONCILE_HEALTH` | Repeatable optional HTTP(S) health URL for `<unit>`. |
| `--health-timeout-sec <N>` | `BROKKR_RECONCILE_HEALTH_TIMEOUT_SEC` | Polling timeout in seconds (`1`-`3600`, default `15`). |
| `--node-bin <path>` | `BROKKR_RECONCILE_NODE_BIN` | Absolute path to `node` binary (default: `command -v node`). |
| `--log-file <path>` | `BROKKR_RECONCILE_LOG_FILE` | Optional JSONL audit log path (one JSON object per evaluated unit). |
| `--dry-run` / `--apply` | `BROKKR_RECONCILE_MODE` | Mode (`dry-run` default; `apply` required to restart). |

Testability hooks (environment variables):

- `BROKKR_NOW_HHMM` — override current local `HH:MM`
- `BROKKR_PROC_ROOT` — override `/proc`
- `BROKKR_SLEEP_CMD` — override `sleep` between health-check polls

### Privileges

Run as `root` (or with `CAP_SYS_PTRACE` plus permission to restart the target
systemd units). Reading `/proc/<MainPID>/exe` for services owned by another user
fails with `EACCES` otherwise, which causes this reconciler to fail closed with
`reason=unreadable_proc_exe`.

### `systemctl show` contract

The script queries:

```bash
TZ=UTC systemctl show -p ActiveState -p MainPID -p ExecMainStartTimestamp <unit>
```

and parses `key=value` lines independently of property ordering. Running `show`
under `TZ=UTC` avoids ambiguous local timezone abbreviations while leaving the
process's own `$TZ` untouched for local-time blackout checks.

### `needrestart` interaction

If `needrestart` is installed on the host, configure it in list-only mode (or
exclude units managed by this reconciler) so `needrestart` and
`node-service-reconcile.sh` do not race to restart the same service after an
unattended `nodejs` upgrade.

### Audit log format

When `--log-file` is set, one JSON object is appended per evaluated unit:

```json
{"ts":"2026-12-29T15:15:00Z","mode":"apply","unit":"app-api.service","action":"restarted","reason":"newer_node_binary","main_pid":1234,"node_mtime":1798557000,"unit_start_epoch":1798550000,"now_hhmm":"15:15","health_url":"http://127.0.0.1:8080/health","blackout":""}
```

Actions emitted: `skipped_inactive`, `up_to_date`, `deferred_blackout`,
`would_restart`, `restarted`, `failed`.

## Usage examples

Dry-run check (read-only):

```bash
sudo ./scripts/node-service-reconcile.sh \
  --unit memory-store.service \
  --unit app-api.service \
  --unit worker.service \
  --blackout worker.service=23:30-01:00 \
  --health memory-store.service=http://127.0.0.1:8080/health \
  --health app-api.service=http://127.0.0.1:8081/health \
  --log-file /var/log/brokkr/node-service-reconcile.jsonl
```

Apply mode (restarts stale active units sequentially):

```bash
sudo ./scripts/node-service-reconcile.sh \
  --apply \
  --unit memory-store.service \
  --unit app-api.service \
  --unit worker.service \
  --blackout worker.service=23:30-01:00 \
  --health memory-store.service=http://127.0.0.1:8080/health \
  --health app-api.service=http://127.0.0.1:8081/health \
  --health-timeout-sec 15 \
  --log-file /var/log/brokkr/node-service-reconcile.jsonl
```

## Installing and rolling back the example systemd timer

Copy the `.example` units from `systemd/` and customize the unit names, blackout
windows, and health URLs for the host (defaulting to `--dry-run` until verified):

```bash
sudo install -m 0644 systemd/brokkr-node-service-reconcile.service.example \
  /etc/systemd/system/brokkr-node-service-reconcile.service
sudo install -m 0644 systemd/brokkr-node-service-reconcile.timer.example \
  /etc/systemd/system/brokkr-node-service-reconcile.timer
sudo systemctl daemon-reload
sudo systemctl enable --now brokkr-node-service-reconcile.timer
```

Rollback:

```bash
sudo systemctl disable --now brokkr-node-service-reconcile.timer
sudo rm -f /etc/systemd/system/brokkr-node-service-reconcile.{service,timer}
sudo systemctl daemon-reload
```
