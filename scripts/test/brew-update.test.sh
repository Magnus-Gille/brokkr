#!/usr/bin/env bash
# Hermetic tests for scripts/brew-update.sh (BROKKR-192).
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
SCRIPT="$ROOT/scripts/brew-update.sh"
TMP="$(mktemp -d "${TMPDIR:-/tmp}/brokkr-brew-update-test.XXXXXX")" || exit 1
trap 'rm -rf "$TMP"' EXIT

BIN="$TMP/bin"; HOME_DIR="$TMP/home"; STATE="$TMP/state"; CALLS="$TMP/calls"
mkdir -p "$BIN" "$HOME_DIR/.config/brokkr" "$HOME_DIR/.config/grimnir" "$STATE"

cat >"$BIN/brew" <<'FAKE'
#!/usr/bin/env bash
printf 'brew %s\n' "$*" >>"$MOCK_CALLS"
case "$*" in
  update)
    [[ ! -e "$MOCK_DIR/update.fail" ]] || exit 1
    exit 0 ;;
  "outdated --formula --quiet")
    [[ ! -e "$MOCK_DIR/formula.fail" ]] || exit 1
    cat "$MOCK_DIR/formulae" 2>/dev/null || true
    exit 0 ;;
  "upgrade --formula")
    [[ ! -e "$MOCK_DIR/upgrade.fail" ]] || exit 1
    echo "upgraded formulae"
    exit 0 ;;
  "cleanup -s")
    exit 0 ;;
  "outdated --cask --quiet")
    [[ ! -e "$MOCK_DIR/cask.fail" ]] || exit 1
    cat "$MOCK_DIR/casks" 2>/dev/null || true
    exit 0 ;;
  *)
    echo "unexpected brew call: $*" >&2
    exit 99 ;;
esac
FAKE

cat >"$BIN/ssh" <<'FAKE'
#!/usr/bin/env bash
printf 'ssh %s\n' "$*" >>"$MOCK_CALLS"
if [[ -e "$MOCK_DIR/ssh.fail" ]]; then exit 255; fi
if [[ -e "$MOCK_DIR/ssh.fail.first" ]]; then
  rm -f "$MOCK_DIR/ssh.fail.first"
  exit 255
fi
exit 0
FAKE

cat >"$BIN/curl" <<'FAKE'
#!/usr/bin/env bash
printf 'curl %s\n' "$*" >>"$MOCK_CALLS"
[[ ! -e "$MOCK_DIR/curl.fail" ]] || exit 22
printf '200'
exit 0
FAKE

NODE_BIN="$(type -P node 2>/dev/null || true)"
if [[ -n "$NODE_BIN" ]]; then ln -s "$NODE_BIN" "$BIN/node"; fi

chmod 755 "$BIN/brew" "$BIN/ssh" "$BIN/curl"

PASS=0; FAIL=0
ok() { PASS=$((PASS + 1)); printf '  PASS  %s\n' "$1"; }
bad() { FAIL=$((FAIL + 1)); printf '  FAIL  %s\n' "$1" >&2; printf '        rc=%s out=%s\n' "${RC:-}" "${OUT:-}" >&2; }
check() { if eval "$2"; then ok "$1"; else bad "$1"; fi; }

reset() {
  rm -rf "$TMP/mock" "$STATE" "$HOME_DIR/.config/brokkr/brew-update.env" "$HOME_DIR/.config/grimnir/notify.env"
  mkdir -p "$TMP/mock" "$STATE"
  : >"$CALLS"
}

run() {
  OUT="$(env \
    PATH="$BIN:/usr/bin:/bin" \
    HOME="$HOME_DIR" \
    MOCK_DIR="$TMP/mock" \
    MOCK_CALLS="$CALLS" \
    BROKKR_BREW_BIN="$BIN/brew" \
    BROKKR_STATE_DIR="${TEST_STATE_DIR:-$STATE}" \
    BROKKR_BREW_ENV="$HOME_DIR/.config/brokkr/brew-update.env" \
    RATATOSKR_ENV="$TMP/no-ratatoskr.env" \
    NOTIFY_ENV="$HOME_DIR/.config/grimnir/notify.env" \
    bash "$SCRIPT" "$@" 2>&1)"
  RC=$?
}

echo "brew-update.test.sh"

# 1. Dry-run never upgrades, never calls ssh, never writes state.
reset
printf 'jq\nripgrep\n' >"$TMP/mock/formulae"
printf 'libreoffice\n' >"$TMP/mock/casks"
run --dry-run
check "dry-run exits 0" '[[ "$RC" -eq 0 ]]'
check "dry-run reports counts without upgrading" '[[ "$OUT" == *"2 formula(e) outdated; 1 cask(s) need manual upgrade: libreoffice"* ]]'
check "dry-run never runs brew update/upgrade or ssh" '! grep -Eq "^(brew (update|upgrade)|ssh )" "$CALLS"'
check "dry-run writes no state file" '[[ ! -e "$STATE/brew-update.json" ]]'

