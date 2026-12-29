#!/usr/bin/env bash
# Hermetic Munin namespace tests for maintenance-report.sh.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
TMP="$(mktemp -d "${TMPDIR:-/tmp}/brokkr-maintenance-report-test.XXXXXX")"
trap 'rm -rf "$TMP"' EXIT
mkdir -p "$TMP/bin" "$TMP/repos"

cat >"$TMP/bin/curl" <<'MOCK'
#!/usr/bin/env bash
payload=""
previous=""
printf '%s\n' "$@" >>"$MOCK_MUNIN_ARGV"
if [[ "${MOCK_MUNIN_CURL_MODE:-}" == early-exit ]]; then exit 28; fi
cat >"$MOCK_MUNIN_STDIN"
for arg in "$@"; do
  if [[ "$previous" == "-d" ]]; then payload="$arg"; break; fi
  previous="$arg"
done
printf '%s\n' "$payload" >>"$MOCK_MUNIN_CALLS"
printf '%s\n' "${MOCK_MUNIN_RESPONSE:-data: {}}"
MOCK
cat >"$TMP/bin/hostname" <<'MOCK'
#!/usr/bin/env bash
printf 'test-host\n'
MOCK
cat >"$TMP/bin/ssh" <<'MOCK'
#!/usr/bin/env bash
if [[ "${!#}" == true ]]; then exit 0; fi
cat <<'OUT'
REBOOT=no
REBOOT_PKGS=0
UU_INSTALLED=1
SEC_PENDING=0
ALL_PENDING=0
DISK=50
KERNEL=fixture
FW_MECH=none
FW_STATUS=current
FW_PENDING=0
FW_CUR=
FW_LAT=
FW_DETAIL=
OUT
MOCK
chmod +x "$TMP/bin/curl" "$TMP/bin/hostname" "$TMP/bin/ssh"

cat >"$TMP/services.json" <<'JSON'
{"components":[{"name":"fixture","repo":"fixture","host":"other-host","deploy":true,"scan":false}]}
JSON

PASS=0
not() { ! "$@"; }
FAIL=0
check() {
  local label="$1"
  shift
  if "$@"; then
    printf 'ok - %s\n' "$label"
    PASS=$((PASS + 1))
  else
    printf 'not ok - %s\n' "$label" >&2
    FAIL=$((FAIL + 1))
  fi
}

run_report() {
  : >"$TMP/calls.jsonl"
  env \
    PATH="$TMP/bin:$PATH" \
    MOCK_MUNIN_CALLS="$TMP/calls.jsonl" \
    MOCK_MUNIN_ARGV="$TMP/curl.argv" \
    MOCK_MUNIN_STDIN="$TMP/curl.stdin" \
    MOCK_MUNIN_CURL_MODE="${MOCK_MUNIN_CURL_MODE:-}" \
    MUNIN_TOKEN="${MOCK_MUNIN_TOKEN-fixture-token}" \
    REGISTRY_PATH="$TMP/services.json" \
    REGISTRY_NO_GIT=1 \
    REPOS_DIR="$TMP/repos" \
    bash "$ROOT/scripts/maintenance-report.sh" "$MODE" >/dev/null 2>&1
}

has_no_token_in_curl_argv() {
  ! grep -Fq 'fixture-token' "$TMP/curl.argv"
}
has_bearer_header_on_stdin() {
  grep -Fqx 'Authorization: Bearer fixture-token' "$TMP/curl.stdin"
}
curl_uses_stdin_header_file() {
  grep -Fqx '@-' "$TMP/curl.argv"
}
file_lacks_token() {
  ! grep -Fq "$1" "$2"
}

has_call() {
  local method="$1" namespace="$2" key="${3:-}"
  METHOD="$method" NAMESPACE="$namespace" KEY="$key" python3 - "$TMP/calls.jsonl" <<'PY'
import json, os, sys
method, namespace, key = os.environ['METHOD'], os.environ['NAMESPACE'], os.environ['KEY']
for line in open(sys.argv[1], encoding='utf-8'):
    call = json.loads(line)
    params = call['params']
    args = params['arguments']
    if params['name'] == method and args['namespace'] == namespace and (not key or args.get('key') == key):
        raise SystemExit(0)
raise SystemExit(1)
PY
}

echo "maintenance-report.test.sh"

MODE=os run_report
check "OS summary stores the date in its key, not its namespace" has_call memory_write maintenance/os "$(date -u +%Y-%m-%d)"
check "OS run writes no per-run log to the maintenance namespace (BROKKR-196)" not has_call memory_log maintenance
check "Munin bearer is absent from curl argv" has_no_token_in_curl_argv
check "Munin bearer reaches curl as a header on stdin" has_bearer_header_on_stdin
check "Munin curl reads its authorization header from stdin" curl_uses_stdin_header_file

# The replacement CLI reads a token from stdin, keeping it out of the caller's
# argv. It accepts a nonempty final line without a newline and rejects empty,
# malformed, or legacy token arguments before making a request.
run_cli_token() {
  : >"$TMP/calls.jsonl"; : >"$TMP/curl.argv"; : >"$TMP/curl.stdin"
  printf '%s' "$2" | env \
    PATH="$TMP/bin:$PATH" \
    MOCK_MUNIN_CALLS="$TMP/calls.jsonl" \
    MOCK_MUNIN_ARGV="$TMP/curl.argv" \
    MOCK_MUNIN_STDIN="$TMP/curl.stdin" \
    MUNIN_TOKEN=ambient-fixture-token \
    REGISTRY_PATH="$TMP/services.json" REGISTRY_NO_GIT=1 REPOS_DIR="$TMP/repos" \
    bash "$ROOT/scripts/maintenance-report.sh" os "$1" >/dev/null 2>"$TMP/cli.err"
}
if run_cli_token --munin-token-stdin 'cli-fixture-token'; then cli_rc=0; else cli_rc=$?; fi
check "stdin CLI accepts a nonempty final line without newline" test "$cli_rc" -eq 0
check "stdin CLI token is absent from curl argv" file_lacks_token cli-fixture-token "$TMP/curl.argv"
check "stdin CLI token reaches curl on stdin" grep -Fqx 'Authorization: Bearer cli-fixture-token' "$TMP/curl.stdin"

for malformed in '' $'bad\rtoken' $'bad\ntoken' $'bad\r\ntoken'; do
  if run_cli_token --munin-token-stdin "$malformed"; then malformed_rc=0; else malformed_rc=$?; fi
  check "empty or line-broken stdin token fails before request" test "$malformed_rc" -ne 0
  check "malformed stdin token causes no request" test ! -s "$TMP/curl.argv"
  check "malformed stdin token uses a fixed diagnostic" grep -Fq 'Invalid Munin token on stdin; expected one nonempty line without CR/LF' "$TMP/cli.err"
  if [[ -n "$malformed" ]]; then
    check "malformed stdin token value is not echoed" file_lacks_token bad "$TMP/cli.err"
  fi
done

