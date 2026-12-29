#!/usr/bin/env bash
# Hermetic tests for scripts/node-service-reconcile.sh (BROKKR-198 Track 1B).
# Runs under env -i with mocked systemctl, curl, procfs symlinks, node binary,
# clock, and sleep; never touches real systemd units or network endpoints.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
RECONCILE="$REPO_ROOT/scripts/node-service-reconcile.sh"

TMP_BASE="${TMPDIR:-/tmp}"
TMP_BASE="${TMP_BASE%/}"
TMP_ROOT="$(mktemp -d "$TMP_BASE/brokkr-node-reconcile-test.XXXXXX")"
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

assert_not_contains() {
  local label="$1" needle="$2" haystack="$3"
  if [[ "$haystack" != *"$needle"* ]]; then
    pass "$label"
  else
    fail "$label (expected NOT to contain '$needle', got '$haystack')"
  fi
}

# Portable helper to touch a file at an exact YYYYmmddHHMM.SS timestamp in UTC.
# Fixtures use:
#   old time:  2026-12-28 10:00:00 UTC -> touch 202612281000.00
#   new time:  2026-12-29 10:00:00 UTC -> touch 202612291000.00
OLD_TS="2026-12-28 10:00:00 UTC"
NEW_TS="2026-12-29 10:00:00 UTC"
OLD_TOUCH="202612281000.00"
NEW_TOUCH="202612291000.00"

make_env() {
  local name="$1"
  local dir="$TMP_ROOT/$name"
  mkdir -p "$dir/bin" "$dir/proc" "$dir/units" "$dir/log"
  : >"$dir/calls.log"
  : >"$dir/curl_counts"

  cat >"$dir/bin/node" <<'EOF'
#!/usr/bin/env bash
echo "v22.0.0"
EOF
  chmod +x "$dir/bin/node"
  TZ=UTC touch -t "$NEW_TOUCH" "$dir/bin/node"

  cat >"$dir/bin/sleep" <<'EOF'
#!/usr/bin/env bash
echo "sleep $*" >>"$MOCK_CALLS"
exit 0
EOF
  chmod +x "$dir/bin/sleep"

  # Unit fixtures live in $MOCK_UNITS/<unit>.env with:
  #   ACTIVE=active|inactive|failed
  #   PID=1234
  #   START_TS="2026-12-28 10:00:00 UTC"
  #   RESTART_RC=0
  #   POST_ACTIVE_RC=0
  cat >"$dir/bin/systemctl" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
cmd="${1:-}"
shift || true

case "$cmd" in
  is-active)
    quiet=0
    if [[ "${1:-}" == "--quiet" ]]; then
      quiet=1
      shift
    fi
    unit="$1"
    f="$MOCK_UNITS/$unit.env"
    if [[ ! -f "$f" ]]; then
      [[ "$quiet" -eq 1 ]] || echo "inactive"
      exit 3
    fi
    # shellcheck disable=SC1090
    source "$f"
    if [[ "${IS_ACTIVE_ERROR:-0}" == "1" ]]; then
      exit 1
    fi
    if [[ "${RESTARTED:-0}" == "1" ]]; then
      if [[ "${POST_ACTIVE_RC:-0}" -eq 0 ]]; then
        [[ "$quiet" -eq 1 ]] || echo "active"
        exit 0
      fi
      [[ "$quiet" -eq 1 ]] || echo "failed"
      exit 3
    fi
    if [[ "${ACTIVE:-inactive}" == "active" ]]; then
      [[ "$quiet" -eq 1 ]] || echo "active"
      exit 0
    fi
    [[ "$quiet" -eq 1 ]] || echo "${ACTIVE:-inactive}"
    exit 3
    ;;
  show)
    unit="${!#}"
    f="$MOCK_UNITS/$unit.env"
    [[ -f "$f" ]] || exit 1
    # shellcheck disable=SC1090
    source "$f"
    if [[ "${MOCK_LOG_SHOW_TZ:-0}" == "1" ]]; then
      echo "show_tz=${TZ:-unset} unit=$unit" >>"$MOCK_CALLS"
    fi
    printf 'MainPID=%s\n' "${PID:-0}"
    printf 'ExecMainStartTimestamp=%s\n' "${START_TS:-}"
    if [[ "${OMIT_ACTIVE_STATE:-0}" == "1" ]]; then
      printf 'ActiveState=\n'
    else
      printf 'ActiveState=%s\n' "${SHOW_ACTIVE:-${ACTIVE:-inactive}}"
    fi
    exit 0
    ;;
  restart)
    unit="$1"
    echo "restart $unit" >>"$MOCK_CALLS"
    f="$MOCK_UNITS/$unit.env"
    if [[ -f "$f" ]]; then
      # shellcheck disable=SC1090
      source "$f"
      printf 'RESTARTED=1\n' >>"$f"
      exit "${RESTART_RC:-0}"
    fi
    exit 1
    ;;
  *)
    echo "unexpected systemctl call: $cmd $*" >&2
    exit 99
    ;;
