# scripts/

Operational and diagnostic helpers for the fleet.

## Layout

- `models/` — model download and packing helpers
- `bench/` — benchmark and stress helpers
- `diagnostics/` — log, traffic, and failure-diagnosis helpers
- `pxe/` — PXE client and netboot helpers
- `ops/` — host power and deployment helpers
- `gpu-probe/`, `pctv-tools/`, `jellyfin-tvdb-fix/`, `lib/` — self-contained tool suites

Scripts remaining at the root are referenced by host configs, docs, or other
scripts. If you move one, update those references in the same commit.