for legacy in --munin-token --munin-token=legacy-fixture-token; do
  : >"$TMP/curl.argv"
  if env PATH="$TMP/bin:$PATH" MOCK_MUNIN_CALLS="$TMP/calls.jsonl" \
    MOCK_MUNIN_ARGV="$TMP/curl.argv" MOCK_MUNIN_STDIN="$TMP/curl.stdin" \
    MUNIN_TOKEN=fixture-token REGISTRY_PATH="$TMP/services.json" REGISTRY_NO_GIT=1 \
    REPOS_DIR="$TMP/repos" bash "$ROOT/scripts/maintenance-report.sh" os "$legacy" legacy-fixture-token \
    >"$TMP/legacy.out" 2>&1; then legacy_rc=0; else legacy_rc=$?; fi
  check "legacy token option fails early" test "$legacy_rc" -ne 0
  check "legacy error does not echo token" file_lacks_token legacy-fixture-token "$TMP/legacy.out"
  check "legacy token option causes no curl request" test ! -s "$TMP/curl.argv"
done

if MOCK_MUNIN_CURL_MODE=early-exit MODE=os run_report; then curl_early_rc=0; else curl_early_rc=$?; fi
check "Munin curl early exit does not fail maintenance report" test "$curl_early_rc" -eq 0
check "Munin curl early exit still kept token out of argv" has_no_token_in_curl_argv

if env PATH="$TMP/bin:$PATH" MUNIN_TOKEN=fixture-token \
  MOCK_MUNIN_ARGV="$TMP/curl.argv" MOCK_MUNIN_STDIN="$TMP/curl.stdin" \
  MOCK_MUNIN_CALLS="$TMP/calls.jsonl" MOCK_MUNIN_RESPONSE='data: {"ok":true}' \
  bash -c '. "$1"; munin_call "{}"' _ "$ROOT/scripts/lib/munin.sh" >"$TMP/sse.out"; then sse_rc=0; else sse_rc=$?; fi
check "Munin success response keeps first SSE data parsing" test "$sse_rc" -eq 0
check "Munin success response returns parsed JSON data" grep -Fq '{"ok":true}' "$TMP/sse.out"

MODE=deps run_report
check "dependency summary stores the date in its key, not its namespace" has_call memory_write maintenance/deps "$(date -u +%Y-%m-%d)"
check "dependency run writes no per-run log to the maintenance namespace (BROKKR-196)" not has_call memory_log maintenance

MODE=brew run_report
check "brew run writes no per-run log to the maintenance namespace (BROKKR-196)" not has_call memory_log maintenance

: >"$TMP/curl.argv"; : >"$TMP/calls.jsonl"
if MOCK_MUNIN_TOKEN='' MODE=brew run_report; then no_token_rc=0; else no_token_rc=$?; fi
check "missing Munin token preserves successful no-op behavior" test "$no_token_rc" -eq 0
check "missing Munin token sends no requests" test ! -s "$TMP/curl.argv"

# Regression (brokkr-maintenance-os exit 1, 2026-07-25): on the live host, os
# mode exited 1 daily even though it completed its report correctly. Root
# cause: a deploy-tier host was unreachable (nas.local), which is a normal,
# already-alerted condition (any_action=true) — NOT a script failure. Sending
# that alert calls notify_telegram(), which resolves its config from
# ratatoskr/.env. That file never sets RATATOSKR_URL (Ratatoskr doesn't need
# its own URL — only RATATOSKR_SEND_API_KEY/TELEGRAM_ALLOWED_USERS/
# TELEGRAM_BOT_TOKEN), and the lookup helper's pipeline propagated grep's
# "no match" status through `set -o pipefail`, aborting the whole script
# under `set -e`. Reproduce end-to-end: an unreachable deploy host + a
# prod-shaped notify config missing RATATOSKR_URL must still exit 0.
mkdir -p "$TMP/unreachable/bin"
cat >"$TMP/unreachable/bin/ssh" <<'MOCK'
#!/usr/bin/env bash
# Every host, including the liveness check ("... true"), is unreachable.
exit 255
MOCK
cp "$TMP/bin/curl" "$TMP/bin/hostname" "$TMP/unreachable/bin/"
chmod +x "$TMP/unreachable/bin/ssh"

cat >"$TMP/unreachable-services.json" <<'JSON'
{"components":[{"name":"fixture","repo":"fixture","host":"nas-fixture.example","deploy":true,"scan":false}]}
JSON
cat >"$TMP/prod-shaped-notify.env" <<'EOF'
RATATOSKR_SEND_API_KEY=fake-send-key
TELEGRAM_ALLOWED_USERS=123456789
TELEGRAM_BOT_TOKEN=fake-bot-token
EOF

: >"$TMP/calls.jsonl"
set +e
env \
  PATH="$TMP/unreachable/bin:$PATH" \
  MOCK_MUNIN_CALLS="$TMP/calls.jsonl" \
  MUNIN_TOKEN=fixture-token \
  REGISTRY_PATH="$TMP/unreachable-services.json" \
  REGISTRY_NO_GIT=1 \
  REPOS_DIR="$TMP/repos" \
  RATATOSKR_ENV="$TMP/missing-ratatoskr.env" \
  NOTIFY_ENV="$TMP/prod-shaped-notify.env" \
  bash "$ROOT/scripts/maintenance-report.sh" os >"$TMP/unreachable.out" 2>&1
unreachable_rc=$?
set -e
check "an unreachable deploy host + prod-shaped notify config still exits 0" \
  test "$unreachable_rc" -eq 0
check "the run still reports the unreachable host, not a silent abort" \
  grep -q 'nas-fixture: UNREACHABLE' "$TMP/unreachable.out"

# ── Guarded-reboot audit projection (Grimnir ADR-009) ────────────────────────
# The probe emits GUARDED_REBOOT_* keys; the report folds them into the host's Munin status,
# logs reboot / post-boot-issues / health-issues events (reversal kind: irreversible), and
# alerts on an unrecovered reboot for every host tier. The probe parsing itself is covered by
# maintenance-report-probe.test.sh; here the ssh fake returns canned probe output per host.
mkdir -p "$TMP/mbin" "$TMP/probe-out"
cp "$TMP/bin/curl" "$TMP/bin/hostname" "$TMP/mbin/"
cat >"$TMP/mbin/ssh" <<'MOCK'
#!/usr/bin/env bash
# ssh [-o opt]... user@host COMMAND: per-host canned probe output; no file = unreachable.
target="${@: -2:1}"; host="${target#*@}"
[[ -f "$MOCK_PROBE_OUT/$host" ]] || exit 255
if [[ "${!#}" == true ]]; then exit 0; fi
cat "$MOCK_PROBE_OUT/$host"
MOCK
chmod +x "$TMP/mbin/ssh" "$TMP/mbin/curl" "$TMP/mbin/hostname"

cat >"$TMP/services-gr.json" <<'JSON'
{"components":[{"name":"fixture","repo":"fixture","host":"other-host","deploy":true,"scan":false}],
 "nodes":[{"name":"inf-node","hostname":"inference-fixture.example","role":"inference","status":"active"}]}
JSON

