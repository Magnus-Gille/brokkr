#!/usr/bin/env bash
#
# maintenance-report.sh — Brokkr software-update visibility layer.
#
# Two modes (run as separate oneshot timers on control-node):
#
#   os    Daily. For EVERY Pi host in services.json (local + SSH to the rest),
#         report: pending security updates, reboot-required, disk usage,
#         whether unattended-upgrades is installed/healthy, AND firmware status
#         (Pi bootloader EEPROM via rpi-eeprom-update; UEFI capsule/LVFS via
#         fwupd on x86/Jetson — brokkr#9–#12). The actual OS patching is done
#         autonomously by unattended-upgrades (see setup-host-patching.sh);
#         firmware is DETECT+REPORT only (apply+reboot is a deliberate,
#         per-host, scheduled step). Pushes an action-needed Telegram alert when
#         a reboot is pending, security updates are still outstanding, disk is
#         tight, a host lacks the patcher, or a firmware update is available.
#         It also reports journal retention (how far back the persistent
#         journal reaches and how full its cap is) and alerts only for a
#         deploy-tier host whose journal is both shorter than 8 days and at
#         its cap: weekly jobs lose their logs before the next run. A staged
#         journald.conf change that journald has not loaded yet is marked
#         restart-pending, and a short window then alerts with that hint.
#         Reboot-needed means /var/run/reboot-required or a newer installed
#         kernel of the SAME flavour than the running one (needrestart's raw
#         kernel status is not used: false positive on Raspberry Pi 5). It also
#         projects the guarded-reboot job's audit file (Grimnir ADR-009 section
#         on audit): 24 h counts and last action in the host's Munin status, a
#         Munin log entry for reboots / post-boot or daily-health issues, and a
#         Telegram alert (every tier) for a reboot that never reported its
#         post-boot check. An unreachable deploy-tier host is alerted; an
#         unreachable node-tier host is only recorded in Munin (it may be
#         legitimately powered off) UNLESS it is listed in
#         BROKKR_ALERT_UNREACHABLE_NODES.
#
#         BROKKR_ALERT_UNREACHABLE_NODES  Optional, empty by default. A
#         whitespace-separated list of node IDs (the registry node name or the
#         short host name; letters, digits, dot, underscore, hyphen) that
#         must be alerted when unreachable, exactly like a deploy-tier host: the
#         guarded-reboot job may have rebooted them and they may not have come
#         back (Grimnir ADR-009 relies on this for the inference node). Set it
#         in the report's runtime environment (for example a systemd drop-in on
#         the control node); real IDs are never committed. An invalid entry is
#         ignored and an entry matching no active node is reported, both in the
#         Telegram alert, so a typo cannot silently disable the alert.
#
#         BROKKR_OBSERVE_NODES  Optional, empty by default. A whitespace-
#         separated list of host/node IDs (registry node name, short host name,
#         or ssh_alias; letters, digits, dot, underscore, hyphen) that are
#         polled with a least-privilege forced-command SSH probe (`true`,
#         `os-probe`, `reboot-pkgs`) as BROKKR_OBSERVE_USER (default
#         `brokkr-observe`) instead of running a shell probe as DEPLOY_USER.
#         Real IDs are never committed. Invalid or unmatched entries are
#         reported in the Telegram alert so a typo cannot silently fall back.
#
#   deps  Weekly. Run `npm outdated` across every service repo checked out under
#         ~/repos and report counts (total + major bumps) to Munin. DETECT +
#         REPORT ONLY — never auto-applies (per the auto-ops debate verdict).
#
# Results go to Munin (maintenance/* namespace) and Heimdall; alerts go to
# Telegram via Ratatoskr. Mirrors security-scan.sh conventions and reuses the
# shared lib/munin.sh + lib/notify.sh helpers. Compatible with bash 3.2+.
#
# Runtime coupling: reads the host registry from REGISTRY_PATH (defaults to
# /opt/grimnir/services.json — grimnir owns the canonical inventory).
# By default it reads the COMMITTED origin default-branch copy (best-effort fetch
# + git-show snapshot), NOT the working file — that checkout doubles as hugin's
# mutable task tree and is often stale/on the wrong branch (brokkr#20). Falls back
# to the working file if the path isn't a git repo or git/network is unavailable.
# Override path via REGISTRY_PATH=…; force the working file via REGISTRY_NO_GIT=1.
#
# Usage:
#   scripts/maintenance-report.sh os    [--dry-run] [--verbose] [--munin-token-stdin]
#   scripts/maintenance-report.sh deps  [--dry-run] [--verbose] [--munin-token-stdin]
# The explicit token option reads one nonempty line from stdin through EOF. An
# ambient MUNIN_TOKEN or service .env discovery remains available without it.
# Legacy --munin-token VALUE and --munin-token=VALUE forms are rejected.
set -euo pipefail

REPORT_VERSION="1.3.0"

# ── Registry path: grimnir owns the canonical host inventory ─────────────────
: "${REGISTRY_PATH:=/opt/grimnir/services.json}"
export REGISTRY_PATH

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
REGISTRY="$REGISTRY_PATH"
# Cleaned up on exit if resolve_registry() snapshots the committed registry.
# Preserve the real exit code and avoid a short-circuiting `&&` as the trap's
# last command — under `set -e` a false `[[ -n … ]]` (no snapshot) would
# otherwise become the script's exit status and spuriously fail the run.
REGISTRY_SNAPSHOT=""
cleanup_registry_snapshot() {
  local rc=$?
  if [[ -n "${REGISTRY_SNAPSHOT:-}" ]]; then
    rm -f "$REGISTRY_SNAPSHOT" || true
  fi
  return "$rc"
}
trap cleanup_registry_snapshot EXIT
REGISTRY_JS="$SCRIPT_DIR/lib/registry.js"
REPOS_DIR="${REPOS_DIR:-$HOME/repos}"
DEPLOY_USER="${DEPLOY_USER:-brokkr}"
BROKKR_OBSERVE_USER="${BROKKR_OBSERVE_USER:-brokkr-observe}"

# shellcheck source=scripts/lib/munin.sh
source "$SCRIPT_DIR/lib/munin.sh"
# shellcheck source=scripts/lib/notify.sh
source "$SCRIPT_DIR/lib/notify.sh"

TIMESTAMP="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
RUN_DATE="$(date -u +%Y-%m-%d)"
LOCAL_HOST="$(hostname -s)"
DISK_WARN_PCT=85
# 8 days: the last output of a weekly job must survive in the journal until the next run.
JOURNAL_MIN_DAYS=8
# 90%: only a journal window that is short because the journal is at its size cap is a problem;
# a just-raised cap or a new host is still filling and keeps everything it has logged.
JOURNAL_CAP_PCT=90

# ─── Args ────────────────────────────────────────────────────────────────────
MODE="${1:-}"; shift || true
DRY_RUN=false; VERBOSE=false
while [[ $# -gt 0 ]]; do
  case "$1" in
    --dry-run) DRY_RUN=true; shift ;;
    --verbose) VERBOSE=true; shift ;;
    --munin-token-stdin)
      token_from_stdin=""; token_stdin_extra=""
      if IFS= read -r token_from_stdin || [[ -n "$token_from_stdin" ]]; then
        :
      else
        echo "Invalid Munin token on stdin; expected one nonempty line without CR/LF" >&2
        exit 2
      fi
      if [[ -z "$token_from_stdin" ]]; then
        echo "Invalid Munin token on stdin; expected one nonempty line without CR/LF" >&2
        exit 2
      fi
      if IFS= read -r token_stdin_extra || [[ -n "$token_stdin_extra" ]]; then
        echo "Invalid Munin token on stdin; expected one nonempty line without CR/LF" >&2
        exit 2
      fi
      case "$token_from_stdin" in
        *$'\r'*|*$'\n'*)
          echo "Invalid Munin token on stdin; expected one nonempty line without CR/LF" >&2
          exit 2
          ;;
      esac
      MUNIN_TOKEN="$token_from_stdin"
      shift
      ;;
    --munin-token|--munin-token=*)
      echo "--munin-token is no longer supported; use --munin-token-stdin" >&2
      exit 2
      ;;
    *) echo "Unknown arg: $1" >&2; exit 1 ;;
  esac
done
case "$MODE" in
  os|deps|brew) ;;
  *) echo "Usage: $0 {os|deps|brew} [--dry-run] [--verbose] [--munin-token-stdin]" >&2; exit 1 ;;
esac

log_verbose() { $VERBOSE && echo "  $*" >&2 || true; }

