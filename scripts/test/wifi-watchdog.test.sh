#!/usr/bin/env bash
# Hermetic tests for scripts/wifi-watchdog.sh (BROKKR-197).
# Runs under env -i with mocked sysfs, ip, ping, nmcli, systemctl, pgrep, ps,
# sync, boot_id, uptime, and wall-clock time; never touches real network
# interfaces or triggers a real reboot.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
WATCHDOG="$REPO_ROOT/scripts/wifi-watchdog.sh"

TMP_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/brokkr-wifi-watchdog-test.XXXXXX")"
trap 'rm -rf "$TMP_ROOT"' EXIT

PASS=0
FAIL=0

pass() { PASS=$((PASS + 1)); echo "  PASS: $1"; }
fail() { FAIL=$((FAIL + 1)); echo "  FAIL: $1" >&2; }

assert_eq() {
  local label="$1" expected="$2" actual="$3"
  if [[ "$expected" == "$actual" ]]; then
    pass "$label"
  else
    fail "$label (expected='$expected', actual='$actual')"
  fi
}

assert_contains() {
  local label="$1" needle="$2" haystack="$3"
  if [[ "$haystack" == *"$needle"* ]]; then
    pass "$label"
  else
    fail "$label (expected to contain '$needle', got '$haystack')"
  fi
}

make_env() {
  local name="$1"
  local dir="$TMP_ROOT/$name"
  mkdir -p "$dir/bin" "$dir/sys/wlan0" "$dir/sys/eth0" "$dir/state"
  printf 'up\n' >"$dir/sys/wlan0/operstate"
  printf '1\n' >"$dir/sys/wlan0/carrier"
  printf 'down\n' >"$dir/sys/eth0/operstate"
  printf '0\n' >"$dir/sys/eth0/carrier"
  printf 'boot-1\n' >"$dir/boot_id"
  printf '3600.00 3600.00\n' >"$dir/uptime"
  : >"$dir/calls.log"

  cat >"$dir/bin/ip" <<'EOF'
#!/usr/bin/env bash
if [[ "${MOCK_IP_GW:-192.0.2.1}" != "none" ]]; then
  echo "default via ${MOCK_IP_GW:-192.0.2.1} dev ${MOCK_WIFI_IFACE:-wlan0} proto dhcp src 192.0.2.10 metric 600"
fi
EOF
  cat >"$dir/bin/ping" <<'EOF'
#!/usr/bin/env bash
exit "${MOCK_PING_RC:-0}"
EOF
  cat >"$dir/bin/nmcli" <<'EOF'
#!/usr/bin/env bash
echo "nmcli $*" >>"$MOCK_CALLS"
exit "${MOCK_NMCLI_RC:-0}"
EOF
  cat >"$dir/bin/systemctl" <<'EOF'
#!/usr/bin/env bash
if [[ "${1:-}" == "is-active" ]]; then
  if [[ "${MOCK_APT_UNIT_ACTIVE:-0}" == "1" ]]; then
    exit 0
  fi
  exit 3
fi
echo "systemctl $*" >>"$MOCK_CALLS"
exit "${MOCK_SYSTEMCTL_RC:-0}"
EOF
  cat >"$dir/bin/pgrep" <<'EOF'
#!/usr/bin/env bash
if [[ "${1:-}" == "-x" && "${MOCK_DPKG_BUSY:-0}" == "1" ]]; then
  echo "4242"
  exit 0
fi
if [[ "${1:-}" == "-f" && "${MOCK_UU_BUSY:-0}" == "1" ]]; then
  if [[ "${MOCK_UU_BOTH:-0}" == "1" ]]; then
    printf '4343\n4344\n'
  else
    echo "4343"
  fi
  exit 0
fi
exit 1
EOF
  cat >"$dir/bin/ps" <<'EOF'
#!/usr/bin/env bash
pid="${4:-}"
if [[ "${MOCK_UU_BOTH:-0}" == "1" ]]; then
  if [[ "$pid" == "4343" ]]; then
    echo "/usr/bin/python3 /usr/share/unattended-upgrades/unattended-upgrade-shutdown --wait-for-signal"
    exit 0
  elif [[ "$pid" == "4344" ]]; then
    echo "/usr/bin/python3 /usr/bin/unattended-upgrade"
    exit 0
  fi
fi
if [[ "${MOCK_UU_CMD:-}" != "" ]]; then
  echo "$MOCK_UU_CMD"
  exit 0
fi
exit 1
EOF
  cat >"$dir/bin/sync" <<'EOF'
#!/usr/bin/env bash
echo "sync" >>"$MOCK_CALLS"
exit 0
EOF
  chmod +x "$dir/bin/"*
  echo "$dir"
}

