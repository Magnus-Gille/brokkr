#!/usr/bin/env bash
#
# wifi-watchdog.sh — Bounded self-recovery watchdog for Wi-Fi-only hosts (BROKKR-197).
#
# Why: On a Wi-Fi-only Raspberry Pi (eth0 NO-CARRIER, wlan0 sole uplink),
# upgrading firmware-brcm80211 / wpasupplicant / network-manager in place can
# wedge the Broadcom Wi-Fi driver (brcmfmac) in an authentication-timeout loop
# until a cold reboot resets the chip.
#
# Safety invariants (fail-closed):
#   1. If a wired interface (BROKKR_WIRED_IFACE) has carrier=1, no-op.
#   2. Transient blips (< BROKKR_WIFI_SOFT_THRESHOLD) never trigger recovery.
#   3. Soft recovery (bounded nmcli reconnect, fallback wpa_supplicant /
#      NetworkManager restart) runs at most once per outage episode.
#   4. Autonomous reboot requires BROKKR_WIFI_ALLOW_REBOOT=1, defers while
#      apt/dpkg/unattended-upgrades is active, and is guarded by:
#        - an anti-boot-loop latch (stays latched until connectivity succeeds),
#        - a 24h wall-clock cooldown, AND
#        - a monotonic uptime floor on the post-reboot boot (immune to RTC-less
#          forward NTP clock jumps).
#   5. Corrupt or symlinked state/audit files fail closed (never reset latch).
#   6. Every notable action is appended as one JSON line to $STATE_DIR/audit.jsonl
#      (no SSIDs, MACs, or private IPs).
#
# Usage:
#   wifi-watchdog.sh check
#   wifi-watchdog.sh status
set -euo pipefail
export LC_ALL=C

IFACE="${BROKKR_WIFI_IFACE:-wlan0}"
WIRED_IFACE="${BROKKR_WIRED_IFACE-eth0}"
STATE_DIR="${BROKKR_WIFI_STATE_DIR:-/var/lib/brokkr/wifi-watchdog}"
SOFT_THRESHOLD_RAW="${BROKKR_WIFI_SOFT_THRESHOLD:-3}"
REBOOT_THRESHOLD_RAW="${BROKKR_WIFI_REBOOT_THRESHOLD:-6}"
REBOOT_COOLDOWN_RAW="${BROKKR_WIFI_REBOOT_COOLDOWN_SEC:-86400}"
ALLOW_REBOOT="${BROKKR_WIFI_ALLOW_REBOOT:-0}"
DRY_RUN="${BROKKR_WIFI_DRY_RUN:-0}"
SYSFS_NET="${BROKKR_WIFI_SYSFS_NET:-/sys/class/net}"
BOOT_ID_FILE="${BROKKR_WIFI_BOOT_ID_FILE:-/proc/sys/kernel/random/boot_id}"
UPTIME_FILE="${BROKKR_WIFI_UPTIME_FILE:-/proc/uptime}"

# IFNAMSIZ - 1 = 15 characters max
IFACE_RE='^[A-Za-z0-9][A-Za-z0-9_.:-]{0,14}$'
UINT_RE='^[0-9]+$'
BOOT_ID_RE='^[A-Za-z0-9._-]{1,64}$'
IPV4_RE='^([0-9]{1,3}\.){3}[0-9]{1,3}$'

die_usage() { echo "brokkr wifi-watchdog: $*" >&2; exit 2; }
die_unsafe() { echo "brokkr wifi-watchdog: unsafe state: $*" >&2; exit 3; }

[[ "$IFACE" =~ $IFACE_RE ]] || die_usage "invalid BROKKR_WIFI_IFACE"
if [[ -n "$WIRED_IFACE" ]]; then
  [[ "$WIRED_IFACE" =~ $IFACE_RE ]] || die_usage "invalid BROKKR_WIRED_IFACE"
