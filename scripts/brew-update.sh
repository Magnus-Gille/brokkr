#!/usr/bin/env bash
# Brokkr · weekly Homebrew maintenance on macOS workstations (BROKKR-192).
#
# Auto-upgrades Homebrew FORMULAE (CLI tools) and reports outdated CASKS (GUI apps)
# for manual upgrade so apps never restart unexpectedly. Writes an atomic mode-0600
# state file to ${BROKKR_STATE_DIR:-${XDG_STATE_HOME:-~/.local/state}/brokkr}/brew-update.json.
#
# Reporting (no personal hostnames or secrets are hardcoded):
#   Optional owner-only env file: ${BROKKR_BREW_ENV:-~/.config/brokkr/brew-update.env}
#   (regular, non-symlink, current-user-owned, no group/other permissions).
#   - BROKKR_BREW_REPORT_HOPS   space-separated SSH targets (e.g. "operator@control-node")
#   - BROKKR_BREW_REPORT_CMD    remote command (default: "/opt/brokkr/scripts/maintenance-report.sh brew")
#   When SSH reporting is not configured or fails, falls back to local notify_telegram_confirmed()
#   (via scripts/lib/notify.sh) if casks need manual upgrade or an error occurred.
#
# Usage:
#   scripts/brew-update.sh [--dry-run]
set -uo pipefail

export PATH="${PATH:-/usr/bin:/bin}:/opt/homebrew/bin:/opt/homebrew/sbin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
export HOMEBREW_NO_AUTO_UPDATE=1
export HOMEBREW_NO_ENV_HINTS=1

SELF_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
# shellcheck source=scripts/lib/private-env.sh
source "$SELF_DIR/lib/private-env.sh"
# shellcheck source=scripts/lib/notify.sh
source "$SELF_DIR/lib/notify.sh"

DRY_RUN=false
while [[ $# -gt 0 ]]; do
  case "$1" in
    --dry-run) DRY_RUN=true; shift ;;
    -h|--help) grep -E '^#( |$)' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "brokkr brew-update: unknown argument: $1" >&2; exit 64 ;;
  esac
done

ENV_FILE="${BROKKR_BREW_ENV:-$HOME/.config/brokkr/brew-update.env}"
if [[ -e "$ENV_FILE" || -L "$ENV_FILE" ]]; then
  if ! brokkr_source_private_env "$ENV_FILE" "brokkr brew-update"; then
    exit 1
  fi
fi

# Validate configuration before running brew or ssh.
STATE_DIR="${BROKKR_STATE_DIR:-${XDG_STATE_HOME:-$HOME/.local/state}/brokkr}"
case "$STATE_DIR" in
  /*) ;;
  *) echo "brokkr brew-update: BROKKR_STATE_DIR must be an absolute path" >&2; exit 64 ;;
esac
STATE_FILE="$STATE_DIR/brew-update.json"

REPORT_CMD="${BROKKR_BREW_REPORT_CMD:-/opt/brokkr/scripts/maintenance-report.sh brew}"
if [[ -z "${REPORT_CMD// /}" ]]; then
  echo "brokkr brew-update: BROKKR_BREW_REPORT_CMD must not be empty" >&2
  exit 64
fi

HOPS=()
hop_re='^([A-Za-z0-9_][A-Za-z0-9._-]*@)?[A-Za-z0-9][A-Za-z0-9._-]*$'
hops_raw="$(printf '%s' "${BROKKR_BREW_REPORT_HOPS:-}" | tr -s '[:space:]' ' ')"
if [[ -n "${hops_raw// /}" ]]; then
  IFS=' ' read -r -a hop_words <<<"$hops_raw"
  for hop_word in "${hop_words[@]}"; do
    [[ -n "$hop_word" ]] || continue
    if [[ "$hop_word" =~ $hop_re ]]; then
      HOPS+=("$hop_word")
    else
      echo "brokkr brew-update: invalid BROKKR_BREW_REPORT_HOPS entry" >&2
      exit 64
    fi
  done
fi

BREW="${BROKKR_BREW_BIN:-}"
if [[ -z "$BREW" ]]; then
  if [[ -x /opt/homebrew/bin/brew ]]; then
    BREW=/opt/homebrew/bin/brew
  else
    BREW="$(command -v brew 2>/dev/null || true)"
  fi
fi
[[ -n "$BREW" && -x "$BREW" ]] || { echo "brokkr brew-update: brew executable not found" >&2; exit 1; }

ts="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
host="$(hostname -s 2>/dev/null || echo unknown)"
clean_host="$(printf '%s' "$host" | tr -cd 'A-Za-z0-9._-')"
[[ -n "$clean_host" ]] || clean_host="unknown"
echo "=== brokkr brew-update $ts ==="

fail=0
upgrade_failed=0
if $DRY_RUN; then
  echo "[dry-run] skipping brew update and brew upgrade"
else
  "$BREW" update </dev/null >/dev/null 2>&1 || { echo "warn: brew update failed" >&2; fail=1; }
fi

if ! formula_list="$("$BREW" outdated --formula --quiet </dev/null 2>/dev/null)"; then
  echo "warn: brew outdated --formula query failed" >&2
  fail=1
  formula_list=""
fi
n_formulae="$(printf '%s\n' "$formula_list" | grep -c '[^[:space:]]' || true)"

if $DRY_RUN; then
  echo "[dry-run] $n_formulae outdated formula(e)"
else
  echo "upgrading $n_formulae outdated formula(e)..."
  if [[ "$n_formulae" -gt 0 ]]; then
    if ! "$BREW" upgrade --formula </dev/null 2>&1 | tail -n 12; then
      echo "warn: brew upgrade --formula had failures" >&2
      fail=1
      upgrade_failed=1
    fi
  fi
  "$BREW" cleanup -s </dev/null >/dev/null 2>&1 || true
fi

if ! casks_raw="$("$BREW" outdated --cask --quiet </dev/null 2>/dev/null)"; then
  echo "warn: brew outdated --cask query failed" >&2
  fail=1
  casks_raw=""
fi
casks="$(printf '%s' "$casks_raw" | tr '\n' ' ' | tr -s ' ' | sed 's/^ *//;s/ *$//')"
n_casks=0
if [[ -n "$casks" ]]; then
  n_casks="$(printf '%s' "$casks" | wc -w | tr -d ' ')"
