# Owner-workstation global client drift detection

`scripts/workstation-client-drift.mjs` extends Brokkr's dependency visibility (BROKKR-129)
to globally installed CLI tools on owner workstations (for example inference or gateway CLIs
that are not part of a server-side service checkout).

## Contract

- **Detection and reporting only** (`maintenance-policy-contract v1`): never runs `npm install`
  or mutates the workstation automatically.
- **Inventory:** Keep the live inventory untracked on the operator host (mode `0600`), patterned
  after [`profiles/workstation-clients.example.json`](../profiles/workstation-clients.example.json).
  Each entry declares `id`, `package`, `expected_source`, `host`, `upgrade_command`, and
  `rollback_pin_template` (with `{installed}`).
- **Comparison:** Compares `installed_version` against `published_version` and optional
  `gateway_min_version`:
  - `incompatible` when `installed < gateway_min_version`
  - `drifted` when `installed < published_version`
  - `missing` when not installed
  - `ok` when up to date and compatible
- **Deduplicated nudges:** Persists a SHA-256 fingerprint per client in
  `${BROKKR_STATE_DIR}/workstation-client-drift.json`. A drifted client emits **one** actionable
  nudge containing the exact upgrade command and rollback pin; repeat runs with unchanged drift
  are deduplicated until the version changes or the client recovers to `ok`.