esac
EOF
  chmod +x "$dir/bin/systemctl"

  # curl checks URL rules in $MOCK_CURL_RULES (lines: "<url> <fail_count>")
  cat >"$dir/bin/curl" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
url="${!#}"
echo "curl $*" >>"$MOCK_CALLS"
fail_count=0
if [[ -f "${MOCK_CURL_RULES:-}" ]]; then
  match="$(awk -v u="$url" '$1 == u {print $2; exit}' "$MOCK_CURL_RULES")"
  if [[ -n "$match" ]]; then
    fail_count="$match"
  fi
fi
count_file="$MOCK_CURL_COUNTS"
prev="$(awk -v u="$url" '$1 == u {print $2; exit}' "$count_file" 2>/dev/null || true)"
prev="${prev:-0}"
cur=$((prev + 1))
{
  awk -v u="$url" '$1 != u {print}' "$count_file" 2>/dev/null || true
  printf '%s %s\n' "$url" "$cur"
} >"$count_file.tmp"
mv -f "$count_file.tmp" "$count_file"

if [[ "$fail_count" == "always" ]]; then
  exit 22
fi
if [[ "$cur" -le "$fail_count" ]]; then
  exit 22
fi
exit 0
EOF
  chmod +x "$dir/bin/curl"

  echo "$dir"
}

add_unit_fixture() {
  local dir="$1" unit="$2" active="$3" pid="$4" start_ts="$5" exe="${6:-/usr/bin/node}"
  cat >"$dir/units/$unit.env" <<EOF
ACTIVE='$active'
PID='$pid'
START_TS='$start_ts'
EOF
  if [[ "$pid" != "0" ]]; then
    mkdir -p "$dir/proc/$pid"
    ln -sf "$exe" "$dir/proc/$pid/exe"
  fi
}

run_rec() {
  local dir="$1" hhmm="$2"
  shift 2
  env -i \
    PATH="$dir/bin:/usr/bin:/bin" \
    MOCK_CALLS="$dir/calls.log" \
    MOCK_UNITS="$dir/units" \
    MOCK_CURL_RULES="$dir/curl_rules" \
    MOCK_CURL_COUNTS="$dir/curl_counts" \
    BROKKR_PROC_ROOT="$dir/proc" \
    BROKKR_NOW_HHMM="$hhmm" \
    BROKKR_SLEEP_CMD="$dir/bin/sleep" \
    bash "$RECONCILE" "$@"
}

