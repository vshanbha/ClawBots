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
# Shared infrastructure only (searxng — available to all agent platforms)
docker compose up -d

# Start candidates (shared infra starts automatically with them)
docker compose --profile zeroclaw up -d        # candidate #1
docker compose --profile paperclip up -d       # candidate #2
docker compose --profile zeroclaw --profile paperclip up -d   # both

# Equivalent — naming a service enables its profile
docker compose up -d zeroclaw paperclip
```

What runs:
- **zeroclaw** (profile `zeroclaw`, port 42617) - Agent orchestrator (candidate #1)
- **paperclip** (profile `paperclip`, port 3100) - Agent platform (candidate #2)
- **searxng** (no profile, port 5321) - Web search, shared by all candidates

> **Paperclip first run:** add two secrets to `.env` before starting (see `.env.example`):
> ```bash
> echo "BETTER_AUTH_SECRET=$(openssl rand -hex 32)" >> .env
> echo "PAPERCLIP_TOOL_ACTION_SIGNING_SECRET=$(openssl rand -hex 32)" >> .env
> ```
> Then start it, open `http://localhost:3100`, and **claim the instance** to create the first admin account. All Paperclip state (instance data, agent files, task workspaces) lives in `data/paperclip/`.

### 5. Verify Infrastructure
```bash
# Check all containers
docker compose ps

# Test services
curl "http://localhost:5321/search?q=test&format=json"
curl http://localhost:42617/health
curl -o /dev/null -w "%{http_code}\n" http://localhost:3100
```

If all checks pass, your infrastructure is up and running. Continue to [YOUR_FIRST_AGENT_SETUP.md](docs/YOUR_FIRST_AGENT_SETUP.md) to configure agents, models, channels, and skills.