BASE_PROBE=$'REBOOT=no\nREBOOT_PKGS=0\nUU_INSTALLED=1\nSEC_PENDING=0\nALL_PENDING=0\nDISK=50\nKERNEL=fixture\nFW_MECH=none\nFW_STATUS=current\nFW_PENDING=0\nFW_CUR=\nFW_LAT=\nFW_DETAIL=\n'
set_probe() { # host [extra probe lines]
  printf '%s%s' "$BASE_PROBE" "${2:-}" >"$TMP/probe-out/$1"
}
clear_probe() { rm -f "$TMP/probe-out/$1"; }
NOW_E="$(date +%s)"
GR_ACTIVE=$'GUARDED_REBOOT=present\nGUARDED_REBOOT_LAST_ACTION=health-issues\nGUARDED_REBOOT_LAST_EPOCH='"$((NOW_E - 600))"$'\nGUARDED_REBOOT_REBOOTS_24H=1\nGUARDED_REBOOT_DEFERRALS_24H=2\nGUARDED_REBOOT_ALERTS_24H=1\nGUARDED_REBOOT_ISSUES_24H=1\nGUARDED_REBOOT_HEALTH_ISSUES_24H=1\nGUARDED_REBOOT_LAST_REBOOT_EPOCH='"$((NOW_E - 7200))"$'\nGUARDED_REBOOT_UNRECOVERED=0\nGUARDED_REBOOT_LATCHED=1\n'
REBOOT_EPOCH=1793000000
REBOOT_ISO="$(python3 -c 'import datetime,sys; print(datetime.datetime.fromtimestamp(int(sys.argv[1]), datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"))' "$REBOOT_EPOCH")"
GR_UNRECOVERED=$'GUARDED_REBOOT=present\nGUARDED_REBOOT_LAST_ACTION=reboot\nGUARDED_REBOOT_LAST_EPOCH='"$REBOOT_EPOCH"$'\nGUARDED_REBOOT_REBOOTS_24H=0\nGUARDED_REBOOT_DEFERRALS_24H=0\nGUARDED_REBOOT_ALERTS_24H=0\nGUARDED_REBOOT_ISSUES_24H=0\nGUARDED_REBOOT_HEALTH_ISSUES_24H=0\nGUARDED_REBOOT_LAST_REBOOT_EPOCH='"$REBOOT_EPOCH"$'\nGUARDED_REBOOT_UNRECOVERED=1\nGUARDED_REBOOT_LATCHED=0\n'

run_os() { # [extra args...]: os mode against the per-host fake; stdout in $TMP/os.out
  : >"$TMP/calls.jsonl"; : >"$TMP/curl.argv"
  env \
    PATH="$TMP/mbin:$PATH" \
    MOCK_PROBE_OUT="$TMP/probe-out" \
    MOCK_MUNIN_CALLS="$TMP/calls.jsonl" MOCK_MUNIN_ARGV="$TMP/curl.argv" MOCK_MUNIN_STDIN="$TMP/curl.stdin" \
    MUNIN_TOKEN="${MOCK_MUNIN_TOKEN-fixture-token}" \
    REGISTRY_PATH="$TMP/services-gr.json" REGISTRY_NO_GIT=1 REPOS_DIR="$TMP/repos" \
    RATATOSKR_ENV="$TMP/none.env" NOTIFY_ENV="$TMP/none.env" \
    bash "$ROOT/scripts/maintenance-report.sh" os "$@" >"$TMP/os.out" 2>"$TMP/os.err"
}
call_has_text() { # method namespace text [key]
  METHOD="$1" NAMESPACE="$2" TEXT="$3" KEY="${4:-}" python3 - "$TMP/calls.jsonl" <<'PY'
import json, os, sys
for line in open(sys.argv[1], encoding='utf-8'):
    params = json.loads(line)['params']
    args = params['arguments']
    if (params['name'] == os.environ['METHOD'] and args['namespace'] == os.environ['NAMESPACE']
            and (not os.environ['KEY'] or args.get('key') == os.environ['KEY'])
            and os.environ['TEXT'] in args.get('content', '')):
        raise SystemExit(0)
raise SystemExit(1)
PY
}
out_has() { grep -qF -- "$1" "$TMP/os.out"; }

clear_probe inference-fixture.example
set_probe other-host "$GR_ACTIVE"
run_os
check "guarded-reboot counters are part of the host's Munin status" \
  call_has_text memory_write maintenance/os/other-host "reboots_24h=1 deferrals_24h=2 alerts_24h=1 issues_24h=1 health_issues_24h=1 unrecovered=0 latched=1" latest
check "the Munin status shows the last guarded-reboot action" \
  call_has_text memory_write maintenance/os/other-host "guarded_reboot=last:health-issues@" latest
check "a 24 h reboot / post-boot-issues / health-issues event is logged for the host" \
  has_call memory_log maintenance/os/other-host
check "the audit-event log says the reversal kind is irreversible" \
  call_has_text memory_log maintenance/os/other-host "reversal: irreversible"
check "the audit-event log carries the 24 h counts" \
  call_has_text memory_log maintenance/os/other-host "reboots=1 post_boot_issues=1 health_issues=1"
check "no unrecovered alert when the reboot was followed by a post-boot record" \
  not out_has "never reported its post-boot check"

set_probe other-host $'GUARDED_REBOOT=absent\n'
run_os
check "absent audit file: status says guarded_reboot=absent" \
  call_has_text memory_write maintenance/os/other-host "guarded_reboot=absent" latest
check "absent audit file: no audit-event log" not has_call memory_log maintenance/os/other-host

set_probe other-host
run_os
check "a probe without guarded-reboot keys is tolerated (treated as absent)" \
  call_has_text memory_write maintenance/os/other-host "guarded_reboot=absent" latest

set_probe other-host $'GUARDED_REBOOT=present\nGUARDED_REBOOT_LAST_ACTION=deferred\nGUARDED_REBOOT_LAST_EPOCH=1\nGUARDED_REBOOT_REBOOTS_24H=0\nGUARDED_REBOOT_DEFERRALS_24H=3\nGUARDED_REBOOT_ALERTS_24H=0\nGUARDED_REBOOT_ISSUES_24H=0\nGUARDED_REBOOT_HEALTH_ISSUES_24H=0\nGUARDED_REBOOT_UNRECOVERED=0\nGUARDED_REBOOT_LATCHED=0\n'
run_os
check "deferrals alone do not produce an audit-event log" not has_call memory_log maintenance/os/other-host

set_probe other-host $'GUARDED_REBOOT=present\nGUARDED_REBOOT_LAST_ACTION=health-issues\nGUARDED_REBOOT_LAST_EPOCH=1\nGUARDED_REBOOT_REBOOTS_24H=0\nGUARDED_REBOOT_DEFERRALS_24H=0\nGUARDED_REBOOT_ALERTS_24H=0\nGUARDED_REBOOT_ISSUES_24H=0\nGUARDED_REBOOT_HEALTH_ISSUES_24H=2\nGUARDED_REBOOT_UNRECOVERED=0\nGUARDED_REBOOT_LATCHED=0\n'
run_os
check "a daily health regression alone is logged like post-boot issues" \
  call_has_text memory_log maintenance/os/other-host "health_issues=2"

