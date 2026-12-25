#!/usr/bin/env bash
# Hermetic tests for launchd/install-brew-update.sh and launchd/io.grimnir.brokkr.brew-update.plist (BROKKR-192).
# shellcheck disable=SC2034 # assertions consume PLIST/REL/OUT/RC through eval
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
TMP="$(mktemp -d "${TMPDIR:-/tmp}/brokkr-launchd-brew-test.XXXXXX")" || exit 1
trap 'rm -rf "$TMP"' EXIT

REPO="$TMP/repo"
HOME_DIR="$TMP/home"
BIN="$TMP/bin"
CALLS="$TMP/calls"
mkdir -p "$REPO/launchd" "$REPO/scripts/lib" "$HOME_DIR" "$BIN"

cp "$ROOT/launchd/install-brew-update.sh" "$REPO/launchd/"
cp "$ROOT/launchd/io.grimnir.brokkr.brew-update.plist" "$REPO/launchd/"
cp "$ROOT/scripts/brew-update.sh" "$REPO/scripts/"
cp "$ROOT/scripts/lib/private-env.sh" "$REPO/scripts/lib/"
cp "$ROOT/scripts/lib/notify.sh" "$REPO/scripts/lib/"

git -C "$REPO" init -q
git -C "$REPO" config user.name "Test"
git -C "$REPO" config user.email "test@example.com"
git -C "$REPO" add .
git -C "$REPO" commit -q -m "fixture"
REV="$(git -C "$REPO" rev-parse HEAD)"

cat >"$BIN/uname" <<'FAKE'
#!/usr/bin/env bash
echo Darwin
FAKE
cat >"$BIN/launchctl" <<'FAKE'
#!/usr/bin/env bash
printf 'launchctl %s\n' "$*" >>"$MOCK_CALLS"
if [[ "${1:-}" == print ]]; then
  if [[ -e "$MOCK_DIR/running" ]]; then
    echo "    state = running"
    exit 0
  fi
  if [[ -e "$MOCK_DIR/loaded" ]]; then
    echo "    state = waiting"
    exit 0
  fi
  exit 113
fi
exit 0
FAKE
chmod 755 "$BIN/uname" "$BIN/launchctl"

PASS=0; FAIL=0
ok() { PASS=$((PASS + 1)); printf '  PASS  %s\n' "$1"; }
bad() { FAIL=$((FAIL + 1)); printf '  FAIL  %s\n' "$1" >&2; printf '        rc=%s out=%s\n' "${RC:-}" "${OUT:-}" >&2; }
check() { if eval "$2"; then ok "$1"; else bad "$1"; fi; }

mkdir -p "$TMP/mock"
run_inst() {
  : >"$CALLS"
  OUT="$(env PATH="$BIN:/usr/bin:/bin" HOME="${TEST_HOME:-$HOME_DIR}" MOCK_DIR="$TMP/mock" MOCK_CALLS="$CALLS" \
    bash "$REPO/launchd/install-brew-update.sh" "$@" 2>&1)"
  RC=$?
}

echo "launchd-brew-update.test.sh"

run_inst install
PLIST="$HOME_DIR/Library/LaunchAgents/io.grimnir.brokkr.brew-update.plist"
REL="$HOME_DIR/.local/lib/brokkr/brew-update/releases/$REV"
check "install succeeds and renders plist" '[[ "$RC" -eq 0 && -f "$PLIST" ]]'
check "install copies all 3 committed files into release" '[[ -x "$REL/scripts/brew-update.sh" && -f "$REL/scripts/lib/private-env.sh" && -f "$REL/scripts/lib/notify.sh" ]]'
check "rendered plist has no unrendered placeholders" '! grep -Eq "__RELEASE__|__HOME__" "$PLIST"'
check "rendered plist points at exact release SHA" 'grep -Fq "$REL/scripts/brew-update.sh" "$PLIST"'
check "install calls bootout, bootstrap, enable" 'grep -Fq "launchctl bootstrap" "$CALLS" && grep -Fq "launchctl enable" "$CALLS"'

: >"$TMP/mock/running"
run_inst install
rm -f "$TMP/mock/running"
check "install refuses while job is running" '[[ "$RC" -eq 1 && "$OUT" == *"running an update right now"* ]]'

echo "# dirty" >>"$REPO/scripts/brew-update.sh"
run_inst install
git -C "$REPO" checkout -- scripts/brew-update.sh
check "install refuses uncommitted changes in updater" '[[ "$RC" -eq 1 && "$OUT" == *"uncommitted changes"* ]]'

TEST_HOME="/bad#home" run_inst install
check "install refuses unsafe HOME character" '[[ "$RC" -eq 1 && "$OUT" == *"cannot be rendered"* ]]'

run_inst uninstall
check "uninstall removes plist and calls bootout" '[[ "$RC" -eq 0 && ! -e "$PLIST" ]] && grep -Fq "launchctl bootout" "$CALLS"'

echo "----"
echo "PASS=$PASS FAIL=$FAIL"
[[ "$FAIL" -eq 0 ]]
