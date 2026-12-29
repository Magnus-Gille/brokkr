#!/usr/bin/env bash
# Hermetic tests for scripts/workstation-client-drift.mjs (BROKKR-129).
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
SCRIPT="$REPO_ROOT/scripts/workstation-client-drift.mjs"
TMP="$(mktemp -d "${TMPDIR:-/tmp}/brokkr-client-drift-test.XXXXXX")"
trap 'rm -rf "$TMP"' EXIT

cat >"$TMP/inventory.json" <<'EOF'
{
  "schema_version": "v1",
  "clients": [
    {
      "id": "example-cli",
      "package": "@example/cli",
      "expected_source": "https://registry.npmjs.org",
      "host": "workstation.example",
      "upgrade_command": "npm install -g @example/cli@latest",
      "rollback_pin_template": "npm install -g @example/cli@{installed}"
    }
  ]
}
EOF
chmod 0600 "$TMP/inventory.json"

echo "1. Healthy client emits no nudge"
cat >"$TMP/obs-ok.json" <<'EOF'
{ "clients": { "example-cli": { "installed_version": "1.3.7", "published_version": "1.3.7", "gateway_min_version": "1.3.0" } } }
EOF
out="$(node "$SCRIPT" --inventory "$TMP/inventory.json" --observations "$TMP/obs-ok.json" --state-dir "$TMP/state")"
node -e '
  const r = JSON.parse(process.argv[1]);
  if (r.drifted !== 0 || r.unknown !== 0 || r.nudges_emitted !== 0 || r.findings[0].status !== "ok") process.exit(1);
' "$out"
echo "  PASS: healthy client"

echo "2. Incompatible drifted client emits one actionable nudge with upgrade + rollback pin"
cat >"$TMP/obs-drift.json" <<'EOF'
{ "clients": { "example-cli": { "installed_version": "1.2.0", "published_version": "1.3.7", "gateway_min_version": "1.3.0" } } }
EOF
out1="$(node "$SCRIPT" --inventory "$TMP/inventory.json" --observations "$TMP/obs-drift.json" --state-dir "$TMP/state")"
node -e '
  const r = JSON.parse(process.argv[1]);
  const f = r.findings[0];
  if (r.drifted !== 1 || r.nudges_emitted !== 1) process.exit(1);
  if (f.status !== "incompatible") process.exit(1);
  if (!f.nudge_message.includes("npm install -g @example/cli@latest")) process.exit(1);
  if (!f.nudge_message.includes("npm install -g @example/cli@1.2.0")) process.exit(1);
' "$out1"
echo "  PASS: first drift emits actionable nudge"

echo "3. Repeat run with identical drift is deduplicated (0 new nudges)"
out2="$(node "$SCRIPT" --inventory "$TMP/inventory.json" --observations "$TMP/obs-drift.json" --state-dir "$TMP/state")"
node -e '
  const r = JSON.parse(process.argv[1]);
  if (r.drifted !== 1 || r.nudges_emitted !== 0 || r.findings[0].deduplicated !== true) process.exit(1);
' "$out2"
echo "  PASS: repeat drift deduplicated"

echo "4. Newer published version emits a fresh nudge"
cat >"$TMP/obs-drift2.json" <<'EOF'
{ "clients": { "example-cli": { "installed_version": "1.2.0", "published_version": "1.3.8", "gateway_min_version": "1.3.0" } } }
EOF
out3="$(node "$SCRIPT" --inventory "$TMP/inventory.json" --observations "$TMP/obs-drift2.json" --state-dir "$TMP/state")"
node -e '
  const r = JSON.parse(process.argv[1]);
  if (r.nudges_emitted !== 1) process.exit(1);
' "$out3"
echo "  PASS: new version triggers fresh nudge"

echo "5. Recovery clears dedup state so future drift nudges again"
node "$SCRIPT" --inventory "$TMP/inventory.json" --observations "$TMP/obs-ok.json" --state-dir "$TMP/state" >/dev/null
out4="$(node "$SCRIPT" --inventory "$TMP/inventory.json" --observations "$TMP/obs-drift2.json" --state-dir "$TMP/state")"
node -e '
  const r = JSON.parse(process.argv[1]);
  if (r.nudges_emitted !== 1) process.exit(1);
' "$out4"
echo "  PASS: recovery resets dedup state"