# Hostile or garbled probe values degrade to zero / unknown instead of aborting the run.
set_probe other-host $'GUARDED_REBOOT=present\nGUARDED_REBOOT_LAST_ACTION=$(rm -rf /)\nGUARDED_REBOOT_LAST_EPOCH=abc\nGUARDED_REBOOT_REBOOTS_24H=x\nGUARDED_REBOOT_UNRECOVERED=7\nGUARDED_REBOOT_LATCHED=yes\n'
if run_os; then garbled_rc=0; else garbled_rc=$?; fi
check "garbled guarded-reboot values do not fail the run" test "$garbled_rc" -eq 0
check "garbled guarded-reboot values are not echoed into Munin" not grep -q 'rm -rf' "$TMP/calls.jsonl"
check "garbled flags are not read as set" call_has_text memory_write maintenance/os/other-host "unrecovered=0 latched=0" latest

set_probe other-host "$GR_ACTIVE"
run_os --dry-run
check "dry-run writes no Munin state or log for the guarded-reboot projection" test ! -s "$TMP/calls.jsonl"
if MOCK_MUNIN_TOKEN='' run_os; then notoken_rc=0; else notoken_rc=$?; fi
check "a missing Munin token is tolerated with guarded-reboot data" test "$notoken_rc" -eq 0
check "a missing Munin token sends no request" test ! -s "$TMP/curl.argv"

# Unrecovered reboot: alerted for every tier through the existing Telegram path.
set_probe other-host "$GR_UNRECOVERED"
set_probe inference-fixture.example "$GR_UNRECOVERED"
run_os --dry-run
check "unrecovered reboot on a deploy-tier host alerts with the reboot time" \
  out_has "other-host rebooted at $REBOOT_ISO but never reported its post-boot check"
check "unrecovered reboot on a node-tier host alerts too" \
  out_has "inference-fixture rebooted at $REBOOT_ISO but never reported its post-boot check"
run_os
check "unrecovered=1 is visible in the Munin status" \
  call_has_text memory_write maintenance/os/other-host "unrecovered=1" latest

# What the report already does when a host is unreachable over SSH, so that a host that never
# came back is surfaced even though it cannot report: a deploy-tier host is alerted as
# unreachable; a node-tier host is only recorded in Munin (it may be legitimately powered off)
# and gets no Telegram alert.
clear_probe other-host
clear_probe inference-fixture.example
run_os --dry-run
check "unreachable deploy-tier host is alerted" out_has "other-host unreachable for OS maintenance check"
check "unreachable node-tier host is recorded in the summary" out_has "inference-fixture: unreachable (node, best-effort)"
check "unreachable node-tier host is not alerted" not out_has "inference-fixture unreachable"
run_os
check "unreachable hosts overwrite their Munin status with UNREACHABLE" \
  call_has_text memory_write maintenance/os/other-host "UNREACHABLE" latest

# BROKKR_ALERT_UNREACHABLE_NODES: space-separated node IDs (the registry node name, or the short
# host name) whose unreachability alerts like a deploy-tier host (the guarded-reboot job may have
# rebooted them and they may not have come back). Unlisted nodes keep the Munin-only behaviour.
ALERT_TEXT="inference-fixture unreachable for OS maintenance check — if it was rebooted by the guarded-reboot job it may not have come back"
set_probe other-host
clear_probe inference-fixture.example
BROKKR_ALERT_UNREACHABLE_NODES="inf-node" run_os --dry-run
check "a listed unreachable node (by registry name) is alerted with the guarded-reboot hint" out_has "$ALERT_TEXT"
check "a listed unreachable node is flagged UNREACHABLE in the summary" out_has "inference-fixture: UNREACHABLE"
BROKKR_ALERT_UNREACHABLE_NODES="something-else inference-fixture" run_os --dry-run
check "a listed unreachable node (by short host name, among several IDs) is alerted" out_has "$ALERT_TEXT"
BROKKR_ALERT_UNREACHABLE_NODES="something-else" run_os --dry-run
check "an unlisted unreachable node stays Munin-only" not out_has "inference-fixture unreachable"
check "an unlisted unreachable node is still recorded in the summary" out_has "inference-fixture: unreachable (node, best-effort)"
set_probe inference-fixture.example
BROKKR_ALERT_UNREACHABLE_NODES="inf-node" run_os --dry-run
check "a listed node that is reachable is not alerted" not out_has "inference-fixture unreachable"
clear_probe inference-fixture.example
BROKKR_ALERT_UNREACHABLE_NODES="inf-node" run_os
check "a listed unreachable node still overwrites its Munin status" \
  call_has_text memory_write maintenance/os/inference-fixture "UNREACHABLE" latest

# An invalid or unmatched entry must not silently disable the alert: the run continues and
# says so in the alert. The invalid text is never echoed.
if BROKKR_ALERT_UNREACHABLE_NODES='inf-node bad;$(id) ghost-node' run_os --dry-run; then listed_rc=0; else listed_rc=$?; fi
check "a bad entry does not fail the run" test "$listed_rc" -eq 0
check "a valid entry beside a bad one still alerts" out_has "$ALERT_TEXT"
check "an invalid entry is reported as ignored, without echoing it" \
  out_has "BROKKR_ALERT_UNREACHABLE_NODES has an invalid entry (ignored)"
check "invalid entry text is not echoed" not out_has 'bad;'
check "an entry matching no active node is reported" out_has "BROKKR_ALERT_UNREACHABLE_NODES lists 'ghost-node', which matches no active registry node"
BROKKR_ALERT_UNREACHABLE_NODES='' run_os --dry-run
check "an empty setting (default) raises no configuration alert" not out_has "BROKKR_ALERT_UNREACHABLE_NODES"

# ── Journal retention ────────────────────────────────────────────────────────
# The probe emits JOURNAL_* keys (how far back the journal reaches, its size cap and current
# size). The report shows them for every host and alerts, for a deploy-tier host only, when the
# window is shorter than JOURNAL_MIN_DAYS (8) AND the journal is at JOURNAL_CAP_PCT (90 %) of its
# cap: only a window that is short because it is full loses weekly jobs' logs. The probe side is
# covered by maintenance-report-probe.test.sh.
DAY=86400
jset() { # host access storage dir max use span_s
  local host="$1"; shift
  set_probe "$host" "$(printf 'JOURNAL_ACCESS=%s\nJOURNAL_STORAGE=%s\nJOURNAL_DIR=%s\nJOURNAL_MAX=%s\nJOURNAL_USE=%s\nJOURNAL_SPAN_S=%s\n' "$@")"$'\n'
}
status_has() { call_has_text memory_write maintenance/os/other-host "$1" latest; }
ran_without_journal_alert() { # the run's exit status: it succeeded and said nothing about the journal window
  [[ "$1" -eq 0 ]] && ! grep -q 'journal keeps only' "$TMP/os.out"
}
J_ALERT_TAIL="weekly jobs lose their logs; raise SystemMaxUse or quieten the noisiest unit"

clear_probe inference-fixture.example