assert_jsonl_valid() {
  local label="$1" log_file="$2" expected_lines="$3"
  local actual_lines
  actual_lines="$(wc -l <"$log_file" | tr -d ' ')"
  assert_eq "$label line count" "$expected_lines" "$actual_lines"
  if command -v node >/dev/null 2>&1; then
    if node -e '
      const fs = require("fs");
      const lines = fs.readFileSync(process.argv[1], "utf8").split("\n").filter(Boolean);
      const keys = ["ts","mode","unit","action","reason","main_pid","node_mtime","unit_start_epoch","now_hhmm","health_url","blackout"];
      for (const line of lines) {
        const obj = JSON.parse(line);
        if (!obj || typeof obj !== "object" || Array.isArray(obj)) process.exit(1);
        for (const k of keys) if (!(k in obj)) process.exit(1);
      }
    ' "$log_file" >/dev/null 2>&1; then
      pass "$label valid JSONL schema"
    else
      fail "$label invalid JSONL content: $(cat "$log_file")"
    fi
  elif command -v jq >/dev/null 2>&1; then
    if jq -e -s 'all(.[]; type == "object" and has("ts","mode","unit","action","reason","main_pid","node_mtime","unit_start_epoch","now_hhmm","health_url","blackout"))' "$log_file" >/dev/null; then
      pass "$label valid JSONL schema"
    else
      fail "$label invalid JSONL content: $(cat "$log_file")"
    fi
  else
    fail "$label requires node or jq for JSONL validation"
  fi
}

echo "1. Up-to-date active service -> no-op"
d="$(make_env uptodate)"
TZ=UTC touch -t "$OLD_TOUCH" "$d/bin/node"
add_unit_fixture "$d" "app-api.service" "active" "101" "$NEW_TS" "/usr/bin/node"
out="$(run_rec "$d" "14:00" --apply --unit app-api.service --node-bin "$d/bin/node" --log-file "$d/log/audit.jsonl")"
assert_contains "up_to_date action" "action=up_to_date" "$out"
assert_eq "no restart calls" "" "$(cat "$d/calls.log")"
assert_jsonl_valid "uptodate jsonl" "$d/log/audit.jsonl" "1"

echo "2. Inactive/stopped/failed services are NEVER started or restarted"
d="$(make_env inactive)"
add_unit_fixture "$d" "stopped.service" "inactive" "0" "$OLD_TS"
add_unit_fixture "$d" "broken.service" "failed" "0" "$OLD_TS"
add_unit_fixture "$d" "app-api.service" "active" "201" "$OLD_TS"
out="$(run_rec "$d" "14:00" --apply --unit stopped.service --unit broken.service --unit app-api.service --node-bin "$d/bin/node" --log-file "$d/log/audit.jsonl")"
assert_contains "stopped skipped" "unit=stopped.service action=skipped_inactive" "$out"
assert_contains "failed skipped" "unit=broken.service action=skipped_inactive" "$out"
assert_contains "active restarted" "unit=app-api.service action=restarted" "$out"
assert_eq "only app-api restarted" "restart app-api.service" "$(cat "$d/calls.log")"
assert_jsonl_valid "inactive jsonl" "$d/log/audit.jsonl" "3"

echo "3. Blackout window defers matching unit only"
d="$(make_env blackout)"
add_unit_fixture "$d" "memory-store.service" "active" "301" "$OLD_TS"
add_unit_fixture "$d" "worker.service" "active" "302" "$OLD_TS"
out="$(run_rec "$d" "14:30" --apply \
  --unit worker.service \
  --unit memory-store.service \
  --blackout worker.service=14:00-15:00 \
  --node-bin "$d/bin/node" \
  --log-file "$d/log/audit.jsonl")"
assert_contains "worker deferred" "unit=worker.service action=deferred_blackout" "$out"
assert_contains "memory-store restarted" "unit=memory-store.service action=restarted" "$out"
assert_eq "only memory-store restarted" "restart memory-store.service" "$(cat "$d/calls.log")"
assert_contains "blackout recorded in jsonl" '"blackout":"14:00-15:00"' "$(cat "$d/log/audit.jsonl")"
assert_jsonl_valid "blackout jsonl" "$d/log/audit.jsonl" "2"

echo "4. Midnight-crossing blackout window (23:30-01:00)"
for tc in "23:29:restarted" "23:30:deferred_blackout" "23:45:deferred_blackout" "00:30:deferred_blackout" "01:00:restarted"; do
  hhmm="$(echo "$tc" | cut -d: -f1-2)"
  expected="$(echo "$tc" | cut -d: -f3)"
  d="$(make_env "midnight_${hhmm/:/}")"
  add_unit_fixture "$d" "worker.service" "active" "401" "$OLD_TS"
  out="$(run_rec "$d" "$hhmm" --apply --unit worker.service --blackout worker.service=23:30-01:00 --node-bin "$d/bin/node")"
  assert_contains "midnight $hhmm -> $expected" "action=$expected" "$out"
