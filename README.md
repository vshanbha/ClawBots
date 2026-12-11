# ClawBots

## Quick Start: Get Infrastructure Up and Running

### Prerequisites
- [Docker Desktop](https://www.docker.com/products/docker-desktop/) (macOS) or [Docker Engine](https://docs.docker.com/engine/install/) (Linux)
- Ollama (optional if using OpenCode) installed on host
- At least 8GB RAM recommended

### 1. Clone
```bash
git clone <repo-url>
cd ClawBots
```

### 2. Configure Environment
```bash
cp .env.example .env
```

Edit `.env` with your values:
```env
UID=$(id -u)
GID=$(id -g)
SEARXNG_PORT=5321
AGENT_NAME=<your_agent_name>
SHARED_WORKSPACE_HOST=<absolute_path_to_workspace>
SHARED_WORKSPACE_CONTAINER=/workspace
TZ=UTC
```

### 3. Pull Local Model (Optional - only if using local models)
```bash
ollama serve &
ollama pull lfm3:latest
```

### 4. Start Services

Services are split by **profiles** — shared infrastructure has no profile, each agent candidate has its own:

```bash
# Shared infrastructure only (searxng + speech — available to all agent platforms)
docker compose up -d

# Start candidates (shared infra starts automatically with them)
docker compose --profile zeroclaw up -d        # candidate #1
docker compose --profile paperclip up -d       # candidate #2
docker compose --profile hermes up -d          # candidate #3
docker compose --profile mausbot up -d         # candidate #4
docker compose --profile zeroclaw --profile paperclip --profile hermes --profile mausbot up -d  # all

# Equivalent — naming a service enables its profile
docker compose up -d zeroclaw paperclip hermes mausbot
```

What runs:
- **zeroclaw** (profile `zeroclaw`, port 42617) - Agent orchestrator (candidate #1)
- **paperclip** (profile `paperclip`, port 3100) - Agent platform (candidate #2)
- **hermes** (profile `hermes`, ports 8642/9119) - Hermes Agent by Nous Research (candidate #3)
- **mausbot** (profile `mausbot`, port 8080) + **mausbot-caddy** - OpenMausBot by mausbot.com (candidate #4, always tracks `latest`)
- **searxng** (no profile, port 5321) - Web search, shared by all candidates
- **speech** (no profile, port 9001, loopback) - OpenAI-compatible **STT + fast TTS** (faster-whisper + Piper/Kokoro), shared by all candidates

> **Paperclip first run:** add two secrets to `.env` before starting (see `.env.example`):
> ```bash
> echo "BETTER_AUTH_SECRET=$(openssl rand -hex 32)" >> .env
> echo "PAPERCLIP_TOOL_ACTION_SIGNING_SECRET=$(openssl rand -hex 32)" >> .env
> ```
> Then start it, open `http://localhost:3100`, and **claim the instance** to create the first admin account. All Paperclip state (instance data, agent files, task workspaces) lives in `data/paperclip/`.

> **Hermes first run:** add secrets to `.env` before starting (see `.env.example`):
> ```bash
> echo "HERMES_API_SERVER_KEY=$(openssl rand -hex 32)" >> .env
> echo "HERMES_DASHBOARD_BASIC_AUTH_USERNAME=admin" >> .env
> echo "HERMES_DASHBOARD_BASIC_AUTH_PASSWORD=$(openssl rand -hex 16)" >> .env
> echo "HERMES_DASHBOARD_BASIC_AUTH_SECRET=$(openssl rand -hex 32)" >> .env
> ```
> Then give it a model — either the interactive wizard (writes provider keys into `data/hermes/.env`):
> ```bash
> docker compose --profile hermes run --rm hermes setup
> ```
> or a **local endpoint, no account needed** (host Ollama):
> ```bash
> docker exec hermes hermes config set model.provider custom
> docker exec hermes hermes config set model.base_url http://host.docker.internal:11434/v1
> docker exec hermes hermes config set model.default <ollama-model-with-tools>
> ```
> Start it: dashboard at `http://localhost:9119` (basic auth), OpenAI-compatible API at `http://localhost:8642/v1` (bearer key), health at `http://localhost:8642/health`. All Hermes state lives in `data/hermes/`. Web search is pre-wired to the shared SearXNG via `SEARXNG_URL`.

> **MausBot first run:** no secrets — the image tracks `latest` on every `docker compose up` (`pull_policy: always`; note: upstream recommends *pinning* a release before the first start so a `main` build never writes your data — we chose `latest` deliberately, data lives in `./data/mausbot` and survives restarts/recreates regardless). Start it, then open `http://localhost:8080` (loopback-only) and **pair a device** (desktop app "Connect to another computer", or `docker compose exec mausbot openmausbot pair --label "<name>"`). Engine CLIs are **not baked into the published image** — after pairing install/sign in engines via Settings → AI → Providers. All state lives in `data/mausbot/`; the official Caddy sidecar (`mausbot-caddy`) fronts the loopback-only server.

### Voice pipeline (STT + TTS)

Two engines, both OpenAI-compatible, split by measured role (details: [`docs/OPERATIONS.md`](docs/OPERATIONS.md) §Voice):

- **speech** (compose, shared infra, `http://localhost:9001/v1`): **STT** via `POST /v1/audio/transcriptions` (faster-whisper) and **TTS** via `POST /v1/audio/speech` (Kokoro-82M — 54 voices incl. 4 Hindi, per-language, 4–14 s; Piper was removed earlier). **Since 2026-12-06 this is MausBot's voice backend** — model id `tts-1`, tailnet `:8444` (see [`docs/OPERATIONS.md`](docs/OPERATIONS.md) §Voice · *Kokoro swap*). First request downloads models into `data/speech/`.
- **Chatterbox** (native host process, `http://host.docker.internal:8004/v1`): **idle fallback since 2026-12-06** — MausBot's voice moved to Kokoro (tail-hallucination bug upstream + 15–45 s latency, see `docs/OPERATIONS.md` §Voice). Still what Kokoro can't do: **voice cloning, emotion control, `[laugh]`-style tags** across 23 languages incl. Hindi (Multilingual, ~10–31 s warm on this Air); the **Turbo** engine (~4 s, English-only) can be hot-swapped in the Web UI or via `model.repo_id` in `data/chatterbox/server/config.yaml` + restart. **Never switch engines by passing a different `model` in an API request** — it blocks the server (see `docs/OPERATIONS.md` §Voice). **Not in compose** — Docker on macOS can never reach the Apple GPU. Manage with `archive/chatterbox.sh setup|start|stop|status` (archived 2026-12-11 — disabled to reclaim its idle memory; launchd, state in `data/chatterbox/`).

Tailnet access (host Tailscale app; both binds stay loopback):
```bash
tailscale serve --bg --https=8443 http://127.0.0.1:9001   # speech
tailscale serve --bg --https=8444 http://127.0.0.1:9001   # speech (Kokoro for MausBot; was chatterbox — see OPERATIONS §Voice)
# → https://<node>.<tailnet>.ts.net:8443/v1  and  :8444/v1
```

### 5. Verify Infrastructure
```bash
# Check all containers
docker compose ps

# Test services
curl "http://localhost:5321/search?q=test&format=json"
curl http://localhost:42617/health
curl -o /dev/null -w "%{http_code}\n" http://localhost:3100
curl http://localhost:8642/health
curl http://localhost:8080/api/health
curl http://localhost:9001/v1/models          # speech (STT+TTS)
curl http://localhost:8004/api/ui/initial-data # chatterbox (if running)
```

If all checks pass, your infrastructure is up and running. Continue to [YOUR_FIRST_AGENT_SETUP.md](docs/YOUR_FIRST_AGENT_SETUP.md) to configure agents, models, channels, and skills.
