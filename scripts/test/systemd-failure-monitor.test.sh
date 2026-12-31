#!/usr/bin/env bash
# Hermetic regression for Brokkr's systemd failure monitor (brokkr#6).
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
MONITOR="$ROOT/scripts/systemd-failure-monitor.sh"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

mkdir -p "$TMP/bin" "$TMP/state" "$TMP/python"
CALLS="$TMP/calls"
REQUEST="$TMP/request.json"
UNEXPECTED="$TMP/unexpected-systemctl"
SYSTEMCTL_CALLS="$TMP/systemctl-calls"
ORDER_LOG="$TMP/order"
: >"$CALLS"; : >"$UNEXPECTED"; : >"$SYSTEMCTL_CALLS"; : >"$ORDER_LOG"

cat >"$TMP/bin/systemctl" <<'EOF'
#!/usr/bin/env bash
case "$*" in
  *"list-units"*"--type=service"*"--state=failed"*)
    printf 'list\n' >>"$MOCK_SYSTEMCTL_CALLS"
    printf 'list\n' >>"$MOCK_ORDER_LOG"
    list_count=1
    if [[ -n "${MOCK_LIST_COUNT_FILE:-}" ]]; then
      list_count=0
      if [[ -f "$MOCK_LIST_COUNT_FILE" ]]; then
        list_count="$(cat "$MOCK_LIST_COUNT_FILE")"
      fi
      list_count=$((list_count + 1))
      printf '%s\n' "$list_count" >"$MOCK_LIST_COUNT_FILE"
    fi
    while IFS= read -r unit; do
      if [[ "$unit" == brokkr-systemd-failure@* && "${MOCK_FINAL_LIST_SELF_CLEARED:-0}" -eq 1 ]]; then
        continue
      fi
      if [[ -n "${MOCK_OMIT_FROM_FINAL_LIST:-}" && "$unit" == "$MOCK_OMIT_FROM_FINAL_LIST" && "$list_count" -gt 1 ]]; then
        continue
      fi
      [ -n "$unit" ] && printf '%s loaded failed failed synthetic failure\n' "$unit"
    done <"$MOCK_FAILED_UNITS"
    ;;
  *"reset-failed"*)
    unit="${@: -1}"
    printf 'reset-failed:%s\n' "$unit" >>"$MOCK_SYSTEMCTL_CALLS"
    printf 'reset-failed:%s\n' "$unit" >>"$MOCK_ORDER_LOG"
    if [[ "${MOCK_CRASH_BEFORE_RESET:-0}" -eq 1 ]]; then
      grep -Fqx "$unit" "$MOCK_PENDING_RESETS" || exit 97
      kill -TERM "$PPID"
    fi
    if [[ "${MOCK_RESET_RC:-0}" -eq 0 ]]; then
      filtered="${MOCK_FAILED_UNITS}.filtered"
      grep -Fvx "$unit" "$MOCK_FAILED_UNITS" >"$filtered" || :
      mv "$filtered" "$MOCK_FAILED_UNITS"
      producer="${unit#brokkr-systemd-failure@}"
      producer="${producer%.service}"
      if [[ "${MOCK_PRODUCER_REFAIL_AFTER_RESET:-0}" -eq 1 ]]; then
        printf '%s\n' "$producer" >>"$MOCK_FAILED_UNITS"
      fi
      if [[ "${MOCK_REPORTER_REFAIL_AFTER_RESET:-0}" -eq 1 ]]; then
        printf '%s\n' "$unit" >>"$MOCK_FAILED_UNITS"
      fi
      LC_ALL=C sort -u "$MOCK_FAILED_UNITS" -o "$MOCK_FAILED_UNITS"
    fi
    exit "${MOCK_RESET_RC:-0}"
    ;;
  *"show"*)
    unit="${@: -1}"
    printf 'show:%s\n' "$unit" >>"$MOCK_SYSTEMCTL_CALLS"
    printf 'show:%s\n' "$unit" >>"$MOCK_ORDER_LOG"
    if [[ -n "${MOCK_PRODUCER_REFAIL_ON_REPORTER:-}" && "$unit" == "$MOCK_PRODUCER_REFAIL_ON_REPORTER" && -n "${MOCK_PRODUCER_REFAIL_PRODUCER:-}" ]]; then
      printf '%s\n' "$MOCK_PRODUCER_REFAIL_PRODUCER" >>"$MOCK_FAILED_UNITS"
      LC_ALL=C sort -u "$MOCK_FAILED_UNITS" -o "$MOCK_FAILED_UNITS"
    fi
    if [[ "$unit" == brokkr-systemd-failure@* && "${MOCK_PRODUCER_REFAIL_BEFORE_REPORTER_READBACK:-0}" -eq 1 ]]; then
      producer="${unit#brokkr-systemd-failure@}"
      producer="${producer%.service}"
      printf '%s\n' "$producer" >>"$MOCK_FAILED_UNITS"
      LC_ALL=C sort -u "$MOCK_FAILED_UNITS" -o "$MOCK_FAILED_UNITS"
    fi
    if grep -Fqx "$unit" "$MOCK_FAILED_UNITS"; then
      case "$unit" in
        brokkr-systemd-failure@*) state="${MOCK_REPORTER_STATE:-failed}" ;;
        *) state=failed ;;
      esac
    else
      state="${MOCK_UNIT_STATE:-inactive}"
    fi
    printf '%s\n' "$state"
    ;;
  *) printf '%s\n' "$*" >>"$MOCK_UNEXPECTED_SYSTEMCTL"; exit 64 ;;
