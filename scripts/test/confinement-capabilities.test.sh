#!/usr/bin/env bash
# Hermetic gates for scripts/confinement-capabilities.sh: /proc, /sys and /dev are temp
# fixtures, tool lookups and syscalls are disabled, and nothing real is probed or changed.
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
SCRIPT="$ROOT/scripts/confinement-capabilities.sh"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

fail=0
check() { # name expected-substring actual
  if [[ "$3" == *"$2"* ]]; then echo "ok   $1"; else echo "FAIL $1: wanted '$2' in:"; echo "$3"; fail=1; fi
}
absent() {
  if [[ "$3" != *"$2"* ]]; then echo "ok   $1"; else echo "FAIL $1: unexpected '$2'"; fail=1; fi
}
run() { BROKKR_CONF_PROC="$TMP/proc" BROKKR_CONF_SYS="$TMP/sys" BROKKR_CONF_DEV="$TMP/dev" \
  BROKKR_CONF_PATH_PROBE=0 BROKKR_CONF_SYSCALLS=0 bash "$SCRIPT"; }

mkdir -p "$TMP/proc/self" "$TMP/proc/sys/user" "$TMP/proc/sys/net/ipv4" "$TMP/sys/kernel/security" "$TMP/dev"
printf 'Name:\tx\nSeccomp:\t2\n' > "$TMP/proc/self/status"
echo 31000 > "$TMP/proc/sys/user/max_user_namespaces"
echo 0 > "$TMP/proc/sys/net/ipv4/ip_unprivileged_port_start"
echo "capability,landlock,lockdown,yama,apparmor" > "$TMP/sys/kernel/security/lsm"
touch "$TMP/dev/kvm"

out="$(run)"
check landlock-listed "landlock_in_lsm_list=yes" "$out"
check seccomp-mode "seccomp_self_mode=2" "$out"
check userns-max "max_user_namespaces=31000" "$out"
check low-port "ip_unprivileged_port_start=0" "$out"
check kvm-present "kvm_device=present" "$out"
check userns-clone-absent "unprivileged_userns_clone=absent" "$out"
check syscalls-skipped "landlock_abi=skipped" "$out"
check schema "schema=1" "$out"

rm -f "$TMP/dev/kvm" "$TMP/sys/kernel/security/lsm"
out="$(run)"
check kvm-absent "kvm_device=absent" "$out"
check lsm-unreadable "landlock_in_lsm_list=unknown" "$out"

echo "capability,yama" > "$TMP/sys/kernel/security/lsm"
check landlock-missing "landlock_in_lsm_list=no" "$(run)"

# Output is facts only: no hostname, no home path, no user name.
out="$(run)"
bad="$(printf '%s\n' "$out" | grep -vE '^[a-z_-]+=[A-Za-z0-9_.,:()=+-]*$' || true)"
[[ -z "$bad" ]] && echo "ok   every-line-is-a-coarse-key-value" || { echo "FAIL unexpected line: $bad"; fail=1; }
absent no-home "$HOME" "$out"

# Read-only: the fixture tree must be unchanged by a run.
before="$(find "$TMP" -type f -exec sha256sum {} + | sort | sha256sum)"
run >/dev/null
after="$(find "$TMP" -type f -exec sha256sum {} + | sort | sha256sum)"
check read-only "$before" "$after"

exit "$fail"
