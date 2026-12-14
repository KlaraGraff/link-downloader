# Embedded Python Host (M1)

Reserved for Milestone M1 (`PLAN.md` §4 / §5.1):
- `PyHost.c` / `PyHost.h`: CPython 3.13 embedding entrypoints (`pyhost_start`, `pyhost_call`, `pyhost_set_host`).
- `ios_bridge.py`: iOS adapter layer dispatching into synced `android_bridge.py` and `app/` modules.