esac
EOF
cat >"$TMP/bin/curl" <<'EOF'
#!/usr/bin/env bash
cat >/dev/null
printf '%s\n' "$*" >>"$MOCK_NOTIFY_CALLS"
if [[ "$*" == *"-w %{http_code}"* ]]; then printf 200; fi
EOF
cat >"$TMP/bin/flock" <<'EOF'
#!/usr/bin/env bash
[[ "$*" == '-n 9' ]] || exit 64
exit "${MOCK_FLOCK_RC:-0}"
EOF
cat >"$TMP/bin/mv" <<'EOF'
#!/usr/bin/env bash
destination="${@: -1}"
if [[ "${MOCK_FAIL_DURABLE_STATE_MV:-0}" -eq 1 && "$destination" == */failed-units ]]; then
  exit 1
fi
exec /bin/mv "$@"
EOF
cat >"$TMP/bin/node" <<'EOF'
#!/usr/bin/env bash
python3 -c 'import json, os; print(json.dumps(os.environ.get("MSG", "")), end="")'
EOF
chmod +x "$TMP/bin/systemctl" "$TMP/bin/curl" "$TMP/bin/flock" "$TMP/bin/mv" "$TMP/bin/node"

cat >"$TMP/python/sitecustomize.py" <<'PY'
import json, os, urllib.error, urllib.request

class Response:
    def __init__(self, status): self.status = status
    def __enter__(self): return self
    def __exit__(self, *_): return False

class Opener:
    def open(self, request, timeout):
        with open(os.environ['MOCK_REQUEST_FILE'], 'w', encoding='utf-8') as fh:
            json.dump({'body': json.loads(request.data.decode()), 'timeout': timeout}, fh)
        with open(os.environ['MOCK_ORDER_LOG'], 'a', encoding='utf-8') as fh:
            fh.write('delivery\n')
        status = int(os.environ.get('MOCK_HTTP_STATUS', '200'))
        count_file = os.environ.get('MOCK_HTTP_COUNT_FILE')
        if os.environ.get('MOCK_FAIL_SECOND_PUSH') == '1' and count_file:
            try:
                count = int(open(count_file, encoding='utf-8').read())
            except (FileNotFoundError, ValueError):
                count = 0
            with open(count_file, 'w', encoding='utf-8') as fh:
                fh.write(str(count + 1))
            if count == 1:
                status = 500
        if 200 <= status < 300:
            return Response(status)
        raise urllib.error.HTTPError(request.full_url, status, 'mock', {}, None)

def build_opener(*_handlers): return Opener()
urllib.request.build_opener = build_opener
PY

FAILED_UNITS="$TMP/failed-units"
: >"$FAILED_UNITS"
export PATH="$TMP/bin:$PATH" PYTHONPATH="$TMP/python"
export MOCK_FAILED_UNITS="$FAILED_UNITS" MOCK_UNEXPECTED_SYSTEMCTL="$UNEXPECTED"
export MOCK_NOTIFY_CALLS="$CALLS" MOCK_REQUEST_FILE="$REQUEST"
export MOCK_SYSTEMCTL_CALLS="$SYSTEMCTL_CALLS" MOCK_ORDER_LOG="$ORDER_LOG"
export MOCK_HTTP_COUNT_FILE="$TMP/http-count"
export MOCK_LIST_COUNT_FILE="$TMP/list-count"
export MOCK_PENDING_RESETS="$TMP/state/systemd-failures/reset-reporters"
export BROKKR_STATE_DIR="$TMP/state"
export HEIMDALL_HUB_URL=http://heimdall.invalid/api/panels HEIMDALL_FLEET_TOKEN=test-token
export RATATOSKR_URL=http://ratatoskr.invalid/api/send RATATOSKR_SEND_API_KEY=test-key
export TELEGRAM_ALLOWED_USERS=123456789
export MOCK_HTTP_STATUS=200
export MOCK_UNIT_STATE=failed

PASS=0; FAIL=0
ok() { PASS=$((PASS + 1)); printf '  PASS  %s\n' "$1"; }
bad() { FAIL=$((FAIL + 1)); printf '  FAIL  %s\n' "$1" >&2; }
check() { if eval "$2"; then ok "$1"; else bad "$1"; fi; }
# shellcheck disable=SC2034 # checks consume OUT and RC through eval.
run() { OUT="$(bash "$MONITOR" "$@" 2>&1)"; RC=$?; }

echo "systemd-failure-monitor.test.sh"

mkdir -p "$TMP/state/systemd-failures/.lock"
printf 'alpha.service\n' >"$FAILED_UNITS"
run --sweep
check "stale lock path from a crashed predecessor does not suppress reporting" '[[ "$RC" -eq 0 && "$OUT" == *"new failure: alpha.service"* ]]'
check "initial failure writes durable dedup state" 'grep -qx "alpha.service" "$TMP/state/systemd-failures/failed-units"'
check "failure panel is pushed through Heimdall with per-host panel key and a warning for a foreign unit" 'python3 -c '\''import json,sys; d=json.load(open(sys.argv[1])); assert d["body"]["panel"].startswith("systemd-failures-") and len(d["body"]["panel"]) > len("systemd-failures-") and d["body"]["label"].startswith("Systemd Unit Failures (") and d["body"]["state"] == "warn" and "alpha.service" in d["body"]["message"]'\'' "$REQUEST"'
check "failure panel keeps its delivery stamp separate from hardware health" '[[ -s "$TMP/state/systemd-failures-last-push-success" && ! -e "$TMP/state/last-push-success" ]]'
check "new failure sends one operator notification" '[[ "$(wc -l < "$CALLS" | tr -d " ")" -eq 1 ]]'

