#!/usr/bin/env bash
# Brokkr · bounded Node.js service reconciler (BROKKR-198, Track 1B).
#
# Restarts active systemd services running stale Node.js binaries after an
# unattended `nodejs` upgrade, one unit at a time, with optional per-unit
# blackout windows and HTTP health checks.
#
# Safety invariants (fail-closed):
#   - Default mode is --dry-run (read-only, zero mutations). Explicit --apply
#     is required to call `systemctl restart`.
#   - Inactive/stopped/failed units are NEVER started or restarted.
#   - Staleness is detected via either:
#       (a) ${BROKKR_PROC_ROOT:-/proc}/<MainPID>/exe ending in " (deleted)"
#           and referencing "node", OR
#       (b) the resolved node binary mtime being strictly newer than the
#           unit's ExecMainStartTimestamp.
#   - Per-unit blackout windows (local HH:MM-HH:MM, including midnight-crossing
#     windows such as 23:30-01:00) defer restarts without aborting other units.
#   - Under --apply, restarts are strictly serial: after each restart, the
#     unit must be active and (if configured) pass its HTTP health check within
#     --health-timeout-sec. Any failure stops immediately and exits 1 without
#     restarting remaining units.
#   - Runs under bash 3.2 and 5+: no associative arrays, mapfile, ${x,,},
#     namerefs, or wait -n.
#
# Exit codes:
#   0  Success (including dry-run, up-to-date, skipped_inactive, deferred_blackout)
#   1  Runtime failure (restart/active/health failure, unreadable metadata, log write error)
#   64 Usage or configuration validation error
set -euo pipefail
export LC_ALL=C

PROG="brokkr node-service-reconcile"

die_usage() { echo "$PROG: $*" >&2; exit 64; }
fatal() { echo "$PROG: $*" >&2; exit 1; }

usage_text() {
  cat <<'EOF'
usage: node-service-reconcile.sh [options]

Bounded, ordered, health-checked Node.js service reconciler.
Defaults to --dry-run (read-only); pass --apply to restart stale active units.

Options:
  --unit <unit>                Systemd .service unit to evaluate (repeatable, ordered)
  --blackout <unit=HH:MM-HH:MM>
                               Local time blackout window for <unit> (repeatable;
                               supports midnight-crossing windows like 23:30-01:00)
  --health <unit=url>          Optional HTTP(S) health URL checked with curl after
                               restarting <unit> (repeatable)
  --health-timeout-sec <N>     Seconds to poll health URL at 1s intervals (default: 15)
  --node-bin <path>            Path to node binary (default: resolved `command -v node`)
  --log-file <path>            Append one JSONL audit record per evaluated unit
  --dry-run                    Read-only mode; never call systemctl restart (default)
  --apply                      Restart stale active units one at a time
  -h, --help                   Show this help text and exit

Environment defaults:
  BROKKR_RECONCILE_MODE                dry-run | apply (default: dry-run)
  BROKKR_RECONCILE_UNITS               Space-separated .service unit list
  BROKKR_RECONCILE_BLACKOUTS           Space-separated unit=HH:MM-HH:MM entries
  BROKKR_RECONCILE_HEALTH              Space-separated unit=url entries
  BROKKR_RECONCILE_HEALTH_TIMEOUT_SEC  Positive integer seconds (default: 15)
  BROKKR_RECONCILE_NODE_BIN            Absolute path to node binary
  BROKKR_RECONCILE_LOG_FILE            Absolute path to JSONL audit log

Testability hooks:
  BROKKR_NOW_HHMM              Override current local HH:MM
  BROKKR_PROC_ROOT             Override /proc root
  BROKKR_SLEEP_CMD             Override sleep command
EOF
}