# ── Canonical registry resolution ────────────────────────────────────────────
# grimnir owns services.json, but an operator checkout can also be a mutable
# automation workspace, so the working file can be stale or on the wrong branch
# (brokkr#20). The canonical registry is
# the COMMITTED origin default branch, not the working tree. Resolve REGISTRY to
# a snapshot of that ref (best-effort `fetch` first), so the report is immune to
# whatever automation last left checked out. Falls back to the plain working file when the
# path isn't in a git repo, or git/network is unavailable. Set REGISTRY_NO_GIT=1
# to force the working file (used by tests / offline overrides).
resolve_registry() {
  [[ "${REGISTRY_NO_GIT:-0}" == 1 ]] && return 0
  [[ -f "$REGISTRY" ]] || return 0
  local reg_dir reg_base repo_root rel ref snap
  reg_dir="$(cd "$(dirname "$REGISTRY")" 2>/dev/null && pwd)" || return 0
  reg_base="$(basename "$REGISTRY")"
  repo_root="$(git -C "$reg_dir" rev-parse --show-toplevel 2>/dev/null)" || return 0
  rel="${reg_dir#"$repo_root"}"; rel="${rel#/}"; rel="${rel:+$rel/}$reg_base"
  ref="$(git -C "$reg_dir" symbolic-ref --quiet --short refs/remotes/origin/HEAD 2>/dev/null || echo origin/main)"
  git -C "$reg_dir" fetch -q --no-tags origin 2>/dev/null || true
  snap="$(mktemp "${TMPDIR:-/tmp}/brokkr-registry.XXXXXX")" || return 0
  if git -C "$reg_dir" show "$ref:$rel" > "$snap" 2>/dev/null && [[ -s "$snap" ]]; then
    REGISTRY_SNAPSHOT="$snap"; REGISTRY="$snap"
    log_verbose "registry: using committed $ref:$rel (working tree bypassed)"
  else
    rm -f "$snap"
    log_verbose "registry: git snapshot unavailable — using working file $REGISTRY"
  fi
}
resolve_registry

munin_discover_token "$REPOS_DIR" || true
if [[ -z "${MUNIN_TOKEN:-}" ]]; then
  echo "WARNING: no Munin token found — Munin writes will be skipped" >&2
fi

