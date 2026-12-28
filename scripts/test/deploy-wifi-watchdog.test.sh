#!/usr/bin/env bash
# Hermetic tests for scripts/deploy-wifi-watchdog.sh (BROKKR-197).
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"

TMP_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/brokkr-deploy-wifi-watchdog-test.XXXXXX")"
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

# Build a clean disposable git repo containing the deployer and its payload
FIX_REPO="$TMP_ROOT/repo"
mkdir -p "$FIX_REPO/scripts/lib" "$FIX_REPO/systemd"
cp "$REPO_ROOT/scripts/deploy-wifi-watchdog.sh" "$FIX_REPO/scripts/"
cp "$REPO_ROOT/scripts/wifi-watchdog.sh" "$FIX_REPO/scripts/"
cp "$REPO_ROOT/scripts/lib/deploy-source.sh" "$FIX_REPO/scripts/lib/"
cp "$REPO_ROOT/systemd/brokkr-wifi-watchdog.service.in" "$FIX_REPO/systemd/"
cp "$REPO_ROOT/systemd/brokkr-wifi-watchdog.timer" "$FIX_REPO/systemd/"
chmod +x "$FIX_REPO/scripts/deploy-wifi-watchdog.sh" "$FIX_REPO/scripts/wifi-watchdog.sh"

git -C "$FIX_REPO" init -q
git -C "$FIX_REPO" config user.email "test@example.invalid"
git -C "$FIX_REPO" config user.name "Brokkr Test"
git -C "$FIX_REPO" add .
git -C "$FIX_REPO" commit -q -m "fixture"
FIX_SHA="$(git -C "$FIX_REPO" rev-parse HEAD)"
FIX_PHYS="$(cd "$FIX_REPO" && pwd -P)"

echo "1. Rejects option-like --target (SSH option injection)"
rc=0
(cd "$FIX_PHYS" && BROKKR_EXPECTED_SOURCE="$FIX_PHYS" BROKKR_EXPECTED_COMMIT="$FIX_SHA" \
  bash "$FIX_PHYS/scripts/deploy-wifi-watchdog.sh" --target "-oProxyCommand=id") >/dev/null 2>&1 || rc=$?
assert_eq "option-like target rejected" "64" "$rc"

echo "2. Rejects root@host target"
rc=0
(cd "$FIX_PHYS" && BROKKR_EXPECTED_SOURCE="$FIX_PHYS" BROKKR_EXPECTED_COMMIT="$FIX_SHA" \
  bash "$FIX_PHYS/scripts/deploy-wifi-watchdog.sh" --target "root@wifi-host.example") >/dev/null 2>&1 || rc=$?
assert_eq "root@host rejected" "64" "$rc"

echo "3. Rejects symlinked entry-point path"
ln -s "$FIX_PHYS" "$TMP_ROOT/repo-link"
rc=0
(cd "$FIX_PHYS" && BROKKR_EXPECTED_SOURCE="$FIX_PHYS" BROKKR_EXPECTED_COMMIT="$FIX_SHA" \
  bash "$TMP_ROOT/repo-link/scripts/deploy-wifi-watchdog.sh" --target "operator@wifi-host.example") >/dev/null 2>&1 || rc=$?
assert_eq "symlinked entry point rejected" "64" "$rc"

echo "4. Rejects missing source binding"
rc=0
(cd "$FIX_PHYS" && env -u BROKKR_EXPECTED_SOURCE -u BROKKR_EXPECTED_COMMIT \
  bash "$FIX_PHYS/scripts/deploy-wifi-watchdog.sh" --target "operator@wifi-host.example") >/dev/null 2>&1 || rc=$?
if [[ "$rc" -ne 0 ]]; then
  pass "missing source binding rejected (rc=$rc)"
else
  fail "missing source binding should fail"
fi

echo "5. Dry-run renders service and timer with no leftover placeholders"
out="$(cd "$FIX_PHYS" && BROKKR_EXPECTED_SOURCE="$FIX_PHYS" BROKKR_EXPECTED_COMMIT="$FIX_SHA" \
  bash "$FIX_PHYS/scripts/deploy-wifi-watchdog.sh" --target "operator@wifi-host.example" --allow-reboot 1)"
assert_contains "dry-run header" "DRY-RUN brokkr-wifi-watchdog" "$out"
assert_contains "allow reboot rendered" "BROKKR_WIFI_ALLOW_REBOOT=1" "$out"
assert_contains "release dir pinned to sha" "/usr/local/lib/brokkr/wifi-watchdog/releases/$FIX_SHA/scripts/wifi-watchdog.sh" "$out"
if grep -qE '@[A-Z0-9_]+@' <<<"$out"; then
  fail "unrendered placeholder in dry-run output"
else
  pass "no unrendered placeholders in dry-run output"
fi

echo "6. Mocked --apply sends single BatchMode ssh tar stream with -- separator"
MOCK_BIN="$TMP_ROOT/mock-bin"
mkdir -p "$MOCK_BIN"
cat >"$MOCK_BIN/ssh" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >"$MOCK_SSH_ARGS"
cat >"$MOCK_SSH_STDIN"
exit 0
EOF
chmod +x "$MOCK_BIN/ssh"
(cd "$FIX_PHYS" && PATH="$MOCK_BIN:$PATH" MOCK_SSH_ARGS="$TMP_ROOT/ssh.args" MOCK_SSH_STDIN="$TMP_ROOT/ssh.tar" \
  BROKKR_EXPECTED_SOURCE="$FIX_PHYS" BROKKR_EXPECTED_COMMIT="$FIX_SHA" \
  bash "$FIX_PHYS/scripts/deploy-wifi-watchdog.sh" --target "operator@wifi-host.example" --allow-reboot 1 --apply) >/dev/null
ssh_args="$(cat "$TMP_ROOT/ssh.args")"
assert_contains "ssh uses BatchMode=yes" "-o BatchMode=yes" "$ssh_args"
assert_contains "ssh uses -- separator" "-- operator@wifi-host.example" "$ssh_args"
tar_list="$(tar -tf "$TMP_ROOT/ssh.tar")"
assert_contains "tar includes wifi-watchdog.sh" "wifi-watchdog.sh" "$tar_list"
assert_contains "tar includes service" "brokkr-wifi-watchdog.service" "$tar_list"
assert_contains "tar includes timer" "brokkr-wifi-watchdog.timer" "$tar_list"

echo
echo "Summary: $PASS passed, $FAIL failed"
[[ "$FAIL" -eq 0 ]]