# 2. Normal run with SSH hop uses -- and /opt/brokkr/scripts/maintenance-report.sh brew.
reset
printf 'jq\n' >"$TMP/mock/formulae"
printf 'libreoffice\nblender\n' >"$TMP/mock/casks"
cat >"$HOME_DIR/.config/brokkr/brew-update.env" <<'ENV'
BROKKR_BREW_REPORT_HOPS="operator@control-node.example"
ENV
chmod 600 "$HOME_DIR/.config/brokkr/brew-update.env"
run
check "normal run exits 0" '[[ "$RC" -eq 0 ]]'
check "normal run upgrades formulae" 'grep -Fqx "brew upgrade --formula" "$CALLS"'
check "normal run forwards via SSH (-n --) to /opt/brokkr/scripts/maintenance-report.sh brew" \
  'grep -Fq -- "-n -o ConnectTimeout=10 -o BatchMode=yes -- operator@control-node.example" "$CALLS" && grep -Fq "/opt/brokkr/scripts/maintenance-report.sh brew" "$CALLS"'
check "normal run writes state file with ok result and ssh report status" \
  '[[ -f "$STATE/brew-update.json" ]] && grep -Fq "\"result\": \"ok\"" "$STATE/brew-update.json" && grep -Fq "\"report\": \"ssh:operator@control-node.example\"" "$STATE/brew-update.json"'

# 3. Multi-hop SSH fallback tries second hop when first fails.
reset
: >"$TMP/mock/ssh.fail.first"
cat >"$HOME_DIR/.config/brokkr/brew-update.env" <<'ENV'
BROKKR_BREW_REPORT_HOPS="operator@first.example operator@second.example"
ENV
chmod 600 "$HOME_DIR/.config/brokkr/brew-update.env"
run
check "multi-hop SSH falls back to second hop" \
  '[[ "$RC" -eq 0 ]] && grep -Fq "\"report\": \"ssh:operator@second.example\"" "$STATE/brew-update.json"'

# 4. SSH hop failure falls back to direct notify_telegram_confirmed with real message payload.
reset
printf 'libreoffice\n' >"$TMP/mock/casks"
: >"$TMP/mock/ssh.fail"
cat >"$HOME_DIR/.config/brokkr/brew-update.env" <<'ENV'
BROKKR_BREW_REPORT_HOPS="operator@control-node.example"
ENV
chmod 600 "$HOME_DIR/.config/brokkr/brew-update.env"
cat >"$HOME_DIR/.config/grimnir/notify.env" <<'ENV'
RATATOSKR_URL="http://127.0.0.1:3034/api/send"
RATATOSKR_SEND_API_KEY="fixture-send-key"
TELEGRAM_ALLOWED_USERS="123456"
ENV
chmod 600 "$HOME_DIR/.config/grimnir/notify.env"
run
check "SSH failure falls back to direct notify with summary payload when casks need upgrade" \
  '[[ "$RC" -eq 0 ]] && grep -Fq "libreoffice" "$CALLS" && grep -Fq "\"report\": \"notify-direct\"" "$STATE/brew-update.json"'

# 5. Unsafe permissions and symlinked brew-update.env are refused fail-closed before running brew.
reset
cat >"$HOME_DIR/.config/brokkr/brew-update.env" <<'ENV'
BROKKR_BREW_REPORT_HOPS="operator@control-node.example"
ENV
chmod 644 "$HOME_DIR/.config/brokkr/brew-update.env"
run
check "unsafe env file mode is refused before brew runs" '[[ "$RC" -eq 1 ]] && ! grep -Fq "brew " "$CALLS"'

reset
printf 'BROKKR_BREW_REPORT_HOPS="operator@control-node.example"\n' >"$TMP/real.env"
chmod 600 "$TMP/real.env"
ln -s "$TMP/real.env" "$HOME_DIR/.config/brokkr/brew-update.env"
run
check "symlinked env file is refused before brew runs" '[[ "$RC" -eq 1 ]] && ! grep -Fq "brew " "$CALLS"'

# 6. Invalid SSH hop (flag injection / glob) exits 64 before running brew.
reset
cat >"$HOME_DIR/.config/brokkr/brew-update.env" <<'ENV'
BROKKR_BREW_REPORT_HOPS="-oProxyCommand=evil"
ENV
chmod 600 "$HOME_DIR/.config/brokkr/brew-update.env"
run
check "invalid SSH hop entry is rejected with exit 64 before brew runs" '[[ "$RC" -eq 64 ]] && ! grep -Fq "brew " "$CALLS"'

# 7. Relative BROKKR_STATE_DIR is rejected with exit 64.
reset
TEST_STATE_DIR="relative/state" run
check "relative state dir is rejected with exit 64" '[[ "$RC" -eq 64 ]] && ! grep -Fq "brew " "$CALLS"'

# 8. Failed brew upgrade reports "attempted" (not "upgraded") and exits non-zero.
reset
printf 'jq\n' >"$TMP/mock/formulae"
: >"$TMP/mock/upgrade.fail"
run
check "failed brew upgrade reports attempted (not upgraded) and exits 1" \
  '[[ "$RC" -eq 1 && "$OUT" == *"attempted 1 formula(e)"* && "$OUT" != *"upgraded 1 formula(e)"* ]] && grep -Fq "\"result\": \"error\"" "$STATE/brew-update.json"'

# 9. Brew query failure exits non-zero and records error in state.
reset
: >"$TMP/mock/formula.fail"
run
check "failed brew query returns non-zero and marks error state" \
  '[[ "$RC" -eq 1 ]] && grep -Fq "\"result\": \"error\"" "$STATE/brew-update.json"'

echo "----"
echo "PASS=$PASS FAIL=$FAIL"
[[ "$FAIL" -eq 0 ]]