# memory_write/memory_log wrappers honouring --dry-run and missing token.
report_write() {  # namespace key content tags_json
  $DRY_RUN && { log_verbose "[dry-run] memory_write $1/$2"; return 0; }
  [[ -z "${MUNIN_TOKEN:-}" ]] && return 0
  local args
  args=$(NS="$1" K="$2" C="$3" T="$4" node --input-type=commonjs -e '
    console.log(JSON.stringify({namespace:process.env.NS,key:process.env.K,content:process.env.C,tags:JSON.parse(process.env.T)}))') \
    || { echo "WARNING: Munin payload build failed ($1/$2)" >&2; return 0; }
  munin_tool_call memory_write "$args" >/dev/null || echo "WARNING: Munin write failed ($1/$2)" >&2
}
report_log() {    # namespace content tags_json
  $DRY_RUN && { log_verbose "[dry-run] memory_log $1"; return 0; }
  [[ -z "${MUNIN_TOKEN:-}" ]] && return 0
  local args
  args=$(NS="$1" C="$2" T="$3" node --input-type=commonjs -e '
    console.log(JSON.stringify({namespace:process.env.NS,content:process.env.C,tags:JSON.parse(process.env.T)}))') \
    || { echo "WARNING: Munin payload build failed ($1)" >&2; return 0; }
  munin_tool_call memory_log "$args" >/dev/null || echo "WARNING: Munin log failed ($1)" >&2
}
# notify.sh documents notify_telegram() as best-effort: a notify failure must
# NEVER fail this report. Guard the call itself (not just notify.sh's own
# internals) so a future bug inside the notify path degrades to a skipped
# alert instead of silently aborting the whole maintenance run under `set -e`
# (see brokkr-maintenance-os exit-1 regression, 2026-07-25).
alert() { $DRY_RUN && { echo "  [dry-run] telegram: $1"; return 0; }; notify_telegram "$1" || echo "  WARNING: alert dispatch failed (best-effort, continuing)" >&2; }

# ═════════════════════════════════════════════════════════════════════════════
# OS MODE
# ═════════════════════════════════════════════════════════════════════════════
os_probe_cmd() {
cat <<'PROBE'
#
# BROKKR_PROBE_ROOT is a test seam only: it prefixes every path the probe reads
# so a hermetic test can point it at a fixture tree. It is unset in production
# (and is not forwarded over ssh), so the probe then reads the real system.
R=${BROKKR_PROBE_ROOT:-}
RR=no; [ -e "$R/var/run/reboot-required" ] && RR=yes
# Backup signal: a newer kernel of the SAME flavour is installed than the one
# running. Flavour rule (identical to the guarded-reboot job): the version part
# of a kernel release is the longest prefix matching
#   ^[0-9]+(\.[0-9]+)*(\+[a-z0-9]+)?(-[0-9]+)?
# and the flavour is everything after the "-" that follows it:
#   7.0.0-38-generic -> generic        6.12.48+deb13-amd64 -> amd64
#   6.12.48+deb13-rt-amd64 -> rt-amd64 6.18.50+rpt-rpi-2712 -> rpi-2712 (vs rpi-v8)
# Candidates are the installed vmlinuz-* whose flavour equals the running one
# EXACTLY, so rt-amd64 never counts for amd64. needrestart's raw kernel status
# (NEEDRESTART-KSTA) is deliberately NOT used: on a Raspberry Pi 5 it compares the
# running 2712 kernel with the v8 flavour (KSTA 3) although both are the same
# version, a permanent false positive. Version order uses sort -V, so 6.12.9
# sorts below 6.12.48. No flavour or no candidate means no signal.
kflav() { printf '%s\n' "$1" | sed -nE 's/^[0-9]+(\.[0-9]+)*(\+[a-z0-9]+)?(-[0-9]+)?-//p'; }
if [ "$RR" = no ]; then
  KREL=$(uname -r)
  KFLAV=$(kflav "$KREL")
  if [ -n "$KFLAV" ]; then
    KNEWEST=$(for k in "$R"/boot/vmlinuz-*; do
      [ -e "$k" ] || continue
      kr=${k##*/vmlinuz-}
      [ "$(kflav "$kr")" = "$KFLAV" ] && printf '%s\n' "$kr"
    done | sort -V | tail -n 1)
    # Reboot only if the newest candidate is NEWER than the running kernel (sort -V),
    # not merely different: a running kernel newer than everything in /boot is not a trigger.
    if [ -n "$KNEWEST" ] && [ "$KNEWEST" != "$KREL" ] &&
       [ "$(printf '%s\n%s\n' "$KREL" "$KNEWEST" | sort -V | tail -n 1)" = "$KNEWEST" ]; then
      RR=yes
    fi
  fi
fi
RRPKGS=0; [ -f "$R/var/run/reboot-required.pkgs" ] && RRPKGS=$(wc -l < "$R/var/run/reboot-required.pkgs" | tr -d ' ')
UU=$(dpkg -l unattended-upgrades 2>/dev/null | grep -c '^ii' || true)
if [ -x "$R/usr/lib/update-notifier/apt-check" ]; then
  AC=$("$R/usr/lib/update-notifier/apt-check" 2>&1); ALLUP=${AC%;*}; SEC=${AC#*;}
else
  ALLUP=$(apt-get -s upgrade 2>/dev/null | grep -c '^Inst' || true)
  SEC=$(apt-get -s upgrade 2>/dev/null | awk '/^Inst/ && /security/{c++} END{print c+0}')
fi
DISK=$(df -P / | awk 'NR==2{gsub(/%/,"",$5); print $5}')
echo "REBOOT=$RR"; echo "REBOOT_PKGS=$RRPKGS"; echo "UU_INSTALLED=$UU"
echo "SEC_PENDING=${SEC:-0}"; echo "ALL_PENDING=${ALLUP:-0}"; echo "DISK=${DISK:-0}"; echo "KERNEL=$(uname -r)"

# ── Journal retention (Brokkr journald policy) ───────────────────────────────
# How far back the journal reaches and whether it is at its size cap. A short
# window that is cap-bound loses weekly jobs' logs before anyone looks. Read
# unprivileged; the report decides what to alert. Without root or membership of
# adm/systemd-journal, journalctl shows only part of the journal, so the figures
# are marked partial. Every step tolerates a missing tool, and none of them can
# fail the probe or print anything but the KEY=value lines at the end.
JACCESS=partial
if command -v id >/dev/null 2>&1; then
  [ "$(id -u 2>/dev/null)" = 0 ] && JACCESS=full
  case " $(id -Gn 2>/dev/null) " in *" adm "*|*" systemd-journal "*) JACCESS=full ;; esac
fi
JSTORAGE=; JMAX=; JUSE=; JSPAN=; JPENDING=
JDIR=no; [ -d "$R/var/log/journal" ] && JDIR=yes
if command -v journalctl >/dev/null 2>&1; then
  if command -v systemd-analyze >/dev/null 2>&1; then
    JCONF=$(systemd-analyze cat-config systemd/journald.conf 2>/dev/null)
    # cat-config prints the files in precedence order, each after a "# /path" header line, so
    # the last assignment wins. Only [Journal] assignments count, every file starts outside any
    # section, and journald accepts blanks around "=".
    JCFG=$(printf '%s\n' "$JCONF" | awk '
      /^# \/[^ \t]*$/ { sec = ""; next }
      /^[ \t]*[#;]/ { next }
      /^[ \t]*\[/ { s = $0; gsub(/[ \t]/, "", s); sec = s; next }
      sec != "[Journal]" { next }
      { eq = index($0, "="); if (!eq) next
        k = substr($0, 1, eq - 1); v = substr($0, eq + 1)
        gsub(/^[ \t]+|[ \t]+$/, "", k); gsub(/^[ \t]+|[ \t]+$/, "", v)
        if (k == "Storage") st = v; else if (k == "SystemMaxUse") mx = v }
      END { printf "S=%s\nM=%s\n", st, mx }')
    JSTORAGE=$(printf '%s\n' "$JCFG" | sed -n 's/^S=//p')
    JMAX=$(printf '%s\n' "$JCFG" | sed -n 's/^M=//p')
    # journald reads its configuration only when it starts. A file, or a drop-in directory, that
    # changed after the running journald started is a staged change that is not in force yet
    # (setup-persistent-journal.sh --apply without --restart), so the running cap may still be the
    # old one. ctime, not mtime: touch -t and cp -p cannot set it back, and a drop-in directory's
    # ctime moves when a file is removed from it. A symlink counts with its target (stat -L).
    # Removing /etc/systemd/journald.conf or the whole journald.conf.d changes only /etc/systemd,
    # so /etc/systemd counts while either is missing (otherwise its other files would count too).
    # Unknown start or no stat: no verdict.
    if command -v systemctl >/dev/null 2>&1 && command -v stat >/dev/null 2>&1; then
      JSTART=$(systemctl show --timestamp=unix -p ActiveEnterTimestamp --value systemd-journald.service 2>/dev/null | sed -n 's/^@\([0-9]\{1,12\}\)$/\1/p')
      if [ -n "$JSTART" ]; then
        JPENDING=no
        JPARENT=
        { [ -e "$R/etc/systemd/journald.conf" ] && [ -e "$R/etc/systemd/journald.conf.d" ]; } || JPARENT=/etc/systemd
        set -f  # a header path is a literal path, never a glob
        for f in $(printf '%s\n' "$JCONF" | sed -n 's/^# \(\/[^[:space:]]*\)$/\1/p') \
          /etc/systemd/journald.conf.d /usr/local/lib/systemd/journald.conf.d /usr/lib/systemd/journald.conf.d $JPARENT; do
          [ -e "$R$f" ] || [ -L "$R$f" ] || continue
          for c in $(stat -c %Z "$R$f" 2>/dev/null) $(stat -L -c %Z "$R$f" 2>/dev/null); do
            [ "$(awk -v c="$c" -v s="$JSTART" 'BEGIN { print (c ~ /^[0-9]+$/ && c + 0 > s + 0) ? 1 : 0 }')" = 1 ] && JPENDING=yes
          done
        done
        set +f
      fi
    fi
  fi
  # Measure the persistent directory only (-D): the default paths also hold the runtime journal
  # in /run, which SystemMaxUse does not cover.
  if [ "$JDIR" = yes ]; then
    JUSE=$(journalctl -D "$R/var/log/journal" --disk-usage 2>/dev/null | sed -n 's/.* take up \([0-9.]*[A-Z]*\) .*/\1/p')
    # The first line is the oldest entry (epoch seconds with -o short-unix). Anything else
    # ("-- No entries --", text, over 12 digits, a time in the future) is no span. awk does the
    # subtraction so that a zero-padded number is never read as an octal literal by the shell.
    # --system: system units are what weekly jobs log to. A quiet user's active journal file can
    # start weeks back and would make a cap-bound system window look long.
    JOLDEST=$(journalctl -D "$R/var/log/journal" --system -q --no-pager -o short-unix 2>/dev/null | head -n 1 | cut -d. -f1)
    case "$JOLDEST" in
      ''|*[!0-9]*|?????????????*) ;;
      *) JSPAN=$(awk -v n="$(date +%s)" -v o="$JOLDEST" 'BEGIN { if (n ~ /^[0-9]+$/ && o + 0 <= n + 0) printf "%.0f", n - o }') ;;
    esac
  fi
fi
# printf, not echo: an escape-interpreting echo (dash) would let a "\n" in a config value forge
# another KEY=value line.
printf 'JOURNAL_ACCESS=%s\nJOURNAL_STORAGE=%s\nJOURNAL_DIR=%s\n' "$JACCESS" "$JSTORAGE" "$JDIR"
printf 'JOURNAL_MAX=%s\nJOURNAL_USE=%s\nJOURNAL_SPAN_S=%s\nJOURNAL_PENDING=%s\n' "$JMAX" "$JUSE" "$JSPAN" "$JPENDING"

# ── Guarded-reboot audit projection (Grimnir ADR-009) ────────────────────────
# The guarded-reboot job appends one JSON object per line to a root-owned,
# world-readable audit file; this only READS it (unprivileged, sed/awk only, no
# jq or python on the host). Key order is fixed:
#   {"ts":..,"epoch":N,"host":..,"mode":..,"action":..,"triggers":..,"guards":..,"boot_id":..,"detail":..}
# Only the anchored prefix up to "action" is parsed (and "detail" start for the
# latch marker), so free text in detail cannot forge a counted action. Lines
# that do not match are ignored. The last 10000 lines bound the work.
#   UNRECOVERED=1: the latest "reboot" record is >=60 min old and no
#     post-boot-ok / post-boot-issues record follows it. A "reboot" line is the
#     job's intent record: a following "deferred" whose detail starts with
#     "reboot aborted", or an "alert" whose detail starts with "reboot command
#     failed", means it never rebooted, so it is neither unrecovered nor
#     counted in REBOOTS_24H.
#   LATCHED=1: the latest latch-related record is an "alert" whose detail starts
#     with "latched" and no later "latch-cleared" record (action "none", appended
#     by the owner's clear-latch command) follows it. A later reboot does not
#     clear the latch; only the owner does.
#   An "alert" whose detail starts with "eeprom-cancelled" (a staged EEPROM
#     update found outside a guarded reboot, and cancelled) is just an alert: it
#     is counted in ALERTS_24H and has no action value of its own.
GR_DIR="$R/var/lib/brokkr/guarded-reboot"; GR_FILE="$GR_DIR/audit.jsonl"
if [ -r "$GR_FILE" ]; then
  echo "GUARDED_REBOOT=present"
  tail -n 10000 "$GR_FILE" 2>/dev/null | awk -v now="$(date +%s)" '
    BEGIN {
      cutoff = now - 86400; la = "none"; le = 0; lre = 0; rec = 1; latched = 0
      n = split("none deferred would-reboot reboot alert post-boot-ok post-boot-issues health-ok health-issues", a, " ")
      for (i = 1; i <= n; i++) known[a[i]] = 1
    }
    {
      if (!match($0, /^\{"ts":"[^"]*","epoch":[0-9]+,"host":"[^"]*","mode":"[^"]*","action":"[^"]*"/)) next
      p = substr($0, 1, RLENGTH)
      e = p; sub(/^.*"epoch":/, "", e); sub(/,.*$/, "", e); e += 0
      x = p; sub(/^.*"action":"/, "", x); sub(/"$/, "", x)
      if (!(x in known)) x = "unknown"
      la = x; le = e
      if (x == "reboot") { lre = e; rec = 0; if (e >= cutoff) nr++ }
      else if (x == "post-boot-ok" || x == "post-boot-issues") { if (lre > 0) rec = 1 }
      else if ((x == "deferred" && $0 ~ /^\{"ts":"[^"]*","epoch":[0-9]+,"host":"[^"]*","mode":"[^"]*","action":"[^"]*","triggers":"[^"]*","guards":"[^"]*","boot_id":"[^"]*","detail":"reboot aborted/) ||
               (x == "alert" && $0 ~ /^\{"ts":"[^"]*","epoch":[0-9]+,"host":"[^"]*","mode":"[^"]*","action":"[^"]*","triggers":"[^"]*","guards":"[^"]*","boot_id":"[^"]*","detail":"reboot command failed/)) {
        # The "reboot" line is the job'"'"'s intent record; an abort or a refused reboot
        # command means it never rebooted (a refused command also latches, below).
        if (lre > 0 && rec == 0) { if (lre >= cutoff && nr > 0) nr--; lre = 0; rec = 1 }
      }
      else if (x == "alert" && $0 ~ /^\{"ts":"[^"]*","epoch":[0-9]+,"host":"[^"]*","mode":"[^"]*","action":"[^"]*","triggers":"[^"]*","guards":"[^"]*","boot_id":"[^"]*","detail":"latched/) latched = 1
      else if (x == "none" && $0 ~ /^\{"ts":"[^"]*","epoch":[0-9]+,"host":"[^"]*","mode":"[^"]*","action":"[^"]*","triggers":"[^"]*","guards":"[^"]*","boot_id":"[^"]*","detail":"latch-cleared/) latched = 0
      if (e >= cutoff) {
        if (x == "deferred") nd++
        else if (x == "alert") na++
        else if (x == "post-boot-issues") ni++
        else if (x == "health-issues") nh++
      }
    }
    END {
      unrec = (lre > 0 && rec == 0 && now - lre >= 3600) ? 1 : 0
      printf "GUARDED_REBOOT_LAST_ACTION=%s\n", la
      printf "GUARDED_REBOOT_LAST_EPOCH=%.0f\n", le
      printf "GUARDED_REBOOT_REBOOTS_24H=%d\n", nr
      printf "GUARDED_REBOOT_DEFERRALS_24H=%d\n", nd
      printf "GUARDED_REBOOT_ALERTS_24H=%d\n", na
      printf "GUARDED_REBOOT_ISSUES_24H=%d\n", ni
      printf "GUARDED_REBOOT_HEALTH_ISSUES_24H=%d\n", nh
      printf "GUARDED_REBOOT_LAST_REBOOT_EPOCH=%.0f\n", lre
      printf "GUARDED_REBOOT_UNRECOVERED=%d\n", unrec
      printf "GUARDED_REBOOT_LATCHED=%d\n", latched
    }'
elif [ -e "$GR_FILE" ] || { [ -d "$GR_DIR" ] && [ ! -x "$GR_DIR" ]; }; then
  echo "GUARDED_REBOOT=unreadable"
else
  echo "GUARDED_REBOOT=absent"
fi

# ── Firmware status — mechanism auto-detected, DETECT+REPORT only ────────────
# rpi-eeprom handles Pi bootloader EEPROM; fwupd handles UEFI capsule/LVFS hosts;
# nvbootctrl-only Jetsons report as unmanaged. Applying firmware is a
# deliberate, scheduled, per-host step (reboot policy differs by host) — this
# layer only surfaces "pending". All probes are read-only and run unprivileged.
FW_MECH=none; FW_STATUS=unknown; FW_PENDING=0; FW_CUR=; FW_LAT=; FW_DETAIL=
if command -v rpi-eeprom-update >/dev/null 2>&1; then
  FW_MECH=rpi-eeprom
  FWOUT=$(rpi-eeprom-update 2>/dev/null || true)
  if [ -z "$FWOUT" ]; then FW_STATUS=unknown
  elif printf '%s' "$FWOUT" | grep -qi 'update available'; then FW_STATUS=update-available; FW_PENDING=1
  else FW_STATUS=current; fi
  FW_CUR=$(printf '%s' "$FWOUT" | sed -n 's/.*CURRENT:[[:space:]]*//p' | head -1 | sed 's/ *([0-9]*) *$//')
  FW_LAT=$(printf '%s' "$FWOUT" | sed -n 's/.*LATEST:[[:space:]]*//p' | head -1 | sed 's/ *([0-9]*) *$//')
  FW_DETAIL=$(printf '%s' "$FWOUT" | sed -n 's/.*RELEASE:[[:space:]]*\([^ ]*\).*/release=\1/p' | head -1)
elif command -v fwupdmgr >/dev/null 2>&1; then
  FW_MECH=fwupd
  # JSON is the source of truth: `get-upgrades --json` lists ONLY devices that
  # have a pending upgrade (empty {"Devices":[]} when current, even at exit 2).
  # Text output is the fallback for when JSON is unavailable/unparseable.
  FWPARSED=""
  if command -v python3 >/dev/null 2>&1; then
    FWPARSED=$(fwupdmgr get-upgrades --json 2>/dev/null | python3 -c '
import sys, json
try:
    d = json.load(sys.stdin)
except Exception:
    print("ERR|"); sys.exit(0)
devs = d.get("Devices") or []
out = []
for dev in devs:
    rel = dev.get("Releases") or []
    ver = rel[0].get("Version", "?") if rel else "?"
    out.append(dev.get("Name", "?") + "->" + ver)
print(str(len(devs)) + "|" + ", ".join(out))' 2>/dev/null || true)
  fi
  FW_PENDING=${FWPARSED%%|*}; FW_DETAIL=${FWPARSED#*|}
  case "$FW_PENDING" in
    0)       FW_STATUS=current; FW_DETAIL= ;;
    [1-9]*)  FW_STATUS=update-available ;;
    *)       # JSON missing/unparseable (no python3, bad json, ERR): fall back to
             # the text signal, and fail LOUD as pending if it is not clearly current.
             FWOUT=$(LC_ALL=C fwupdmgr get-upgrades 2>&1 || true)
             if printf '%s' "$FWOUT" | grep -qiE 'No updates available|No updatable devices|No upgrades'; then
               FW_STATUS=current; FW_PENDING=0; FW_DETAIL=
             else
               FW_STATUS=update-available; FW_PENDING=1; FW_DETAIL="pending (fwupd enumeration unavailable)"
             fi ;;
  esac
elif command -v nvbootctrl >/dev/null 2>&1; then
  FW_MECH=jetson-nvboot; FW_STATUS=unmanaged; FW_DETAIL=nvbootctrl-only
fi
echo "FW_MECH=$FW_MECH"; echo "FW_STATUS=$FW_STATUS"; echo "FW_PENDING=${FW_PENDING:-0}"
echo "FW_CUR=$FW_CUR"; echo "FW_LAT=$FW_LAT"; echo "FW_DETAIL=$FW_DETAIL"

# ── Node.js version & pending apt upgrade (BROKKR-198, DETECT+REPORT only) ───
NODE_VER=absent; NODE_PENDING=0; NODE_CAND=
if command -v node >/dev/null 2>&1; then
  NODE_RAW=$(node -v 2>/dev/null | head -n 1 | tr -d '\r' || true)
  NODE_VER=${NODE_RAW:-unknown}
  NODE_INST=; NODE_CAND_RAW=
  if command -v apt-cache >/dev/null 2>&1; then
    NODE_CFG=$(LC_ALL=C apt-cache policy nodejs 2>/dev/null | awk '
      inst == "" && /^[ \t]*Installed:/ { sub(/^[ \t]*Installed:[ \t]*/, ""); sub(/[ \t\r]+$/, ""); inst = $0 }
      cand == "" && /^[ \t]*Candidate:/ { sub(/^[ \t]*Candidate:[ \t]*/, ""); sub(/[ \t\r]+$/, ""); cand = $0 }
      END { printf "I=%s\nC=%s\n", inst, cand }' || true)
    NODE_INST=$(printf '%s\n' "$NODE_CFG" | sed -n 's/^I=//p')
    NODE_CAND_RAW=$(printf '%s\n' "$NODE_CFG" | sed -n 's/^C=//p')
  fi
  if [ -n "$NODE_INST" ] && [ -n "$NODE_CAND_RAW" ]; then
    if [ "$NODE_INST" != "(none)" ] && [ "$NODE_CAND_RAW" != "(none)" ]; then
      if command -v dpkg >/dev/null 2>&1; then
        if dpkg --compare-versions "$NODE_CAND_RAW" gt "$NODE_INST" 2>/dev/null; then
          NODE_PENDING=1; NODE_CAND=$NODE_CAND_RAW
        fi
      elif [ "$NODE_CAND_RAW" != "$NODE_INST" ] &&
           [ "$(printf '%s\n%s\n' "$NODE_INST" "$NODE_CAND_RAW" | sort -V | tail -n 1)" = "$NODE_CAND_RAW" ]; then
        NODE_PENDING=1; NODE_CAND=$NODE_CAND_RAW
      fi
    fi
  elif [ -z "$NODE_INST" ] && [ -z "$NODE_CAND_RAW" ] && command -v apt-get >/dev/null 2>&1; then
    NODE_CAND_RAW=$(LC_ALL=C apt-get -s upgrade 2>/dev/null | awk '
      /^Inst nodejs / { if (match($0, /\([^ )]+/)) { print substr($0, RSTART + 1, RLENGTH - 1); exit } }' || true)
    if [ -n "$NODE_CAND_RAW" ]; then
      NODE_PENDING=1; NODE_CAND=$NODE_CAND_RAW
    fi
  fi
fi
printf 'NODE_VER=%s\nNODE_PENDING=%s\n' "$NODE_VER" "$NODE_PENDING"
if [ "$NODE_PENDING" = 1 ] && [ -n "$NODE_CAND" ]; then
  printf 'NODE_CAND=%s\n' "$NODE_CAND"
fi
PROBE
}

# Resolve a host to a usable SSH target, mirroring deploy.sh/setup-host-patching:
# "LOCAL" if it's this machine, else user@.local, else user@bare (Tailscale),
# else empty (unreachable). Avoids a transient mDNS blip false-flagging a host.
# SSH options shared by every probe: BatchMode (never prompt) + accept-new so a
# first-contact node's host key is auto-added (refuses a CHANGED key — safe),
# which matters for newly discovered inventory nodes the local host has not
# contacted before.
SSH_OPTS=(-o ConnectTimeout=6 -o BatchMode=yes -o StrictHostKeyChecking=accept-new)

resolve_remote() {
  local host="$1" alias="${2:-}" ssh_user="${3:-$DEPLOY_USER}" short="${1%%.*}" bare="${1%.local}"
  if [[ "$short" == "$LOCAL_HOST" ]]; then echo "LOCAL"; return 0; fi
  if ssh "${SSH_OPTS[@]}" "$ssh_user@$host" true 2>/dev/null; then
    echo "$ssh_user@$host"; return 0; fi
  if [[ "$bare" != "$host" ]] && ssh "${SSH_OPTS[@]}" "$ssh_user@$bare" true 2>/dev/null; then
    echo "$ssh_user@$bare"; return 0; fi
  if [[ -n "$alias" && "$alias" != "$host" && "$alias" != "$bare" ]] && \
     ssh "${SSH_OPTS[@]}" "$ssh_user@$alias" true 2>/dev/null; then
    echo "$ssh_user@$alias"; return 0; fi
  return 1
}

# journald size string -> whole bytes on stdout: digits with an optional fraction, an optional
# K/M/G/T/P/E suffix (base 1024) and an optional trailing B ("256M", "246.4M", "1G", "4096",
# "4096B"). Prints nothing for anything else (lower case, "%", text, more than 12 integer digits)
# and for sizes above 2^53 (8 PiB: not a journal, and it keeps the byte arithmetic of the caller
# inside 64 bits). Always returns 0, so it is safe under set -euo pipefail.
size_bytes() {
  local s="${1:-}" re='^[0-9]{1,12}(\.[0-9]+)?[KMGTPE]?B?$'
  [[ ${#s} -le 40 && "$s" =~ $re ]] || return 0
  awk -v s="$s" 'BEGIN {
    m["K"] = 1024; m["M"] = 1048576; m["G"] = 1073741824
    m["T"] = 1099511627776; m["P"] = 1125899906842624; m["E"] = 1152921504606846976
    sub(/B$/, "", s)
    u = substr(s, length(s)); mult = 1
    if (u ~ /[KMGTPE]/) { mult = m[u]; s = substr(s, 1, length(s) - 1) }
    v = s * mult
    if (v <= 9007199254740992) printf "%.0f\n", int(v)
  }' || true
}

# Epoch seconds -> ISO-8601 UTC for the guarded-reboot projection (GNU date -d,
# BSD date -r, else the raw number); "-" for 0 / unset.
epoch_iso() {
  local e="${1:-0}"
  [[ "$e" =~ ^[0-9]+$ && "$e" -gt 0 ]] || { echo "-"; return 0; }
  date -u -d "@$e" +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || date -u -r "$e" +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || echo "$e"
}

run_os() {
  echo "Brokkr OS maintenance report — $TIMESTAMP (v$REPORT_VERSION)"
  echo

  # Deploy-tier: the service-deploy targets — the critical service substrate.
  # Always fully reported AND alerted.
  local DEPLOY_HOSTS=()
  while IFS= read -r h; do
    [[ -n "$h" ]] && DEPLOY_HOSTS+=("$h")
  done < <(REGISTRY_PATH="$REGISTRY" QUERY=deploy \
    node --input-type=commonjs "$REGISTRY_JS" | cut -d'|' -f3 | grep -v '^$' | sort -u)
  [[ ${#DEPLOY_HOSTS[@]} -gt 0 ]] || { echo "No deploy hosts found in $REGISTRY" >&2; exit 1; }

  # Node-tier: active infra/inference nodes from the hardware inventory
  # (services.json → nodes) that aren't already deploy targets — e.g. m5, orin,
  # skald. Extends firmware/OS visibility to the whole substrate (brokkr#9, #12,
  # #18). BEST-EFFORT: an unreachable node is recorded but NOT alerted, and only
  # a pending-firmware finding raises Telegram (OS-patch conditions surface in
  # Munin/Heimdall without alert noise on these newly-monitored hosts).
  # Resolved via each node's hostname (preferred) or ssh_alias; nodes with
  # neither (not-yet-provisioned) are skipped — this tracks grimnir keeping the
  # node hostnames current (grimnir#41).
  # Exception: nodes listed in BROKKR_ALERT_UNREACHABLE_NODES (runtime env, never
  # committed) ARE alerted when unreachable, like a deploy-tier host: the
  # guarded-reboot job may have rebooted them and they may not have come back.
  local NODE_HOSTS=() NODE_NAMES=() NODE_ALIASES=() KNOWN_IDS=" "
  while IFS='|' read -r n_name n_host n_alias _ n_status _rest; do
    [[ "$n_status" == "active" ]] || continue
    local nh="${n_host:-$n_alias}"
    [[ -n "$nh" ]] || continue
    local nshort="${nh%%.*}" dup=0 dh
    if [[ "$nh" =~ ^[0-9]+(\.[0-9]+){3}$ || "$nh" == *:* ]]; then
      nshort="$n_name"
    fi
    KNOWN_IDS+="$n_name $nshort "
    if [[ -n "$n_alias" ]]; then
      KNOWN_IDS+="$n_alias ${n_alias%%.*} "
    fi
    [[ "$nshort" == "$LOCAL_HOST" || ( -n "$n_alias" && "${n_alias%%.*}" == "$LOCAL_HOST" ) ]] && continue
    for dh in "${DEPLOY_HOSTS[@]}"; do
      [[ "${dh%%.*}" == "$nshort" || ( -n "$n_alias" && "${dh%%.*}" == "${n_alias%%.*}" ) ]] && { dup=1; break; }
    done
    if [[ "$dup" == 0 ]]; then NODE_HOSTS+=("$nh"); NODE_NAMES+=("$n_name"); NODE_ALIASES+=("$n_alias"); fi
  done < <(REGISTRY_PATH="$REGISTRY" QUERY=nodes \
    node --input-type=commonjs "$REGISTRY_JS")

  # Combined, tier-tagged worklist: "deploy|host" and "node|host|name|alias". Guard the
  # NODE_HOSTS expansion: it can be empty, and under `set -u` bash 3.2/4.3 abort
  # on "${empty[@]}"; this script deliberately supports bash 3.2+.
  local ENTRIES=() e ni=0
  for e in "${DEPLOY_HOSTS[@]}"; do ENTRIES+=("deploy|$e"); KNOWN_IDS+="${e%%.*} "; done
  if [[ ${#NODE_HOSTS[@]} -gt 0 ]]; then
    for e in "${NODE_HOSTS[@]}"; do ENTRIES+=("node|$e|${NODE_NAMES[$ni]}|${NODE_ALIASES[$ni]}"); ni=$((ni + 1)); done
  fi

  local probe; probe="$(os_probe_cmd)"
  local summary="OS patch status ($RUN_DATE):" alerts="" any_action=false

  # BROKKR_ALERT_UNREACHABLE_NODES: whitespace-separated node IDs (registry node
  # name or short host name). Validated; an invalid or unmatched entry never
  # silently disables the alert — the run continues and the alert says so (the
  # invalid text itself is not echoed).
  local ALERT_NODES=() an_list an_raw an_id an_re='^[A-Za-z0-9][A-Za-z0-9._-]*$' an_bad=false
  an_raw="$(printf '%s' "${BROKKR_ALERT_UNREACHABLE_NODES:-}" | tr -s '[:space:]' ' ')"
  if [[ -n "${an_raw// /}" ]]; then
    read -r -a an_list <<<"$an_raw"
    for an_id in "${an_list[@]}"; do
      if [[ "$an_id" =~ $an_re ]]; then
        ALERT_NODES+=("$an_id")
        if [[ "$KNOWN_IDS" != *" $an_id "* ]]; then
          echo "WARNING: BROKKR_ALERT_UNREACHABLE_NODES lists '$an_id', which matches no active registry node" >&2
          alerts+=$'\n'"⚠️ BROKKR_ALERT_UNREACHABLE_NODES lists '$an_id', which matches no active registry node"
          any_action=true
        fi
      else
        an_bad=true
      fi
    done
  fi
  if $an_bad; then
    echo "WARNING: BROKKR_ALERT_UNREACHABLE_NODES has an invalid entry (ignored)" >&2
    alerts+=$'\n'"⚠️ BROKKR_ALERT_UNREACHABLE_NODES has an invalid entry (ignored)"
    any_action=true
  fi

  # BROKKR_OBSERVE_NODES: whitespace-separated host/node IDs polled via a
  # forced-command SSH user (BROKKR_OBSERVE_USER, default brokkr-observe) using
  # literal `true`, `os-probe`, and `reboot-pkgs` commands.
  local OBSERVE_NODES=() ob_list ob_raw ob_id ob_bad=false ob_user_ok=true
  local ob_user_re='^[A-Za-z_][A-Za-z0-9._-]*$'
  ob_raw="$(printf '%s' "${BROKKR_OBSERVE_NODES:-}" | tr -s '[:space:]' ' ')"
  if [[ -n "${ob_raw// /}" ]]; then
    if [[ ! "$BROKKR_OBSERVE_USER" =~ $ob_user_re ]]; then
      ob_user_ok=false
      echo "WARNING: BROKKR_OBSERVE_USER is invalid; forced-command hosts will not fall back to DEPLOY_USER" >&2
      alerts+=$'\n'"⚠️ BROKKR_OBSERVE_USER is invalid; forced-command hosts skipped"
      any_action=true
    fi
    read -r -a ob_list <<<"$ob_raw"
    for ob_id in "${ob_list[@]}"; do
      if [[ "$ob_id" =~ $an_re ]]; then
        OBSERVE_NODES+=("$ob_id")
        if [[ "$KNOWN_IDS" != *" $ob_id "* ]]; then
          echo "WARNING: BROKKR_OBSERVE_NODES lists '$ob_id', which matches no active registry node" >&2
          alerts+=$'\n'"⚠️ BROKKR_OBSERVE_NODES lists '$ob_id', which matches no active registry node"
          any_action=true
        fi
      else
        ob_bad=true
      fi
    done
  fi
  if $ob_bad; then
    echo "WARNING: BROKKR_OBSERVE_NODES has an invalid entry (ignored)" >&2
    alerts+=$'\n'"⚠️ BROKKR_OBSERVE_NODES has an invalid entry (ignored)"
    any_action=true
  fi

  for entry in "${ENTRIES[@]}"; do
    local tier="${entry%%|*}" rest="${entry#*|}"
    local host="${rest%%|*}" nname="" nalias="" listed=false use_observe=false
    if [[ "$rest" == *"|"* ]]; then
      local tail="${rest#*|}"
      nname="${tail%%|*}"
      [[ "$tail" == *"|"* ]] && nalias="${tail#*|}"
    fi
    local short="${host%%.*}" blob target
    # IPv4/IPv6 literal hostnames must never truncate to their first octet (e.g. "100"),
    # which collapses distinct nodes onto a single Munin key (BROKKR-190).
    if [[ "$host" =~ ^[0-9]+(\.[0-9]+){3}$ || "$host" == *:* ]]; then
      short="${nname:-$host}"
    fi
    if [[ "$tier" == "node" && ${#ALERT_NODES[@]} -gt 0 ]]; then
      for an_id in "${ALERT_NODES[@]}"; do
        [[ "$an_id" == "$short" || ( -n "$nname" && "$an_id" == "$nname" ) || \
           ( -n "$nalias" && ( "$an_id" == "$nalias" || "$an_id" == "${nalias%%.*}" ) ) ]] && listed=true
      done
    fi
    if [[ ${#OBSERVE_NODES[@]} -gt 0 ]]; then
      for ob_id in "${OBSERVE_NODES[@]}"; do
        [[ "$ob_id" == "$short" || ( -n "$nname" && "$ob_id" == "$nname" ) || \
           ( -n "$nalias" && ( "$ob_id" == "$nalias" || "$ob_id" == "${nalias%%.*}" ) ) ]] && use_observe=true
      done
    fi
    echo "▶ $host ($tier)"
    if $use_observe && ! $ob_user_ok; then
      target=""; blob=""
    elif $use_observe; then
      if target="$(resolve_remote "$host" "$nalias" "$BROKKR_OBSERVE_USER")"; then
        if [[ "$target" == "LOCAL" ]]; then
          blob="$(bash -c "$probe" 2>/dev/null || true)"
        else
          blob="$(ssh "${SSH_OPTS[@]}" "$target" os-probe 2>/dev/null || true)"
        fi
      else
        target=""; blob=""
      fi
    elif target="$(resolve_remote "$host" "$nalias")"; then
      if [[ "$target" == "LOCAL" ]]; then
        blob="$(bash -c "$probe" 2>/dev/null || true)"
      else
        blob="$(ssh "${SSH_OPTS[@]}" "$target" "$probe" 2>/dev/null || true)"
      fi
    else
      target=""; blob=""
    fi
    if [[ -z "$blob" ]]; then
      echo "  unreachable"
      # Overwrite per-host latest so consumers don't keep seeing a stale
      # "healthy" value (both OS and firmware) while the host is unreachable.
      report_write "maintenance/os/$short" "latest" \
        "$short OS status @ $TIMESTAMP"$'\n'"  $short: UNREACHABLE" \
        "[\"maintenance\",\"os\",\"$short\",\"automated\",\"error\"]"
      report_write "maintenance/firmware/$short" "latest" \
        "$short firmware @ $TIMESTAMP: mech=unknown, status=unreachable, pending=0" \
        "[\"maintenance\",\"firmware\",\"$short\",\"automated\",\"error\"]"
      if [[ "$tier" == "node" ]] && ! $listed; then
        # Best-effort node (may be legitimately powered off, e.g. orin) —
        # record it, but do NOT alert or flag action.
        summary+=$'\n'"  $short: unreachable (node, best-effort)"
      elif $listed; then
        # Listed in BROKKR_ALERT_UNREACHABLE_NODES: alert like a deploy-tier host.
        summary+=$'\n'"  $short: UNREACHABLE"
        alerts+=$'\n'"⚠️ $short unreachable for OS maintenance check — if it was rebooted by the guarded-reboot job it may not have come back"
        any_action=true
      else
        summary+=$'\n'"  $short: UNREACHABLE"
        alerts+=$'\n'"⚠️ $short unreachable for OS maintenance check"
        any_action=true
      fi
      continue
    fi
    local rr rrpkgs uu sec all disk kern
    rr=$(grep '^REBOOT=' <<<"$blob" | cut -d= -f2)
    rrpkgs=$(grep '^REBOOT_PKGS=' <<<"$blob" | cut -d= -f2)
    uu=$(grep '^UU_INSTALLED=' <<<"$blob" | cut -d= -f2)
    sec=$(grep '^SEC_PENDING=' <<<"$blob" | cut -d= -f2)
    all=$(grep '^ALL_PENDING=' <<<"$blob" | cut -d= -f2)
    disk=$(grep '^DISK=' <<<"$blob" | cut -d= -f2)
    kern=$(grep '^KERNEL=' <<<"$blob" | cut -d= -f2)

    # Tolerant extraction: a truncated blob (OS lines present but FW_* cut off)
    # must not abort os-mode under set -euo pipefail — default each field.
    local fw_mech fw_status fw_pending fw_cur fw_lat fw_detail
    fw_mech=$(grep -m1 '^FW_MECH=' <<<"$blob" | cut -d= -f2 || true);   fw_mech="${fw_mech:-none}"
    fw_status=$(grep -m1 '^FW_STATUS=' <<<"$blob" | cut -d= -f2 || true); fw_status="${fw_status:-unknown}"
    fw_pending=$(grep -m1 '^FW_PENDING=' <<<"$blob" | cut -d= -f2 || true)
    fw_cur=$(grep -m1 '^FW_CUR=' <<<"$blob" | cut -d= -f2- || true)
    fw_lat=$(grep -m1 '^FW_LAT=' <<<"$blob" | cut -d= -f2- || true)
    fw_detail=$(grep -m1 '^FW_DETAIL=' <<<"$blob" | cut -d= -f2- || true)

    # Journal retention. Every value is untrusted text from the host: access is "full" only on an
    # exact match, storage is only compared, the span is reduced to at most 12 digits, and a size
    # is shown or compared only after size_bytes accepted it (anything else prints as ? / default).
    # A restart counts as pending only on an exact "yes".
    local j_access j_storage j_dir j_max j_use j_span j_max_b j_use_b j_pending
    j_pending=$(grep -m1 '^JOURNAL_PENDING=' <<<"$blob" | cut -d= -f2- || true)
    [[ "$j_pending" == yes ]] || j_pending=no
    j_access=$(grep -m1 '^JOURNAL_ACCESS=' <<<"$blob" | cut -d= -f2- || true)
    j_storage=$(grep -m1 '^JOURNAL_STORAGE=' <<<"$blob" | cut -d= -f2- || true)
    j_dir=$(grep -m1 '^JOURNAL_DIR=' <<<"$blob" | cut -d= -f2- || true)
    j_max=$(grep -m1 '^JOURNAL_MAX=' <<<"$blob" | cut -d= -f2- || true)
    j_use=$(grep -m1 '^JOURNAL_USE=' <<<"$blob" | cut -d= -f2- || true)
    j_span=$(grep -m1 '^JOURNAL_SPAN_S=' <<<"$blob" | cut -d= -f2- || true)
    case "$j_span" in *[!0-9]*|''|?????????????*) j_span="" ;; esac
    if [[ -n "$j_span" ]]; then j_span=$((10#$j_span)); fi
    j_max_b=$(size_bytes "$j_max"); j_use_b=$(size_bytes "$j_use")
    if [[ -z "$j_max_b" ]]; then j_max=""; fi
    if [[ -z "$j_use_b" ]]; then j_use=""; fi

    # Guarded-reboot audit projection (Grimnir ADR-009). The values come from an
    # audit file on the host: treat them as untrusted text — numbers are reduced
    # to digits-or-zero, flags are set only by an exact "1", and the last action
    # must be a known audit action. A probe without these keys counts as absent.
    local gr_state gr_last gr_last_epoch gr_reboots gr_deferrals gr_alerts gr_issues gr_health gr_last_reboot gr_unrec gr_latched
    gr_state=$(grep -m1 '^GUARDED_REBOOT=' <<<"$blob" | cut -d= -f2 || true)
    gr_last=$(grep -m1 '^GUARDED_REBOOT_LAST_ACTION=' <<<"$blob" | cut -d= -f2- || true)
    gr_last_epoch=$(grep -m1 '^GUARDED_REBOOT_LAST_EPOCH=' <<<"$blob" | cut -d= -f2- || true)
    gr_reboots=$(grep -m1 '^GUARDED_REBOOT_REBOOTS_24H=' <<<"$blob" | cut -d= -f2- || true)
    gr_deferrals=$(grep -m1 '^GUARDED_REBOOT_DEFERRALS_24H=' <<<"$blob" | cut -d= -f2- || true)
    gr_alerts=$(grep -m1 '^GUARDED_REBOOT_ALERTS_24H=' <<<"$blob" | cut -d= -f2- || true)
    gr_issues=$(grep -m1 '^GUARDED_REBOOT_ISSUES_24H=' <<<"$blob" | cut -d= -f2- || true)
    gr_health=$(grep -m1 '^GUARDED_REBOOT_HEALTH_ISSUES_24H=' <<<"$blob" | cut -d= -f2- || true)
    gr_last_reboot=$(grep -m1 '^GUARDED_REBOOT_LAST_REBOOT_EPOCH=' <<<"$blob" | cut -d= -f2- || true)
    gr_unrec=$(grep -m1 '^GUARDED_REBOOT_UNRECOVERED=' <<<"$blob" | cut -d= -f2- || true)
    gr_latched=$(grep -m1 '^GUARDED_REBOOT_LATCHED=' <<<"$blob" | cut -d= -f2- || true)
    case "$gr_state" in present|unreadable) ;; *) gr_state=absent ;; esac
    case "$gr_last" in
      none|deferred|would-reboot|reboot|alert|post-boot-ok|post-boot-issues|health-ok|health-issues) ;;
      *) gr_last=unknown ;;
    esac

    # Sanitize numeric fields — apt-check writes to stderr and can emit a
    # non-numeric error (e.g. apt-lock contention); a non-numeric value would
    # make the `[[ x -gt 0 ]]` tests below return 2 and abort under set -e.
    local v
    for v in rrpkgs uu sec all disk fw_pending gr_last_epoch gr_reboots gr_deferrals gr_alerts gr_issues gr_health gr_last_reboot; do
      # Over 12 digits is garbage for a count or an epoch (and would overflow -gt).
      case "${!v}" in *[!0-9]*|''|?????????????*) printf -v "$v" '%s' 0 ;; esac
    done
    [[ "$gr_unrec" == 1 ]] || gr_unrec=0
    [[ "$gr_latched" == 1 ]] || gr_latched=0

    # Node.js version (optional — older brokkr-observe forced-command probes may omit NODE_*).
    # Treat values as untrusted text from the host; omit node=... from summary when omitted or invalid.
    local node_ver node_pending node_cand node_desc=""
    local node_ver_re='^v?[0-9]+(\.[0-9]+){1,2}([+-][A-Za-z0-9._-]+)?$'
    local node_cand_re='^[0-9][0-9A-Za-z.+~:-]*$'
    node_ver=$(grep -m1 '^NODE_VER=' <<<"$blob" | cut -d= -f2- || true)
    node_pending=$(grep -m1 '^NODE_PENDING=' <<<"$blob" | cut -d= -f2- || true)
    node_cand=$(grep -m1 '^NODE_CAND=' <<<"$blob" | cut -d= -f2- || true)
    [[ "$node_pending" == 1 ]] || node_pending=0
    case "$node_ver" in
      ''|absent|unknown) ;;
      *) [[ ${#node_ver} -le 64 && "$node_ver" =~ $node_ver_re ]] || node_ver="" ;;
    esac
    if [[ -n "$node_cand" ]]; then
      [[ ${#node_cand} -le 64 && "$node_cand" =~ $node_cand_re ]] || node_cand=""
    fi
    if [[ -n "$node_ver" ]]; then
      if [[ "$node_ver" == absent ]]; then
        node_desc="absent"
      elif [[ "$node_pending" == 1 ]]; then
        node_desc="${node_ver}(update:${node_cand:-pending})"
      else
        node_desc="$node_ver"
      fi
    fi

    # Human-readable description of what firmware update is pending (mechanism
    # dependent: Pi EEPROM reports a current→latest date pair, fwupd reports
    # device->version names).
    local fw_desc=""
    if [[ "$fw_pending" -gt 0 ]] 2>/dev/null; then
      if [[ "$fw_mech" == "rpi-eeprom" ]]; then fw_desc="${fw_cur:-?} → ${fw_lat:-?}"
      else fw_desc="${fw_detail:-pending}"; fi
    fi

    # Journal summary: "<days>d(<size>/<cap>)", or why there is no trustworthy figure. A journal
    # is persistent when journald says so, or when Storage is auto/unset and /var/log/journal
    # exists (auto stores to disk only then). Days are floored to a tenth, so a window just under
    # the limit never reads as the limit.
    local j_persist=false j_days="" j_desc j_tenths
    case "$j_storage" in
      persistent) j_persist=true ;;
      ''|auto) if [[ "$j_dir" == yes ]]; then j_persist=true; fi ;;
    esac
    # A staged Storage= change is not in force either: while a restart is pending and the
    # persistent directory exists, journald may still be writing it.
    if [[ "$j_pending" == yes && "$j_dir" == yes ]]; then j_persist=true; fi
    if [[ -n "$j_span" ]]; then
      j_tenths=$((j_span * 10 / 86400))
      j_days="$((j_tenths / 10)).$((j_tenths % 10))"
    fi
    if [[ "$j_access" != full ]]; then j_desc="unknown(no journal access)"
    elif ! $j_persist; then j_desc="volatile"
    elif [[ -z "$j_span" ]]; then j_desc="unknown"
    else j_desc="${j_days}d(${j_use:-?}/${j_max:-default})"
      if [[ "$j_pending" == yes ]]; then j_desc="${j_desc%)};journald-restart-pending)"; fi
    fi

    printf "  reboot=%s(%s) security_pending=%s all_pending=%s uu=%s disk=%s%% kernel=%s\n" \
      "$rr" "$rrpkgs" "$sec" "$all" "$uu" "$disk" "$kern"
    printf "  journal=%s\n" "$j_desc"
    printf "  firmware[%s]=%s pending=%s%s\n" \
      "$fw_mech" "$fw_status" "$fw_pending" "${fw_desc:+ ($fw_desc)}"

    # Guarded-reboot summary for the status line and console (absent / unreadable
    # when the host has no readable audit file). An empty audit reads as last=none.
    local gr_desc
    if [[ "$gr_state" == present ]]; then
      gr_desc="last:${gr_last}@$(epoch_iso "$gr_last_epoch") reboots_24h=$gr_reboots deferrals_24h=$gr_deferrals alerts_24h=$gr_alerts issues_24h=$gr_issues health_issues_24h=$gr_health unrecovered=$gr_unrec latched=$gr_latched"
    else
      gr_desc="$gr_state"
    fi
    printf "  guarded_reboot=%s\n" "$gr_desc"
    if [[ -n "$node_desc" ]]; then printf "  node=%s\n" "$node_desc"; fi

    local line="  $short: security_pending=$sec, all_pending=$all, reboot=$rr, disk=${disk}%, journal=$j_desc, uu_installed=$uu, kernel=$kern, firmware=$fw_mech:$fw_status${fw_desc:+ ($fw_desc)}, guarded_reboot=$gr_desc${node_desc:+, node=$node_desc}"
    summary+=$'\n'"$line"

    # Per-host Munin state
    report_write "maintenance/os/$short" "latest" \
      "$short OS status @ $TIMESTAMP"$'\n'"$line" \
      "[\"maintenance\",\"os\",\"$short\",\"automated\"]"
    # Dedicated firmware namespace so Heimdall / the faults layer (brokkr#8) can
    # consume firmware state independently of the OS-patch state.
    report_write "maintenance/firmware/$short" "latest" \
      "$short firmware @ $TIMESTAMP: mech=$fw_mech, status=$fw_status, pending=$fw_pending${fw_desc:+ — $fw_desc}${fw_cur:+ (cur=$fw_cur, lat=$fw_lat)}" \
      "[\"maintenance\",\"firmware\",\"$short\",\"$fw_mech\",\"automated\"]"

    # Audit-event projection (ADR-009): an executed reboot, a failed post-boot
    # check, or a daily health regression in the last 24 h is an autonomous
    # mutation record. The daily run makes the 24 h windows consecutive, so each
    # event is projected about once. Best-effort like the writes above.
    if [[ "$gr_reboots" -gt 0 || "$gr_issues" -gt 0 || "$gr_health" -gt 0 ]]; then
      report_log "maintenance/os/$short" \
        "Guarded-reboot audit @ $TIMESTAMP: $short last 24 h: reboots=$gr_reboots post_boot_issues=$gr_issues health_issues=$gr_health (last record: $gr_last at $(epoch_iso "$gr_last_epoch")). Autonomous host mutation; reversal: irreversible (ADR-009)." \
        "[\"maintenance\",\"os-event\",\"guarded-reboot\",\"audit\",\"$short\",\"automated\"]"
    fi

    # An unrecovered reboot (reboot record >= 60 min old with no post-boot
    # record) is alerted for EVERY tier: the host came up unhealthy or never
    # reported, and nothing else will say so.
    if [[ "$gr_unrec" == 1 ]]; then
      alerts+=$'\n'"🚨 $short rebooted at $(epoch_iso "$gr_last_reboot") but never reported its post-boot check"; any_action=true
    fi

    # OS-condition alerts fire for deploy-tier (critical service hosts) only;
    # node-tier OS status is recorded to Munin but not alerted, to avoid surprise
    # alert storms on newly-monitored inference hosts.
    if [[ "$tier" == "deploy" ]]; then
      [[ "$rr" == "yes" ]] && { alerts+=$'\n'"🔁 $short needs a REBOOT ($rrpkgs pkg(s)): $(ssh_pkglist "$target" "$use_observe")"; any_action=true; }
      [[ "${sec:-0}" -gt 0 ]] 2>/dev/null && { alerts+=$'\n'"🔒 $short has $sec security update(s) still pending"; any_action=true; }
      [[ "${uu:-0}" -eq 0 ]] 2>/dev/null && { alerts+=$'\n'"❗ $short: unattended-upgrades NOT installed"; any_action=true; }
      [[ "${disk:-0}" -ge "$DISK_WARN_PCT" ]] 2>/dev/null && { alerts+=$'\n'"💾 $short disk at ${disk}%"; any_action=true; }
      # A journal that reaches back less than JOURNAL_MIN_DAYS because it is at JOURNAL_CAP_PCT of
      # its cap loses weekly jobs' logs before the next run. Needs full access, a persistent
      # journal and a known window, usage and cap; a window that is short but still filling is not.
      # With a staged configuration that journald has not loaded, the running cap is unknown (it
      # may still be the old one): a short window then alerts with the restart hint instead.
      if [[ "$j_access" == full ]] && $j_persist && [[ -n "$j_span" ]] \
         && [[ "$j_span" -lt $((JOURNAL_MIN_DAYS * 86400)) ]]; then
        if [[ "$j_pending" == yes ]]; then
          alerts+=$'\n'"📜 $short journal keeps only ${j_days} days and its journald.conf change is not active yet (journald started before it): restart systemd-journald or reboot to apply it"; any_action=true
        elif [[ -n "$j_use_b" && -n "$j_max_b" && "$j_max_b" -gt 0 ]] \
           && [[ $((j_use_b * 100)) -ge $((j_max_b * JOURNAL_CAP_PCT)) ]]; then
          alerts+=$'\n'"📜 $short journal keeps only ${j_days} days at its cap (${j_use}/${j_max}): weekly jobs lose their logs; raise SystemMaxUse or quieten the noisiest unit"; any_action=true
        fi
      fi
    fi
    # Firmware-pending alerts fire for EVERY tier — surfacing a pending firmware
    # update is the point of the node sweep (brokkr#9, #12).
    [[ "${fw_pending:-0}" -gt 0 ]] 2>/dev/null && { alerts+=$'\n'"🧩 $short firmware update available ($fw_mech): ${fw_desc:-pending} — apply+reboot is a scheduled manual step"; any_action=true; }
  done

  echo
  echo "$summary"

  report_write "maintenance/os" "$RUN_DATE" "$summary" \
    "[\"maintenance\",\"os\",\"automated\"]"

  if $any_action && [[ -n "$alerts" ]]; then
    alert "🛠️ Brokkr OS maintenance ($RUN_DATE)${alerts}"
  fi
  echo
  $any_action && echo "Action needed (alert sent)." || echo "All hosts patched & healthy."
}

# Best-effort fetch of the reboot-required package list for the alert.
# Arg is a resolved target from resolve_remote ("LOCAL" or user@host).
ssh_pkglist() {  # target [use_observe]
  local target="$1" use_observe="${2:-false}" cmd='head -3 /var/run/reboot-required.pkgs 2>/dev/null | tr "\n" "," | sed "s/,$//"'
  if [[ "$target" == "LOCAL" ]]; then bash -c "$cmd" 2>/dev/null || true
  elif [[ "$use_observe" == true ]]; then ssh "${SSH_OPTS[@]}" "$target" reboot-pkgs 2>/dev/null || true
  else ssh "${SSH_OPTS[@]}" "$target" "$cmd" 2>/dev/null || true; fi
}

# ═════════════════════════════════════════════════════════════════════════════
# DEPS MODE
# ═════════════════════════════════════════════════════════════════════════════
run_deps() {
  echo "Brokkr npm dependency report — $TIMESTAMP (v$REPORT_VERSION)"
  echo

  local repos; repos="$(REGISTRY_PATH="$REGISTRY" QUERY=scan node --input-type=commonjs "$REGISTRY_JS")"
  local summary="npm outdated ($RUN_DATE):" grand_total=0 grand_major=0 checked=0 errors=0

  for repo in $repos; do
    local dir="$REPOS_DIR/$repo"
    if [[ ! -f "$dir/package.json" ]]; then
      log_verbose "skip $repo (no package.json under $dir)"; continue
    fi
    checked=$((checked + 1))
    local out rc counts total major
    # npm outdated exits 0 when up to date, 1 when packages ARE outdated, and
    # nonzero with empty/invalid stdout on a real error (network/registry).
    # Capture both stdout and exit code so a failed check isn't read as "0".
    set +e
    out="$(cd "$dir" && npm_config_cache="${npm_config_cache:-/tmp/npm-cache}" npm outdated --json 2>/dev/null)"
    rc=$?
    set -e
    counts="$(OUT="$out" RC="$rc" node --input-type=commonjs -e '
      const out=(process.env.OUT||"").trim(), rc=process.env.RC||"0";
      let o;
      try { o = out === "" ? {} : JSON.parse(out); }
      catch (e) { process.stdout.write("ERR"); process.exit(0); }
      // Error states (only when rc!=0): empty output, or npm error envelope
      // {"error":{code,summary,...}}. Distinguish that from a real dependency
      // literally named "error" (which has current/wanted/latest fields).
      const errEnv = o && o.error && typeof o.error === "object" &&
        !("latest" in o.error || "current" in o.error || "wanted" in o.error);
      if (rc !== "0" && (out === "" || errEnv)) { process.stdout.write("ERR"); process.exit(0); }
      let total=0, major=0;
      for (const k of Object.keys(o)) {
        const e = o[k];
        if (!e || typeof e !== "object") continue;   // skip non-dependency entries
        total++;
        const cur=(e.current||e.wanted||"0").split(".")[0];
        const lat=(e.latest||"0").split(".")[0];
        if (Number(lat) > Number(cur)) major++;
      }
      process.stdout.write(total+" "+major);
    ')"
    if [[ "$counts" == "ERR" ]]; then
      errors=$((errors + 1))
      printf "  %-16s CHECK FAILED (npm rc=%s)\n" "$repo" "$rc"
      summary+=$'\n'"  $repo: CHECK FAILED"
      report_write "maintenance/deps/$repo" "latest" \
        "$repo dependency check FAILED @ $TIMESTAMP (npm outdated rc=$rc)" \
        "[\"maintenance\",\"deps\",\"$repo\",\"automated\",\"error\"]"
      continue
    fi
    total="${counts%% *}"; major="${counts##* }"
    grand_total=$((grand_total + total)); grand_major=$((grand_major + major))

    printf "  %-16s outdated=%s (major=%s)\n" "$repo" "$total" "$major"
    summary+=$'\n'"  $repo: outdated=$total, major=$major"
    report_write "maintenance/deps/$repo" "latest" \
      "$repo outdated deps @ $TIMESTAMP: total=$total, major=$major" \
      "[\"maintenance\",\"deps\",\"$repo\",\"automated\"]"
  done

  summary+=$'\n'"TOTAL: $grand_total outdated across $checked repos ($grand_major major); $errors check error(s)"
  echo
  echo "$summary"

  report_write "maintenance/deps" "$RUN_DATE" "$summary" \
    "[\"maintenance\",\"deps\",\"automated\"]"

  if [[ "$grand_total" -gt 0 || "$errors" -gt 0 ]]; then
    alert "📦 Brokkr deps ($RUN_DATE): $grand_total outdated across $checked repos ($grand_major major bump(s)), $errors check error(s). Review & bump deliberately.${summary#npm outdated ($RUN_DATE):}"
  fi
  echo
  echo "Done — detect+report only, nothing auto-applied."
}

# ═════════════════════════════════════════════════════════════════════════════
# BREW MODE — reports a laptop Homebrew run forwarded over SSH from the laptop.
# Data arrives via env (heredoc-free single ssh command, robust under launchd):
#   BREW_SUMMARY_B64  base64 of the one-line summary
#   BREW_NCASKS       count of casks needing manual upgrade (>0 ⇒ Telegram)
#   BREW_ALERT        "1" if the laptop run had update/upgrade failures (⇒ Telegram)
# ═════════════════════════════════════════════════════════════════════════════
run_brew() {
  local summary ncasks balert
  summary="$(printf '%s' "${BREW_SUMMARY_B64:-}" | base64 -d 2>/dev/null || true)"
  [[ -n "$summary" ]] || summary="brew (laptop) @ $TIMESTAMP: (no summary provided)"
  ncasks="${BREW_NCASKS:-0}"
  case "$ncasks" in *[!0-9]*|'') ncasks=0 ;; esac
  balert="${BREW_ALERT:-0}"
  echo "$summary"

  report_write "maintenance/brew/laptop" "latest" "$summary" \
    "[\"maintenance\",\"brew\",\"laptop\",\"automated\"]"

  { [[ "$ncasks" -gt 0 ]] || [[ "$balert" == "1" ]]; } && alert "🍺 $summary"
  echo "Done."
}

case "$MODE" in
  os) run_os ;;
  deps) run_deps ;;
  brew) run_brew ;;
esac