fi

fail_note=""
[[ "$fail" -eq 1 ]] && fail_note=" [UPGRADE ERRORS — see log]"
if $DRY_RUN; then
  summary="brew ($clean_host) @ $ts [dry-run]: ${n_formulae} formula(e) outdated; ${n_casks} cask(s) need manual upgrade${casks:+: $casks}${fail_note}"
elif [[ "$upgrade_failed" -eq 1 ]]; then
  summary="brew ($clean_host) @ $ts: attempted ${n_formulae} formula(e); ${n_casks} cask(s) need manual upgrade${casks:+: $casks}${fail_note}"
else
  summary="brew ($clean_host) @ $ts: upgraded ${n_formulae} formula(e); ${n_casks} cask(s) need manual upgrade${casks:+: $casks}${fail_note}"
fi
echo "$summary"

report_status="skipped"
if ! $DRY_RUN; then
  b64="$(printf '%s' "$summary" | base64 | tr -d '\n')"
  reported=""
  if [[ ${#HOPS[@]} -gt 0 ]]; then
    for hop in "${HOPS[@]}"; do
      if ssh -n -o ConnectTimeout=10 -o BatchMode=yes -- "$hop" \
           "BREW_SUMMARY_B64='$b64' BREW_NCASKS='$n_casks' BREW_ALERT='$fail' bash $REPORT_CMD"; then
        reported="$hop"
        break
      fi
      echo "  report hop to $hop failed; trying next..." >&2
    done
  fi

  if [[ -n "$reported" ]]; then
    report_status="ssh:$reported"
    echo "reported via $reported"
  elif [[ "$n_casks" -gt 0 || "$fail" -eq 1 ]]; then
    if notify_telegram_confirmed "🍺 $summary" >/dev/null 2>&1; then
      report_status="notify-direct"
      echo "reported via direct notify fallback"
    else
      report_status="unreported"
      echo "warn: report hop failed and direct notify unavailable — formulae were still upgraded" >&2
    fi
  elif [[ ${#HOPS[@]} -gt 0 ]]; then
    report_status="unreported"
    echo "warn: report hop failed on all targets — formulae were still upgraded" >&2
  else
    report_status="local-only"
  fi

  clean_casks="$(printf '%s' "$casks" | tr -cd 'A-Za-z0-9._+@ -')"
  clean_status="$(printf '%s' "$report_status" | tr -cd 'A-Za-z0-9._@:-')"
  tmp=""
  if (umask 077; mkdir -p "$STATE_DIR") && tmp="$(umask 077; mktemp "$STATE_DIR/.brew-update.json.XXXXXX")"; then
    if printf '{\n  "timestamp": "%s",\n  "hostname": "%s",\n  "result": "%s",\n  "formulae_count": %s,\n  "casks_count": %s,\n  "casks": "%s",\n  "report": "%s"\n}\n' \
        "$ts" "$clean_host" "$([[ "$fail" -eq 0 ]] && echo ok || echo error)" "$n_formulae" "$n_casks" "$clean_casks" "$clean_status" >"$tmp" \
      && mv -f "$tmp" "$STATE_FILE"; then
      :
    else
      rm -f "$tmp"
      echo "brokkr brew-update: failed to write state file $STATE_FILE" >&2
      fail=1
    fi
  else
    [[ -n "$tmp" ]] && rm -f "$tmp"
    echo "brokkr brew-update: failed to prepare state directory $STATE_DIR" >&2
    fail=1
  fi
fi

exit "$fail"