# size_bytes: journald size strings to bytes, nothing for anything else.
SIZE_FN="$(sed -n '/^size_bytes() {$/,/^}$/p' "$ROOT/scripts/maintenance-report.sh")"
check "size_bytes is defined at the top level of the script" test -n "$SIZE_FN"
size_is() { # input expected-output
  ( set -euo pipefail; eval "$SIZE_FN"; out="$(size_bytes "$1")"; [[ "$out" == "$2" ]] )
}
size_ok() { # input: the call returns 0 whatever the input is
  ( set -euo pipefail; eval "$SIZE_FN"; size_bytes "$1" >/dev/null )
}
check "size_bytes: 256M" size_is 256M 268435456
check "size_bytes: 1G" size_is 1G 1073741824
check "size_bytes: a bare number is bytes" size_is 4096 4096
check "size_bytes: an optional trailing B" size_is 4096B 4096
check "size_bytes: 1K" size_is 1K 1024
check "size_bytes: 1MB" size_is 1MB 1048576
check "size_bytes: 1T" size_is 1T 1099511627776
check "size_bytes: 1P" size_is 1P 1125899906842624
check "size_bytes: a fractional size is floored (246.4M)" size_is 246.4M 258369126
check "size_bytes: 1.5K" size_is 1.5K 1536
check "size_bytes: 0" size_is 0 0
check "size_bytes: 12 integer digits are accepted" size_is 123456789012 123456789012
check "size_bytes: leading zeros are plain decimal" size_is 0256M 268435456
for bad in "" 256m 25% abc 1e9 "1 M" -5M +5M 1.M .5M 0x10 M B 256MiB 256MM '$(rm -rf /)' '`id`' '256M;id' $'256M\nfoo' $'256M\n' 1234567890123 12345678901234M 123456789012G 1E 9P; do
  check "size_bytes rejects '$bad' with no output and a zero status" size_is "$bad" ""
  check "size_bytes never fails under set -euo pipefail for '$bad'" size_ok "$bad"
done
check "size_bytes: exactly 8 PiB is the largest accepted size" size_is 8P 9007199254740992

# A deploy-tier host whose journal is short because it is at its cap alerts, with the figures.
jset other-host full persistent yes 256M 246.4M "$((3 * DAY))"
run_os --dry-run
check "journal: a 3-day window at 96% of the cap alerts a deploy-tier host" \
  out_has "📜 other-host journal keeps only 3.0 days at its cap (246.4M/256M): $J_ALERT_TAIL"
check "journal: the alert run reports that action is needed" out_has "Action needed (alert sent)."
check "journal: the console shows the journal line" out_has "  journal=3.0d(246.4M/256M)"
run_os
check "journal: the Munin status carries the journal window and sizes" status_has "journal=3.0d(246.4M/256M)"
check "journal: the journal summary sits after disk= in the status line" status_has "disk=50%, journal=3.0d(246.4M/256M), "
check "journal: the Munin status is still written when the journal alerts" status_has "other-host: security_pending=0"

# Short but still filling (a just-raised cap or a new host): no alert.
jset other-host full persistent yes 1G 300M "$((3 * DAY))"
run_os --dry-run
check "journal: a short window well below the cap does not alert" not out_has "journal keeps only"
check "journal: ... and the run is healthy" out_has "All hosts patched & healthy."
run_os
check "journal: ... but the status shows the window" status_has "journal=3.0d(300M/1G)"

# A window of 8 days or more is long enough, however full the journal is.
jset other-host full persistent yes 256M 250M "$((12 * DAY))"
run_os --dry-run
check "journal: a 12-day window at the cap does not alert" not out_has "journal keeps only"
run_os
check "journal: ... and the status shows 12.0d" status_has "journal=12.0d(250M/256M)"
jset other-host full persistent yes 256M 250M "$((8 * DAY))"
run_os --dry-run
check "journal: exactly 8 days is long enough (the limit is strict)" not out_has "journal keeps only"
jset other-host full persistent yes 256M 250M "$((8 * DAY - 1))"
run_os --dry-run
check "journal: one second under 8 days alerts, and the days are floored (7.9, never 8.0)" \
  out_has "other-host journal keeps only 7.9 days at its cap (250M/256M)"

# The cap threshold is 90%: exactly 90% alerts, a hair under does not.
jset other-host full persistent yes 100M 90M "$((2 * DAY))"
run_os --dry-run
check "journal: exactly 90% of the cap alerts" out_has "other-host journal keeps only 2.0 days at its cap (90M/100M)"
jset other-host full persistent yes 100M 89.9M "$((2 * DAY))"
run_os --dry-run
check "journal: just under 90% of the cap does not alert" not out_has "journal keeps only"

# Node tier is recorded, never alerted for the journal.
jset other-host full persistent yes 256M 100M "$((20 * DAY))"
jset inference-fixture.example full persistent yes 256M 246.4M "$((3 * DAY))"
run_os --dry-run
check "journal: a short at-cap window on a node-tier host does not alert" not out_has "journal keeps only"
check "journal: ... and the node line still shows it on the console" out_has "journal=3.0d(246.4M/256M)"
run_os
check "journal: ... and its Munin status records it" \
  call_has_text memory_write maintenance/os/inference-fixture "journal=3.0d(246.4M/256M)" latest
clear_probe inference-fixture.example

# Without journal access the figures are not trustworthy: unknown, never an alert.
jset other-host partial persistent yes 256M 246.4M "$((3 * DAY))"
run_os --dry-run
check "journal: partial access does not alert" not out_has "journal keeps only"
run_os
check "journal: partial access shows unknown(no journal access)" status_has "journal=unknown(no journal access)"
check "journal: partial access does not show the figures" not status_has "246.4M"

# Storage: persistent, or auto/empty with /var/log/journal present. Volatile is reported, not alerted.
jset other-host full volatile no 256M 246.4M "$((3 * DAY))"
run_os --dry-run
check "journal: volatile storage does not alert" not out_has "journal keeps only"
run_os
check "journal: volatile storage shows volatile" status_has "journal=volatile"
jset other-host full auto no 256M 246.4M "$((3 * DAY))"
run_os
check "journal: Storage=auto without /var/log/journal is volatile" status_has "journal=volatile"
jset other-host full "" no 256M 246.4M "$((3 * DAY))"
run_os
check "journal: unset Storage without /var/log/journal is volatile" status_has "journal=volatile"
jset other-host full none yes 256M 246.4M "$((3 * DAY))"
run_os
check "journal: Storage=none is not persistent even with a journal directory" status_has "journal=volatile"
jset other-host full "" yes 256M 246.4M "$((3 * DAY))"
run_os --dry-run
check "journal: unset Storage with /var/log/journal counts as persistent (alerts)" \
  out_has "other-host journal keeps only 3.0 days at its cap (246.4M/256M)"
jset other-host full auto yes 256M 246.4M "$((3 * DAY))"
run_os --dry-run
check "journal: Storage=auto with /var/log/journal counts as persistent (alerts)" \
  out_has "other-host journal keeps only 3.0 days at its cap (246.4M/256M)"