# --- validation patterns -------------------------------------------------------------------------
UNIT_RE='^[A-Za-z0-9@_][A-Za-z0-9@._-]*\.service$'
HHMM_RE='^[0-9][0-9]:[0-9][0-9]$'
RANGE_RE='^[0-9][0-9]:[0-9][0-9]-[0-9][0-9]:[0-9][0-9]$'
UINT_RE='^[0-9]+$'
POS_INT_RE='^[1-9][0-9]*$'
URL_RE='^https?://[][A-Za-z0-9._:-]+(/[A-Za-z0-9._~:@+=/%?&-]*)?$'

validate_url() {
  local url=$1 rest authority
  case "$url" in
    http://*) rest=${url#http://} ;;
    https://*) rest=${url#https://} ;;
    *) die_usage "invalid health URL '$url' (expected http:// or https:// URL)" ;;
  esac
  authority=${rest%%/*}
  [ -n "$authority" ] || die_usage "invalid health URL '$url' (missing host)"
  case "$authority" in
    -*|.*|:*|\]*) die_usage "invalid health URL '$url' (invalid host)" ;;
  esac
  [[ "$url" =~ $URL_RE ]] || die_usage "invalid health URL '$url' (expected http:// or https:// URL without unsafe characters)"
}

validate_unit() {
  local unit=$1 label=$2
  [ -n "$unit" ] || die_usage "$label must not be empty"
  [[ "$unit" != *..* ]] || die_usage "invalid $label '$unit' (must not contain '..')"
  [[ "$unit" =~ $UNIT_RE ]] || die_usage "invalid $label '$unit' (expected safe .service unit name)"
}

validate_path() {
  local path=$1 label=$2
  case "$path" in
    /*) ;;
    *) die_usage "$label must be an absolute path" ;;
  esac
  case "$path" in
    *[[:cntrl:]]*|*' '*|*$'\t'*) die_usage "$label must not contain whitespace or control characters" ;;
    *//*|*/./*|*/../*|*/.|*/..) die_usage "$label must not contain empty, '.' or '..' components" ;;
  esac
}