done

echo "5. Default mode and explicit --dry-run never mutate"
d="$(make_env dryrun)"
add_unit_fixture "$d" "app-api.service" "active" "501" "$OLD_TS"
out_def="$(run_rec "$d" "14:00" --unit app-api.service --node-bin "$d/bin/node" --log-file "$d/log/default.jsonl")"
assert_contains "default is dry-run would_restart" "action=would_restart" "$out_def"
assert_contains "default mode field" "mode=dry-run" "$out_def"
out_exp="$(run_rec "$d" "14:00" --dry-run --unit app-api.service --node-bin "$d/bin/node")"
assert_contains "explicit --dry-run would_restart" "action=would_restart" "$out_exp"
assert_eq "dry-run never calls restart" "" "$(cat "$d/calls.log")"
assert_jsonl_valid "dryrun jsonl" "$d/log/default.jsonl" "1"

echo "6. --apply restarts stale active units in strict order with health check polling"
d="$(make_env ordered)"
add_unit_fixture "$d" "memory-store.service" "active" "601" "$OLD_TS"
add_unit_fixture "$d" "app-api.service" "active" "602" "$OLD_TS"
add_unit_fixture "$d" "worker.service" "active" "603" "$OLD_TS"
printf 'http://127.0.0.1:8080/health 2\n' >"$d/curl_rules"
out="$(run_rec "$d" "14:00" --apply \
  --unit memory-store.service \
  --unit app-api.service \
  --unit worker.service \
  --health memory-store.service=http://127.0.0.1:8080/health \
  --health app-api.service=http://127.0.0.1:8081/health \
  --health-timeout-sec 5 \
  --node-bin "$d/bin/node" \
  --log-file "$d/log/audit.jsonl")"
assert_contains "memory-store restarted" "unit=memory-store.service action=restarted" "$out"
assert_contains "app-api restarted" "unit=app-api.service action=restarted" "$out"
assert_contains "worker restarted" "unit=worker.service action=restarted" "$out"
restart_order="$(grep '^restart ' "$d/calls.log" | tr '\n' ',' | sed 's/,$//')"
assert_eq "strict restart order" "restart memory-store.service,restart app-api.service,restart worker.service" "$restart_order"
assert_contains "curl uses -fsSg --max-time 5" "curl -fsSg --max-time 5 http://127.0.0.1:8080/health" "$(cat "$d/calls.log")"
assert_eq "polled 3 times for memory-store (2 fails + 1 ok)" "3" "$(grep -c 'http://127.0.0.1:8080/health' "$d/calls.log")"
assert_jsonl_valid "ordered jsonl" "$d/log/audit.jsonl" "3"

echo "7. Failed health check aborts immediately without restarting subsequent units"
d="$(make_env healthfail)"
add_unit_fixture "$d" "memory-store.service" "active" "701" "$OLD_TS"
add_unit_fixture "$d" "app-api.service" "active" "702" "$OLD_TS"
printf 'http://127.0.0.1:8080/health always\n' >"$d/curl_rules"
rc=0
out="$(run_rec "$d" "14:00" --apply \
  --unit memory-store.service \
  --unit app-api.service \
  --health memory-store.service=http://127.0.0.1:8080/health \
  --health-timeout-sec 3 \
  --node-bin "$d/bin/node" \
  --log-file "$d/log/audit.jsonl")" || rc=$?
assert_eq "health failure exits 1" "1" "$rc"
assert_contains "logs failed reason=health_check_failed" "unit=memory-store.service action=failed reason=health_check_failed" "$out"
assert_not_contains "subsequent unit not restarted" "restart app-api.service" "$(cat "$d/calls.log")"
assert_jsonl_valid "healthfail jsonl" "$d/log/audit.jsonl" "1"