run --sweep
check "unchanged failure is deduplicated" '[[ "$RC" -eq 0 && "$OUT" == *"no state change"* ]]'
check "unchanged failure sends no second operator notification" '[[ "$(wc -l < "$CALLS" | tr -d " ")" -eq 1 ]]'

printf 'alpha.service\nbeta.service\n' >"$FAILED_UNITS"
export MOCK_HTTP_STATUS=500
run --sweep
check "failed Heimdall push is non-zero" '[[ "$RC" -ne 0 && "$OUT" == *"failure state retained for retry"* ]]'
check "failed Heimdall push leaves prior state intact" 'grep -qx "alpha.service" "$TMP/state/systemd-failures/failed-units" && ! grep -qx "beta.service" "$TMP/state/systemd-failures/failed-units"'
check "failed Heimdall push sends no unacknowledged notification" '[[ "$(wc -l < "$CALLS" | tr -d " ")" -eq 1 ]]'
export MOCK_HTTP_STATUS=200
run --sweep
check "successful retry reports the previously undelivered unit" '[[ "$RC" -eq 0 && "$OUT" == *"new failure: beta.service"* ]]'
check "successful retry publishes the new state atomically" 'grep -qx "alpha.service" "$TMP/state/systemd-failures/failed-units" && grep -qx "beta.service" "$TMP/state/systemd-failures/failed-units"'
check "successful retry sends beta's exact operator notification" 'grep -Fq "Brokkr systemd failure on" "$CALLS" && grep -Fq "beta.service" "$CALLS"'

# Severity attribution: a failed unit owned by another component is a fleet
# warning on Brokkr's panel, not a Brokkr outage. Only Brokkr's own units (its
# platform jobs and alert-path reporters) make the panel fail.
panel_state() { python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); print(d["body"]["state"])' "$REQUEST"; }
snapshot_check_status() { python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); print([c["status"] for c in d["checks"] if c["name"] == "systemd:" + sys.argv[2]][0])' "$TMP/state/systemd-failures/systemd-failures.json" "$1"; }
run --sweep
check "foreign-only failures publish warn, not fail" '[[ "$RC" -eq 0 && "$(panel_state)" == "warn" ]]'
check "foreign failed unit is a warn check" '[[ "$(snapshot_check_status alpha.service)" == "warn" ]]'
check "foreign failed unit is still named in the panel message" 'python3 -c '\''import json,sys; d=json.load(open(sys.argv[1])); assert "alpha.service" in d["body"]["message"] and "beta.service" in d["body"]["message"]'\'' "$REQUEST"'
printf 'alpha.service\nbeta.service\nbrokkr-maintenance-os.service\n' >"$FAILED_UNITS"
run --sweep
check "a failed Brokkr-owned unit makes the panel fail" '[[ "$RC" -eq 0 && "$(panel_state)" == "fail" ]]'
check "Brokkr-owned failed unit is a fail check" '[[ "$(snapshot_check_status brokkr-maintenance-os.service)" == "fail" ]]'
check "foreign unit stays warn beside a Brokkr failure" '[[ "$(snapshot_check_status beta.service)" == "warn" ]]'
check "a Brokkr-owned failure still notifies the operator" 'grep -Fq "brokkr-maintenance-os.service" "$CALLS"'
# shellcheck disable=SC2034 # consumed by a check through eval.
CALLS_BEFORE_CLEAR="$(wc -l < "$CALLS" | tr -d " ")"

: >"$FAILED_UNITS"
export MOCK_UNIT_STATE=inactive
run --sweep
check "clearing every failed unit emits recoveries" '[[ "$RC" -eq 0 && "$OUT" == *"recovered: alpha.service"* && "$OUT" == *"recovered: beta.service"* ]]'
check "recovery clears durable failed-unit state" '[[ ! -s "$TMP/state/systemd-failures/failed-units" ]]'
check "recovery updates Heimdall to pass" 'python3 -c '\''import json,sys; d=json.load(open(sys.argv[1])); assert d["body"]["state"] == "pass"'\'' "$REQUEST"'
check "recovery sends one notification per recovered unit" '[[ "$(wc -l < "$CALLS" | tr -d " ")" -eq $((CALLS_BEFORE_CLEAR + 3)) ]]'

# The immediate OnFailure path must reconcile the explicitly reported unit even
# when a concurrent list-units snapshot omits it. A positive failed-state
# readback preserves a genuine failure; a positive inactive-state readback
# permits a recovered unit to leave durable reporter state.
printf 'alpha.service\nbeta.service\n' >"$FAILED_UNITS"
run --sweep
check "mixed failure baseline is durable before immediate reconciliation" '[[ "$RC" -eq 0 ]] && grep -qx "alpha.service" "$TMP/state/systemd-failures/failed-units" && grep -qx "beta.service" "$TMP/state/systemd-failures/failed-units"'

: >"$FAILED_UNITS"
export MOCK_UNIT_STATE=failed
run --unit beta.service
check "still-failing OnFailure unit survives a list snapshot race" '[[ "$RC" -eq 0 ]] && grep -qx "beta.service" "$TMP/state/systemd-failures/failed-units"'
check "still-failing unit is not reported as recovered" '[[ "$OUT" != *"recovered: beta.service"* ]]'

export MOCK_UNIT_STATE=inactive
run --unit beta.service
check "recovered OnFailure unit is removed from durable reporter state" '[[ "$RC" -eq 0 ]] && [[ ! -s "$TMP/state/systemd-failures/failed-units" ]] && [[ "$OUT" == *"recovered: beta.service"* ]]'