parse_hhmm_to_min() {
  local val=$1 label=$2 hh mm
  [[ "$val" =~ $HHMM_RE ]] || die_usage "invalid $label '$val' (expected HH:MM)"
  hh=$((10#${val%:*}))
  mm=$((10#${val#*:}))
  if [ "$hh" -gt 23 ] || [ "$mm" -gt 59 ]; then
    die_usage "invalid $label '$val' (hour 00-23, minute 00-59)"
  fi
  printf '%s' $((hh * 60 + mm))
}

# --- state collected from env / CLI --------------------------------------------------------------
MODE=${BROKKR_RECONCILE_MODE:-dry-run}
case "$MODE" in
  dry-run|apply) ;;
  *) die_usage "invalid BROKKR_RECONCILE_MODE '$MODE' (expected dry-run or apply)" ;;
esac

CLI_MODE_SET=0
CLI_DRY_RUN=0
CLI_APPLY=0

UNITS=()
CLI_UNITS=0
BLACKOUT_UNITS=()
BLACKOUT_RANGES=()
BLACKOUT_STARTS=()
BLACKOUT_ENDS=()
CLI_BLACKOUTS=0
HEALTH_UNITS=()
HEALTH_URLS=()
CLI_HEALTH=0

HEALTH_TIMEOUT_RAW=${BROKKR_RECONCILE_HEALTH_TIMEOUT_SEC:-15}
NODE_BIN=${BROKKR_RECONCILE_NODE_BIN:-}
LOG_FILE=${BROKKR_RECONCILE_LOG_FILE:-}
PROC_ROOT=${BROKKR_PROC_ROOT:-/proc}
SLEEP_CMD=${BROKKR_SLEEP_CMD:-sleep}

add_unit() {
  local unit=$1 i=0
  validate_unit "$unit" "unit"
  while [ "$i" -lt "${#UNITS[@]}" ]; do
    if [ "${UNITS[$i]}" = "$unit" ]; then
      die_usage "duplicate unit '$unit'"
    fi
    i=$((i + 1))
  done
  UNITS[${#UNITS[@]}]=$unit
}

add_blackout() {
  local spec=$1 unit range start_s end_s start_min end_min
  case "$spec" in
    *=*) ;;
    *) die_usage "invalid blackout '$spec' (expected unit=HH:MM-HH:MM)" ;;
  esac
  unit=${spec%%=*}
  range=${spec#*=}
  validate_unit "$unit" "blackout unit"
  [[ "$range" =~ $RANGE_RE ]] || die_usage "invalid blackout window '$spec' (expected unit=HH:MM-HH:MM)"
  start_s=${range%-*}
  end_s=${range#*-}
  start_min=$(parse_hhmm_to_min "$start_s" "blackout start")
  end_min=$(parse_hhmm_to_min "$end_s" "blackout end")
  if [ "$start_min" -eq "$end_min" ]; then
    die_usage "invalid blackout window '$spec' (start and end must differ)"
  fi
  BLACKOUT_UNITS[${#BLACKOUT_UNITS[@]}]=$unit
  BLACKOUT_RANGES[${#BLACKOUT_RANGES[@]}]=$range
  BLACKOUT_STARTS[${#BLACKOUT_STARTS[@]}]=$start_min
  BLACKOUT_ENDS[${#BLACKOUT_ENDS[@]}]=$end_min
}

add_health() {
  local spec=$1 unit url i
  case "$spec" in
    *=*) ;;
    *) die_usage "invalid health mapping '$spec' (expected unit=url)" ;;
  esac
  unit=${spec%%=*}
  url=${spec#*=}
  validate_unit "$unit" "health unit"
  validate_url "$url"
  i=0
  while [ "$i" -lt "${#HEALTH_UNITS[@]}" ]; do
    if [ "${HEALTH_UNITS[$i]}" = "$unit" ]; then
      die_usage "duplicate health mapping for unit '$unit'"
    fi
    i=$((i + 1))
  done
  HEALTH_UNITS[${#HEALTH_UNITS[@]}]=$unit
  HEALTH_URLS[${#HEALTH_URLS[@]}]=$url
}

# --- argument parsing ----------------------------------------------------------------------------
require_arg() {
  local opt=$1 count=$2
  [ "$count" -ge 2 ] || die_usage "option $opt requires a value"
}

while [ "$#" -gt 0 ]; do
  case "$1" in
    --unit)
      require_arg "$1" "$#"
      CLI_UNITS=1
      add_unit "$2"
      shift 2
      ;;
    --unit=*)
      CLI_UNITS=1
      add_unit "${1#*=}"
      shift
      ;;
    --blackout)
      require_arg "$1" "$#"
      CLI_BLACKOUTS=1
      add_blackout "$2"
      shift 2
      ;;
    --blackout=*)
      CLI_BLACKOUTS=1
      add_blackout "${1#*=}"
      shift
      ;;
    --health)
      require_arg "$1" "$#"
      CLI_HEALTH=1
      add_health "$2"
      shift 2
      ;;
    --health=*)
      CLI_HEALTH=1
      add_health "${1#*=}"
      shift
      ;;
    --health-timeout-sec)
      require_arg "$1" "$#"
      HEALTH_TIMEOUT_RAW=$2
      shift 2
      ;;
    --health-timeout-sec=*)
      HEALTH_TIMEOUT_RAW=${1#*=}
      shift
      ;;
    --node-bin)
      require_arg "$1" "$#"
      NODE_BIN=$2
      shift 2
      ;;
    --node-bin=*)
      NODE_BIN=${1#*=}
      shift
      ;;
    --log-file)
      require_arg "$1" "$#"
      LOG_FILE=$2
      shift 2
      ;;
    --log-file=*)
      LOG_FILE=${1#*=}
      shift
      ;;
    --dry-run)
      CLI_MODE_SET=1
      CLI_DRY_RUN=1
      shift
      ;;
    --apply)
      CLI_MODE_SET=1
      CLI_APPLY=1
      shift
      ;;
    -h|--help)
      usage_text
      exit 0
      ;;
    *)
      die_usage "unknown option '$1' (use --help)"
      ;;
  esac
done

if [ "$CLI_DRY_RUN" -eq 1 ] && [ "$CLI_APPLY" -eq 1 ]; then
  die_usage "--dry-run and --apply are mutually exclusive"
fi
if [ "$CLI_MODE_SET" -eq 1 ]; then
  if [ "$CLI_APPLY" -eq 1 ]; then MODE=apply; else MODE=dry-run; fi
fi

# Populate list defaults from environment when the matching CLI flag was not supplied.
if [ "$CLI_UNITS" -eq 0 ] && [ -n "${BROKKR_RECONCILE_UNITS:-}" ]; then
  case "$BROKKR_RECONCILE_UNITS" in
    *[!A-Za-z0-9@._\ -]*) die_usage "invalid BROKKR_RECONCILE_UNITS (space-separated .service unit names)" ;;
  esac
  for word in $BROKKR_RECONCILE_UNITS; do
    add_unit "$word"
  done
fi

if [ "$CLI_BLACKOUTS" -eq 0 ] && [ -n "${BROKKR_RECONCILE_BLACKOUTS:-}" ]; then
  case "$BROKKR_RECONCILE_BLACKOUTS" in
    *[!A-Za-z0-9@._=:\ -]*) die_usage "invalid BROKKR_RECONCILE_BLACKOUTS (space-separated unit=HH:MM-HH:MM entries)" ;;
  esac
  for word in $BROKKR_RECONCILE_BLACKOUTS; do
    add_blackout "$word"
  done