run_wd() {
  local dir="$1" now="$2"
  shift 2
  env -i \
    PATH="$dir/bin:/usr/bin:/bin" \
    MOCK_CALLS="$dir/calls.log" \
    BROKKR_WIFI_SYSFS_NET="$dir/sys" \
    BROKKR_WIFI_STATE_DIR="$dir/state" \
    BROKKR_WIFI_BOOT_ID_FILE="$dir/boot_id" \
    BROKKR_WIFI_UPTIME_FILE="$dir/uptime" \
    BROKKR_WIFI_IFACE="wlan0" \
    BROKKR_WIRED_IFACE="eth0" \
    BROKKR_WIFI_SOFT_THRESHOLD="3" \
    BROKKR_WIFI_REBOOT_THRESHOLD="6" \
    BROKKR_WIFI_REBOOT_COOLDOWN_SEC="86400" \
    BROKKR_WIFI_NOW="$now" \
    "$@" \
    bash "$WATCHDOG" check
}

echo "1. Healthy wlan0 link -> no-op, fail_count=0"
d="$(make_env healthy)"
out="$(run_wd "$d" 1700000000 BROKKR_WIFI_ALLOW_REBOOT=1)"
assert_contains "healthy status" "action=ok" "$out"
assert_eq "no recovery calls" "" "$(cat "$d/calls.log")"

echo "2. Wired eth0 carrier=1 -> no-op even when wlan0 is down"
d="$(make_env wired)"
printf '1\n' >"$d/sys/eth0/carrier"
printf 'down\n' >"$d/sys/wlan0/operstate"
printf '0\n' >"$d/sys/wlan0/carrier"
out="$(run_wd "$d" 1700000000 MOCK_PING_RC=1 BROKKR_WIFI_ALLOW_REBOOT=1)"
assert_contains "wired skips check" "action=wired-present" "$out"
assert_eq "no recovery calls when wired" "" "$(cat "$d/calls.log")"

echo "3. Missing default route counts as offline"
d="$(make_env no_gw)"
out="$(run_wd "$d" 1700000000 MOCK_IP_GW=none BROKKR_WIFI_ALLOW_REBOOT=1)"
assert_contains "no gw -> offline" "action=offline" "$out"

echo "4. Transient failures (< soft threshold) -> count only, no action"
d="$(make_env transient)"
printf 'down\n' >"$d/sys/wlan0/operstate"
printf '0\n' >"$d/sys/wlan0/carrier"
out1="$(run_wd "$d" 1700000000 MOCK_PING_RC=1 BROKKR_WIFI_ALLOW_REBOOT=1)"
out2="$(run_wd "$d" 1700000180 MOCK_PING_RC=1 BROKKR_WIFI_ALLOW_REBOOT=1)"
assert_contains "fail 1" "action=offline" "$out1"
assert_contains "fail 2" "fail_count=2" "$out2"
assert_eq "no calls below threshold" "" "$(cat "$d/calls.log")"

echo "5. Soft recovery uses bounded nmcli --wait and falls back to systemctl restart on nmcli failure"
out3="$(run_wd "$d" 1700000360 MOCK_PING_RC=1 MOCK_NMCLI_RC=1 BROKKR_WIFI_ALLOW_REBOOT=1)"
assert_contains "soft recover triggered at 3" "action=soft-recover" "$out3"
assert_contains "nmcli --wait used" "nmcli --wait 20 device connect wlan0" "$(cat "$d/calls.log")"
assert_contains "fallback restarts wpa_supplicant" "systemctl restart wpa_supplicant.service" "$(cat "$d/calls.log")"
assert_contains "fallback restarts NetworkManager" "systemctl restart NetworkManager.service" "$(cat "$d/calls.log")"
calls_after_3="$(wc -l <"$d/calls.log" | tr -d ' ')"
out4="$(run_wd "$d" 1700000540 MOCK_PING_RC=1 BROKKR_WIFI_ALLOW_REBOOT=1)"
assert_contains "fail 4 does not re-trigger soft recover" "action=offline" "$out4"
assert_eq "no extra soft calls at 4" "$calls_after_3" "$(wc -l <"$d/calls.log" | tr -d ' ')"

echo "6. Recovery after soft-recover resets state and logs recovered"
printf 'up\n' >"$d/sys/wlan0/operstate"
printf '1\n' >"$d/sys/wlan0/carrier"
out_rec="$(run_wd "$d" 1700000720 MOCK_PING_RC=0 BROKKR_WIFI_ALLOW_REBOOT=1)"
assert_contains "recovered action" "action=recovered" "$out_rec"
assert_contains "audit logged recovered" '"action":"recovered"' "$(cat "$d/state/audit.jsonl")"

echo "7. Report-only mode (ALLOW_REBOOT=0) logs would-reboot without calling reboot"
d="$(make_env report_only)"
printf '0\n' >"$d/sys/wlan0/carrier"
for i in 1 2 3 4 5; do
  run_wd "$d" $((1700000000 + i * 180)) MOCK_PING_RC=1 BROKKR_WIFI_ALLOW_REBOOT=0 >/dev/null