fi
[[ "$STATE_DIR" == /* && "$STATE_DIR" != *..* ]] || die_usage "BROKKR_WIFI_STATE_DIR must be an absolute normalized path"
[[ "$SYSFS_NET" == /* && "$SYSFS_NET" != *..* ]] || die_usage "BROKKR_WIFI_SYSFS_NET must be an absolute normalized path"
[[ "$SOFT_THRESHOLD_RAW" =~ $UINT_RE ]] || die_usage "invalid BROKKR_WIFI_SOFT_THRESHOLD"
[[ "$REBOOT_THRESHOLD_RAW" =~ $UINT_RE ]] || die_usage "invalid BROKKR_WIFI_REBOOT_THRESHOLD"
[[ "$REBOOT_COOLDOWN_RAW" =~ $UINT_RE ]] || die_usage "invalid BROKKR_WIFI_REBOOT_COOLDOWN_SEC"

SOFT_THRESHOLD=$((10#$SOFT_THRESHOLD_RAW))
REBOOT_THRESHOLD=$((10#$REBOOT_THRESHOLD_RAW))
REBOOT_COOLDOWN_SEC=$((10#$REBOOT_COOLDOWN_RAW))
[[ "$SOFT_THRESHOLD" -ge 1 ]] || die_usage "BROKKR_WIFI_SOFT_THRESHOLD must be >= 1"
[[ "$REBOOT_THRESHOLD" -ge "$SOFT_THRESHOLD" ]] || die_usage "BROKKR_WIFI_REBOOT_THRESHOLD must be >= soft threshold"

case "$ALLOW_REBOOT" in 0|1) ;; *) die_usage "BROKKR_WIFI_ALLOW_REBOOT must be 0 or 1" ;; esac
case "$DRY_RUN" in 0|1) ;; *) die_usage "BROKKR_WIFI_DRY_RUN must be 0 or 1" ;; esac

STATE_FILE="$STATE_DIR/state.env"
AUDIT_FILE="$STATE_DIR/audit.jsonl"

TMP_STATE=""
cleanup_tmp() {
  if [[ -n "${TMP_STATE:-}" ]]; then
    rm -f "$TMP_STATE" || true
  fi
}
trap cleanup_tmp EXIT

now_epoch() {
  if [[ -n "${BROKKR_WIFI_NOW:-}" ]]; then
    [[ "$BROKKR_WIFI_NOW" =~ $UINT_RE ]] || die_usage "invalid BROKKR_WIFI_NOW"
    printf '%s\n' "$((10#$BROKKR_WIFI_NOW))"
  else
    date +%s
  fi
}

now_iso() {
  local e="$1"
  date -u -d "@$e" +%Y-%m-%dT%H:%M:%SZ 2>/dev/null \
    || date -u -r "$e" +%Y-%m-%dT%H:%M:%SZ 2>/dev/null \
    || printf '%s' "$e"
}

current_boot_id() {
  if [[ -r "$BOOT_ID_FILE" && ! -L "$BOOT_ID_FILE" ]]; then
    local b
    b="$(tr -d '[:space:]' <"$BOOT_ID_FILE" 2>/dev/null || true)"
    if [[ "$b" =~ $BOOT_ID_RE ]]; then
      printf '%s\n' "$b"
      return 0
    fi
  fi
  printf 'unknown\n'
}

current_uptime_sec() {
  if [[ -r "$UPTIME_FILE" && ! -L "$UPTIME_FILE" ]]; then
    local u
    u="$(awk '{print int($1)}' "$UPTIME_FILE" 2>/dev/null || true)"
    if [[ "$u" =~ $UINT_RE ]]; then
      printf '%s\n' "$((10#$u))"
      return 0
    fi
  fi
  printf '0\n'
}

ensure_safe_state_dir() {
  if [[ -L "$STATE_DIR" ]]; then
    die_unsafe "state dir is a symlink"
  fi
  if [[ -e "$STATE_DIR" && ! -d "$STATE_DIR" ]]; then
    die_unsafe "state dir is not a directory"
  fi
  mkdir -p "$STATE_DIR"
  if [[ -L "$STATE_DIR" || ! -d "$STATE_DIR" ]]; then
    die_unsafe "state dir invalid after mkdir"
  fi
}

# State variables (loaded fail-closed from state.env)
FAIL_COUNT=0
SOFT_ATTEMPTED=0
REBOOT_LATCHED=0
LAST_REBOOT_EPOCH=0
LAST_OK_EPOCH=0
COOLDOWN_BOOT_ID=""

load_state() {
  if [[ -L "$STATE_DIR" ]] || { [[ -e "$STATE_DIR" ]] && [[ ! -d "$STATE_DIR" ]]; }; then
    die_unsafe "state dir is not a regular directory"
  fi
  if [[ ! -e "$STATE_FILE" && ! -L "$STATE_FILE" ]]; then
    return 0
  fi
  if [[ -L "$STATE_FILE" || ! -f "$STATE_FILE" || ! -r "$STATE_FILE" ]]; then
    die_unsafe "state file is not a readable regular non-symlink file"
  fi

  local line k v corrupt=0 saw_latch=0
  while IFS= read -r line || [[ -n "$line" ]]; do
    [[ -n "$line" ]] || continue
    if [[ "$line" != *=* ]]; then
      corrupt=1
      break
    fi
    k="${line%%=*}"
    v="${line#*=}"
    case "$k" in
      FAIL_COUNT)
        if [[ "$v" =~ $UINT_RE ]]; then FAIL_COUNT=$((10#$v)); else corrupt=1; break; fi ;;
      SOFT_ATTEMPTED)
        case "$v" in 0|1) SOFT_ATTEMPTED="$v" ;; *) corrupt=1; break ;; esac ;;
      REBOOT_LATCHED)
        case "$v" in 0|1) REBOOT_LATCHED="$v"; saw_latch=1 ;; *) corrupt=1; break ;; esac ;;
      LAST_REBOOT_EPOCH)
        if [[ "$v" =~ $UINT_RE ]]; then LAST_REBOOT_EPOCH=$((10#$v)); else corrupt=1; break; fi ;;
      LAST_OK_EPOCH)
        if [[ "$v" =~ $UINT_RE ]]; then LAST_OK_EPOCH=$((10#$v)); else corrupt=1; break; fi ;;
      COOLDOWN_BOOT_ID)
        if [[ -z "$v" || "$v" =~ $BOOT_ID_RE ]]; then COOLDOWN_BOOT_ID="$v"; else corrupt=1; break; fi ;;
      *)
        corrupt=1; break ;;
    esac
  done <"$STATE_FILE"

  if [[ "$corrupt" -ne 0 || "$saw_latch" -ne 1 ]]; then
    # Fail closed: never allow a corrupt state file to clear the reboot latch.
    REBOOT_LATCHED=1
    die_unsafe "corrupt state file (refusing to fail open)"
  fi
}

save_state() {
  ensure_safe_state_dir
  if [[ -L "$STATE_FILE" ]] || { [[ -e "$STATE_FILE" ]] && [[ ! -f "$STATE_FILE" ]]; }; then
    die_unsafe "state file target is not a regular non-symlink file"
  fi
  TMP_STATE="$(mktemp "$STATE_DIR/.state.XXXXXX")"
  {
    printf 'FAIL_COUNT=%s\n' "$FAIL_COUNT"
    printf 'SOFT_ATTEMPTED=%s\n' "$SOFT_ATTEMPTED"
    printf 'REBOOT_LATCHED=%s\n' "$REBOOT_LATCHED"
    printf 'LAST_REBOOT_EPOCH=%s\n' "$LAST_REBOOT_EPOCH"
    printf 'LAST_OK_EPOCH=%s\n' "$LAST_OK_EPOCH"
    printf 'COOLDOWN_BOOT_ID=%s\n' "$COOLDOWN_BOOT_ID"
  } >"$TMP_STATE"
  chmod 0644 "$TMP_STATE"
  mv -f "$TMP_STATE" "$STATE_FILE"
  TMP_STATE=""
}

audit_log() { # action detail epoch
  local action="$1" detail="$2" epoch="$3" ts
  ensure_safe_state_dir
  if [[ -L "$AUDIT_FILE" ]] || { [[ -e "$AUDIT_FILE" ]] && [[ ! -f "$AUDIT_FILE" ]]; }; then
    die_unsafe "audit file is not a regular non-symlink file"
  fi
  ts="$(now_iso "$epoch")"
  detail="$(printf '%s' "$detail" | tr -d '[:cntrl:]"\\')"
  printf '{"ts":"%s","epoch":%s,"iface":"%s","action":"%s","fail_count":%s,"reboot_latched":%s,"detail":"%s"}\n' \
    "$ts" "$epoch" "$IFACE" "$action" "$FAIL_COUNT" "$REBOOT_LATCHED" "$detail" >>"$AUDIT_FILE"
  if [[ ! -L "$AUDIT_FILE" && -f "$AUDIT_FILE" ]]; then
    chmod 0644 "$AUDIT_FILE" 2>/dev/null || true
  fi
}

wired_has_carrier() {
  [[ -n "$WIRED_IFACE" ]] || return 1
  local cfile="$SYSFS_NET/$WIRED_IFACE/carrier"
  [[ -r "$cfile" && ! -L "$cfile" ]] || return 1
  local val
  val="$(tr -d '[:space:]' <"$cfile" 2>/dev/null || true)"
  [[ "$val" == "1" ]]
}

wifi_is_healthy() {
  local opfile="$SYSFS_NET/$IFACE/operstate"
  local cfile="$SYSFS_NET/$IFACE/carrier"
  [[ -r "$opfile" && ! -L "$opfile" && -r "$cfile" && ! -L "$cfile" ]] || return 1
  local op car gw
  op="$(tr -d '[:space:]' <"$opfile" 2>/dev/null || true)"
  car="$(tr -d '[:space:]' <"$cfile" 2>/dev/null || true)"
  [[ "$op" == "up" && "$car" == "1" ]] || return 1

  gw="$(ip -4 route show default dev "$IFACE" 2>/dev/null | awk '/^default via / {print $3; exit}')"
  [[ "$gw" =~ $IPV4_RE ]] || return 1
  ping -c 2 -W 2 -I "$IFACE" "$gw" >/dev/null 2>&1
}

# Mirror guarded-reboot.sh apt-busy guard so we never reboot mid-dpkg/apt/initramfs.
apt_is_busy() {
  if command -v systemctl >/dev/null 2>&1; then
    if systemctl is-active --quiet apt-daily-upgrade.service 2>/dev/null \
      || systemctl is-active --quiet apt-daily.service 2>/dev/null; then
      return 0
    fi
  fi
  if command -v pgrep >/dev/null 2>&1; then
    if pgrep -x 'apt|apt-get|dpkg' >/dev/null 2>&1; then
      return 0
    fi
    # Match active unattended-upgrade worker, excluding permanent unattended-upgrade-shutdown daemon.
    local pids pid cmd
    pids="$(pgrep -f '[u]nattended-upgrade' 2>/dev/null || true)"
    while IFS= read -r pid; do
      [[ -n "$pid" ]] || continue
      cmd="$(ps -o args= -p "$pid" 2>/dev/null || true)"
      case "$cmd" in
        *unattended-upgrade-shutdown*) ;;
        *unattended-upgrade*) return 0 ;;
      esac
    done <<<"$pids"
  fi
  return 1
}

run_soft_recovery() {
  if [[ "$DRY_RUN" == "1" ]]; then
    return 0
  fi
  if command -v nmcli >/dev/null 2>&1; then
    nmcli --wait 10 device disconnect "$IFACE" >/dev/null 2>&1 || true
    if nmcli --wait 20 device connect "$IFACE" >/dev/null 2>&1; then
      return 0
    fi
  fi
  if command -v systemctl >/dev/null 2>&1; then
    systemctl restart wpa_supplicant.service >/dev/null 2>&1 || true
    systemctl restart NetworkManager.service >/dev/null 2>&1 || true
  fi
}

cmd_status() {
  load_state
  printf 'iface=%s wired_iface=%s fail_count=%s soft_attempted=%s reboot_latched=%s last_reboot_epoch=%s last_ok_epoch=%s cooldown_boot_id=%s allow_reboot=%s\n' \
    "$IFACE" "${WIRED_IFACE:-none}" "$FAIL_COUNT" "$SOFT_ATTEMPTED" "$REBOOT_LATCHED" "$LAST_REBOOT_EPOCH" "$LAST_OK_EPOCH" "${COOLDOWN_BOOT_ID:-none}" "$ALLOW_REBOOT"
  if [[ -r "$AUDIT_FILE" && ! -L "$AUDIT_FILE" ]]; then
    local last_line
    last_line="$(tail -n 1 "$AUDIT_FILE" 2>/dev/null || true)"
    [[ -n "$last_line" ]] && printf 'last_audit=%s\n' "$last_line"
  fi
}

cmd_check() {
  local now boot_id uptime_sec
  now="$(now_epoch)"
  boot_id="$(current_boot_id)"
  uptime_sec="$(current_uptime_sec)"
  load_state

  if wired_has_carrier; then
    if [[ "$FAIL_COUNT" -gt 0 || "$SOFT_ATTEMPTED" -ne 0 ]]; then
      FAIL_COUNT=0
      SOFT_ATTEMPTED=0
      save_state
    fi
    echo "brokkr wifi-watchdog: action=wired-present wired_iface=$WIRED_IFACE"
    return 0
  fi

  if wifi_is_healthy; then
    local was_down=0
    if [[ "$FAIL_COUNT" -gt 0 || "$REBOOT_LATCHED" -ne 0 ]]; then
      was_down=1
    fi
    if [[ "$REBOOT_LATCHED" -eq 1 && "$boot_id" != "unknown" ]]; then
      # Bind monotonic uptime cooldown to this post-reboot boot so a forward NTP
      # step on an RTC-less Pi cannot immediately bypass the 24h cooldown.
      COOLDOWN_BOOT_ID="$boot_id"
    fi
    FAIL_COUNT=0
    SOFT_ATTEMPTED=0
    REBOOT_LATCHED=0
    LAST_OK_EPOCH="$now"
    save_state
    if [[ "$was_down" -eq 1 ]]; then
      audit_log "recovered" "wifi connectivity restored; latch cleared" "$now"
      echo "brokkr wifi-watchdog: action=recovered iface=$IFACE"
    else
      echo "brokkr wifi-watchdog: action=ok iface=$IFACE"
    fi
    return 0
  fi

  FAIL_COUNT=$((FAIL_COUNT + 1))

  if [[ "$FAIL_COUNT" -ge "$REBOOT_THRESHOLD" ]]; then
    if [[ "$REBOOT_LATCHED" -eq 1 ]]; then
      save_state
      audit_log "reboot-suppressed" "latched-until-online" "$now"
      echo "brokkr wifi-watchdog: action=reboot-suppressed reason=latched-until-online fail_count=$FAIL_COUNT"
      return 0
    fi
    if [[ "$LAST_REBOOT_EPOCH" -gt 0 && $((now - LAST_REBOOT_EPOCH)) -lt "$REBOOT_COOLDOWN_SEC" ]]; then
      save_state
      audit_log "reboot-suppressed" "cooldown-active" "$now"
      echo "brokkr wifi-watchdog: action=reboot-suppressed reason=cooldown-active fail_count=$FAIL_COUNT"
      return 0
    fi
    if [[ -n "$COOLDOWN_BOOT_ID" && "$boot_id" == "$COOLDOWN_BOOT_ID" && "$uptime_sec" -lt "$REBOOT_COOLDOWN_SEC" ]]; then
      save_state
      audit_log "reboot-suppressed" "cooldown-uptime-active" "$now"
      echo "brokkr wifi-watchdog: action=reboot-suppressed reason=cooldown-uptime-active fail_count=$FAIL_COUNT"
      return 0
    fi
    if apt_is_busy; then
      save_state
      audit_log "reboot-deferred" "apt-busy" "$now"
      echo "brokkr wifi-watchdog: action=reboot-deferred reason=apt-busy fail_count=$FAIL_COUNT"
      return 0
    fi
    if [[ "$ALLOW_REBOOT" != "1" ]]; then
      save_state
      audit_log "would-reboot" "allow_reboot=0; reboot skipped" "$now"
      echo "brokkr wifi-watchdog: action=would-reboot fail_count=$FAIL_COUNT"
      return 0
    fi

    # Persist latch & cooldown timestamp BEFORE rebooting so power loss or a
    # still-down AP can never cause a boot loop.
    REBOOT_LATCHED=1
    LAST_REBOOT_EPOCH="$now"
    COOLDOWN_BOOT_ID=""
    FAIL_COUNT=0
    SOFT_ATTEMPTED=0
    save_state
    audit_log "reboot" "bounded recovery reboot after sustained wifi outage" "$now"
    sync || true
    echo "brokkr wifi-watchdog: action=reboot iface=$IFACE"
    if [[ "$DRY_RUN" != "1" ]]; then
      if ! systemctl reboot; then
        audit_log "reboot-failed" "systemctl reboot returned non-zero; latch retained" "$now"
        echo "brokkr wifi-watchdog: action=reboot-failed iface=$IFACE" >&2
        return 1
      fi
    fi
    return 0
  fi

  if [[ "$FAIL_COUNT" -ge "$SOFT_THRESHOLD" && "$SOFT_ATTEMPTED" -eq 0 ]]; then
    SOFT_ATTEMPTED=1
    save_state
    audit_log "soft-recover" "attempting interface reconnect after sustained outage" "$now"
    run_soft_recovery
    echo "brokkr wifi-watchdog: action=soft-recover iface=$IFACE fail_count=$FAIL_COUNT"
    return 0
  fi

  save_state
  echo "brokkr wifi-watchdog: action=offline iface=$IFACE fail_count=$FAIL_COUNT"
}

MODE="${1:-}"
case "$MODE" in
  check)  cmd_check ;;
  status) cmd_status ;;
  *)      die_usage "usage: $0 {check|status}" ;;
esac