fi

if [ "$CLI_HEALTH" -eq 0 ] && [ -n "${BROKKR_RECONCILE_HEALTH:-}" ]; then
  health_rest=$BROKKR_RECONCILE_HEALTH
  while [ -n "$health_rest" ]; do
    case "$health_rest" in
      ' '*) health_rest=${health_rest# }; continue ;;
      *' '*) word=${health_rest%% *}; health_rest=${health_rest#* } ;;
      *) word=$health_rest; health_rest='' ;;
    esac
    add_health "$word"
  done
fi

# --- finalize & validate runtime config ----------------------------------------------------------
[ "${#UNITS[@]}" -gt 0 ] || die_usage "no units specified (use --unit <unit> or BROKKR_RECONCILE_UNITS)"

[[ "$HEALTH_TIMEOUT_RAW" =~ $UINT_RE ]] || die_usage "invalid --health-timeout-sec '$HEALTH_TIMEOUT_RAW' (expected integer 1-3600)"
HEALTH_TIMEOUT_SEC=$((10#$HEALTH_TIMEOUT_RAW))
if [ "$HEALTH_TIMEOUT_SEC" -lt 1 ] || [ "$HEALTH_TIMEOUT_SEC" -gt 3600 ]; then
  die_usage "invalid --health-timeout-sec '$HEALTH_TIMEOUT_RAW' (expected integer 1-3600)"
fi

if [ -z "$NODE_BIN" ]; then
  NODE_BIN=$(command -v node 2>/dev/null || true)
fi
[ -n "$NODE_BIN" ] || die_usage "node binary not found (install node or pass --node-bin <path>)"
validate_path "$NODE_BIN" "--node-bin"
if [ ! -f "$NODE_BIN" ] || [ ! -x "$NODE_BIN" ]; then
  die_usage "node binary '$NODE_BIN' does not exist or is not executable"
fi

validate_path "$PROC_ROOT" "BROKKR_PROC_ROOT"

command -v systemctl >/dev/null 2>&1 || die_usage "systemctl command not found"
if [ "${#HEALTH_UNITS[@]}" -gt 0 ]; then
  command -v curl >/dev/null 2>&1 || die_usage "curl command not found (required when --health is configured)"
fi

if [ -n "$LOG_FILE" ]; then
  validate_path "$LOG_FILE" "--log-file"
  LOG_DIR=$(dirname "$LOG_FILE")
  if [ -L "$LOG_DIR" ]; then
    die_usage "--log-file parent directory '$LOG_DIR' must not be a symlink"
  fi
  if [ -e "$LOG_DIR" ] && [ ! -d "$LOG_DIR" ]; then
    die_usage "--log-file parent path '$LOG_DIR' is not a directory"
  fi
  if [ ! -d "$LOG_DIR" ]; then
    mkdir -p "$LOG_DIR" || fatal "cannot create log directory '$LOG_DIR'"
  fi
  if [ -L "$LOG_DIR" ] || [ ! -d "$LOG_DIR" ]; then
    die_usage "--log-file parent directory '$LOG_DIR' is invalid"
  fi
  if [ -L "$LOG_FILE" ] || { [ -e "$LOG_FILE" ] && [ ! -f "$LOG_FILE" ]; }; then
    die_usage "--log-file '$LOG_FILE' must be a regular non-symlink file"
  fi
  if ! : >>"$LOG_FILE" 2>/dev/null; then
    fatal "log file '$LOG_FILE' is not writable"
  fi
fi

[ -n "$SLEEP_CMD" ] || die_usage "BROKKR_SLEEP_CMD must not be empty"
command -v "$SLEEP_CMD" >/dev/null 2>&1 || die_usage "sleep command '$SLEEP_CMD' not found"

if [ -n "${BROKKR_NOW_HHMM+set}" ]; then
  NOW_HHMM=$BROKKR_NOW_HHMM
  NOW_MIN=$(parse_hhmm_to_min "$NOW_HHMM" "BROKKR_NOW_HHMM")
else
  NOW_HHMM=$(date +%H:%M)
  NOW_MIN=$(parse_hhmm_to_min "$NOW_HHMM" "current local time")
fi

# --- helpers -------------------------------------------------------------------------------------
JSTR=
json_str() {
  local s=$1 out='' c i=0 n code
  case "$s" in
    *[!A-Za-z0-9\ ._:@/+,\;=\(\)-]*) ;;
    *) JSTR="\"$s\""; return 0 ;;
  esac
  n=${#s}
  while [ "$i" -lt "$n" ]; do
    c=${s:i:1}
    case "$c" in
      \\) out="$out\\\\" ;;
      '"') out="$out\\\"" ;;
      [[:cntrl:]])
        code=$(printf '%d' "'$c")
        out="$out$(printf '\\u%04x' "$code")" ;;
      *) out="$out$c" ;;
    esac
    i=$((i + 1))
  done
  JSTR="\"$out\""
}