done
out6="$(run_wd "$d" 1700001200 MOCK_PING_RC=1 BROKKR_WIFI_ALLOW_REBOOT=0)"
assert_contains "would-reboot logged" "action=would-reboot" "$out6"
if grep -q "systemctl reboot" "$d/calls.log"; then
  fail "systemctl reboot must NOT be called when ALLOW_REBOOT=0"
else
  pass "systemctl reboot not called when ALLOW_REBOOT=0"
fi

echo "8. Active apt/dpkg transaction defers reboot without latching"
d="$(make_env apt_busy)"
printf '0\n' >"$d/sys/wlan0/carrier"
for i in 1 2 3 4 5; do
  run_wd "$d" $((1700000000 + i * 180)) MOCK_PING_RC=1 BROKKR_WIFI_ALLOW_REBOOT=1 >/dev/null
done
out_apt="$(run_wd "$d" 1700001200 MOCK_PING_RC=1 MOCK_APT_UNIT_ACTIVE=1 BROKKR_WIFI_ALLOW_REBOOT=1)"
assert_contains "apt busy defers reboot" "action=reboot-deferred" "$out_apt"
assert_contains "apt busy reason" "reason=apt-busy" "$out_apt"
if grep -q "systemctl reboot" "$d/calls.log"; then
  fail "systemctl reboot must NOT be called while apt is active"
else
  pass "no reboot while apt is active"
fi
# Shutdown daemon (PID 1) + active unattended-upgrade worker (PID 2) MUST defer reboot
out_both="$(run_wd "$d" 1700001300 MOCK_PING_RC=1 MOCK_UU_BUSY=1 MOCK_UU_BOTH=1 BROKKR_WIFI_ALLOW_REBOOT=1)"
assert_contains "active worker after shutdown daemon defers reboot" "action=reboot-deferred" "$out_both"
# Permanent unattended-upgrade-shutdown daemon alone must NOT count as apt-busy
out_shutdown="$(run_wd "$d" 1700001380 MOCK_PING_RC=1 MOCK_UU_BUSY=1 MOCK_UU_CMD="/usr/bin/python3 /usr/share/unattended-upgrades/unattended-upgrade-shutdown --wait-for-signal" BROKKR_WIFI_ALLOW_REBOOT=1)"
assert_contains "unattended-upgrade-shutdown does not block reboot" "action=reboot" "$out_shutdown"

echo "9. Bounded reboot sets anti-boot-loop latch; latch blocks second reboot even >24h later"
d="$(make_env bounded_reboot)"
printf '0\n' >"$d/sys/wlan0/carrier"
for i in 1 2 3 4 5; do
  run_wd "$d" $((1700000000 + i * 180)) MOCK_PING_RC=1 BROKKR_WIFI_ALLOW_REBOOT=1 >/dev/null
done
out6="$(run_wd "$d" 1700001200 MOCK_PING_RC=1 BROKKR_WIFI_ALLOW_REBOOT=1)"
assert_contains "reboot triggered" "action=reboot" "$out6"
assert_contains "systemctl reboot invoked" "systemctl reboot" "$(cat "$d/calls.log")"
: >"$d/calls.log"
for i in 1 2 3 4 5; do
  run_wd "$d" $((1700100000 + i * 180)) MOCK_PING_RC=1 BROKKR_WIFI_ALLOW_REBOOT=1 >/dev/null
done
out_latched="$(run_wd "$d" 1700101200 MOCK_PING_RC=1 BROKKR_WIFI_ALLOW_REBOOT=1)"
assert_contains "latched suppresses reboot" "action=reboot-suppressed" "$out_latched"
assert_contains "latched reason" "reason=latched-until-online" "$out_latched"
if grep -q "systemctl reboot" "$d/calls.log"; then
  fail "systemctl reboot must NOT be called while latched"
else
  pass "no reboot while latched"
fi

echo "10. Forward NTP clock jump after post-reboot recovery still blocked by monotonic uptime floor"
d="$(make_env ntp_jump)"
printf '0\n' >"$d/sys/wlan0/carrier"
# Offline boot with stale RTC-less clock (1600000000) triggers reboot
for i in 1 2 3 4 5 6; do
  run_wd "$d" $((1600000000 + i * 180)) MOCK_PING_RC=1 BROKKR_WIFI_ALLOW_REBOOT=1 >/dev/null
