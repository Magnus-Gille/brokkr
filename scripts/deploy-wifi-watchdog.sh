#!/usr/bin/env bash
#
# deploy-wifi-watchdog.sh — Source-bound deployer for brokkr-wifi-watchdog (BROKKR-197).
#
# Dry-run by default; pass --apply to install on the target host.
# Requires BROKKR_EXPECTED_SOURCE and BROKKR_EXPECTED_COMMIT.
#
# Usage:
#   BROKKR_EXPECTED_SOURCE=... BROKKR_EXPECTED_COMMIT=<sha> \
#     scripts/deploy-wifi-watchdog.sh --target user@host [--iface wlan0] \
#     [--wired-iface eth0] [--allow-reboot 0|1] [--apply]
set -euo pipefail
export LC_ALL=C

die() { echo "brokkr deploy-wifi-watchdog: $*" >&2; exit 64; }

ENTRY_SCRIPT="${BASH_SOURCE[0]}"
ENTRY_PATH="$ENTRY_SCRIPT"
[[ "$ENTRY_PATH" == /* ]] || ENTRY_PATH="$(pwd -P)/$ENTRY_PATH"
[[ "$ENTRY_PATH" != *$'\n'* && "$ENTRY_PATH" != *$'\r'* ]] || die "entry point path must not contain line breaks"
ENTRY_CURSOR=/
IFS=/ read -r -a ENTRY_COMPONENTS <<<"${ENTRY_PATH#/}"
for ENTRY_COMPONENT in "${ENTRY_COMPONENTS[@]}"; do
  case "$ENTRY_COMPONENT" in ''|.) continue ;; ..) ENTRY_CURSOR="$(dirname "$ENTRY_CURSOR")"; continue ;; esac
  ENTRY_CURSOR="${ENTRY_CURSOR%/}/$ENTRY_COMPONENT"
  [[ ! -L "$ENTRY_CURSOR" ]] || die "entry point path must not contain symlinks"
done

SCRIPT_DIR="$(cd "$(dirname "$ENTRY_SCRIPT")" && pwd -P)"
HERE="$(cd "$SCRIPT_DIR/.." && pwd -P)"

# shellcheck source=scripts/lib/deploy-source.sh
source "$HERE/scripts/lib/deploy-source.sh"

TARGET=""
IFACE="wlan0"
WIRED_IFACE="eth0"
ALLOW_REBOOT="0"
INSTALL_BASE="/usr/local/lib/brokkr/wifi-watchdog"
APPLY=0

while [[ $# -gt 0 ]]; do
  case "$1" in
    --target)       [[ $# -ge 2 ]] || die "--target requires a value"; TARGET="$2"; shift 2 ;;
    --iface)        [[ $# -ge 2 ]] || die "--iface requires a value"; IFACE="$2"; shift 2 ;;
    --wired-iface)  [[ $# -ge 2 ]] || die "--wired-iface requires a value"; WIRED_IFACE="$2"; shift 2 ;;
    --allow-reboot) [[ $# -ge 2 ]] || die "--allow-reboot requires a value"; ALLOW_REBOOT="$2"; shift 2 ;;
    --apply)        APPLY=1; shift ;;
    *)              die "unknown argument: $1" ;;
  esac
done

TARGET_RE='^[A-Za-z0-9_][A-Za-z0-9._-]*(@[A-Za-z0-9][A-Za-z0-9._-]*)?$'
[[ -n "$TARGET" && "$TARGET" =~ $TARGET_RE ]] || die "--target must be a valid non-option user@host or host alias"
case "$TARGET" in
  root|root@*) die "--target must not be root; run as an unprivileged operator with sudo" ;;
esac

IFACE_RE='^[A-Za-z0-9][A-Za-z0-9_.:-]{0,14}$'
[[ "$IFACE" =~ $IFACE_RE ]] || die "invalid --iface"
if [[ -n "$WIRED_IFACE" ]]; then
  [[ "$WIRED_IFACE" =~ $IFACE_RE ]] || die "invalid --wired-iface"
fi
case "$ALLOW_REBOOT" in 0|1) ;; *) die "--allow-reboot must be 0 or 1" ;; esac

require_brokkr_deploy_source_binding "$HERE"
DEPLOY_PAYLOAD_PARENT=""
DEPLOY_PAYLOAD_ROOT=""
RENDER_DIR=""
cleanup_all() {
  [[ -z "${RENDER_DIR:-}" ]] || rm -rf "$RENDER_DIR"
  [[ -z "${DEPLOY_PAYLOAD_PARENT:-}" ]] || rm -rf "$DEPLOY_PAYLOAD_PARENT"
}
trap cleanup_all EXIT
trap 'cleanup_all; exit 1' HUP INT TERM
materialize_brokkr_deploy_payload "$HERE" "$BROKKR_EXPECTED_COMMIT"

for rel in scripts/wifi-watchdog.sh systemd/brokkr-wifi-watchdog.service.in systemd/brokkr-wifi-watchdog.timer; do
  [[ -f "$DEPLOY_PAYLOAD_ROOT/$rel" && ! -L "$DEPLOY_PAYLOAD_ROOT/$rel" ]] \
    || die "payload file missing or symlinked: $rel"
done

RELEASE_DIR="$INSTALL_BASE/releases/$BROKKR_EXPECTED_COMMIT"
RENDER_DIR="$(mktemp -d "${TMPDIR:-/tmp}/brokkr-wifi-watchdog-render.XXXXXX")"

sed \
  -e "s|@IFACE@|$IFACE|g" \
  -e "s|@WIRED_IFACE@|$WIRED_IFACE|g" \
  -e "s|@ALLOW_REBOOT@|$ALLOW_REBOOT|g" \
  -e "s|@RELEASE_DIR@|$RELEASE_DIR|g" \
  "$DEPLOY_PAYLOAD_ROOT/systemd/brokkr-wifi-watchdog.service.in" \
  >"$RENDER_DIR/brokkr-wifi-watchdog.service"

if grep -qE '@[A-Z0-9_]+@' "$RENDER_DIR/brokkr-wifi-watchdog.service"; then
  die "unrendered placeholder left in brokkr-wifi-watchdog.service"
fi

cp "$DEPLOY_PAYLOAD_ROOT/systemd/brokkr-wifi-watchdog.timer" \
  "$RENDER_DIR/brokkr-wifi-watchdog.timer"
cp "$DEPLOY_PAYLOAD_ROOT/scripts/wifi-watchdog.sh" \
  "$RENDER_DIR/wifi-watchdog.sh"

if [[ "$APPLY" -ne 1 ]]; then
  echo "==> DRY-RUN brokkr-wifi-watchdog -> $TARGET ($BROKKR_EXPECTED_COMMIT)"
  echo "--- brokkr-wifi-watchdog.service ---"
  cat "$RENDER_DIR/brokkr-wifi-watchdog.service"
  echo "--- brokkr-wifi-watchdog.timer ---"
  cat "$RENDER_DIR/brokkr-wifi-watchdog.timer"
  echo "==> Re-run with --apply to install."
  exit 0
fi

echo "==> Installing brokkr-wifi-watchdog ($BROKKR_EXPECTED_COMMIT) on $TARGET"
COPYFILE_DISABLE=1 tar -C "$RENDER_DIR" -cf - wifi-watchdog.sh brokkr-wifi-watchdog.service brokkr-wifi-watchdog.timer | \
  ssh -o BatchMode=yes -- "$TARGET" "
    set -euo pipefail
    stage=\$(mktemp -d /tmp/brokkr-wifi-watchdog-stage.XXXXXX)
    preflight_state=\$(mktemp -d /tmp/brokkr-wifi-watchdog-preflight.XXXXXX)
    trap 'rm -rf \"\$stage\" \"\$preflight_state\"' EXIT
    tar -C \"\$stage\" -xf -

    # Preflight: interface, tools, and dry-run health check before installing/enabling.
    if [ ! -d '/sys/class/net/$IFACE' ]; then
      echo 'ERROR: Wi-Fi interface $IFACE does not exist under /sys/class/net' >&2
      exit 2
    fi
    for tool in ip ping systemctl; do
      command -v \"\$tool\" >/dev/null 2>&1 || { echo \"ERROR: required tool missing: \$tool\" >&2; exit 2; }
    done
    chmod 0755 \"\$stage/wifi-watchdog.sh\"
    preflight_out=\$(BROKKR_WIFI_IFACE='$IFACE' BROKKR_WIRED_IFACE='$WIRED_IFACE' BROKKR_WIFI_DRY_RUN=1 BROKKR_WIFI_ALLOW_REBOOT=0 BROKKR_WIFI_STATE_DIR=\"\$preflight_state\" \"\$stage/wifi-watchdog.sh\" check)
    case \"\$preflight_out\" in
      *action=ok*|*action=wired-present*) ;;
      *) echo \"ERROR: preflight health check failed (\$preflight_out); refusing to enable timer\" >&2; exit 2 ;;
    esac

    # Ensure every intermediate directory component is a non-symlink root-owned directory.
    ensure_root_dir() {
      d=\"\$1\"
      if sudo -n test -L \"\$d\"; then
        echo \"ERROR: refusing symlinked directory \$d\" >&2
        exit 2
      fi
      if sudo -n test -e \"\$d\"; then
        if ! sudo -n test -d \"\$d\" || ! sudo -n test -O \"\$d\"; then
          echo \"ERROR: \$d exists and is not a root-owned directory\" >&2
          exit 2
        fi
        if [ -n \"\$(sudo -n find \"\$d\" -maxdepth 0 \\( -perm -020 -o -perm -002 \\) -print)\" ]; then
          echo \"ERROR: \$d is group- or world-writable\" >&2
          exit 2
        fi
      else
        sudo -n install -d -m 0755 -o root -g root \"\$d\"
      fi
    }
    for dir in /usr/local/lib/brokkr '$INSTALL_BASE' '$INSTALL_BASE/releases' '$RELEASE_DIR' '$RELEASE_DIR/scripts' /var/lib/brokkr /var/lib/brokkr/wifi-watchdog; do
      ensure_root_dir \"\$dir\"
    done

    sudo -n install -o root -g root -m 0755 \"\$stage/wifi-watchdog.sh\" '$RELEASE_DIR/scripts/wifi-watchdog.sh'
    sudo -n install -o root -g root -m 0644 \"\$stage/brokkr-wifi-watchdog.service\" /etc/systemd/system/brokkr-wifi-watchdog.service
    sudo -n install -o root -g root -m 0644 \"\$stage/brokkr-wifi-watchdog.timer\" /etc/systemd/system/brokkr-wifi-watchdog.timer

    sudo -n systemctl daemon-reload
    sudo -n systemctl enable --now brokkr-wifi-watchdog.timer
    sudo -n '$RELEASE_DIR/scripts/wifi-watchdog.sh' status
    systemctl list-timers brokkr-wifi-watchdog.timer --no-pager
  "
echo "==> Done. Rollback: sudo systemctl disable --now brokkr-wifi-watchdog.timer && sudo rm -f /etc/systemd/system/brokkr-wifi-watchdog.{service,timer} && sudo systemctl daemon-reload"