file_mtime_epoch() {
  local path=$1 val
  # Follow symlinks (-L) so alternatives symlinks report the real binary's mtime.
  val=$(stat -L -c %Y "$path" 2>/dev/null || stat -L -f %m "$path" 2>/dev/null || true)
  [[ "$val" =~ $UINT_RE ]] || return 1
  printf '%s' "$((10#$val))"
}

NODE_MTIME=$(file_mtime_epoch "$NODE_BIN") || fatal "cannot stat node binary '$NODE_BIN'"

TS_UTC_RE='^[0-9]{4}-[0-9]{2}-[0-9]{2} [0-9]{2}:[0-9]{2}:[0-9]{2} (UTC|GMT)$'
TS_ISOZ_RE='^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$'
TS_OFFSET_RE='^[0-9]{4}-[0-9]{2}-[0-9]{2} [0-9]{2}:[0-9]{2}:[0-9]{2} [+-][0-9]{4}$'
TS_BARE_RE='^[0-9]{4}-[0-9]{2}-[0-9]{2} [0-9]{2}:[0-9]{2}:[0-9]{2}$'

parse_timestamp_epoch() {
  local raw=$1 cleaned tz epoch=''
  # Guard against empty strings (GNU `date -d ""` evaluates to midnight today).
  [ -n "$raw" ] || return 1
  case "$raw" in
    n/a|N/A|null|-) return 1 ;;
  esac

  cleaned=$(printf '%s' "$raw" | sed -E 's/^(Mon|Tue|Wed|Thu|Fri|Sat|Sun)[[:space:]]+//')

  # Strictly anchor format before calling date so neither GNU nor BSD date
  # accepts relative strings ("0", "now") or trailing garbage.
  if [[ "$cleaned" =~ $TS_UTC_RE ]]; then
    tz=${BASH_REMATCH[1]}
    epoch=$(date -u -d "$cleaned" +%s 2>/dev/null || true)
    if ! [[ "$epoch" =~ $UINT_RE ]]; then
      epoch=$(date -u -j -f "%Y-%m-%d %H:%M:%S ${tz}" "$cleaned" +%s 2>/dev/null || true)
    fi
  elif [[ "$cleaned" =~ $TS_ISOZ_RE ]]; then
    epoch=$(date -u -d "$cleaned" +%s 2>/dev/null || true)
    if ! [[ "$epoch" =~ $UINT_RE ]]; then
      epoch=$(date -u -j -f '%Y-%m-%dT%H:%M:%SZ' "$cleaned" +%s 2>/dev/null || true)
    fi
  elif [[ "$cleaned" =~ $TS_OFFSET_RE ]]; then
    epoch=$(date -d "$cleaned" +%s 2>/dev/null || true)
    if ! [[ "$epoch" =~ $UINT_RE ]]; then
      epoch=$(date -j -f '%Y-%m-%d %H:%M:%S %z' "$cleaned" +%s 2>/dev/null || true)
    fi
  elif [[ "$cleaned" =~ $TS_BARE_RE ]]; then
    epoch=$(date -d "$cleaned" +%s 2>/dev/null || true)
    if ! [[ "$epoch" =~ $UINT_RE ]]; then
      epoch=$(date -j -f '%Y-%m-%d %H:%M:%S' "$cleaned" +%s 2>/dev/null || true)
    fi
  else
    return 1
  fi

  if [[ "$epoch" =~ $UINT_RE ]]; then
    printf '%s' "$((10#$epoch))"
    return 0
  fi
  return 1
}

