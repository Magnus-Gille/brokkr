#!/usr/bin/env bash
# Hermetic tests for scripts/root-disk-collector.py (BROKKR-186).
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
COLLECTOR="$REPO_ROOT/scripts/root-disk-collector.py"
TMP="$(mktemp -d "${TMPDIR:-/tmp}/brokkr-root-disk-test.XXXXXX")"
trap 'rm -rf "$TMP"' EXIT

echo "1. Fill mode: pass (<85%), warn (89%), fail (93%) + Heimdall snapshot + free-space JSON"
cat >"$TMP/stat-pass.json" <<'EOF'
{ "/": { "total_bytes": 1000000000000, "avail_bytes": 300000000000, "free_bytes": 300000000000 } }
EOF
python3 "$COLLECTOR" fill --mounts / --warn-pct 85 --crit-pct 92 \
  --mock-statvfs "$TMP/stat-pass.json" --now "2026-12-29T12:00:00Z" \
  --out-json "$TMP/free-pass.json" --out-heimdall "$TMP/hd-pass.json" >/dev/null
python3 -c '
import json, sys
f = json.load(open(sys.argv[1]))
h = json.load(open(sys.argv[2]))
assert f["status"] == "pass" and f["mounts"][0]["used_pct"] == 70.0
assert f["mounts"][0]["avail_bytes"] == 300000000000
assert h["status"] == "pass" and h["checks"][0]["name"] == "disk:/"
' "$TMP/free-pass.json" "$TMP/hd-pass.json"
echo "  PASS: fill pass (<85%)"

cat >"$TMP/stat-warn.json" <<'EOF'
{ "/": { "total_bytes": 1000000000000, "avail_bytes": 110000000000, "free_bytes": 110000000000 } }
EOF
python3 "$COLLECTOR" fill --mounts / --warn-pct 85 --crit-pct 92 \
  --mock-statvfs "$TMP/stat-warn.json" --now "2026-12-29T12:00:00Z" \
  --out-json "$TMP/free-warn.json" --out-heimdall "$TMP/hd-warn.json" >/dev/null
python3 -c '
import json, sys
f = json.load(open(sys.argv[1]))
h = json.load(open(sys.argv[2]))
assert f["status"] == "warn" and f["mounts"][0]["used_pct"] == 89.0
assert h["status"] == "warn"
' "$TMP/free-warn.json" "$TMP/hd-warn.json"
echo "  PASS: fill warn (89%)"

cat >"$TMP/stat-fail.json" <<'EOF'
{ "/": { "total_bytes": 1000000000000, "avail_bytes": 70000000000, "free_bytes": 70000000000 } }
EOF
python3 "$COLLECTOR" fill --mounts / --warn-pct 85 --crit-pct 92 \
  --mock-statvfs "$TMP/stat-fail.json" --now "2026-12-29T12:00:00Z" \
  --out-json "$TMP/free-fail.json" --out-heimdall "$TMP/hd-fail.json" >/dev/null
python3 -c '
import json, sys
f = json.load(open(sys.argv[1]))
h = json.load(open(sys.argv[2]))
assert f["status"] == "fail" and f["mounts"][0]["used_pct"] == 93.0
assert h["status"] == "fail"
' "$TMP/free-fail.json" "$TMP/hd-fail.json"
echo "  PASS: fill crit (93%)"

echo "2. Consumers mode: top by size, 7-day growth, 0600 permissions, and max-depth mismatch safety"
printf '500000\t/var/lib/containers\troot\n200000\t/var/cache\troot\n100000\t/home/operator/models \toperator\n' >"$TMP/du-week1.tsv"
python3 "$COLLECTOR" consumers --root / --max-depth 3 --top 2 \
  --state-dir "$TMP/state" --mock-du "$TMP/du-week1.tsv" --now "2026-12-22T04:10:00Z" \
  --out-json "$TMP/cons-1.json" --update-baseline >/dev/null

printf '520000\t/var/lib/containers\troot\n200000\t/var/cache\troot\n450000\t/home/operator/models \toperator\n' >"$TMP/du-week2.tsv"
python3 "$COLLECTOR" consumers --root / --max-depth 3 --top 2 \
  --state-dir "$TMP/state" --mock-du "$TMP/du-week2.tsv" --now "2026-12-29T04:10:00Z" \
  --out-json "$TMP/cons-2.json" --update-baseline >/dev/null

python3 -c '
import json, os, stat, sys
r = json.load(open(sys.argv[1]))
assert r["baseline_observed_at"] == "2026-12-22T04:10:00Z"
assert len(r["top_by_size"]) == 2
assert r["top_by_size"][0]["path"] == "/var/lib/containers"
assert r["top_by_size"][0]["owner"] == "root"
assert r["top_growth"][0]["path"] == "/home/operator/models "
assert r["top_growth"][0]["growth_bytes"] == 350000
assert r["top_growth"][1]["path"] == "/var/lib/containers"
assert r["top_growth"][1]["growth_bytes"] == 20000
assert stat.S_IMODE(os.lstat(sys.argv[1]).st_mode) == 0o600
assert stat.S_IMODE(os.lstat(sys.argv[2]).st_mode) == 0o600
' "$TMP/cons-2.json" "$TMP/state/consumers-baseline.json"
echo "  PASS: top by size, trailing-space path preserved, 7-day growth, and 0600 permissions"

# Changing --max-depth must not compare against incompatible baseline
python3 "$COLLECTOR" consumers --root / --max-depth 4 --top 2 \
  --state-dir "$TMP/state" --mock-du "$TMP/du-week2.tsv" --now "2026-12-30T04:10:00Z" \
  --out-json "$TMP/cons-3.json" >/dev/null
python3 -c '
import json, sys
r = json.load(open(sys.argv[1]))
assert r["baseline_observed_at"] is None and r["top_growth"] == []
' "$TMP/cons-3.json"
echo "  PASS: mismatched max-depth ignores incompatible baseline"

echo "3. Symlinked output, trailing-slash symlinked state-dir, and option-like --root fail closed (exit 2)"
ln -s /dev/null "$TMP/out-link.json"
rc=0; python3 "$COLLECTOR" fill --mounts / --mock-statvfs "$TMP/stat-pass.json" --out-json "$TMP/out-link.json" >/dev/null 2>&1 || rc=$?; [[ "$rc" -eq 2 ]]

ln -s "$TMP/state" "$TMP/state-link"
rc=0; python3 "$COLLECTOR" consumers --root / --state-dir "$TMP/state-link/" --mock-du "$TMP/du-week1.tsv" >/dev/null 2>&1 || rc=$?; [[ "$rc" -eq 2 ]]

rc=0; python3 "$COLLECTOR" consumers --root="-x" --mock-du "$TMP/du-week1.tsv" >/dev/null 2>&1 || rc=$?; [[ "$rc" -eq 2 ]]
echo "  PASS: symlinked output, trailing-slash symlinked state-dir, and option-like --root rejected"

echo "All root-disk-collector tests passed."
