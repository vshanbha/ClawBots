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

## Voice (STT / TTS)

Two engines, deliberately split — each has a measured role:

| service | engines | endpoints | role |
|---|---|---|---|
| `speech` (container, shared infra) | faster-whisper (STT) + Piper/Kokoro (TTS) | OpenAI-compatible `POST /v1/audio/transcriptions`, `POST /v1/audio/speech` | STT default + instant TTS fallback (`en_GB-alan-medium` + `hi_IN-priyamvada-medium`), real-time+ on CPU |
| Chatterbox (native host process) | **Multilingual** (default) / Turbo (EN-only, faster) on MPS | `http://host.docker.internal:8004/v1` | primary TTS: voice cloning, emotion, `[laugh]` tags; ~10–31 s warm |

### Why Chatterbox is NOT a compose service (measured, not guessed)

| path | short reply | notes |
|---|---|---|
| prod, GPU-less box, CPU container | **~15 s** (~65 s / 400 chars, 390 % CPU cap) | the numbers that got it removed |
| container on **this Mac** | ~same | Docker on macOS runs containers in a Linux VM that never sees the Apple GPU — no Metal passthrough, no equivalent of the NVIDIA container toolkit. A containerised Chatterbox here reproduces the prod numbers. |
| native + PyTorch **MPS**, Multilingual engine (what runs) | **~10–31 s** warm (measured on this MacBook Air; first-ever call ~34 s) | the deliberate exception to "everything in compose"; covers EN + HI |
| native + MPS, Turbo engine (opt-in) | ~4–5 s warm | faster English-only alternative — switch via UI dropdown or `model.repo_id` + restart (never per-request `model`) |
| native + CoreML/ONNX **Turbo** port | ~1.0–1.5 s | English-only — no Hindi; upgrade path if EN latency ever matters |

Also ruled out earlier: `system` voices (not available in Linux containers —
`systemVoicesAvailable()` is true only for darwin/win32, and the image ships no
speech binaries) and ElevenLabs (a restricted key can list voices but not
synthesize — it needs the *Text to Speech* permission).

### Operations

- **The server serializes everything behind one generation.** While any
  synthesis runs, *all* other endpoints hang — UI data, `/v1/audio/voices`
  (looks like "there are no voices"), other API calls — until it completes
  (measured: a throttled long run blocked everything for 320 s). Not
  engine-specific; plan for one-at-a-time usage, and don't diagnose an empty
  voice dropdown while a generation is in flight.
- **Engine switching: UI dropdown or `model.repo_id` + restart ONLY.** Passing a
  different `model` in a `/v1/audio/speech` request while another engine is
  loaded triggers a blocking hot-swap: the request hangs (300 s+ timeout seen),
  and the server stops answering other callers until the load finishes. Measured
  the hard way — switch engines the clean way.
- **Hindi is verified working** (2026-12-03): Multilingual generated a Hindi
  sentence that whisper transcribed back as Hindi (auto-detect romanized
  *"Namaste, yet chatterbox hey…"*; forced `language=hi` returned Devanagari).
  **Hindi is the default language** — `generation_defaults.language: hi` (set
  from the UI; the UI selector persists to this key, not `ui_state`), and
  API calls that omit `language` are Hindi: verified both directions (Hindi
  text → Hindi audio, English text → clean English — the model infers from the
  text, `language` is only a hint). Quality check by ear: `afplay` the sample —
  whisper-small's Hindi transcript was slightly garbled, which is as likely its
  own weakness as the audio's.
- **Latency degrades hard under sustained use** (Air thermals): ~24 s warm →
  138 s after an hour of continuous generation. Let it idle before diagnosing
  any latency regression.
- Chatterbox is managed by `ops/chatterbox.sh` (`setup|start|stop|status`) and
  a launchd plist (`ops/dev.clawbots.chatterbox.plist`) so it survives reboots;
  state lives in `data/chatterbox/` (HF cache, voices, logs, config).
- Tailnet access for both engines uses the host Tailscale app (this Mac already
  has a tailnet identity — the `tailscale` compose profile is for hosts without
  it):
  ```bash
  tailscale serve --bg --https=8443 http://127.0.0.1:9001   # speech (STT+TTS)
  tailscale serve --bg --https=8444 http://127.0.0.1:8004   # chatterbox
  # → https://<node>.<tailnet>.ts.net:8443/v1  and  :8444/v1
  ```
- Neither engine has auth: tailnet ACLs are the security boundary; keep the
  binds loopback unless LAN exposure is deliberate (`SPEECH_BIND`).
- First `speech` request pulls whisper + voice models into `data/speech/`
  (HF cache); first Chatterbox start pulls ~4 GB into `data/chatterbox/`.