matching_blackout_for_unit() { # unit -> prints matching HH:MM-HH:MM and returns 0, else returns 1
  local unit=$1 i=0 start_min end_min
  while [ "$i" -lt "${#BLACKOUT_UNITS[@]}" ]; do
    if [ "${BLACKOUT_UNITS[$i]}" = "$unit" ]; then
      start_min=${BLACKOUT_STARTS[$i]}
      end_min=${BLACKOUT_ENDS[$i]}
      if [ "$start_min" -lt "$end_min" ]; then
        if [ "$NOW_MIN" -ge "$start_min" ] && [ "$NOW_MIN" -lt "$end_min" ]; then
          printf '%s' "${BLACKOUT_RANGES[$i]}"
          return 0
        fi
      else
        # Midnight-crossing window (e.g. 23:30-01:00)
        if [ "$NOW_MIN" -ge "$start_min" ] || [ "$NOW_MIN" -lt "$end_min" ]; then
          printf '%s' "${BLACKOUT_RANGES[$i]}"
          return 0
        fi
      fi
    fi
    i=$((i + 1))
  done
  return 1
}

health_url_for_unit() { # unit -> prints URL and returns 0, else returns 1
  local unit=$1 i=0
  while [ "$i" -lt "${#HEALTH_UNITS[@]}" ]; do
    if [ "${HEALTH_UNITS[$i]}" = "$unit" ]; then
      printf '%s' "${HEALTH_URLS[$i]}"
      return 0
    fi
    i=$((i + 1))
  done
  return 1
}