# A reporter can be the only current failure before the first durable snapshot
# when its producer has already recovered. Discover and clear it even though
# PREVIOUS is empty, without emitting a false new-failure notification.
REPORTER="brokkr-systemd-failure@alpha.service.service"
: >"$TMP/state/systemd-failures/failed-units"
printf '%s\n' "$REPORTER" >"$FAILED_UNITS"
: >"$SYSTEMCTL_CALLS"; : >"$ORDER_LOG"
export MOCK_UNIT_STATE=inactive MOCK_REPORTER_STATE=failed MOCK_RESET_RC=0
run --sweep
check "reporter-only current state with empty previous is reconciled" '[[ "$RC" -eq 0 && "$OUT" == *"cleared failed reporter: $REPORTER"* ]] && [[ ! -s "$TMP/state/systemd-failures/failed-units" ]]'
check "reporter-only current state emits no false new-failure notification" '[[ "$OUT" != *"new failure: $REPORTER"* ]] && ! grep -Fq "$REPORTER" "$CALLS"'

# A previously failed immediate reporter can outlive its recovered producer.
# The monitor must clear only that exact reporter instance, after delivery and
# after a direct producer recovery readback.
printf 'alpha.service\n%s\n' "$REPORTER" >"$TMP/state/systemd-failures/failed-units"
printf '%s\n' "$REPORTER" >"$FAILED_UNITS"
: >"$SYSTEMCTL_CALLS"; : >"$ORDER_LOG"
export MOCK_UNIT_STATE=inactive MOCK_REPORTER_STATE=failed MOCK_RESET_RC=0
run --sweep
check "recovered producer with stale reporter succeeds" '[[ "$RC" -eq 0 && "$OUT" == *"cleared failed reporter: $REPORTER"* ]]'
check "reset-failed clears only the exact Brokkr reporter instance" 'grep -Fxq "reset-failed:$REPORTER" "$SYSTEMCTL_CALLS" && ! grep -Fqx "$REPORTER" "$FAILED_UNITS" && ! grep -Fqx "$REPORTER" "$TMP/state/systemd-failures/failed-units"'
check "reporter reset and convergence are enclosed by producer and reporter readbacks" '[[ "$(tr "\n" " " < "$ORDER_LOG")" == "list show:alpha.service delivery show:alpha.service show:$REPORTER reset-failed:$REPORTER show:alpha.service show:$REPORTER list delivery " ]]'
check "final panel omits the reset reporter" 'python3 -c '\''import json,sys; d=json.load(open(sys.argv[1])); assert d["body"]["state"] == "pass"'\'' "$REQUEST" && ! grep -Fq "$REPORTER" "$REQUEST"'

export MOCK_UNIT_STATE=inactive
run --sweep
check "next sweep does not emit a misleading reporter recovery" '[[ "$RC" -eq 0 && "$OUT" != *"recovered: $REPORTER"* ]]'

# Reset suppression is write-ahead durable. A crash immediately before the
# reset command must leave the marker so a later run cannot invent a reporter
# recovery from the still-old PREVIOUS state.
printf 'alpha.service\n%s\n' "$REPORTER" >"$TMP/state/systemd-failures/failed-units"
printf '%s\n' "$REPORTER" >"$FAILED_UNITS"
rm -f "$TMP/state/systemd-failures/reset-reporters"
: >"$SYSTEMCTL_CALLS"; : >"$ORDER_LOG"; : >"$TMP/http-count"
export MOCK_UNIT_STATE=inactive MOCK_REPORTER_STATE=failed MOCK_RESET_RC=0 MOCK_CRASH_BEFORE_RESET=1
run --sweep
check "crash before reset retains write-ahead suppression" '[[ "$RC" -ne 0 ]] && grep -Fqx "$REPORTER" "$TMP/state/systemd-failures/reset-reporters" && grep -Fqx "$REPORTER" "$TMP/state/systemd-failures/failed-units"'
unset MOCK_CRASH_BEFORE_RESET
run --sweep
check "retry after pre-reset crash suppresses misleading reporter recovery" '[[ "$RC" -eq 0 && "$OUT" != *"recovered: $REPORTER"* ]] && [[ ! -s "$TMP/state/systemd-failures/reset-reporters" ]] && [[ ! -s "$TMP/state/systemd-failures/failed-units" ]]'

# Every recovered producer must pass one final aggregate readback after all
# stale reporters have been processed. If alpha fails while beta is being
# checked, the monitor must not publish the clean panel assembled from the
# earlier per-reporter readbacks.
REPORTER_BETA="brokkr-systemd-failure@beta.service.service"
printf 'alpha.service\nbeta.service\n%s\n%s\n' "$REPORTER" "$REPORTER_BETA" >"$TMP/state/systemd-failures/failed-units"
printf '%s\n%s\n' "$REPORTER" "$REPORTER_BETA" >"$FAILED_UNITS"
: >"$SYSTEMCTL_CALLS"; : >"$ORDER_LOG"; : >"$TMP/http-count"
export MOCK_UNIT_STATE=inactive MOCK_REPORTER_STATE=failed MOCK_RESET_RC=0
export MOCK_PRODUCER_REFAIL_ON_REPORTER="$REPORTER_BETA" MOCK_PRODUCER_REFAIL_PRODUCER=alpha.service
run --sweep
check "final aggregate snapshot catches a late refailure" '[[ "$RC" -eq 0 && "$OUT" == *"reconciled fresh aggregate"* ]]'
check "late aggregate producer refailure publishes no false clean panel" '[[ "$(grep -cFx delivery "$ORDER_LOG")" -eq 2 ]] && grep -Fqx "alpha.service" "$FAILED_UNITS" && grep -Fqx "alpha.service" "$TMP/state/systemd-failures/failed-units" && python3 -c '\''import json,sys; d=json.load(open(sys.argv[1])); assert d["body"]["state"] == "warn" and "alpha.service" in d["body"]["message"]'\'' "$REQUEST"'
unset MOCK_PRODUCER_REFAIL_ON_REPORTER MOCK_PRODUCER_REFAIL_PRODUCER
rm -f "$TMP/state/systemd-failures/reset-reporters"