echo "8. Failed systemctl restart aborts immediately"
d="$(make_env restartfail)"
add_unit_fixture "$d" "memory-store.service" "active" "801" "$OLD_TS"
printf 'RESTART_RC=1\n' >>"$d/units/memory-store.service.env"
add_unit_fixture "$d" "app-api.service" "active" "802" "$OLD_TS"
rc=0
out="$(run_rec "$d" "14:00" --apply --unit memory-store.service --unit app-api.service --node-bin "$d/bin/node")" || rc=$?
assert_eq "restart failure exits 1" "1" "$rc"
assert_contains "restart_failed reason" "reason=restart_failed" "$out"
assert_not_contains "second unit skipped on restart fail" "restart app-api.service" "$(cat "$d/calls.log")"

echo "9. Inactive after restart aborts immediately"
d="$(make_env postinactive)"
add_unit_fixture "$d" "memory-store.service" "active" "901" "$OLD_TS"
printf 'POST_ACTIVE_RC=1\n' >>"$d/units/memory-store.service.env"
add_unit_fixture "$d" "app-api.service" "active" "902" "$OLD_TS"
rc=0
out="$(run_rec "$d" "14:00" --apply --unit memory-store.service --unit app-api.service --node-bin "$d/bin/node")" || rc=$?
assert_eq "post-restart inactive exits 1" "1" "$rc"
assert_contains "not_active_after_restart reason" "reason=not_active_after_restart" "$out"
assert_not_contains "second unit skipped on inactive after restart" "restart app-api.service" "$(cat "$d/calls.log")"

echo "10. (deleted) exe basename node* triggers restart; non-node or parent-dir node does not"
d="$(make_env deleted_exe)"
TZ=UTC touch -t "$OLD_TOUCH" "$d/bin/node"
add_unit_fixture "$d" "app-api.service" "active" "1001" "$NEW_TS" "/usr/bin/node (deleted)"
add_unit_fixture "$d" "helper-py.service" "active" "1002" "$NEW_TS" "/usr/bin/python3 (deleted)"
add_unit_fixture "$d" "helper-pkg.service" "active" "1003" "$NEW_TS" "/opt/node_modules/pkg/helper (deleted)"
out="$(run_rec "$d" "14:00" --apply --unit app-api.service --unit helper-py.service --unit helper-pkg.service --node-bin "$d/bin/node" --log-file "$d/log/audit.jsonl")"
assert_contains "node deleted exe restarted" "unit=app-api.service action=restarted reason=deleted_exe" "$out"
assert_contains "python deleted exe stays up_to_date" "unit=helper-py.service action=up_to_date" "$out"
assert_contains "node_modules helper deleted exe stays up_to_date" "unit=helper-pkg.service action=up_to_date" "$out"
assert_eq "only node deleted exe restarted" "restart app-api.service" "$(cat "$d/calls.log")"
assert_jsonl_valid "deleted_exe jsonl" "$d/log/audit.jsonl" "3"

echo "11. Leading-zero HH:MM (08:09) works without bash octal error"
d="$(make_env octal)"
add_unit_fixture "$d" "worker.service" "active" "1101" "$OLD_TS"
out="$(run_rec "$d" "08:09" --apply --unit worker.service --blackout worker.service=08:08-09:08 --node-bin "$d/bin/node")"
assert_contains "leading-zero blackout defers" "action=deferred_blackout" "$out"

echo "12. Unparseable / trailing-garbage / relative ExecMainStartTimestamp fails closed"
for badts_val in "not-a-timestamp" "2026-12-28 10:00:00 BOGUS" "0" "now"; do
  safe_name="$(printf '%s' "$badts_val" | tr -c 'A-Za-z0-9' '_')"
  d="$(make_env "badts_$safe_name")"
  add_unit_fixture "$d" "app-api.service" "active" "1201" "$badts_val" "/usr/bin/node"
  rc=0
  out="$(run_rec "$d" "14:00" --apply --unit app-api.service --node-bin "$d/bin/node")" || rc=$?
  assert_eq "bad timestamp '$badts_val' exits 1" "1" "$rc"
  assert_contains "bad timestamp '$badts_val' reason" "reason=unparseable_start_timestamp" "$out"
  assert_eq "no restart on bad timestamp '$badts_val'" "" "$(cat "$d/calls.log")"
