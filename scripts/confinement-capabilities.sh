#!/usr/bin/env bash
# Read-only, unprivileged report of the kernel facts that decide which OS-confinement
# options (bubblewrap, Landlock, seccomp user-notification, container, microVM) can work
# on this host. It writes nothing, changes no setting, and starts no service. It prints
# coarse key=value facts only: no hostnames, addresses, usernames or paths of private data.
# Origin: GRIM-255 / BROKKR-188. For full OpenShell qualification use its own
# `openshell-sandbox capability-probe`; this script only answers the cheap questions first.
#
# Test seams (hermetic tests only): BROKKR_CONF_PROC, BROKKR_CONF_SYS, BROKKR_CONF_DEV,
# BROKKR_CONF_PATH_PROBE=0 to skip the command lookups, BROKKR_CONF_SYSCALLS=0 to skip
# the Landlock/seccomp syscalls.
set -euo pipefail

PROC="${BROKKR_CONF_PROC:-/proc}"
SYS="${BROKKR_CONF_SYS:-/sys}"
DEV="${BROKKR_CONF_DEV:-/dev}"

emit() { printf '%s=%s\n' "$1" "$2"; }
read_first() { # file default
  if [[ -r "$1" ]]; then head -n 1 "$1" 2>/dev/null | tr -d '\r' || printf '%s' "$2"; else printf '%s' "$2"; fi
}

emit schema 1
emit arch "$(uname -m 2>/dev/null || echo unknown)"
emit kernel_release "$(uname -r 2>/dev/null || echo unknown)"
emit page_size_bytes "$(getconf PAGESIZE 2>/dev/null || echo unknown)"

lsm="$(read_first "$SYS/kernel/security/lsm" unknown)"
emit active_lsm "$lsm"
if [[ "$lsm" == unknown ]]; then emit landlock_in_lsm_list unknown
else case ",$lsm," in *,landlock,*) emit landlock_in_lsm_list yes ;; *) emit landlock_in_lsm_list no ;; esac; fi

seccomp_line="$(grep -m1 '^Seccomp:' "$PROC/self/status" 2>/dev/null || true)"
seccomp_mode="${seccomp_line#Seccomp:}"
seccomp_mode="${seccomp_mode//[[:space:]]/}"
emit seccomp_self_mode "${seccomp_mode:-unknown}"

emit max_user_namespaces "$(read_first "$PROC/sys/user/max_user_namespaces" unknown)"
emit unprivileged_userns_clone "$(read_first "$PROC/sys/kernel/unprivileged_userns_clone" absent)"
emit apparmor_restrict_unprivileged_userns "$(read_first "$PROC/sys/kernel/apparmor_restrict_unprivileged_userns" absent)"
emit ip_unprivileged_port_start "$(read_first "$PROC/sys/net/ipv4/ip_unprivileged_port_start" unknown)"

if [[ -e "$DEV/kvm" ]]; then emit kvm_device present; else emit kvm_device absent; fi

if [[ "${BROKKR_CONF_PATH_PROBE:-1}" == "1" ]]; then
  for tool in bwrap docker podman systemd-run pasta; do
    if command -v "$tool" >/dev/null 2>&1; then emit "tool_$tool" present; else emit "tool_$tool" absent; fi
  done
fi

if [[ "${BROKKR_CONF_SYSCALLS:-1}" == "1" ]] && command -v python3 >/dev/null 2>&1; then
  python3 -I - <<'PY'
import ctypes, platform
libc = ctypes.CDLL(None, use_errno=True)
syscall = libc.syscall
syscall.restype = ctypes.c_long
# landlock_create_ruleset(NULL, 0, LANDLOCK_CREATE_RULESET_VERSION) is 444 on x86_64 and aarch64.
r = syscall(444, None, ctypes.c_size_t(0), ctypes.c_uint32(1))
print("landlock_abi=%s" % (r if r >= 0 else "unavailable(errno=%d)" % ctypes.get_errno()))
# seccomp(SECCOMP_GET_NOTIF_SIZES=3, 0, buf): proves user-notification support exists.
nr = {"x86_64": 317, "aarch64": 277}.get(platform.machine())
if nr is None:
    print("seccomp_notif_sizes=unknown_arch")
else:
    buf = ctypes.create_string_buffer(6)
    r = syscall(nr, ctypes.c_uint(3), ctypes.c_uint(0), buf)
    print("seccomp_notif_sizes=%s" % ("supported" if r == 0 else "unavailable(errno=%d)" % ctypes.get_errno()))
PY
else
  emit landlock_abi skipped
  emit seccomp_notif_sizes skipped
fi