# A fresh aggregate can omit a still-failed producer during a list race. The
# direct ActiveState reconciliation must preserve it before CURRENT is replaced
# so the final panel cannot publish a false recovery.
printf 'alpha.service\nbeta.service\n%s\n%s\n' "$REPORTER" "$REPORTER_BETA" >"$TMP/state/systemd-failures/failed-units"
printf 'alpha.service\n%s\n' "$REPORTER_BETA" >"$FAILED_UNITS"
: >"$SYSTEMCTL_CALLS"; : >"$ORDER_LOG"; : >"$TMP/http-count"; : >"$TMP/list-count"
export MOCK_UNIT_STATE=inactive MOCK_REPORTER_STATE=failed MOCK_RESET_RC=0 MOCK_OMIT_FROM_FINAL_LIST=alpha.service
run --sweep
check "aggregate omission preserves a directly verified failed producer" '[[ "$RC" -eq 0 && "$OUT" == *"reconciled fresh aggregate"* ]] && grep -Fqx "alpha.service" "$TMP/state/systemd-failures/failed-units"'
check "aggregate omission never publishes a false producer recovery" '[[ "$OUT" != *"recovered: alpha.service"* ]] && python3 -c '\''import json,sys; d=json.load(open(sys.argv[1])); assert d["body"]["state"] == "warn" and "alpha.service" in d["body"]["message"]'\'' "$REQUEST"'
unset MOCK_OMIT_FROM_FINAL_LIST

# If the converged second delivery fails, keep the reset marker and durable
# pre-reset state so the next retry suppresses only the already-cleared
# reporter, while still publishing the producer recovery.
printf 'alpha.service\n%s\n' "$REPORTER" >"$TMP/state/systemd-failures/failed-units"
printf '%s\n' "$REPORTER" >"$FAILED_UNITS"
: >"$SYSTEMCTL_CALLS"; : >"$ORDER_LOG"; : >"$TMP/http-count"
export MOCK_UNIT_STATE=inactive MOCK_REPORTER_STATE=failed MOCK_RESET_RC=0 MOCK_FAIL_SECOND_PUSH=1
run --sweep
check "failed converged panel push is visible" '[[ "$RC" -ne 0 && "$OUT" == *"final Heimdall push failed"* ]]'
check "failed converged push leaves reset marker and retryable state" 'grep -Fqx "$REPORTER" "$TMP/state/systemd-failures/reset-reporters" && grep -Fqx "$REPORTER" "$TMP/state/systemd-failures/failed-units"'

export MOCK_FAIL_SECOND_PUSH=0
run --sweep
check "retry after failed converged push clears stale reporter without recovery noise" '[[ "$RC" -eq 0 && "$OUT" != *"recovered: $REPORTER"* ]] && [[ ! -s "$TMP/state/systemd-failures/reset-reporters" ]] && [[ ! -s "$TMP/state/systemd-failures/failed-units" ]]'

# Pending reset suppression must survive a failed durable-state publication.
# The retry may report the producer recovery, but must not invent a reporter
# recovery from the still-old PREVIOUS state.
printf 'alpha.service\n%s\n' "$REPORTER" >"$TMP/state/systemd-failures/failed-units"
printf '%s\n' "$REPORTER" >"$FAILED_UNITS"
rm -f "$TMP/state/systemd-failures/reset-reporters"
: >"$SYSTEMCTL_CALLS"; : >"$ORDER_LOG"; : >"$TMP/http-count"
export MOCK_UNIT_STATE=inactive MOCK_REPORTER_STATE=failed MOCK_RESET_RC=0 MOCK_FAIL_DURABLE_STATE_MV=1
run --sweep
check "failed durable-state publication retains reset suppression" '[[ "$RC" -ne 0 ]] && grep -Fqx "$REPORTER" "$TMP/state/systemd-failures/reset-reporters" && grep -Fqx "$REPORTER" "$TMP/state/systemd-failures/failed-units"'
unset MOCK_FAIL_DURABLE_STATE_MV
run --sweep
check "retry after durable-state failure suppresses misleading reporter recovery" '[[ "$RC" -eq 0 && "$OUT" != *"recovered: $REPORTER"* ]] && [[ ! -s "$TMP/state/systemd-failures/reset-reporters" ]] && [[ ! -s "$TMP/state/systemd-failures/failed-units" ]]'