done

echo "13. Invalid inputs fail closed (exit 64)"
d="$(make_env invalid)"
add_unit_fixture "$d" "app-api.service" "active" "1301" "$OLD_TS"
expect_usage_fail() {
  local label="$1"
  shift
  local rc=0
  run_rec "$d" "14:00" "$@" >/dev/null 2>&1 || rc=$?
  assert_eq "$label exits 64" "64" "$rc"
}

expect_usage_fail "missing unit" --node-bin "$d/bin/node"
expect_usage_fail "unit with space" --unit "app api.service" --node-bin "$d/bin/node"
expect_usage_fail "unit with semicolon" --unit "app;id.service" --node-bin "$d/bin/node"
expect_usage_fail "unit starting with dash" --unit "-bad.service" --node-bin "$d/bin/node"
expect_usage_fail "unit with dotdot" --unit "a..b.service" --node-bin "$d/bin/node"
expect_usage_fail "unit without .service" --unit "app-api" --node-bin "$d/bin/node"
expect_usage_fail "bad blackout hour" --unit app-api.service --blackout "app-api.service=25:00-01:00" --node-bin "$d/bin/node"
expect_usage_fail "bad blackout minute" --unit app-api.service --blackout "app-api.service=23:60-01:00" --node-bin "$d/bin/node"
expect_usage_fail "zero-width blackout" --unit app-api.service --blackout "app-api.service=02:00-02:00" --node-bin "$d/bin/node"
expect_usage_fail "malformed blackout" --unit app-api.service --blackout "app-api.service=bad" --node-bin "$d/bin/node"
expect_usage_fail "non-numeric timeout" --unit app-api.service --health-timeout-sec abc --node-bin "$d/bin/node"
expect_usage_fail "zero timeout" --unit app-api.service --health-timeout-sec 0 --node-bin "$d/bin/node"
expect_usage_fail "missing node binary" --unit app-api.service --node-bin "$d/no-such-node"
expect_usage_fail "invalid health scheme" --unit app-api.service --health "app-api.service=ftp://127.0.0.1/health" --node-bin "$d/bin/node"
expect_usage_fail "health URL with shell metachar" --unit app-api.service --health 'app-api.service=http://127.0.0.1:8080/h;id' --node-bin "$d/bin/node"
expect_usage_fail "mutually exclusive dry-run and apply" --dry-run --apply --unit app-api.service --node-bin "$d/bin/node"
expect_usage_fail "unknown flag" --bogus --unit app-api.service --node-bin "$d/bin/node"
expect_usage_fail "duplicate unit" --unit app-api.service --unit app-api.service --node-bin "$d/bin/node"

ln -sf /dev/null "$d/log/link.jsonl"
expect_usage_fail "symlinked log-file" --unit app-api.service --node-bin "$d/bin/node" --log-file "$d/log/link.jsonl"

ln -s "$d/log" "$d/log_link"
expect_usage_fail "symlinked log-file parent dir" --unit app-api.service --node-bin "$d/bin/node" --log-file "$d/log_link/audit.jsonl"

rc=0
env -i PATH="$d/bin:/usr/bin:/bin" MOCK_UNITS="$d/units" BROKKR_NOW_HHMM="24:00" \
  bash "$RECONCILE" --unit app-api.service --node-bin "$d/bin/node" >/dev/null 2>&1 || rc=$?
assert_eq "invalid BROKKR_NOW_HHMM exits 64" "64" "$rc"

# Unwritable log-file must fail closed before systemctl restart is called.
d="$(make_env unwritable_log)"
add_unit_fixture "$d" "app-api.service" "active" "1302" "$OLD_TS"
touch "$d/log/readonly.jsonl"
chmod 0444 "$d/log/readonly.jsonl"
rc=0
run_rec "$d" "14:00" --apply --unit app-api.service --node-bin "$d/bin/node" --log-file "$d/log/readonly.jsonl" >/dev/null 2>&1 || rc=$?
assert_eq "unwritable log-file exits 1" "1" "$rc"
assert_eq "no restart when log-file unwritable" "" "$(cat "$d/calls.log")"
chmod 0644 "$d/log/readonly.jsonl"

