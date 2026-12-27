#!/usr/bin/env bash
# Read-only operator-context report for an agent session (BROKKR-142).
#
#   agent-operator-context.sh [--probe HOST:PORT]... [--evidence none|policy-denial|service-down]
#                             [--timeout SECONDS]
#
# Run inside the session whose boundary you want to describe. It changes nothing, reads no file,
# sends no credential, and makes no request beyond one plain TCP connect per --probe. It prints one
# line of JSON with booleans, counts and fixed snake_case codes. It never prints account names,
# host names, addresses, ports, paths or raw command output.
#
# context            privileged_groups_present when the account is in a group that normally grants
#                    operator power (sudo, admin, wheel, adm, docker, lxd, root); otherwise
#                    unprivileged_account. This does not prove the egress or host isolation: use the
#                    verification commands in docs/agent-account.md for that.
# probes[].outcome   connected, refused, timeout, unreachable, error or invalid. HOST must be an IP
#                    literal (names are invalid: a DNS failure is not a refusal). `error` is anything
#                    else (for example a missing tool) and always stays unresolved. A TCP connect
#                    proves reachability of the socket only. It is not an authentication check.
# probes[].state     connected: nothing to hand off. Otherwise:
#                      unresolved          a refusal or timeout alone. It is a transport observation:
#                                          not a credential diagnosis, and it cannot tell isolation
#                                          from a service that is down.
#                      denied_by_isolation --evidence policy-denial: policy or state evidence from a
#                                          context entitled to look shows the destination class is
#                                          rejected for this account.
#                      service_unavailable --evidence service-down: the entitled context observed
#                                          that the service is not listening or not running.
# An operator command is never reported as run or succeeded by this script: that needs an
# observable result from the operator context.
set -Eeuo pipefail

die() { echo "agent-operator-context: $*" >&2; exit 64; }

PROBES=() EVIDENCE=none TIMEOUT=3
while [[ $# -gt 0 ]]; do
  [[ $# -ge 2 ]] || die "an option is missing its value"
  case $1 in
    --probe) PROBES+=("$2") ;;
    --evidence) EVIDENCE=$2 ;;
    --timeout) TIMEOUT=$2 ;;
    *) die "unknown option" ;;
  esac
  shift 2
done
case $EVIDENCE in none | policy-denial | service-down) ;; *) die "invalid --evidence" ;; esac
[[ $TIMEOUT =~ ^[1-9][0-9]{0,2}$ ]] || die "invalid --timeout"

command -v timeout >/dev/null 2>&1 || die "timeout is required"
context=unknown
if groups=$(id -nG 2>/dev/null) && [[ -n $groups ]]; then
  context=unprivileged_account
  for group in $groups; do
    case $group in sudo | admin | wheel | adm | docker | lxd | root) context=privileged_groups_present ;; esac
  done
  if [[ $(id -u 2>/dev/null || echo 1) == 0 ]]; then context=privileged_groups_present; fi
fi

probe_one() { # HOST:PORT -> outcome code on stdout
  local target=$1 host port
  if [[ $target != *:* ]]; then echo invalid; return; fi
  host=${target%:*} port=${target##*:}
  host=${host#[} host=${host%]}
  if [[ ! $host =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ && ! $host =~ ^[0-9A-Fa-f:]+$ ]] || [[ ! $port =~ ^[0-9]{1,5}$ ]]; then
    echo invalid; return
  fi
  port=$((10#$port))
  if (( port < 1 || port > 65535 )); then echo invalid; return; fi
  local rc=0 err
  err=$(timeout "$TIMEOUT" bash -c 'exec 3<>"/dev/tcp/$1/$2"' _ "$host" "$port" 2>&1) || rc=$?
  case $rc in
    0) echo connected ;;
    124) echo timeout ;;
    *)
      case $err in
        *"onnection refused"*) echo refused ;;
        *"unreachable"* | *"No route"*) echo unreachable ;;
        *) echo error ;;
      esac ;;
  esac
}

state_for() {
  case $1 in
    connected) echo connected ;;
    invalid) echo invalid ;;
    error) echo unresolved ;;
    *)
      case $EVIDENCE in
        policy-denial) echo denied_by_isolation ;;
        service-down) echo service_unavailable ;;
        *) echo unresolved ;;
      esac ;;
  esac
}

json_probes=''
index=0
for target in "${PROBES[@]+"${PROBES[@]}"}"; do
  index=$((index + 1))
  outcome=$(probe_one "$target")
  state=$(state_for "$outcome")
  json_probes+="${json_probes:+,}{\"index\":$index,\"outcome\":\"$outcome\",\"state\":\"$state\"}"
done

printf '{"schema":"v1","context":"%s","evidence":"%s","probes":[%s],"notes":["refusal_is_not_a_credential_diagnosis","operator_action_needs_observed_result"]}\n' \
  "$context" "${EVIDENCE//-/_}" "$json_probes"
