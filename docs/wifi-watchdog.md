# Bounded Wi-Fi recovery watchdog

`scripts/wifi-watchdog.sh` provides bounded, opt-in self-recovery for Wi-Fi-only Linux hosts
(for example a Raspberry Pi whose wired `eth0` interface has no cable and whose sole uplink is
`wlan0`).

## Why it exists

During unattended OS patching (`unattended-upgrades`), upgrading `firmware-brcm80211`,
`wpasupplicant`, and `network-manager` restarts the Wi-Fi stack in place. On Raspberry Pi
Broadcom (`brcmfmac`) hardware, that restart can wedge `wlan0` in an infinite authentication-timeout
loop (`CONN_FAILED`). The host stays up locally with `Network is unreachable` until a cold reboot
resets the radio.

## State machine and safety invariants

The timer (`systemd/brokkr-wifi-watchdog.timer`) runs `wifi-watchdog.sh check` every 3 minutes
(starting 5 minutes after boot, `Persistent=false`):

1. **Wired-carrier guard:** If `BROKKR_WIRED_IFACE` (default `eth0`) has `carrier=1`, the check
   is a no-op and never touches Wi-Fi or reboots.
2. **Health check:** Verifies `operstate=up`, `carrier=1`, a default IPv4 route on
   `BROKKR_WIFI_IFACE` (default `wlan0`), and ICMP echo (`ping -c 2 -W 2`) to that default gateway.
3. **Transient failures (`fail_count < 3`):** Increments the counter only (~9 min grace).
4. **Soft recovery (`fail_count == 3`, once per outage):** Runs bounded `nmcli --wait 10 device
   disconnect` / `nmcli --wait 20 device connect` (falling back to restarting `wpa_supplicant`
   and `NetworkManager` independently).
5. **Bounded reboot (`fail_count >= 6`, ~18 min offline):**
   - Requires explicit `BROKKR_WIFI_ALLOW_REBOOT=1` (defaults to `0`, which logs `would-reboot`).
   - **Package-transaction guard:** Defers (`reboot-deferred`, reason `apt-busy`) while
     `apt-daily-upgrade.service`, `apt-daily.service`, `apt`, `apt-get`, `dpkg`, or an active
     `unattended-upgrade` worker is running (excluding `unattended-upgrade-shutdown`).
   - **Anti-boot-loop latch:** Persists `REBOOT_LATCHED=1` before calling `systemctl reboot`. If
     the host comes back up and Wi-Fi is still down (for example the AP or router is offline), no
     further reboot is attempted until connectivity succeeds at least once.
   - **Cooldown (wall-clock + monotonic uptime):** At most one autonomous reboot per
     `BROKKR_WIFI_REBOOT_COOLDOWN_SEC` (default `86400` s / 24 h) across separate outages, paired
     with a per-boot monotonic `/proc/uptime` floor so a forward NTP clock jump on an RTC-less Pi
     cannot bypass the cooldown.
   - **Fail-closed state:** Corrupt or symlinked state/audit files exit non-zero and never clear
     the latch.
6. **Audit trail:** Appends one JSON object per notable event (`recovered`, `soft-recover`,
   `reboot-deferred`, `would-reboot`, `reboot`, `reboot-failed`, `reboot-suppressed`) to
   `/var/lib/brokkr/wifi-watchdog/audit.jsonl` without recording SSIDs, MAC addresses, or private IPs.

## Deploy and rollback

```bash
# Dry-run first (source-bound):
BROKKR_EXPECTED_SOURCE="$(pwd -P)" BROKKR_EXPECTED_COMMIT=<full-sha> \
  ./scripts/deploy-wifi-watchdog.sh --target operator@wifi-host.example --allow-reboot 1

# Apply after verifying the rendered units (runs remote interface/tool/health preflight first):
BROKKR_EXPECTED_SOURCE="$(pwd -P)" BROKKR_EXPECTED_COMMIT=<full-sha> \
  ./scripts/deploy-wifi-watchdog.sh --target operator@wifi-host.example --allow-reboot 1 --apply
```

Rollback:

```bash
sudo systemctl disable --now brokkr-wifi-watchdog.timer
sudo rm -f /etc/systemd/system/brokkr-wifi-watchdog.{service,timer}
sudo systemctl daemon-reload
```