# Missing curl when --health is configured fails closed in preflight.
d="$(make_env no_curl)"
rm -f "$d/bin/curl"
add_unit_fixture "$d" "app-api.service" "active" "1303" "$OLD_TS"
rc=0
err_out="$(env -i PATH="$d/bin" MOCK_UNITS="$d/units" BROKKR_PROC_ROOT="$d/proc" BROKKR_NOW_HHMM="14:00" BROKKR_SLEEP_CMD="$d/bin/sleep" \
  /bin/bash "$RECONCILE" --unit app-api.service --health "app-api.service=http://127.0.0.1:8080/health" --node-bin "$d/bin/node" 2>&1)" || rc=$?
assert_eq "missing curl with --health exits 64" "64" "$rc"
assert_contains "missing curl error message" "curl command not found" "$err_out"

echo "14. Environment defaults (BROKKR_RECONCILE_UNITS/BLACKOUTS/HEALTH/MODE) work cleanly"
d="$(make_env env_defaults)"
add_unit_fixture "$d" "memory-store.service" "active" "1401" "$OLD_TS"
add_unit_fixture "$d" "worker.service" "active" "1402" "$OLD_TS"
out="$(env -i \
  PATH="$d/bin:/usr/bin:/bin" \
  MOCK_CALLS="$d/calls.log" \
  MOCK_UNITS="$d/units" \
  MOCK_CURL_RULES="$d/curl_rules" \
  MOCK_CURL_COUNTS="$d/curl_counts" \
  BROKKR_PROC_ROOT="$d/proc" \
  BROKKR_NOW_HHMM="14:30" \
  BROKKR_SLEEP_CMD="$d/bin/sleep" \
  BROKKR_RECONCILE_MODE="apply" \
  BROKKR_RECONCILE_UNITS="memory-store.service worker.service" \
  BROKKR_RECONCILE_BLACKOUTS="worker.service=14:00-15:00" \
  BROKKR_RECONCILE_HEALTH="memory-store.service=http://127.0.0.1:8080/health" \
  BROKKR_RECONCILE_NODE_BIN="$d/bin/node" \
  BROKKR_RECONCILE_LOG_FILE="$d/log/audit.jsonl" \
  bash "$RECONCILE")"
assert_contains "env default memory-store restarted" "unit=memory-store.service action=restarted" "$out"
assert_contains "env default worker deferred" "unit=worker.service action=deferred_blackout" "$out"
assert_jsonl_valid "env default jsonl" "$d/log/audit.jsonl" "2"

echo "15. --help exits 0"
rc=0
help_out="$(bash "$RECONCILE" --help)" || rc=$?
assert_eq "--help exits 0" "0" "$rc"
assert_contains "--help mentions --dry-run" "--dry-run" "$help_out"