# reset-failed is not a synchronization barrier. If the producer fails again
# before the converged recovery publication, retain the durable pre-reset
# state, keep the pending marker, and leave the fresh producer failure in the
# mocked current systemd state. No clean second delivery is permitted.
printf 'alpha.service\n%s\n' "$REPORTER" >"$TMP/state/systemd-failures/failed-units"
printf '%s\n' "$REPORTER" >"$FAILED_UNITS"
: >"$SYSTEMCTL_CALLS"; : >"$ORDER_LOG"; : >"$TMP/http-count"
export MOCK_UNIT_STATE=inactive MOCK_REPORTER_STATE=failed MOCK_RESET_RC=0
export MOCK_PRODUCER_REFAIL_AFTER_RESET=1
run --sweep
check "producer refailure after reporter reset fails closed" '[[ "$RC" -ne 0 && "$OUT" == *"failed again after reporter reset"* ]]'
check "post-reset producer failure remains current and durable" 'grep -Fqx "alpha.service" "$FAILED_UNITS" && grep -Fqx "alpha.service" "$TMP/state/systemd-failures/failed-units" && grep -Fqx "$REPORTER" "$TMP/state/systemd-failures/failed-units"'
check "post-reset producer failure retains pending reset" 'grep -Fqx "$REPORTER" "$TMP/state/systemd-failures/reset-reporters"'
check "post-reset producer failure never publishes a clean panel" '[[ "$(grep -cFx delivery "$ORDER_LOG")" -eq 1 ]] && python3 -c '\''import json,sys; d=json.load(open(sys.argv[1])); assert d["body"]["state"] == "fail"'\'' "$REQUEST" && grep -Fq "$REPORTER" "$REQUEST"'
check "a failed alert-path reporter for a foreign producer is a fail check" '[[ "$(snapshot_check_status "$REPORTER")" == "fail" ]]'
unset MOCK_PRODUCER_REFAIL_AFTER_RESET

# A reporter that fails again after reset is equally ambiguous and must not be
# removed from CURRENT or durable state before a later retry.
printf 'alpha.service\n%s\n' "$REPORTER" >"$TMP/state/systemd-failures/failed-units"
printf '%s\n' "$REPORTER" >"$FAILED_UNITS"
: >"$SYSTEMCTL_CALLS"; : >"$ORDER_LOG"; : >"$TMP/http-count"
export MOCK_UNIT_STATE=inactive MOCK_REPORTER_STATE=failed MOCK_RESET_RC=0
export MOCK_REPORTER_REFAIL_AFTER_RESET=1
run --sweep
check "reporter refailure after reset fails closed" '[[ "$RC" -ne 0 && "$OUT" == *"failed again after reset"* ]]'
check "post-reset reporter failure retains durable state" 'grep -Fqx "alpha.service" "$TMP/state/systemd-failures/failed-units" && grep -Fqx "$REPORTER" "$TMP/state/systemd-failures/failed-units"'
check "post-reset reporter failure does not publish a clean panel" '[[ "$(grep -cFx delivery "$ORDER_LOG")" -eq 1 ]]'
unset MOCK_REPORTER_REFAIL_AFTER_RESET

# A reporter can self-clear before reset-failed, but the producer can fail
# again before the reporter readback completes. The common post-readback gate
# must retain both durable failures and the already-delivered failure panel.
printf 'alpha.service\n%s\n' "$REPORTER" >"$TMP/state/systemd-failures/failed-units"
printf '%s\n' "$REPORTER" >"$FAILED_UNITS"
rm -f "$TMP/state/systemd-failures/reset-reporters"
: >"$SYSTEMCTL_CALLS"; : >"$ORDER_LOG"; : >"$TMP/http-count"
export MOCK_UNIT_STATE=inactive MOCK_REPORTER_STATE=inactive MOCK_RESET_RC=0
export MOCK_PRODUCER_REFAIL_BEFORE_REPORTER_READBACK=1
run --sweep
check "producer refailure before self-cleared reporter readback fails closed" '[[ "$RC" -ne 0 && "$OUT" == *"failed again before reporter recovery commit"* ]]'
check "pre-readback producer failure remains current and durable" 'grep -Fqx "alpha.service" "$FAILED_UNITS" && grep -Fqx "alpha.service" "$TMP/state/systemd-failures/failed-units" && grep -Fqx "$REPORTER" "$TMP/state/systemd-failures/failed-units"'
check "pre-readback producer failure does not reset reporter" '! grep -Fq "reset-failed:" "$SYSTEMCTL_CALLS" && [[ ! -s "$TMP/state/systemd-failures/reset-reporters" ]]'
check "pre-readback producer failure never publishes a clean panel" '[[ "$(grep -cFx delivery "$ORDER_LOG")" -eq 1 ]] && python3 -c '\''import json,sys; d=json.load(open(sys.argv[1])); assert d["body"]["state"] == "fail"'\'' "$REQUEST" && grep -Fq "$REPORTER" "$REQUEST"'
unset MOCK_PRODUCER_REFAIL_BEFORE_REPORTER_READBACK

# The non-racing self-cleared reporter path still publishes the producer
# recovery, even though no pending reset marker exists.
printf 'alpha.service\n%s\n' "$REPORTER" >"$TMP/state/systemd-failures/failed-units"
printf '%s\n' "$REPORTER" >"$FAILED_UNITS"
: >"$SYSTEMCTL_CALLS"; : >"$ORDER_LOG"; : >"$TMP/http-count"
export MOCK_UNIT_STATE=inactive MOCK_REPORTER_STATE=inactive MOCK_RESET_RC=0
export MOCK_FINAL_LIST_SELF_CLEARED=1
run --sweep
check "self-cleared reporter recovery succeeds without reset" '[[ "$RC" -eq 0 && "$OUT" == *"recovered: alpha.service"* && "$OUT" != *"recovered: $REPORTER"* ]] && ! grep -Fq "reset-failed:" "$SYSTEMCTL_CALLS"'
check "self-cleared reporter recovery publishes pass" '[[ ! -s "$TMP/state/systemd-failures/failed-units" ]] && python3 -c '\''import json,sys; d=json.load(open(sys.argv[1])); assert d["body"]["state"] == "pass"'\'' "$REQUEST"'
unset MOCK_FINAL_LIST_SELF_CLEARED

