# Systemd failure monitor

`brokkr#6` makes failed **system** services fail loud on every host that
installs the Brokkr monitor. It covers timer-driven oneshots: a timer can remain
healthy while its service is `failed`, so timer liveness alone is not evidence
that the work ran.

## Design and ownership

Brokkr owns the substrate concern: detect and deliver the fact that a systemd
service is failed. The owning service still defines what its work means and how
to repair it. This monitor neither restarts a service nor changes its data; it
only reports the failure and recovery.

Two paths use one durable state directory:

1. `brokkr-systemd-failure@.service` is the reusable immediate handler. A
   system-service owner opts in with `OnFailure=brokkr-systemd-failure@%n.service`.
2. `brokkr-systemd-failure-sweep.timer` runs every two minutes and reconciles
   every failed system service on the host. It catches timer-driven oneshots and
   services that have not adopted `OnFailure=` yet.

The common state file is
`${BROKKR_STATE_DIR:-~/.local/state/brokkr}/systemd-failures/failed-units`.
It means an OnFailure handler followed by a sweep produces one alert, not two.
Each newly failed unit gets an authenticated per-host Heimdall
`systemd-failures-<node>` panel update (`Systemd Unit Failures (<node>)`, where
`<node>` defaults to the sanitized lowercase short hostname and can be overridden
with `BROKKR_SYSTEMD_FAILURES_NODE`, max 40 chars) and a best-effort operator
notification through `scripts/lib/notify.sh`. Scoping the panel per host prevents
a healthy host from overwriting another host's active failure on `/services`.
When a unit leaves failed state, the monitor sends one recovery and updates the
same panel. The panel is refreshed on every sweep; notification delivery is
deduplicated. A failed Heimdall push leaves the previous state in place, so the
next run retries rather than claiming the incident was delivered.

Panel severity is attributed by owner, because the panel renders on Brokkr's
own Heimdall service card. A failed unit whose name starts with `brokkr-` (a
Brokkr platform job or an alert-path reporter) is a `fail` check and makes the
panel `fail`. A failed unit owned by another component (an application or a
one-off transient job) is a `warn` check: it is still listed by name and still
notified, but it no longer marks Brokkr itself as down. The owning component is
responsible for its own health signal. Ownership is decided by unit name only,
so the `brokkr-` prefix is a reserved namespace for units Brokkr installs.

The immediate `--unit` path also reads the named unit's `ActiveState` when a
concurrent failed-unit listing omits it. A direct `failed` readback keeps that
unit in durable state; only a stable `active` or `inactive` state permits a
recovery transition. Reloading, activating, deactivating, maintenance,
unknown, or any other transitional/ambiguous state fails closed and leaves the
previous durable state untouched, so a transient systemd race cannot hide
another failure.
If the producer's exact `brokkr-systemd-failure@...service` instance is still
failed, the monitor clears that instance with `systemctl reset-failed` only
after the panel delivery succeeds and the producer recovery is verified. It
then reads both producer and reporter state again before removing the reporter
from the failure view or publishing recovery. A fresh failure, transitional or
ambiguous state, reporter readback error, or reset error leaves the prior state
visible and retryable.

The handler and sweep deliberately have no `OnFailure=` themselves: recursively
alerting a broken alert path would create a failure storm. Their non-zero status
is visible in journald and retried by the sweep. The off-box control-node
dead-man remains the independent answer for loss of the host or its local alert
path.

## Configuration

The monitor requires both values in the existing owner-only Brokkr environment
file, normally `/home/brokkr/.config/brokkr/env`:

```text
HEIMDALL_HUB_URL=https://heimdall.example/api/panels
HEIMDALL_FLEET_TOKEN=replace-with-local-secret
```

It fails non-zero when either is absent; a configured-looking monitor may not
silently skip delivery. `scripts/lib/notify.sh` then optionally adds the
established Ratatoskr/direct-Telegram fallback. It is secondary to the
authenticated Heimdall upsert and remains best effort by that helper's contract.
Never commit the environment file or any values from it.