# Missing pieces degrade to unknown / placeholders and never alert.
jset other-host full persistent yes 256M 246.4M ""
run_os --dry-run
check "journal: no span: no alert" not out_has "journal keeps only"
run_os
check "journal: no span shows unknown" status_has "journal=unknown, "
jset other-host full persistent yes "" 246.4M "$((3 * DAY))"
run_os --dry-run
check "journal: no cap (the journald default applies): no alert" not out_has "journal keeps only"
run_os
check "journal: no cap shows the default" status_has "journal=3.0d(246.4M/default)"
jset other-host full persistent yes 256M "" "$((3 * DAY))"
run_os --dry-run
check "journal: no usage figure: no alert" not out_has "journal keeps only"
run_os
check "journal: no usage figure shows ?" status_has "journal=3.0d(?/256M)"
jset other-host full persistent yes 256M 246.4M "000000259200"
run_os
check "journal: a zero-padded span is read as decimal" status_has "journal=3.0d(246.4M/256M)"

# Older or truncated probe output without any JOURNAL_* key.
set_probe other-host
if run_os --dry-run; then nojournal_rc=0; else nojournal_rc=$?; fi
check "journal: a probe without JOURNAL_* keys does not fail the run" test "$nojournal_rc" -eq 0
check "journal: ... and raises no journal alert" not out_has "journal keeps only"
run_os
check "journal: ... and the status says unknown(no journal access)" status_has "journal=unknown(no journal access)"

# Hostile or garbled values: nothing is executed, echoed, or alerted.
set_probe other-host $'JOURNAL_ACCESS=full\nJOURNAL_STORAGE=persistent\nJOURNAL_DIR=yes\nJOURNAL_MAX=1e9\nJOURNAL_USE=$(rm -rf /)\nJOURNAL_SPAN_S=abc\n'
if run_os --dry-run; then hostile_rc=0; else hostile_rc=$?; fi
check "journal: hostile values do not fail the run" test "$hostile_rc" -eq 0
check "journal: hostile values are not echoed to the console" not grep -q 'rm -rf' "$TMP/os.out"
check "journal: hostile values raise no journal alert" not out_has "journal keeps only"
run_os
check "journal: hostile values are not echoed into Munin" not grep -q 'rm -rf' "$TMP/calls.jsonl"
check "journal: hostile values are not echoed to stderr" not grep -q 'rm -rf' "$TMP/os.err"
check "journal: garbage span shows unknown" status_has "journal=unknown, "
set_probe other-host $'JOURNAL_ACCESS=full\nJOURNAL_STORAGE=persistent\nJOURNAL_DIR=yes\nJOURNAL_MAX=1e9\nJOURNAL_USE=$(rm -rf /)\nJOURNAL_SPAN_S=259200\n'
if run_os --dry-run; then hostile_rc=0; else hostile_rc=$?; fi
check "journal: a valid span with hostile sizes does not fail the run" test "$hostile_rc" -eq 0
check "journal: ... and raises no journal alert" not out_has "journal keeps only"
run_os
check "journal: ... shows ? and default instead of the raw text" status_has "journal=3.0d(?/default)"
check "journal: ... and nothing hostile reaches Munin" not grep -Eq 'rm -rf|1e9' "$TMP/calls.jsonl"
set_probe other-host $'JOURNAL_ACCESS=$(rm -rf /)\nJOURNAL_STORAGE=persistent\nJOURNAL_DIR=yes\nJOURNAL_MAX=256M\nJOURNAL_USE=246.4M\nJOURNAL_SPAN_S=259200\n'
if run_os --dry-run; then hostile_rc=0; else hostile_rc=$?; fi
check "journal: an unknown JOURNAL_ACCESS value is not full: no alert, no failure" ran_without_journal_alert "$hostile_rc"
for span in 99999999999999 -5 3.5 '2 3' '$((1+1))'; do
  set_probe other-host "JOURNAL_ACCESS=full"$'\n'"JOURNAL_STORAGE=persistent"$'\n'"JOURNAL_DIR=yes"$'\n'"JOURNAL_MAX=256M"$'\n'"JOURNAL_USE=246.4M"$'\n'"JOURNAL_SPAN_S=$span"$'\n'
  if run_os --dry-run; then hostile_rc=0; else hostile_rc=$?; fi
  check "journal: span '$span' is ignored: run succeeds, no alert" ran_without_journal_alert "$hostile_rc"
done
set_probe other-host $'JOURNAL_ACCESS=full\nJOURNAL_STORAGE=persistent\nJOURNAL_DIR=yes\nJOURNAL_MAX=256M\nJOURNAL_USE=246.4M\nJOURNAL_SPAN_S=259200\nJOURNAL_SPAN_S=9999999\nJOURNAL_USE=1M\n'
run_os --dry-run
check "journal: the first occurrence of a key wins" out_has "other-host journal keeps only 3.0 days at its cap (246.4M/256M)"

# A staged journald.conf change that journald has not loaded yet (JOURNAL_PENDING=yes): the running
# cap may still be the old one, so a short window alerts with the restart hint, never as "at its
# cap", whatever the staged cap says.
J_PENDING_TAIL="journald.conf change is not active yet (journald started before it): restart systemd-journald or reboot to apply it"
jset other-host full persistent yes 1G 246.4M $((3 * DAY)); printf 'JOURNAL_PENDING=yes\n' >>"$TMP/probe-out/other-host"
run_os --dry-run
check "journal: a staged cap that is not active yet alerts a short window with the restart hint" out_has "other-host journal keeps only 3.0 days and its $J_PENDING_TAIL"
check "journal: ... and never as at its cap" not out_has "journal keeps only 3.0 days at its cap"
run_os
check "journal: ... and the status marks the restart as pending" status_has "journal=3.0d(246.4M/1G;journald-restart-pending)"
jset other-host full persistent yes 256M 246.4M $((12 * DAY)); printf 'JOURNAL_PENDING=yes\n' >>"$TMP/probe-out/other-host"
run_os --dry-run
check "journal: a pending restart with a long window does not alert" not out_has "journal keeps only"
jset other-host full persistent yes 256M 246.4M $((3 * DAY)); printf 'JOURNAL_PENDING=no\n' >>"$TMP/probe-out/other-host"
run_os --dry-run
check "journal: JOURNAL_PENDING=no keeps the at-cap alert" out_has "other-host journal keeps only 3.0 days at its cap (246.4M/256M)"
jset other-host full persistent yes 256M 246.4M $((3 * DAY)); printf 'JOURNAL_PENDING=yes;rm -rf /\n' >>"$TMP/probe-out/other-host"
if run_os --dry-run; then pend_rc=0; else pend_rc=$?; fi
check "journal: a garbled JOURNAL_PENDING is not read as pending" out_has "other-host journal keeps only 3.0 days at its cap (246.4M/256M)"
check "journal: ... and is not echoed" not grep -q 'rm -rf' "$TMP/os.out"
check "journal: ... and does not fail the run" test "$pend_rc" -eq 0
jset inference-fixture.example full persistent yes 1G 246.4M $((3 * DAY)); printf 'JOURNAL_PENDING=yes\n' >>"$TMP/probe-out/inference-fixture.example"
jset other-host full persistent yes 1G 100M $((20 * DAY))
run_os --dry-run
check "journal: a pending restart on a node-tier host does not alert" not out_has "inference-fixture journal keeps only"
clear_probe inference-fixture.example