# Recovery is only clearable for a stable producer state. Transitional states
# must fail closed before delivery or reset-failed, preserving both states for
# a later sweep.
for transitional in reloading activating deactivating maintenance; do
  printf 'alpha.service\n%s\n' "$REPORTER" >"$TMP/state/systemd-failures/failed-units"
  printf '%s\n' "$REPORTER" >"$FAILED_UNITS"
  : >"$SYSTEMCTL_CALLS"; : >"$ORDER_LOG"
  export MOCK_UNIT_STATE="$transitional" MOCK_REPORTER_STATE=failed MOCK_RESET_RC=0
  run --sweep
  check "producer $transitional state remains ambiguous" '[[ "$RC" -ne 0 && "$OUT" == *"ambiguous producer state"* ]] && ! grep -Fq "reset-failed:" "$SYSTEMCTL_CALLS" && ! grep -Fq "delivery" "$ORDER_LOG"'
  check "producer $transitional state preserves durable failure" 'grep -Fqx "alpha.service" "$TMP/state/systemd-failures/failed-units" && grep -Fqx "$REPORTER" "$TMP/state/systemd-failures/failed-units"'
done

# A producer that is still failed must keep both the producer and reporter
# failures visible; no reset-failed command is permitted.
printf 'alpha.service\n%s\n' "$REPORTER" >"$FAILED_UNITS"
: >"$SYSTEMCTL_CALLS"; : >"$ORDER_LOG"
export MOCK_UNIT_STATE=failed
run --sweep
check "still-failing producer preserves reporter failure" '[[ "$RC" -eq 0 ]] && grep -Fqx "$REPORTER" "$FAILED_UNITS" && ! grep -Fq "reset-failed:" "$SYSTEMCTL_CALLS"'

# Unknown producer state and reset failure both fail closed before durable state
# publication; the failed reporter remains observable for a later retry.
printf 'alpha.service\n%s\n' "$REPORTER" >"$TMP/state/systemd-failures/failed-units"
printf '%s\n' "$REPORTER" >"$FAILED_UNITS"
: >"$SYSTEMCTL_CALLS"; : >"$ORDER_LOG"
export MOCK_UNIT_STATE=unknown MOCK_RESET_RC=0
run --sweep
check "ambiguous producer recovery refuses before delivery" '[[ "$RC" -ne 0 && "$OUT" == *"unknown state"* ]] && ! grep -Fq "delivery" "$ORDER_LOG"'
check "ambiguous producer recovery preserves durable state" 'grep -Fqx "alpha.service" "$TMP/state/systemd-failures/failed-units" && grep -Fqx "$REPORTER" "$TMP/state/systemd-failures/failed-units"'

export MOCK_UNIT_STATE=inactive MOCK_RESET_RC=1
run --sweep
check "failed reporter reset is non-zero and attributable" '[[ "$RC" -ne 0 && "$OUT" == *"could not clear failed reporter"* ]]'
check "failed reporter reset preserves durable state" 'grep -Fqx "alpha.service" "$TMP/state/systemd-failures/failed-units" && grep -Fqx "$REPORTER" "$TMP/state/systemd-failures/failed-units"'

export MOCK_RESET_RC=0

export MOCK_UNIT_STATE=failed

printf 'brokkr-health.service\n' >"$FAILED_UNITS"
run --unit brokkr-health.service
check "OnFailure unit mode accepts the exact adopted unit instance" '[[ "$RC" -eq 0 && "$OUT" == *"new failure: brokkr-health.service"* ]]'
check "OnFailure unit mode includes the exact adopted unit in notification" 'grep -Fq "brokkr-health.service" "$CALLS"'
check "OnFailure template preserves the escaped instance with percent-i" 'grep -Fqx "Description=Brokkr report failed systemd service %i" "$ROOT/systemd/brokkr-systemd-failure@.service" && grep -Fqx "ExecStart=/opt/brokkr/scripts/systemd-failure-monitor.sh --unit %i" "$ROOT/systemd/brokkr-systemd-failure@.service"'

printf '%s\n' 'escaped\x2dunit.service' >"$FAILED_UNITS"
run --sweep
check "escaped systemd service names are retained and reported" '[[ "$RC" -eq 0 && "$OUT" == *"new failure: escaped\\x2dunit.service"* ]] && grep -Fqx "escaped\\x2dunit.service" "$TMP/state/systemd-failures/failed-units"'
run --unit 'bad unit.service'
check "unsafe OnFailure unit argument is rejected" '[[ "$RC" -eq 64 && "$OUT" == *"invalid unit"* ]]'
check "monitor talks only to the system systemctl API" '[[ ! -s "$UNEXPECTED" ]]'

# BROKKR-180: the sweep must never track its own unit. While a sweep runs, its
# own service is `activating`, so a stale self-entry in the durable failed set
# would read back as an ambiguous "recovery" and fail the sweep, which then keeps
# the unit in `failed` forever.
SELF_SWEEP="brokkr-systemd-failure-sweep.service"
printf '%s\n' "$SELF_SWEEP" >"$TMP/state/systemd-failures/failed-units"
: >"$FAILED_UNITS"
: >"$SYSTEMCTL_CALLS"; : >"$ORDER_LOG"
export MOCK_UNIT_STATE=activating MOCK_RESET_RC=0
run --sweep
check "stale self sweep entry does not make the sweep fail" '[[ "$RC" -eq 0 && "$OUT" != *"ambiguous producer state"* ]]'
check "stale self sweep entry is dropped from durable state" '! grep -Fqx "$SELF_SWEEP" "$TMP/state/systemd-failures/failed-units"'
printf '%s\n' "$SELF_SWEEP" >"$FAILED_UNITS"
run --sweep
check "failed self sweep unit is not tracked or reported" '[[ "$RC" -eq 0 && "$OUT" != *"new failure: $SELF_SWEEP"* ]] && ! grep -Fqx "$SELF_SWEEP" "$TMP/state/systemd-failures/failed-units"'
: >"$FAILED_UNITS"
export MOCK_UNIT_STATE=failed

