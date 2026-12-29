#!/usr/bin/env python3
"""
root-disk-collector.py — Read-only root filesystem fill-level & weekly
top-consumers collector (BROKKR-186).

Never deletes or modifies user/application data. Reports sizes, paths, and
owners only (no file contents).

Modes:
  fill       Inspect local mount fill levels (warn >= 85%, crit >= 92%), write
             a machine-readable free-space JSON (0644) for downstream consumers,
             and optionally emit a Heimdall platform snapshot JSON.
  consumers  Run a one-filesystem (`du -0 -x -B1`) scan up to --max-depth, rank
             top-N directories by size and biggest 7-day growth against the
             0600 baseline, and write a 0600 JSON report.
"""

import argparse
import datetime as dt
import json
import os
import pwd
import subprocess
import sys
import tempfile


def now_iso(override=None):
    if override:
        return override
    return dt.datetime.now(dt.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def norm_no_trailing_slash(path_str):
    stripped = path_str.rstrip("/")
    return stripped if stripped else "/"


def validate_abs_path(path_str, label):
    if not path_str.startswith("/") or ".." in path_str.split("/"):
        raise ValueError(f"invalid {label}: {path_str}")
    return norm_no_trailing_slash(path_str)


def ensure_regular_target(path_str, label):
    clean = norm_no_trailing_slash(path_str)
    if os.path.islink(clean):
        raise ValueError(f"{label} must not be a symlink: {clean}")
    if os.path.exists(clean) and not os.path.isfile(clean):
        raise ValueError(f"{label} must be a regular file: {clean}")


def ensure_safe_dir(dir_path, label):
    clean = norm_no_trailing_slash(dir_path)
    if os.path.islink(clean):
        raise ValueError(f"{label} must not be a symlink: {clean}")
    if os.path.exists(clean) and not os.path.isdir(clean):
        raise ValueError(f"{label} must be a directory: {clean}")
    os.makedirs(clean, mode=0o755, exist_ok=True)
    if os.path.islink(clean) or not os.path.isdir(clean):
        raise ValueError(f"{label} invalid after create: {clean}")
    return clean


def atomic_write_json(path_str, payload, mode=0o644):
    clean = norm_no_trailing_slash(path_str)
    ensure_regular_target(clean, "output file")
    parent = os.path.dirname(os.path.abspath(clean))
    ensure_safe_dir(parent, "output parent directory")
    fd, tmp_path = tempfile.mkstemp(prefix=".brokkr-disk.", dir=parent)
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as fh:
            json.dump(payload, fh, indent=2, sort_keys=True)
            fh.write("\n")
            fh.flush()
            os.fsync(fh.fileno())
        os.chmod(tmp_path, mode)
        os.replace(tmp_path, clean)
    except Exception:
        try:
            os.unlink(tmp_path)
        except OSError:
            pass
        raise


def stat_mount(mount_path, mock_data=None):
    if mock_data is not None:
        if mount_path not in mock_data:
            raise ValueError(f"mock statvfs missing mount: {mount_path}")
        entry = mock_data[mount_path]
        total = int(entry["total_bytes"])
        avail = int(entry["avail_bytes"])
        free = int(entry.get("free_bytes", avail))
    else:
        if not os.path.ismount(mount_path):
            raise ValueError(f"path is not a mounted filesystem: {mount_path}")
        st = os.statvfs(mount_path)
        total = st.f_blocks * st.f_frsize
        free = st.f_bfree * st.f_frsize
        avail = st.f_bavail * st.f_frsize

    if total <= 0:
        raise ValueError(f"non-positive total bytes for mount {mount_path}")
    used = max(0, total - free)
    # Match df(1) percentage semantics: used / (used + avail)
    denom = used + avail
    used_pct = round((used * 100.0) / denom, 1) if denom > 0 else 100.0
    return {
        "mount": mount_path,
        "total_bytes": total,
        "used_bytes": used,
        "avail_bytes": avail,
        "avail_gib": round(avail / (1024 ** 3), 2),
        "used_pct": used_pct,
    }


def classify_fill(used_pct, warn_pct, crit_pct):
    if used_pct >= crit_pct:
        return "fail"
    if used_pct >= warn_pct:
        return "warn"
    return "pass"


def worst_status(statuses):
    if "fail" in statuses:
        return "fail"
    if "warn" in statuses:
        return "warn"
    return "pass"


def cmd_fill(args):
    if not (0 < args.warn_pct < args.crit_pct <= 100):
        raise ValueError("require 0 < warn-pct < crit-pct <= 100")

    mock_data = None
    if args.mock_statvfs:
        ensure_regular_target(args.mock_statvfs, "mock-statvfs")
        with open(args.mock_statvfs, "r", encoding="utf-8") as fh:
            mock_data = json.load(fh)

    ts = now_iso(args.now)
    mounts_out = []
    checks = []
    for raw_mount in args.mounts:
        mount = validate_abs_path(raw_mount, "mount path")
        info = stat_mount(mount, mock_data)
        status = classify_fill(info["used_pct"], args.warn_pct, args.crit_pct)
        info["status"] = status
        mounts_out.append(info)
        checks.append({
            "name": f"disk:{mount}",
            "status": status,
            "detail": f"{info['used_pct']}% used ({info['avail_gib']} GiB free; warn={args.warn_pct}% crit={args.crit_pct}%)",
        })

    overall = worst_status([m["status"] for m in mounts_out])
    free_space_doc = {
        "schema_version": "v1",
        "kind": "brokkr-root-disk-fill",
        "observed_at": ts,
        "thresholds": {"warn_pct": args.warn_pct, "crit_pct": args.crit_pct},
        "status": overall,
        "mounts": mounts_out,
    }
    if args.out_json:
        atomic_write_json(args.out_json, free_space_doc, mode=0o644)

    if args.out_heimdall:
        heimdall_doc = {
            "name": "brokkr",
            "namespace": "grimnir",
            "kind": "platform",
            "status": overall,
            "checks": checks,
        }
        atomic_write_json(args.out_heimdall, heimdall_doc, mode=0o644)

    sys.stdout.write(json.dumps(free_space_doc, indent=2, sort_keys=True) + "\n")
    return 0


def owner_of(path_str):
    try:
        uid = os.lstat(path_str).st_uid
    except OSError:
        return "unknown"
    try:
        return pwd.getpwuid(uid).pw_name
    except KeyError:
        return str(uid)


def scan_du(root_path, max_depth, mock_du_file=None):
    entries = []
    if mock_du_file:
        ensure_regular_target(mock_du_file, "mock-du")
        with open(mock_du_file, "r", encoding="utf-8") as fh:
            for line in fh:
                line = line.rstrip("\r\n")
                if not line:
                    continue
                parts = line.split("\t", 2)
                if len(parts) < 2:
                    continue
                try:
                    size_bytes = int(parts[0].strip())
                except ValueError:
                    continue
                dir_path = parts[1]
                if not dir_path:
                    continue
                owner = parts[2].strip() if len(parts) >= 3 and parts[2].strip() else owner_of(dir_path)
                entries.append({"path": dir_path, "size_bytes": size_bytes, "owner": owner})
        return entries

    proc = subprocess.run(
        ["du", "-0", "-x", "-B1", f"--max-depth={max_depth}", "--", root_path],
        capture_output=True,
        text=True,
        errors="replace",
        check=False,
    )
    # du exits 0 on clean walk, or 1 if a transient path vanished mid-walk;
    # signals (rc < 0) or fatal errors (rc >= 2) fail closed.
    if proc.returncode not in (0, 1) or not proc.stdout:
        raise RuntimeError(f"du failed (rc={proc.returncode}): {proc.stderr.strip()[:200]}")

    saw_root = False
    for record in proc.stdout.split("\0"):
        if not record:
            continue
        parts = record.split("\t", 1)
        if len(parts) != 2:
            continue
        try:
            size_bytes = int(parts[0].strip())
        except ValueError:
            continue
        dir_path = parts[1]
        if not dir_path:
            continue
        if dir_path == root_path:
            saw_root = True
        entries.append({"path": dir_path, "size_bytes": size_bytes, "owner": owner_of(dir_path)})

    if not saw_root:
        raise RuntimeError(f"du output truncated (root path {root_path} missing)")
    return entries


def cmd_consumers(args):
    root_path = validate_abs_path(args.root, "root path")
    if args.max_depth < 1 or args.max_depth > 8:
        raise ValueError("--max-depth must be between 1 and 8")
    if args.top < 1 or args.top > 100:
        raise ValueError("--top must be between 1 and 100")

    ts = now_iso(args.now)
    entries = scan_du(root_path, args.max_depth, args.mock_du)

    baseline_map = {}
    baseline_at = None
    baseline_exists = False
    baseline_path = None
    if args.state_dir:
        safe_state_dir = ensure_safe_dir(args.state_dir, "state-dir")
        baseline_path = os.path.join(safe_state_dir, "consumers-baseline.json")
        if os.path.exists(baseline_path) or os.path.islink(baseline_path):
            baseline_exists = True
            ensure_regular_target(baseline_path, "baseline file")
            with open(baseline_path, "r", encoding="utf-8") as fh:
                bdoc = json.load(fh)
            if bdoc.get("root") == root_path and bdoc.get("max_depth") == args.max_depth:
                baseline_at = bdoc.get("observed_at")
                for item in bdoc.get("entries", []):
                    if isinstance(item, dict) and isinstance(item.get("path"), str) and isinstance(item.get("size_bytes"), int):
                        baseline_map[item["path"]] = item["size_bytes"]

    top_by_size = sorted(entries, key=lambda e: (-e["size_bytes"], e["path"]))[: args.top]

    growth = []
    if baseline_map:
        for e in entries:
            prev = baseline_map.get(e["path"], 0)
            delta = e["size_bytes"] - prev
            if delta > 0:
                growth.append({
                    "path": e["path"],
                    "owner": e["owner"],
                    "size_bytes": e["size_bytes"],
                    "prev_bytes": prev,
                    "growth_bytes": delta,
                })
        growth.sort(key=lambda g: (-g["growth_bytes"], g["path"]))
        growth = growth[: args.top]

    report = {
        "schema_version": "v1",
        "kind": "brokkr-root-disk-consumers",
        "observed_at": ts,
        "root": root_path,
        "max_depth": args.max_depth,
        "baseline_observed_at": baseline_at,
        "top_by_size": top_by_size,
        "top_growth": growth,
    }

    # Keep consumer reports & baselines 0600 so root-traversed 0700 directory
    # names/sizes are never exposed to unprivileged local/agent accounts.
    if args.out_json:
        atomic_write_json(args.out_json, report, mode=0o600)

    if baseline_path and (not baseline_exists or args.update_baseline):
        atomic_write_json(
            baseline_path,
            {
                "schema_version": "v1",
                "observed_at": ts,
                "root": root_path,
                "max_depth": args.max_depth,
                "entries": entries,
            },
            mode=0o600,
        )

    sys.stdout.write(json.dumps(report, indent=2, sort_keys=True) + "\n")
    return 0


def main():
    parser = argparse.ArgumentParser(description="Brokkr read-only root disk fill & consumers collector")
    sub = parser.add_subparsers(dest="mode", required=True)

    p_fill = sub.add_parser("fill", help="Report filesystem fill levels and free space")
    p_fill.add_argument("--mounts", nargs="+", default=["/"], help="Local mount points to inspect")
    p_fill.add_argument("--warn-pct", type=float, default=85.0)
    p_fill.add_argument("--crit-pct", type=float, default=92.0)
    p_fill.add_argument("--out-json", default="", help="Path for machine-readable free-space JSON (0644)")
    p_fill.add_argument("--out-heimdall", default="", help="Path for Heimdall platform snapshot JSON (0644)")
    p_fill.add_argument("--mock-statvfs", default="", help="Test seam: JSON file mocking statvfs per mount")
    p_fill.add_argument("--now", default="", help="Test seam: ISO-8601 UTC timestamp override")

    p_cons = sub.add_parser("consumers", help="Report top directories by size and 7-day growth")
    p_cons.add_argument("--root", default="/")
    p_cons.add_argument("--max-depth", type=int, default=3)
    p_cons.add_argument("--top", type=int, default=20)
    p_cons.add_argument("--state-dir", default="", help="Directory holding 0600 consumers-baseline.json")
    p_cons.add_argument("--out-json", default="", help="Path for 0600 JSON report")
    p_cons.add_argument("--update-baseline", action="store_true", help="Refresh baseline after computing growth")
    p_cons.add_argument("--mock-du", default="", help="Test seam: TSV file mocking du output (bytes<TAB>path[<TAB>owner])")
    p_cons.add_argument("--now", default="", help="Test seam: ISO-8601 UTC timestamp override")

    args = parser.parse_args()
    try:
        if args.mode == "fill":
            return cmd_fill(args)
        return cmd_consumers(args)
    except Exception as exc:
        sys.stderr.write(f"brokkr root-disk-collector: {exc}\n")
        return 2


if __name__ == "__main__":
    sys.exit(main())