emit_event() { # unit action reason main_pid_json start_epoch_json health_url blackout
  local unit=$1 action=$2 reason=$3 pid_json=$4 start_json=$5 health_url=$6 blackout=$7
  local ts j_mode j_unit j_action j_reason j_now j_health j_blackout line log_dir

  echo "$PROG: unit=$unit action=$action reason=$reason mode=$MODE"

  [ -n "$LOG_FILE" ] || return 0
  log_dir=$(dirname "$LOG_FILE")
  if [ -L "$log_dir" ] || [ ! -d "$log_dir" ]; then
    fatal "log file parent directory '$log_dir' is invalid"
  fi
  if [ -L "$LOG_FILE" ] || { [ -e "$LOG_FILE" ] && [ ! -f "$LOG_FILE" ]; }; then
    fatal "log file '$LOG_FILE' is not a regular non-symlink file"
  fi

  ts=$(date -u +%Y-%m-%dT%H:%M:%SZ)
  json_str "$MODE"; j_mode=$JSTR
  json_str "$unit"; j_unit=$JSTR
  json_str "$action"; j_action=$JSTR
  json_str "$reason"; j_reason=$JSTR
  json_str "$NOW_HHMM"; j_now=$JSTR
  json_str "$health_url"; j_health=$JSTR
  json_str "$blackout"; j_blackout=$JSTR

  line=$(printf '{"ts":"%s","mode":%s,"unit":%s,"action":%s,"reason":%s,"main_pid":%s,"node_mtime":%s,"unit_start_epoch":%s,"now_hhmm":%s,"health_url":%s,"blackout":%s}' \
    "$ts" "$j_mode" "$j_unit" "$j_action" "$j_reason" "$pid_json" "$NODE_MTIME" "$start_json" "$j_now" "$j_health" "$j_blackout")
  printf '%s\n' "$line" >>"$LOG_FILE" || fatal "cannot append to log file '$LOG_FILE'"
}

wait_for_health() { # url
  local url=$1 attempt=0
  while :; do
    if curl -fsSg --max-time 5 "$url" >/dev/null 2>&1; then
      return 0
    fi
    attempt=$((attempt + 1))
    if [ "$attempt" -ge "$HEALTH_TIMEOUT_SEC" ]; then
      return 1
    fi
    "$SLEEP_CMD" 1
  done
}