echo "6. Numeric prerelease comparison (1.0.0-rc.2 < 1.0.0-rc.10) & malformed gateway_min fail-closed"
cat >"$TMP/obs-pre.json" <<'EOF'
{ "clients": { "example-cli": { "installed_version": "1.0.0-rc.2", "published_version": "1.0.0-rc.10", "gateway_min_version": "1.0.0-rc.10" } } }
EOF
out_pre="$(node "$SCRIPT" --inventory "$TMP/inventory.json" --observations "$TMP/obs-pre.json" --state-dir "$TMP/state-pre" --dry-run)"
node -e '
  const r = JSON.parse(process.argv[1]);
  if (r.findings[0].status !== "incompatible" || r.nudges_emitted !== 1) process.exit(1);
' "$out_pre"
[[ ! -e "$TMP/state-pre" ]]
echo "  PASS: numeric prerelease & --dry-run non-mutation"

cat >"$TMP/obs-bad-gw.json" <<'EOF'
{ "clients": { "example-cli": { "installed_version": "1.3.7", "published_version": "1.3.7", "gateway_min_version": "2.0" } } }
EOF
out_bad="$(node "$SCRIPT" --inventory "$TMP/inventory.json" --observations "$TMP/obs-bad-gw.json" --dry-run)"
node -e '
  const r = JSON.parse(process.argv[1]);
  if (r.unknown !== 1 || r.findings[0].status !== "unknown") process.exit(1);
' "$out_bad"
echo "  PASS: malformed gateway_min_version fails closed to unknown (never ok)"

echo "7. Missing client emits nudge; leading-zero SemVer rejected to unknown"
cat >"$TMP/obs-missing.json" <<'EOF'
{ "clients": {} }
EOF
out_miss="$(node "$SCRIPT" --inventory "$TMP/inventory.json" --observations "$TMP/obs-missing.json" --dry-run)"
node -e '
  const r = JSON.parse(process.argv[1]);
  if (r.findings[0].status !== "missing" || r.nudges_emitted !== 1) process.exit(1);
' "$out_miss"
cat >"$TMP/obs-leadzero.json" <<'EOF'
{ "clients": { "example-cli": { "installed_version": "01.02.03", "published_version": "1.2.3" } } }
EOF
out_lz="$(node "$SCRIPT" --inventory "$TMP/inventory.json" --observations "$TMP/obs-leadzero.json" --dry-run)"
node -e '
  const r = JSON.parse(process.argv[1]);
  if (r.findings[0].status !== "unknown") process.exit(1);
' "$out_lz"
echo "  PASS: missing client & leading-zero SemVer"

echo "8. Symlinks (inventory, observations, state-dir, dangling stateFile) & flag-swallowing fail closed (exit 2)"
ln -s "$TMP/inventory.json" "$TMP/inv-link.json"
rc=0; node "$SCRIPT" --inventory "$TMP/inv-link.json" --observations "$TMP/obs-ok.json" >/dev/null 2>&1 || rc=$?; [[ "$rc" -eq 2 ]]

ln -s "$TMP/obs-ok.json" "$TMP/obs-link.json"
rc=0; node "$SCRIPT" --inventory "$TMP/inventory.json" --observations "$TMP/obs-link.json" >/dev/null 2>&1 || rc=$?; [[ "$rc" -eq 2 ]]

ln -s "$TMP/state" "$TMP/state-link"
rc=0; node "$SCRIPT" --inventory "$TMP/inventory.json" --observations "$TMP/obs-ok.json" --state-dir "$TMP/state-link" >/dev/null 2>&1 || rc=$?; [[ "$rc" -eq 2 ]]

mkdir -p "$TMP/dangling-state"
ln -s "$TMP/does-not-exist" "$TMP/dangling-state/workstation-client-drift.json"
rc=0; node "$SCRIPT" --inventory "$TMP/inventory.json" --observations "$TMP/obs-ok.json" --state-dir "$TMP/dangling-state" --dry-run >/dev/null 2>&1 || rc=$?; [[ "$rc" -eq 2 ]]

rc=0; node "$SCRIPT" --inventory "$TMP/inventory.json" --observations "$TMP/obs-ok.json" --state-dir --dry-run >/dev/null 2>&1 || rc=$?; [[ "$rc" -eq 2 ]]
echo "  PASS: all symlink and flag-swallowing checks rejected (exit 2)"

echo "All workstation-client-drift tests passed."