On the control node, `deploy-control-node.sh` requires two explicit deployment
inputs before it enables the sweep:

- `BROKKR_HEIMDALL_URL` — the non-secret base `http(s)` panel endpoint, with
  no query string (the installer appends its authenticated service readback).
- `BROKKR_HEIMDALL_TOKEN_SOURCE` — an absolute, server-side file containing
  exactly one non-empty `HEIMDALL_FLEET_TOKEN=` assignment.

The token source is parsed, never sourced. It must be a regular, non-symlink,
root-owned file with mode `0400` or `0600`; its path and value are never printed.
Its value must use the standard Bearer-token (`b64token`) alphabet so it can be
passed safely to the probe's stdin-only curl configuration.
The installer derives the runtime user's mode-`0600` environment file from the
explicit URL and token source. A missing, malformed, or unsafe source aborts
before any timer is enabled.

Heimdall issues each producer its own write token under the same
`HEIMDALL_FLEET_TOKEN` key, so the source token may be a legacy shared value
that the node no longer uses. When the runtime environment file already holds
exactly one non-empty `HEIMDALL_FLEET_TOKEN=` assignment, a redeploy therefore
**preserves that token** and refreshes only `HEIMDALL_HUB_URL`; the source token
seeds the file only when it has none. To deliberately overwrite the node's
token from the source, set `BROKKR_REPLACE_HEIMDALL_TOKEN=1` for that deploy
(unset, or exactly `1`; any other value is refused before SSH). The deploy prints
one secret-free line, either `Heimdall token preserved from existing runtime env`
or `Heimdall token provisioned from protected source`. An existing runtime
environment must be a regular, non-symlink file owned by the runtime user with
mode `0400` or `0600`; only the canonical `HEIMDALL_FLEET_TOKEN=value` spelling
is understood, so leading whitespace, an `export` prefix or blanks around `=`
(in it or in the source) are refused, as is any token value that is not a single
unquoted `b64token` (quotes, blanks or backslashes); a duplicate or empty token assignment in it aborts with
exit status 2 and the file unchanged (also when replacement is requested; repair
or remove the file first). The new file is built beside the old one and renamed
into place, so a failed deploy never leaves a truncated environment.

Before it writes runtime state or enables a timer, the installer also proves
that the explicit runtime user exists, its non-symlink home is writable, and
that user can read the selected registry. Finally it performs an authenticated
`GET /api/panels?service=brokkr` readback from the control node. Only a 2xx
result passes; unreachable, redirected, or unauthorized endpoints abort without
enabling timers. The probe runs against the staged runtime environment, so it
authenticates with the token that will actually be installed (the preserved
producer token, not merely the source token), and the environment file is
replaced only after it passes. The server-side probe sends the token to curl
through stdin configuration, never command arguments or output, and does not
mutate panels. Note the read-back cannot prove write permission: a read-only
legacy credential still passes it, which is why an existing token is preserved
rather than overwritten by default.

## Install after merge

This pull request does not deploy or restart anything. After it is merged, put
the live host/account/locator values in an owner-only, untracked JSON overlay
based on [`../profiles/control-node-deploy.overlay.example.json`](../profiles/control-node-deploy.overlay.example.json).
The schema is versioned and public, but the completed overlay is mode `0600`,
owned by the invoking operator, and deliberately excluded from Git. This keeps
the previously undiscoverable invocation reproducible without publishing live
topology or a root-owned token-source locator:

```bash
# `COMMIT` is intentionally explicit and must be the accepted full SHA.
OVERLAY=/absolute/owner-only/control-node-deploy.overlay.json \
COMMIT=<accepted-full-commit-sha> \
  make deploy-control-node
```

The wrapper validates the closed overlay schema before contacting the host and
then forwards the same explicit values to `deploy-control-node.sh`. It never
sources JSON or derives the commit from `HEAD`; sensitive endpoint and
token-source locators are not printed.