# --- main reconciliation loop --------------------------------------------------------------------
reconcile_unit() {
  local unit=$1 health_url='' is_active_out='' is_active_rc=0 show_out=''
  local active_state='' main_pid='' start_ts='' pid_json=null start_json=null
  local exe_link='' exe_target='' exe_path='' exe_base='' stale=0 stale_reason='' blackout=''

  if [ -z "${BROKKR_NOW_HHMM+set}" ]; then
    NOW_HHMM=$(date +%H:%M)
    NOW_MIN=$(parse_hhmm_to_min "$NOW_HHMM" "current local time")
  fi

  health_url=$(health_url_for_unit "$unit" || true)

  is_active_out=$(systemctl is-active "$unit" 2>/dev/null) || is_active_rc=$?
  is_active_out=$(printf '%s' "$is_active_out" | tr -d '[:space:]')
  if [ -z "$is_active_out" ]; then
    emit_event "$unit" "failed" "systemctl_is_active_failed" "$pid_json" "$start_json" "$health_url" ""
    return 1
  fi
  if [ "$is_active_out" != "active" ] || [ "$is_active_rc" -ne 0 ]; then
    if [ "$is_active_out" = "inactive" ]; then
      emit_event "$unit" "skipped_inactive" "inactive" "$pid_json" "$start_json" "$health_url" ""
    else
      emit_event "$unit" "skipped_inactive" "state_${is_active_out}" "$pid_json" "$start_json" "$health_url" ""
    fi
    return 0
  fi

  if ! show_out=$(TZ=UTC systemctl show -p ActiveState -p MainPID -p ExecMainStartTimestamp "$unit" 2>/dev/null); then
    emit_event "$unit" "failed" "systemctl_show_failed" "$pid_json" "$start_json" "$health_url" ""
    return 1
  fi

  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in
      ActiveState=*) active_state=${line#ActiveState=} ;;
      MainPID=*) main_pid=${line#MainPID=} ;;
      ExecMainStartTimestamp=*) start_ts=${line#ExecMainStartTimestamp=} ;;
    esac
  done <<<"$show_out"

  # Re-check ActiveState against races and reject missing ActiveState fail-closed.
  if [ -z "$active_state" ]; then
    emit_event "$unit" "failed" "missing_active_state" "$pid_json" "$start_json" "$health_url" ""
    return 1
  fi
  if [ "$active_state" != "active" ]; then
    emit_event "$unit" "skipped_inactive" "state_${active_state}" "$pid_json" "$start_json" "$health_url" ""
    return 0
  fi

  if [[ "$main_pid" =~ $POS_INT_RE ]]; then
    pid_json=$((10#$main_pid))
    exe_link="${PROC_ROOT}/${pid_json}/exe"
    if [ -L "$exe_link" ]; then
      if ! exe_target=$(readlink "$exe_link" 2>/dev/null); then
        emit_event "$unit" "failed" "unreadable_proc_exe" "$pid_json" "$start_json" "$health_url" ""
        return 1
      fi
      case "$exe_target" in
        *" (deleted)")
          exe_path=${exe_target%" (deleted)"}
          exe_base=${exe_path##*/}
          case "$exe_base" in
            node*)
              stale=1
              stale_reason="deleted_exe"
              ;;
          esac
          ;;
      esac
    fi
  fi

  if [ -n "$start_ts" ]; then
    if start_epoch=$(parse_timestamp_epoch "$start_ts"); then
      start_json=$start_epoch
      if [ "$stale" -eq 0 ] && [ "$NODE_MTIME" -gt "$start_epoch" ]; then
        stale=1
        stale_reason="newer_node_binary"
      fi
    elif [ "$stale" -eq 0 ]; then
      emit_event "$unit" "failed" "unparseable_start_timestamp" "$pid_json" "$start_json" "$health_url" ""
      return 1
    fi
  elif [ "$stale" -eq 0 ]; then
    emit_event "$unit" "failed" "missing_start_timestamp" "$pid_json" "$start_json" "$health_url" ""
    return 1
  fi

  if [ "$stale" -eq 0 ]; then
    emit_event "$unit" "up_to_date" "current" "$pid_json" "$start_json" "$health_url" ""
    return 0
  fi

  if blackout=$(matching_blackout_for_unit "$unit"); then
    emit_event "$unit" "deferred_blackout" "$stale_reason" "$pid_json" "$start_json" "$health_url" "$blackout"
    return 0
  fi

  if [ "$MODE" = "dry-run" ]; then
    emit_event "$unit" "would_restart" "$stale_reason" "$pid_json" "$start_json" "$health_url" ""
    return 0
  fi

  if ! systemctl restart "$unit" >/dev/null 2>&1; then
    emit_event "$unit" "failed" "restart_failed" "$pid_json" "$start_json" "$health_url" ""
    return 1
  fi

  if ! systemctl is-active --quiet "$unit" >/dev/null 2>&1; then
    emit_event "$unit" "failed" "not_active_after_restart" "$pid_json" "$start_json" "$health_url" ""
    return 1
  fi

  if [ -n "$health_url" ]; then
    if ! wait_for_health "$health_url"; then
      emit_event "$unit" "failed" "health_check_failed" "$pid_json" "$start_json" "$health_url" ""
      return 1
    fi
  fi

  emit_event "$unit" "restarted" "$stale_reason" "$pid_json" "$start_json" "$health_url" ""
  return 0
}

for unit in "${UNITS[@]}"; do
  if ! reconcile_unit "$unit"; then
    exit 1
  fi
done