# A staged Storage= change is not in force either: with a restart pending and the persistent
# directory present, journald may still be writing it, so the window is judged as persistent.
jset other-host full volatile yes 1G 246.4M $((3 * DAY)); printf 'JOURNAL_PENDING=yes\n' >>"$TMP/probe-out/other-host"
run_os --dry-run
check "journal: a staged Storage=volatile with a restart pending still gets the restart hint" out_has "other-host journal keeps only 3.0 days and its $J_PENDING_TAIL"
run_os
check "journal: ... and the status shows the window with the pending marker, not volatile" status_has "journal=3.0d(246.4M/1G;journald-restart-pending)"
jset other-host full volatile no 1G 246.4M $((3 * DAY)); printf 'JOURNAL_PENDING=yes\n' >>"$TMP/probe-out/other-host"
run_os
check "journal: a pending restart without a persistent directory stays volatile" status_has "journal=volatile"

# BROKKR-190: IP-addressed nodes must use their registry node name as the Munin/display key
# (never truncating "198.51.100.10" and "198.51.100.20" to "198"), and may fall back to ssh_alias.
cat >"$TMP/services-ip.json" <<'JSON'
{
  "components":[{"name":"fixture","repo":"fixture","host":"other-host","deploy":true,"scan":false}],
  "nodes":[
    {"name":"alpha-node","hostname":"198.51.100.10","ssh_alias":"alpha-ssh","role":"inference","status":"active"},
    {"name":"beta-node","hostname":"198.51.100.20","ssh_alias":"beta-ssh","role":"inference","status":"active"}
  ]
}
JSON
set_probe other-host
clear_probe 198.51.100.10
set_probe alpha-ssh
clear_probe 198.51.100.20
clear_probe beta-ssh
env \
  PATH="$TMP/mbin:$PATH" \
  MOCK_MUNIN_CALLS="$TMP/calls.jsonl" \
  MOCK_MUNIN_ARGV="$TMP/curl.argv" \
  MOCK_MUNIN_STDIN="$TMP/curl.stdin" \
  MOCK_PROBE_OUT="$TMP/probe-out" \
  MUNIN_TOKEN="fixture-token" \
  REGISTRY_PATH="$TMP/services-ip.json" \
  REGISTRY_NO_GIT=1 \
  REPOS_DIR="$TMP/repos" \
  RATATOSKR_ENV="$TMP/none.env" NOTIFY_ENV="$TMP/none.env" \
  BROKKR_ALERT_UNREACHABLE_NODES="beta-node" \
  bash "$ROOT/scripts/maintenance-report.sh" os --dry-run >"$TMP/os.out" 2>&1
check "IP-addressed node falls back to ssh_alias and uses registry name (not first octet)" \
  out_has "  alpha-node: security_pending=0"
check "IP-addressed unreachable node uses registry name and never truncates to first octet" \
  out_has "  beta-node: UNREACHABLE"
check "IP-addressed nodes never emit a truncated first-octet key (198)" \
  not out_has "  198:"
check "BROKKR_ALERT_UNREACHABLE_NODES alerts IP-addressed node by registry name" \
  out_has "beta-node unreachable for OS maintenance check"

# BROKKR-190 review fix: BROKKR_ALERT_UNREACHABLE_NODES must also match by ssh_alias and never
# accept a truncated IP first octet ("198") as a known registry node ID.
env \
  PATH="$TMP/mbin:$PATH" \
  MOCK_MUNIN_CALLS="$TMP/calls.jsonl" \
  MOCK_MUNIN_ARGV="$TMP/curl.argv" \
  MOCK_MUNIN_STDIN="$TMP/curl.stdin" \
  MOCK_PROBE_OUT="$TMP/probe-out" \
  MUNIN_TOKEN="fixture-token" \
  REGISTRY_PATH="$TMP/services-ip.json" \
  REGISTRY_NO_GIT=1 \
  REPOS_DIR="$TMP/repos" \
  RATATOSKR_ENV="$TMP/none.env" NOTIFY_ENV="$TMP/none.env" \
  BROKKR_ALERT_UNREACHABLE_NODES="beta-ssh" \
  bash "$ROOT/scripts/maintenance-report.sh" os --dry-run >"$TMP/os.out" 2>&1
check "BROKKR_ALERT_UNREACHABLE_NODES alerts IP-addressed node when listed by ssh_alias" \
  out_has "beta-node unreachable for OS maintenance check"
env \
  PATH="$TMP/mbin:$PATH" \
  MOCK_MUNIN_CALLS="$TMP/calls.jsonl" \
  MOCK_MUNIN_ARGV="$TMP/curl.argv" \
  MOCK_MUNIN_STDIN="$TMP/curl.stdin" \
  MOCK_PROBE_OUT="$TMP/probe-out" \
  MUNIN_TOKEN="fixture-token" \
  REGISTRY_PATH="$TMP/services-ip.json" \
  REGISTRY_NO_GIT=1 \
  REPOS_DIR="$TMP/repos" \
  RATATOSKR_ENV="$TMP/none.env" NOTIFY_ENV="$TMP/none.env" \
  BROKKR_ALERT_UNREACHABLE_NODES="198" \
  bash "$ROOT/scripts/maintenance-report.sh" os --dry-run >"$TMP/os.out" 2>&1
check "BROKKR_ALERT_UNREACHABLE_NODES flags truncated IP first octet as unmatched" \
  out_has "BROKKR_ALERT_UNREACHABLE_NODES lists '198', which matches no active registry node"

# BROKKR-135: BROKKR_OBSERVE_NODES polls matching hosts via forced-command SSH
# user (default brokkr-observe) using literal true, os-probe, and reboot-pkgs.
mkdir -p "$TMP/obin"
cat >"$TMP/obin/hostname" <<'MOCK'
#!/usr/bin/env bash
printf 'control-host\n'
MOCK
cat >"$TMP/obin/curl" <<'MOCK'
#!/usr/bin/env bash
cat >/dev/null
printf 'data: {}\n'
MOCK
cat >"$TMP/obin/ssh" <<'MOCK'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$MOCK_SSH_LOG"
target=""
for a in "$@"; do
  case "$a" in *@*) target="$a"; break ;; esac
done
cmd="${!#}"
if [[ "$cmd" == true ]]; then
  if [[ "$target" == brokkr-observe@alpha-ssh || "$target" == brokkr-observe@198.51.100.10 ]]; then exit 0; fi
  if [[ "$target" == brokkr@other-host ]]; then exit 0; fi
  exit 255
fi
if [[ "$target" == brokkr-observe@* && "$cmd" == os-probe ]]; then
  cat <<'OUT'
REBOOT=yes
REBOOT_PKGS=2
UU_INSTALLED=1
SEC_PENDING=0
ALL_PENDING=0
DISK=62
KERNEL=7.0.0-56-generic
GUARDED_REBOOT=present
GUARDED_REBOOT_LAST_ACTION=none
GUARDED_REBOOT_LAST_EPOCH=1766000000
GUARDED_REBOOT_REBOOTS_24H=0
GUARDED_REBOOT_DEFERRALS_24H=0
GUARDED_REBOOT_ALERTS_24H=0
GUARDED_REBOOT_ISSUES_24H=0
GUARDED_REBOOT_HEALTH_ISSUES_24H=0
GUARDED_REBOOT_LAST_REBOOT_EPOCH=0
GUARDED_REBOOT_UNRECOVERED=0
GUARDED_REBOOT_LATCHED=0
FW_MECH=fwupd
FW_STATUS=current
FW_PENDING=0
FW_CUR=
FW_LAT=
FW_DETAIL=
OUT
  exit 0
