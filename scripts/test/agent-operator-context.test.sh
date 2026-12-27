#!/usr/bin/env bash
# Hermetic tests for the read-only operator-context report (BROKKR-142).
# Only loopback sockets opened by this test are probed. `id` is a stub on a private PATH.
set -euo pipefail
ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd -P)
SCRIPT="$ROOT/scripts/agent-operator-context.sh"
TMP=$(mktemp -d "${TMPDIR:-/tmp}/brokkr-operator-context.XXXXXX")
PYTHON=$(command -v python3)
LISTENER_PID=''
cleanup() { [ -n "$LISTENER_PID" ] && kill "$LISTENER_PID" 2>/dev/null || true; rm -rf "$TMP"; }
trap cleanup EXIT
PASS=0 FAIL=0
check() { if [ "$2" = ok ]; then PASS=$((PASS + 1)); else FAIL=$((FAIL + 1)); echo "FAIL: $1" >&2; fi; }
jq_py() { "$PYTHON" -I -c 'import json,sys; d=json.load(sys.stdin); print(eval(sys.argv[1]))' "$1"; }

mkdir -p "$TMP/bin"
for tool in bash timeout cat; do ln -s "$(command -v "$tool")" "$TMP/bin/$tool"; done
cat >"$TMP/bin/id" <<'STUB'
#!/usr/bin/env bash
[ "${1:-}" = -nG ] && { printf '%s\n' "${STUB_GROUPS:-agentacct}"; exit 0; }
exit 1
STUB
chmod +x "$TMP/bin/id"
run() { env PATH="$TMP/bin" "$@"; }

# One open loopback port (listener) and one closed port.
"$PYTHON" -I -c '
import socket, sys, time
s = socket.socket(); s.bind(("127.0.0.1", 0)); s.listen(5)
c = socket.socket(); c.bind(("127.0.0.1", 0))
print(s.getsockname()[1], c.getsockname()[1], flush=True)
c.close()
time.sleep(60)
' >"$TMP/ports" &
LISTENER_PID=$!
for _ in $(seq 1 50); do [ -s "$TMP/ports" ] && break; sleep 0.1; done
read -r OPEN CLOSED <"$TMP/ports"

out=$(run bash "$SCRIPT")
check "no probes: unprivileged, empty probe list" "$(printf '%s' "$out" | jq_py "d['context']=='unprivileged_account' and d['probes']==[]" | grep -q True && echo ok)"
check "single line of JSON" "$([ "$(printf '%s\n' "$out" | wc -l)" -eq 1 ] && echo ok)"

for group in sudo admin wheel adm docker lxd root; do
  out=$(STUB_GROUPS="agentacct $group" run bash "$SCRIPT")
  check "group $group is reported as privileged" "$(printf '%s' "$out" | jq_py "d['context']=='privileged_groups_present'" | grep -q True && echo ok)"
done

out=$(run bash "$SCRIPT" --probe "127.0.0.1:$OPEN")
check "an open port is connected, not a handoff" "$(printf '%s' "$out" | jq_py "d['probes'][0]['outcome']=='connected' and d['probes'][0]['state']=='connected'" | grep -q True && echo ok)"

out=$(run bash "$SCRIPT" --probe "127.0.0.1:$CLOSED")
check "a refusal alone stays unresolved" "$(printf '%s' "$out" | jq_py "d['probes'][0]['outcome']=='refused' and d['probes'][0]['state']=='unresolved'" | grep -q True && echo ok)"
check "the report says a refusal is not a credential diagnosis" "$(printf '%s' "$out" | jq_py "'refusal_is_not_a_credential_diagnosis' in d['notes']" | grep -q True && echo ok)"
check "no credential wording in the probe state" "$(printf '%s' "$out" | grep -Eqi 'credential_(fail|invalid|denied)|auth(entication)?_fail' && echo bad || echo ok)"

