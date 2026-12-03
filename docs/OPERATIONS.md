# Operations — lessons carried over from the prod deployment

Everything below was learned running **prod** on this host (same images, same
`data/` layout as this blueprint) and is written down so a fresh provision from
`dev/` does not rediscover it the hard way. Where a lesson changed the blueprint,
the change is noted — see `docker-compose.yml` and `.env.example`.

---

## Upgrading MausBot

**GHCR tags lag releases.** `v0.1.191` and `v0.1.192` were never published as
image tags — only `:latest` moved. So after every pull, confirm the image really
is the release you think it is:

```bash
docker inspect ghcr.io/milind-soni/openmausbot:latest \
  --format '{{index .Config.Labels "org.opencontainers.image.revision"}}'
# compare with the release tag on GitHub:
#   https://api.github.com/repos/milind-soni/OpenMausBot/git/ref/tags/<tag>
```

Before upgrading an existing install:

```bash
cp data/mausbot/.openmausbot/config.json \
   data/mausbot/.openmausbot/config.json.pre-<version>
```

MausBot also keeps the last ten `config.json.bak.<ts>` itself; restore with
`openmausbot config restore <name>` **while the server is stopped**.

After the upgrade verify: `/api/health` reports the new version, the doctor run
is clean (`checked / fixed / problems`), `OMB_*` env survived, and one
`POST /api/tts/speak` smoke test. Rollback = previous tag or digest (still in
local images) + `docker compose up -d mausbot`.

---

## Bot API and cross-server calls

What has to be true for another OpenMausBot install to call a bot here:

1. **`OMB_WEBHOOK_PUBLIC_URL` must be an address other machines can reach.**
   The Bot API card advertises `<OMB_WEBHOOK_PUBLIC_URL>/hooks/api/bots/<id>/messages`;
   the localhost default is unreachable from anywhere but this machine. (prod uses
   the node's `*.ts.net` name.)
2. **The front door must route `/hooks/*`** to the webhook receiver, not the app —
   see `mausbot-caddy/Caddyfile`. Otherwise the call lands on the SPA's
   `index.html` (a misleading `200`) or 404s.
3. **A tailnet identity** if the peer is on the tailnet: `docker compose
   --profile tailscale up -d` with `TS_AUTHKEY` set.

**Diagnosing a failed call** — the card's own call list is the first place to
look, not the caller's logs:

```bash
docker exec mausbot node -e 'fetch("http://127.0.0.1:8799/api/bots/<botId>/bot-api").then(r=>r.json()).then(j=>console.log(JSON.stringify(j.calls,null,1)))'
```

Failure modes seen in prod:

| status | reason | fix |
|---|---|---|
| 401 | `Invalid key` | wrong key on the calling side |
| 403 | `This bot's AI can't take Bot API calls. Choose another AI for this bot.` | change that bot's AI/engine |
| 200 | `reason: "Replied"` | working |

**TLS:** Tailscale-issued certs verify on a host that trusts Tailscale's CA; a
peer that does not will reject them. Fallback that works either way: plain
`http://<node>.<tailnet>.ts.net:8080` (tailnet-only, WireGuard in transit).

---

## Backups

`data/` is **gitignored**, so git protects the blueprint but **never** the runtime
state — bots, chats and SQLite live only there.

prod runs a nightly job (`03:30`, keep the newest 10 archives, `sha256sum -c`
read back from the NAS, dated logs kept 14 days). **This blueprint does not ship
one yet** — there is no data to protect until the stack is first used. When that
happens, port `prod/backup.sh`; it is nearly copy-paste:

- change the archive prefix (`prod-backup-` → `dev-backup-`) and `DEST_ROOT`;
- keep the exclusions — `data/tailscale/` applies only if the tailscale profile
  is used, `chatterbox/hf_cache/` no longer exists anywhere, `backups/` still
  must not nest;
- the cron line, the `KEEP_BACKUPS` / `PRUNE_DRY_RUN` / `PRUNE_ONLY` knobs and the
  two-tier verification (checksum, falling back to `stat` sizes with an explicit
  `PENDING` message) all carry over unchanged.

---

## Docker and host gotchas (each cost real time in prod)

**Root-owned files in a bind mount.** A service without `user:` runs as root and
writes root-owned state that the host user can neither read nor delete. `mausbot`
now sets `user: "${UID}:${GID}"` for exactly this reason. If it happens anyway,
delete through a throwaway root container instead of reaching for `sudo`:

```bash
docker run --rm --entrypoint sh -v "$PWD":/w alpine/socat:latest \
  -c 'rm -rf /w/the-root-owned-dir'
```

**`ports` + `network_mode: service:…` is refused** — `conflicting options: port
publishing and the container type network mode`. The publish has to sit on the
service that owns the namespace, which forces a recreate of that service.

**Container logs are UTC, the host is CET.** `docker logs` saying `08:27` while
`date` says `09:27` will send you looking in the wrong hour.

**A CIFS/NAS mount can refuse `rename()` (`EACCES`) and reopen of existing files
(`Stale file handle`)** while still accepting new writes. Rule that follows from
it: stage locally, copy across, then verify by reading back — never assume a
transfer finished because no error was printed.

---

## Voice (TTS)

This blueprint ships **no TTS**, deliberately — prod removed Chatterbox for cause:

| | |
|---|---|
| Chatterbox (removed from prod) | ~15 s for a short reply, ~65 s for 400 chars at ~390 % of its CPU cap on this host |
| `system` voices | **not available on Linux** — `systemVoicesAvailable()` returns true only for `darwin`/`win32`, and the image ships no speech binaries |
| ElevenLabs (shared key) | can **list** voices but not synthesise — a restricted key needs the *Text to Speech* permission |

So a fresh provision has no spoken replies until a working engine is chosen
deliberately. Revisit only if voice becomes a requirement.