# A legacy self entry is forgotten silently: no false recovery notification.
printf '%s\n' "$SELF_SWEEP" >"$TMP/state/systemd-failures/failed-units"
: >"$FAILED_UNITS"
export MOCK_UNIT_STATE=activating
run --sweep
check "stale self entry never produces a recovery notification" '[[ "$OUT" != *"recovered: $SELF_SWEEP"* ]]'

# The final fresh aggregate snapshot must apply the same self filter.
SELF_REPORTER="brokkr-systemd-failure@${SELF_SWEEP}.service"
printf 'alpha.service\n%s\n' "$REPORTER" >"$TMP/state/systemd-failures/failed-units"
printf '%s\n%s\n' "$REPORTER" "$SELF_SWEEP" >"$FAILED_UNITS"
: >"$SYSTEMCTL_CALLS"; : >"$ORDER_LOG"
export MOCK_UNIT_STATE=inactive MOCK_REPORTER_STATE=failed MOCK_RESET_RC=0
run --sweep
check "self unit stays out of state when a stale reporter forces the final aggregate" '[[ "$RC" -eq 0 && "$OUT" != *"$SELF_SWEEP"* ]] && ! grep -Fqx "$SELF_SWEEP" "$TMP/state/systemd-failures/failed-units"'

# A failed reporter instance for the sweep unit must not reopen the loop.
printf '%s\n' "$SELF_REPORTER" >"$FAILED_UNITS"
: >"$TMP/state/systemd-failures/failed-units"
export MOCK_UNIT_STATE=activating
run --sweep
check "failed reporter for the sweep unit does not fail the sweep" '[[ "$RC" -eq 0 && "$OUT" != *"ambiguous producer state"* ]]'

# `--unit` for the sweep unit is a no-op, not a tracked failure.
: >"$FAILED_UNITS"; : >"$TMP/state/systemd-failures/failed-units"
export MOCK_UNIT_STATE=failed
run --unit "$SELF_SWEEP"
check "--unit for the sweep unit is ignored" '[[ "$RC" -eq 0 && "$OUT" == *"ignoring the sweep"* ]] && ! grep -Fqx "$SELF_SWEEP" "$TMP/state/systemd-failures/failed-units"'
: >"$FAILED_UNITS"

# Per-host panel scoping regressions (BROKKR-200): distinct nodes never collide,
# FQDN/uppercase/non-ASCII sanitize cleanly under LC_ALL=C, exact 40-char boundary
# passes, and empty/symbol-only/oversized names fail closed (exit 2) before push.
: >"$TMP/state/systemd-failures/failed-units"
BROKKR_SYSTEMD_FAILURES_NODE="Node_Alpha.example.invalid" run --sweep
check "FQDN and uppercase node name sanitize to systemd-failures-node-alpha" '[[ "$RC" -eq 0 ]] && python3 -c '\''import json,sys; d=json.load(open(sys.argv[1])); assert d["body"]["panel"] == "systemd-failures-node-alpha" and d["body"]["label"] == "Systemd Unit Failures (node-alpha)"'\'' "$REQUEST"'

BROKKR_SYSTEMD_FAILURES_NODE="node-beta" run --sweep
check "second node emits distinct systemd-failures-node-beta panel" '[[ "$RC" -eq 0 ]] && python3 -c '\''import json,sys; d=json.load(open(sys.argv[1])); assert d["body"]["panel"] == "systemd-failures-node-beta" and d["body"]["label"] == "Systemd Unit Failures (node-beta)"'\'' "$REQUEST"'

BROKKR_SYSTEMD_FAILURES_NODE="Nöd_PI.example.invalid" run --sweep
check "non-ASCII and uppercase I sanitize cleanly under LC_ALL=C" '[[ "$RC" -eq 0 ]] && python3 -c '\''import json,sys; d=json.load(open(sys.argv[1])); assert d["body"]["panel"] == "systemd-failures-n-d-pi"'\'' "$REQUEST"'

BROKKR_SYSTEMD_FAILURES_NODE="abcdefghijklmnopqrstuvwxyz0123456789abcd" run --sweep
check "exact 40-character node name is accepted" '[[ "$RC" -eq 0 ]] && python3 -c '\''import json,sys; d=json.load(open(sys.argv[1])); assert d["body"]["panel"] == "systemd-failures-abcdefghijklmnopqrstuvwxyz0123456789abcd"'\'' "$REQUEST"'

rm -f "$REQUEST"
BROKKR_SYSTEMD_FAILURES_NODE="" run --sweep
check "explicit empty node name fails closed (exit 2) without pushing" '[[ "$RC" -eq 2 && ! -e "$REQUEST" ]]'

BROKKR_SYSTEMD_FAILURES_NODE="---" run --sweep
check "symbol-only node name fails closed (exit 2) without pushing" '[[ "$RC" -eq 2 && ! -e "$REQUEST" ]]'

BROKKR_SYSTEMD_FAILURES_NODE="abcdefghijklmnopqrstuvwxyz0123456789abcde" run --sweep
check "node name longer than 40 chars fails closed (exit 2) without pushing" '[[ "$RC" -eq 2 && ! -e "$REQUEST" ]]'

echo "----"
echo "PASS=$PASS FAIL=$FAIL"
[[ "$FAIL" -eq 0 ]]