fi
if [[ "$target" == brokkr-observe@* && "$cmd" == reboot-pkgs ]]; then
  printf 'linux-image-7.0.0-56-generic,linux-base\n'
  exit 0
fi
if [[ "$target" == brokkr@other-host ]]; then
  cat <<'OUT'
REBOOT=no
REBOOT_PKGS=0
UU_INSTALLED=1
SEC_PENDING=0
ALL_PENDING=0
DISK=40
KERNEL=6.12.0
FW_MECH=none
FW_STATUS=current
FW_PENDING=0
FW_CUR=
FW_LAT=
FW_DETAIL=
OUT
  exit 0
fi
exit 255
MOCK
chmod +x "$TMP/obin/hostname" "$TMP/obin/curl" "$TMP/obin/ssh"
cat >"$TMP/services-obs.json" <<'JSON'
{
  "components": [{"name":"svc","repo":"svc","host":"other-host","deploy":true,"scan":false}],
  "nodes": [
    {"name":"alpha-node","hostname":"198.51.100.10","ssh_alias":"alpha-ssh","status":"active"}
  ]
}
JSON
: >"$TMP/ssh.log"
env \
  PATH="$TMP/obin:$PATH" \
  MOCK_SSH_LOG="$TMP/ssh.log" \
  MUNIN_TOKEN="fixture-token" \
  REGISTRY_PATH="$TMP/services-obs.json" \
  REGISTRY_NO_GIT=1 \
  REPOS_DIR="$TMP/repos" \
  RATATOSKR_ENV="$TMP/none.env" NOTIFY_ENV="$TMP/none.env" \
  BROKKR_OBSERVE_NODES="alpha-node" \
  bash "$ROOT/scripts/maintenance-report.sh" os --dry-run >"$TMP/os.out" 2>&1
check "BROKKR_OBSERVE_NODES reports forced-command node status" \
  out_has "  alpha-node: security_pending=0, all_pending=0, reboot=yes, disk=62%"
check "BROKKR_OBSERVE_NODES invokes literal os-probe as brokkr-observe" \
  grep -q 'brokkr-observe@198.51.100.10 os-probe' "$TMP/ssh.log"
check "unlisted host keeps DEPLOY_USER and shell probe" \
  out_has "  other-host: security_pending=0, all_pending=0, reboot=no, disk=40%"

: >"$TMP/ssh.log"
env \
  PATH="$TMP/obin:$PATH" \
  MOCK_SSH_LOG="$TMP/ssh.log" \
  MUNIN_TOKEN="fixture-token" \
  REGISTRY_PATH="$TMP/services-obs.json" \
  REGISTRY_NO_GIT=1 \
  REPOS_DIR="$TMP/repos" \
  RATATOSKR_ENV="$TMP/none.env" NOTIFY_ENV="$TMP/none.env" \
  BROKKR_OBSERVE_NODES="alpha-node" \
  BROKKR_OBSERVE_USER="bad user!" \
  bash "$ROOT/scripts/maintenance-report.sh" os --dry-run >"$TMP/os.out" 2>&1
check "invalid BROKKR_OBSERVE_USER warns and does not fall back to DEPLOY_USER" \
  out_has "BROKKR_OBSERVE_USER is invalid"
check "invalid BROKKR_OBSERVE_USER skips ssh for observe node" \
  not grep -q 'alpha-ssh' "$TMP/ssh.log"

env \
  PATH="$TMP/obin:$PATH" \
  MOCK_SSH_LOG="$TMP/ssh.log" \
  MUNIN_TOKEN="fixture-token" \
  REGISTRY_PATH="$TMP/services-obs.json" \
  REGISTRY_NO_GIT=1 \
  REPOS_DIR="$TMP/repos" \
  RATATOSKR_ENV="$TMP/none.env" NOTIFY_ENV="$TMP/none.env" \
  BROKKR_OBSERVE_NODES="missing-node bad!entry" \
  bash "$ROOT/scripts/maintenance-report.sh" os --dry-run >"$TMP/os.out" 2>&1
check "BROKKR_OBSERVE_NODES flags unmatched node" \
  out_has "BROKKR_OBSERVE_NODES lists 'missing-node', which matches no active registry node"
check "BROKKR_OBSERVE_NODES flags invalid entry" \
  out_has "BROKKR_OBSERVE_NODES has an invalid entry"

# ── Node.js version & outdated reporting (BROKKR-198) ────────────────────────
set_probe other-host
run_os
check "node: omitted NODE_* keys omit node= from console" not out_has "  node="
check "node: omitted NODE_* keys omit node= from Munin status" not status_has "node="

set_probe other-host $'NODE_VER=v22.14.0\nNODE_PENDING=0\n'
run_os
check "node: current version included in console" out_has "  node=v22.14.0"
check "node: current version included in Munin status" status_has ", node=v22.14.0"

set_probe other-host $'NODE_VER=v20.18.1\nNODE_PENDING=1\nNODE_CAND=20.19.0-1nodesource1\n'
run_os
check "node: pending update with candidate shown in console" out_has "  node=v20.18.1(update:20.19.0-1nodesource1)"
check "node: pending update with candidate shown in Munin" status_has ", node=v20.18.1(update:20.19.0-1nodesource1)"

set_probe other-host $'NODE_VER=v20.18.1\nNODE_PENDING=1\n'
run_os
check "node: pending update without candidate degrades to update:pending" status_has ", node=v20.18.1(update:pending)"

set_probe other-host $'NODE_VER=unknown\nNODE_PENDING=1\nNODE_CAND=22.15.0-1nodesource1\n'
run_os
check "node: broken node binary preserves unknown + pending candidate" status_has ", node=unknown(update:22.15.0-1nodesource1)"

set_probe other-host $'NODE_VER=absent\nNODE_PENDING=0\n'
run_os
check "node: absent recorded as node=absent" status_has ", node=absent"

set_probe other-host $'NODE_VER=$(id)\nNODE_PENDING=yes\nNODE_CAND=1;rm\n'
run_os
check "node: hostile NODE_VER not echoed to console" not out_has '$(id)'
check "node: hostile NODE_CAND not echoed to console" not out_has "1;rm"
check "node: hostile NODE_VER omitted from Munin status" not status_has "node="

set_probe other-host $'NODE_VER=v22.14.0\nNODE_PENDING=1\nNODE_CAND=1;rm\n'
run_os
check "node: hostile candidate falls back to update:pending" status_has ", node=v22.14.0(update:pending)"
check "node: hostile candidate text not echoed" not out_has "1;rm"

printf '\n%d passed, %d failed\n' "$PASS" "$FAIL"
[[ "$FAIL" -eq 0 ]]