done
# New boot comes online, NTP jumps clock forward +100000000s, uptime is only 600s (<86400s)
printf 'boot-2\n' >"$d/boot_id"
printf '600.00 600.00\n' >"$d/uptime"
printf '1\n' >"$d/sys/wlan0/carrier"
run_wd "$d" 1700000000 MOCK_PING_RC=0 BROKKR_WIFI_ALLOW_REBOOT=1 >/dev/null
# Wi-Fi drops again minutes later on boot-2 (uptime 1800s < 86400s)
: >"$d/calls.log"
printf '0\n' >"$d/sys/wlan0/carrier"
printf '1800.00 1800.00\n' >"$d/uptime"
for i in 1 2 3 4 5; do
  run_wd "$d" $((1700000600 + i * 180)) MOCK_PING_RC=1 BROKKR_WIFI_ALLOW_REBOOT=1 >/dev/null
done
out_ntp="$(run_wd "$d" 1700002000 MOCK_PING_RC=1 BROKKR_WIFI_ALLOW_REBOOT=1)"
assert_contains "uptime cooldown blocks reboot after NTP jump" "reason=cooldown-uptime-active" "$out_ntp"
# Once uptime exceeds 86400s, reboot is allowed again
printf '90000.00 90000.00\n' >"$d/uptime"
out_after_up="$(run_wd "$d" 1700090000 MOCK_PING_RC=1 BROKKR_WIFI_ALLOW_REBOOT=1)"
assert_contains "reboot allowed once uptime exceeds cooldown" "action=reboot" "$out_after_up"

echo "11. Synchronous systemctl reboot failure is audited and retains latch"
d="$(make_env reboot_fail)"
printf '0\n' >"$d/sys/wlan0/carrier"
for i in 1 2 3 4 5; do
  run_wd "$d" $((1700000000 + i * 180)) MOCK_PING_RC=1 BROKKR_WIFI_ALLOW_REBOOT=1 >/dev/null
done
rc=0
run_wd "$d" 1700001200 MOCK_PING_RC=1 MOCK_SYSTEMCTL_RC=1 BROKKR_WIFI_ALLOW_REBOOT=1 >/dev/null 2>&1 || rc=$?
assert_eq "reboot failure exits 1" "1" "$rc"
assert_contains "audit logged reboot-failed" '"action":"reboot-failed"' "$(cat "$d/state/audit.jsonl")"

echo "12. Corrupt, empty/truncated state.env and symlinked audit.jsonl fail closed (exit 3)"
d="$(make_env corrupt)"
printf 'FAIL_COUNT=notanumber\n' >"$d/state/state.env"
rc=0
run_wd "$d" 1700000000 BROKKR_WIFI_ALLOW_REBOOT=1 >/dev/null 2>&1 || rc=$?
assert_eq "corrupt state.env exits 3" "3" "$rc"

d="$(make_env empty_state)"
: >"$d/state/state.env"
rc=0
run_wd "$d" 1700000000 BROKKR_WIFI_ALLOW_REBOOT=1 >/dev/null 2>&1 || rc=$?
assert_eq "empty truncated state.env exits 3" "3" "$rc"

d="$(make_env symlink_audit)"
ln -s /dev/null "$d/state/audit.jsonl"
printf '0\n' >"$d/sys/wlan0/carrier"
run_wd "$d" 1700000000 MOCK_PING_RC=1 BROKKR_WIFI_ALLOW_REBOOT=1 >/dev/null
run_wd "$d" 1700000180 MOCK_PING_RC=1 BROKKR_WIFI_ALLOW_REBOOT=1 >/dev/null
rc=0
run_wd "$d" 1700000360 MOCK_PING_RC=1 BROKKR_WIFI_ALLOW_REBOOT=1 >/dev/null 2>&1 || rc=$?
assert_eq "symlinked audit.jsonl exits 3" "3" "$rc"

echo "13. Leading-zero numeric values normalized (no bash octal error)"
d="$(make_env octal)"
out_oct="$(run_wd "$d" 01700000000 BROKKR_WIFI_SOFT_THRESHOLD=08 BROKKR_WIFI_REBOOT_THRESHOLD=09 BROKKR_WIFI_ALLOW_REBOOT=0)"
assert_contains "leading-zero thresholds accepted" "action=ok" "$out_oct"

echo "14. Invalid interface name rejected fail-closed"
rc=0
env -i PATH="$d/bin:/usr/bin:/bin" BROKKR_WIFI_IFACE="../bad" bash "$WATCHDOG" check >/dev/null 2>&1 || rc=$?
assert_eq "invalid iface exits 2" "2" "$rc"

echo "15. Status subcommand prints state cleanly"
d="$(make_env status_test)"
st="$(env -i PATH="/usr/bin:/bin" BROKKR_WIFI_STATE_DIR="$d/state" bash "$WATCHDOG" status)"
assert_contains "status shows allow_reboot=0" "allow_reboot=0" "$st"

echo
echo "Summary: $PASS passed, $FAIL failed"
[[ "$FAIL" -eq 0 ]]
