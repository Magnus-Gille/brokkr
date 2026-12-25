# Workstation Homebrew updater

`scripts/brew-update.sh` keeps Homebrew **formulae** (CLI tools) up to date weekly on a
macOS workstation while leaving **casks** (GUI apps) detect-and-report only so running apps
never restart unexpectedly.

It runs as a revision-bound LaunchAgent installed by `launchd/install-brew-update.sh`
(`make brew-update-install`), mirroring `launchd/install-agent-cli-update.sh`.

## Configuration (owner-only, untracked)

Create `~/.config/brokkr/brew-update.env` with mode `0600` (regular file, non-symlink,
owned by the workstation user):

```sh
BROKKR_BREW_REPORT_HOPS="operator@control-node.example"
BROKKR_BREW_REPORT_CMD="/opt/brokkr/scripts/maintenance-report.sh brew"
```

- When `BROKKR_BREW_REPORT_HOPS` is configured, the script forwards the summary to
  `maintenance-report.sh brew` on the control node (writing `maintenance/brew/laptop` in
  Munin and alerting on outdated casks or errors).
- When SSH reporting is unconfigured or fails (for example when a Tailscale SSH check
  blocks unattended `launchd` sessions), the script falls back to `notify_telegram_confirmed`
  via `scripts/lib/notify.sh` (`~/.config/grimnir/notify.env`) whenever casks need manual
  upgrade or an upgrade error occurred.
- Every real run atomically writes `~/.local/state/brokkr/brew-update.json` (mode `0600`).

## Usage

```sh
make brew-update ARGS="--dry-run"
make brew-update-install
./launchd/install-brew-update.sh status
./launchd/install-brew-update.sh run
./launchd/install-brew-update.sh uninstall
```
