# Root disk fill-level and weekly top-consumers collector

`scripts/root-disk-collector.py` provides root-capable, **strictly read-only** storage
observability for Linux hosts where root-owned directories (such as container storage) hide
hundreds of GiB from unprivileged `du` runs (BROKKR-186).

## Guarantees

- **Read-only:** never deletes, prunes, or modifies application or container data.
- **Metadata only:** records directory sizes, paths, and owner names/UIDs only — never file contents.
- **Fail-closed:** rejects symlinked state/output paths and writes JSON atomically (`0644` for
  `fill` free-space/Heimdall outputs so unprivileged downstream services can read free space,
  `0600` for `consumers` reports and baselines so private `0700` directory trees are never exposed).

## Modes

1. **`fill`** (every 15 min via `brokkr-root-disk-fill.timer`):
   - Measures `/` (and any configured `--mounts`), alerting **warn at 85%** and **critical at 92%**.
   - Writes `/var/lib/brokkr/root-disk/free-space.json` (`avail_bytes`, `avail_gib`, `used_pct`,
     `status`) for pre-download free-space checks (e.g. 128 GiB staging headroom).
   - Emits a Heimdall platform snapshot JSON for per-host `root-disk-<node>` delivery.
2. **`consumers`** (weekly via `brokkr-root-disk-consumers.timer`, `Nice=19`, `IOSchedulingClass=idle`):
   - Runs one-filesystem `du -x -B1 --max-depth=3` and reports the top 20 directories by size and
     the top 20 biggest positive growth deltas against `consumers-baseline.json`.

## Host rollout note

Brokkr owns the collector and unit templates here. Installing onto the inference host requires
coordination through `gille-inference` (`INFER`) under ADR-010.