out=$(run bash "$SCRIPT" --evidence policy-denial --probe "127.0.0.1:$CLOSED")
check "policy evidence turns a refusal into denied_by_isolation" "$(printf '%s' "$out" | jq_py "d['probes'][0]['state']=='denied_by_isolation'" | grep -q True && echo ok)"
out=$(run bash "$SCRIPT" --evidence service-down --probe "127.0.0.1:$CLOSED")
check "service-down evidence gives service_unavailable" "$(printf '%s' "$out" | jq_py "d['probes'][0]['state']=='service_unavailable'" | grep -q True && echo ok)"
out=$(run bash "$SCRIPT" --evidence policy-denial --probe "127.0.0.1:$OPEN")
check "evidence never overrides a successful connect" "$(printf '%s' "$out" | jq_py "d['probes'][0]['state']=='connected'" | grep -q True && echo ok)"

out=$(run bash "$SCRIPT" --probe "127.0.0.1:$CLOSED" --probe "127.0.0.1:$OPEN")
check "several probes keep their order" "$(printf '%s' "$out" | jq_py "[p['outcome'] for p in d['probes']]==['refused','connected']" | grep -q True && echo ok)"
out=$(run bash "$SCRIPT" --probe 'not-a-target' --probe '127.0.0.1:99999' --probe 'bad host:22')
check "malformed targets are invalid, never run" "$(printf '%s' "$out" | jq_py "[p['state'] for p in d['probes']]==['invalid']*3" | grep -q True && echo ok)"

out=$(run bash "$SCRIPT" --probe "127.0.0.1:$CLOSED")
check "no address, port, group or user in the output" "$(printf '%s' "$out" | grep -Eq "127\.0\.0\.1|$CLOSED|$OPEN|agentacct|$(id -un)" && echo bad || echo ok)"

out=$(run bash "$SCRIPT" --evidence policy-denial --probe 'host.invalid:22')
check "a host name is invalid, never a policy denial" "$(printf '%s' "$out" | jq_py "d['probes'][0]['state']=='invalid'" | grep -q True && echo ok)"
out=$(run bash "$SCRIPT" --probe "127.0.0.1:0$CLOSED")
check "a zero-padded port is parsed as decimal" "$(printf '%s' "$out" | jq_py "d['probes'][0]['outcome'] in ('refused','invalid')" | grep -q True && echo ok)"
cat >"$TMP/bin/id-none" <<'STUB'
#!/usr/bin/env bash
exit 1
STUB
mkdir -p "$TMP/bin2"; for tool in bash timeout cat; do ln -sf "$(command -v "$tool")" "$TMP/bin2/$tool"; done
cp "$TMP/bin/id-none" "$TMP/bin2/id"; chmod +x "$TMP/bin2/id"
out=$(env PATH="$TMP/bin2" bash "$SCRIPT")
check "missing id reports unknown, not unprivileged" "$(printf '%s' "$out" | jq_py "d['context']=='unknown'" | grep -q True && echo ok)"
run bash "$SCRIPT" 'host:22' >"$TMP/o" 2>"$TMP/e" && check "stray argument fails" bad || check "stray argument fails" ok
check "a stray argument is not echoed" "$(grep -q 'host:22' "$TMP/e" "$TMP/o" && echo bad || echo ok)"
mkdir -p "$TMP/bin3"; for tool in bash cat; do ln -sf "$(command -v "$tool")" "$TMP/bin3/$tool"; done
cp "$TMP/bin/id" "$TMP/bin3/id"
env PATH="$TMP/bin3" bash "$SCRIPT" >/dev/null 2>&1 && check "missing timeout fails" bad || check "missing timeout fails" ok

run bash "$SCRIPT" --bogus >/dev/null 2>&1 && check "unknown option fails" bad || check "unknown option fails" ok
run bash "$SCRIPT" --evidence maybe >/dev/null 2>&1 && check "invalid evidence fails" bad || check "invalid evidence fails" ok
run bash "$SCRIPT" --timeout 0 >/dev/null 2>&1 && check "invalid timeout fails" bad || check "invalid timeout fails" ok

echo "agent-operator-context: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
