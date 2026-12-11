# AGENTS.md - ClawBots Development Instructions

## Project Overview

ClawBots is a containerized AI agent platform using Docker Compose. It orchestrates multiple services: ZeroClaw (agent core, candidate #1), Paperclip (agent platform, candidate #2), and SearXNG (search).

## Architecture

```
ZeroClaw (candidate #1) ─→ SearXNG (search)
Paperclip (candidate #2) ─→ SearXNG (search, via host)
Hermes (candidate #3) ────→ SearXNG (search, via SEARXNG_URL)
MausBot (candidate #4) ───→ own tooling (Caddy sidecar; no SearXNG wiring yet)
All candidates ──────────→ speech (speaches: OpenAI STT /v1/audio/transcriptions,
                               fast Piper/Kokoro TTS /v1/audio/speech)
All candidates ──────────→ Chatterbox (native host process, voice cloning/emotion;
                               http://host.docker.internal:8004/v1 — NOT in compose,
                               see docs/OPERATIONS.md §Voice)
```

Shared infra (`searxng`, `speech`) has **no profile** — always available to all
agent platforms. Chatterbox runs natively via `archive/chatterbox.sh` (archived
2026-12-11) because a
container on macOS can never reach the Apple GPU.

All services are configured via `.env` and are gated by **compose profiles**.

## Profiles Convention

- **Each agent candidate under test gets its own profile** (`zeroclaw`, `paperclip`, `hermes`, `mausbot`, …) so candidates can be started, stopped, and compared independently.
- **Shared infrastructure has no profile** (e.g. `searxng`) — it is always available to all agent platforms.
- Usage: `docker compose --profile <name> up -d`, or `docker compose up -d <service-name>` (naming a service enables its profile automatically).

## Development Rules

### Critical
- **NEVER modify `.env` directly** — only edit `.env.example`. The user will manually update `.env`.
- The `data/` directory is gitignored and contains runtime state. Do not modify files in `data/` during development.

### File Operations
- Configuration changes go in `docker-compose.yml` or service-specific configs.
- New services: add to `docker-compose.yml`, create config dir under `data/` if needed, add health checks.

### Testing
```bash
# Verify services start correctly (add the profiles you want to test)
docker compose --profile zeroclaw --profile paperclip up -d
docker compose ps

# Check logs for errors
docker compose logs <service-name>

# Health checks
bash tests/test-services.sh
```

## Operations

Operational lessons from running this stack in **prod** on the same host —
MausBot upgrades (GHCR tags lag releases), Bot API exposure over the tailnet,
backups, Docker/host gotchas, and why no TTS ships here — are in
[`docs/OPERATIONS.md`](docs/OPERATIONS.md). Read it before adding a service that
touches ports, sockets, bind mounts, or anything that synthesizes speech.

## Environment Variables

Refer to `.env.example` for all configurable options:
- `UID`/`GID`: Match host user
- `SEARXNG_PORT`: SearXNG port
- `TZ`: Timezone

## Adding Services

1. Add service definition to `docker-compose.yml`
2. **Candidates get `profiles: ["<candidate>"]`; shared infrastructure gets no profile**
3. Add health check
4. Reference env vars from `.env` using `${VAR}` syntax (candidate secrets are user-managed in `.env`, documented in `.env.example`)
5. Mount configs to `./data/<service>/` (writable) or read-only where appropriate
