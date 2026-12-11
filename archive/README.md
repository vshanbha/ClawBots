# archive/

Parked, still-runnable tooling for services that are **disabled but not
deleted** — kept so resurrection is one command, not one re-implementation.

- **`chatterbox.sh` + `dev.clawbots.chatterbox.plist`** — native Chatterbox
  TTS server (launchd). Archived 2026-12-11: idle since MausBot's voice moved
  to Kokoro, and the "idle" server held ~6.5 GB private memory on an
  exhausted machine. State/models remain in `data/chatterbox/`.
  Resurrect with `archive/chatterbox.sh start` (regenerates the LaunchAgent);
  stop again with `archive/chatterbox.sh stop` + delete
  `~/Library/LaunchAgents/dev.clawbots.chatterbox.plist` (stop alone does not
  survive a login — the plist re-loads then).

Note: these scripts assume they live in a **single-level** directory under the
repo root (`dirname/..` = repo root). Move them deeper only with a matching
path fix.