The release sync is `rsync --delete`, so the deploy target must be a directory
of its own. Job deploys (the agent CLI updater, the guarded reboot, link health,
the pi binary) keep their releases below `<runtime_home>/.local/lib/brokkr/<job>`;
a `deploy_target` that is that job library, contains it, or sits inside it is
refused before the host is contacted, and again on the host after both paths are
resolved physically (through symlinked ancestors), so an alias cannot reach the
library. Every deploy also writes
`.brokkr-release` into the target, with the deployed `commit=` and one
`entry <name>` line per top-level payload entry. On the next deploy, an
existing target may hold only entries that this payload has or that the previous
manifest recorded (plus `.git` and `.local`, which the sync never touches);
anything else stops the deploy before rsync and is named in the error. Names are
compared whole and limited to letters, digits, `.`, `_` and `-`: an entry with any
other character (a space, a newline) stops the deploy, as does a manifest that is
a symlink, not a regular file, or has a line that is not `commit=<full sha>` or
`entry <name>`. A target without a manifest is accepted only when it holds
nothing but payload entries.
The manifest's `commit=` line is also the rollback reference.

For a one-off deployment, the underlying script remains available with every
input explicit; the profile wrapper is the reviewed, repeatable path.

```bash
# NAS (installs the template, sweep, and Brokkr health OnFailure hook)
BROKKR_SSH_TARGET=brokkr@nas-host ./scripts/deploy-nas.sh

```

For another host, copy the three versioned files below to
`/etc/systemd/system/`, run `systemctl daemon-reload`, then enable only the
sweep timer. Do this through that host's approved deployment path, not from a
service repository:

```text
brokkr-systemd-failure@.service
brokkr-systemd-failure-sweep.service
brokkr-systemd-failure-sweep.timer
```

Any system service may add the template opt-in after the template is installed:

```ini
[Unit]
OnFailure=brokkr-systemd-failure@%n.service
```

No service needs to own or duplicate the sweep. `brokkr#6` is limited to
detection/delivery; relocation attribution, drain, mutation, and rollback remain
with the separately owned reconciliation lifecycle.

The control-node installer renders its four service units from the tracked
clean-install defaults into `/etc/systemd/system/` using the explicit runtime
values. It therefore does not execute monitor code from a canonical checkout.
The deploy target is the release copy synchronized by the installer; choose a
separate path rather than a development worktree or checkout.
For a first install, the installer creates the nested release target before
`rsync`, then verifies it is a non-symlink directory owned and writable by the
explicit runtime user; an unsafe existing target aborts before synchronization.
`BROKKR_REGISTRY_PATH` is rendered into the maintenance units and defaults to
`/opt/grimnir/services.json` for a clean install; set it explicitly when the
host keeps its checked-out registry elsewhere.

## Acceptance and rollback

After deployment, first verify configuration and timer scheduling without
inducing a failure:

```bash
systemctl list-timers brokkr-systemd-failure-sweep.timer
systemctl start brokkr-systemd-failure-sweep.service
journalctl -u brokkr-systemd-failure-sweep.service -n 30 --no-pager
```

The run should create or refresh the host's `systemd-failures-<node>` Heimdall
panel (any legacy un-scoped `systemd-failures` panel is no longer refreshed
after upgrading). A safe production drill uses a disposable system service that
exits non-zero, confirms one failure notification and the panel state, repairs
it, then confirms exactly one recovery. Name the drill unit `brokkr-...` to see
a `fail` panel; any other name is attributed to another component and shows as
`warn`. Do not fail a production backup or maintenance unit to test this.

To roll back, disable and stop the sweep timer, remove the three monitor unit
files and any `OnFailure=` lines added to service units, then run
`systemctl daemon-reload`. The state directory is evidence, not a runtime
dependency; retain it for incident review or move it aside before a clean
re-install. This rollback does not restart application services or repair their
underlying failures.