echo "16. Sub-hour UTC timestamp delta under non-UTC TZ (Europe/Stockholm, America/New_York) and TZ=UTC on systemctl show"
for tz_name in "Europe/Stockholm" "America/New_York"; do
  d="$(make_env "tz_stale_${tz_name//\//_}")"
  TZ=UTC touch -t "202612281001.00" "$d/bin/node"
  add_unit_fixture "$d" "app-api.service" "active" "1601" "Mon 2026-12-28 10:00:00 UTC"
  out="$(env -i \
    PATH="$d/bin:/usr/bin:/bin" \
    TZ="$tz_name" \
    MOCK_CALLS="$d/calls.log" \
    MOCK_UNITS="$d/units" \
    MOCK_LOG_SHOW_TZ=1 \
    BROKKR_PROC_ROOT="$d/proc" \
    BROKKR_NOW_HHMM="14:00" \
    BROKKR_SLEEP_CMD="$d/bin/sleep" \
    bash "$RECONCILE" --apply --unit app-api.service --node-bin "$d/bin/node")"
  assert_contains "$tz_name +60s marks stale" "action=restarted reason=newer_node_binary" "$out"
  assert_contains "$tz_name show runs with TZ=UTC" "show_tz=UTC unit=app-api.service" "$(cat "$d/calls.log")"

  d="$(make_env "tz_fresh_${tz_name//\//_}")"
  TZ=UTC touch -t "202612280959.00" "$d/bin/node"
  add_unit_fixture "$d" "app-api.service" "active" "1602" "Mon 2026-12-28 10:00:00 UTC"
  out="$(env -i \
    PATH="$d/bin:/usr/bin:/bin" \
    TZ="$tz_name" \
    MOCK_CALLS="$d/calls.log" \
    MOCK_UNITS="$d/units" \
    BROKKR_PROC_ROOT="$d/proc" \
    BROKKR_NOW_HHMM="14:00" \
    BROKKR_SLEEP_CMD="$d/bin/sleep" \
    bash "$RECONCILE" --apply --unit app-api.service --node-bin "$d/bin/node")"
  assert_contains "$tz_name -60s stays up_to_date" "action=up_to_date" "$out"
done

echo "17. GMT, ISO-Z, and numeric offset timestamps parse accurately"
for ts_fmt in "Mon 2026-12-28 10:00:00 GMT" "2026-12-28T10:00:00Z" "2026-12-28 11:00:00 +0100"; do
  safe_name="$(printf '%s' "$ts_fmt" | tr -c 'A-Za-z0-9' '_')"
  d="$(make_env "tsfmt_$safe_name")"
  TZ=UTC touch -t "202612281001.00" "$d/bin/node"
  add_unit_fixture "$d" "app-api.service" "active" "1701" "$ts_fmt"
  out="$(run_rec "$d" "14:00" --apply --unit app-api.service --node-bin "$d/bin/node")"
  assert_contains "timestamp '$ts_fmt' +60s restarts" "action=restarted reason=newer_node_binary" "$out"
done

echo "18. systemctl is-active error (empty stdout) and missing ActiveState= fail closed"
d="$(make_env is_active_err)"
add_unit_fixture "$d" "app-api.service" "active" "1801" "$OLD_TS"
printf 'IS_ACTIVE_ERROR=1\n' >>"$d/units/app-api.service.env"
rc=0
out="$(run_rec "$d" "14:00" --apply --unit app-api.service --node-bin "$d/bin/node")" || rc=$?
assert_eq "is-active error exits 1" "1" "$rc"
assert_contains "is-active error reason" "action=failed reason=systemctl_is_active_failed" "$out"
assert_eq "no restart on is-active error" "" "$(cat "$d/calls.log")"

d="$(make_env missing_active_state)"
add_unit_fixture "$d" "app-api.service" "active" "1802" "$OLD_TS"
printf 'OMIT_ACTIVE_STATE=1\n' >>"$d/units/app-api.service.env"
rc=0
out="$(run_rec "$d" "14:00" --apply --unit app-api.service --node-bin "$d/bin/node")" || rc=$?
assert_eq "missing ActiveState exits 1" "1" "$rc"
assert_contains "missing ActiveState reason" "action=failed reason=missing_active_state" "$out"
assert_eq "no restart on missing ActiveState" "" "$(cat "$d/calls.log")"

echo "19. Unreadable /proc/<pid>/exe symlink fails closed"
d="$(make_env unreadable_exe)"
add_unit_fixture "$d" "app-api.service" "active" "1901" "$OLD_TS" "/usr/bin/node"
cat >"$d/bin/readlink" <<'EOF'
#!/usr/bin/env bash
exit 1
EOF
chmod +x "$d/bin/readlink"
rc=0
out="$(run_rec "$d" "14:00" --apply --unit app-api.service --node-bin "$d/bin/node")" || rc=$?
assert_eq "unreadable proc exe exits 1" "1" "$rc"
assert_contains "unreadable proc exe reason" "action=failed reason=unreadable_proc_exe" "$out"
assert_eq "no restart on unreadable proc exe" "" "$(cat "$d/calls.log")"

echo
echo "Summary: $PASS passed, $FAIL failed"
[[ "$FAIL" -eq 0 ]]
