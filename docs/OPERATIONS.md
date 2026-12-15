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
  is used, `data/speech/` is the HuggingFace whisper/Kokoro cache (`HF_HOME`;
  ~4.6 GB in prod, re-downloaded on the first STT/TTS request — model ids come
  from the repo-tracked `speech/model_aliases.json`), `chatterbox/hf_cache/` no
  longer exists anywhere, `backups/` still must not nest;
- every exclusion has to be added in all six places — both `find` prunes, the
  `tar --exclude` flags, the self-check grep, `SKIPPED.txt` and the in-backup
  README — or it will quietly leak back into the archive;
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
| `speech` (container, shared infra) | faster-whisper (STT) + Kokoro (TTS; the Piper fallbacks noted earlier are not currently installed) | OpenAI-compatible `POST /v1/audio/transcriptions`, `POST /v1/audio/speech` | STT default + **MausBot's TTS since 2026-12-06** (`model: tts-1`, Hindi voices `hm_*`/`hf_*`), 4–14 s |
| Chatterbox (native host process) | **Multilingual** (default) / Turbo (EN-only, faster) on MPS | `http://host.docker.internal:8004/v1` | **idle fallback since 2026-12-06** (see *Kokoro swap* below): voice cloning, emotion, `[laugh]` tags; ~10–31 s warm; known tail-hallucination issue |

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
- Chatterbox is managed by `archive/chatterbox.sh` (`setup|start|stop|status`)
  and a launchd plist (`archive/dev.clawbots.chatterbox.plist`) so it survives
  reboots; state lives in `data/chatterbox/` (HF cache, voices, logs, config).
  **Archived 2026-12-11** — disabled to reclaim the ~6.5 GB its idle process
  held on an exhausted machine (see `archive/README.md`); resurrect with
  `archive/chatterbox.sh start`.
- Tailnet access for both engines uses the host Tailscale app (this Mac already
  has a tailnet identity — the `tailscale` compose profile is for hosts without
  it):
  ```bash
  tailscale serve --bg --https=8443 http://127.0.0.1:9001   # speech (STT+TTS)
  tailscale serve --bg --https=8444 http://127.0.0.1:9001   # speech (Kokoro TTS for MausBot — was chatterbox :8004, see Kokoro swap)
  # → https://<node>.<tailnet>.ts.net:8443/v1  and  :8444/v1
  ```
- Neither engine has auth: tailnet ACLs are the security boundary; keep the
  binds loopback unless LAN exposure is deliberate (`SPEECH_BIND`).
- First `speech` request pulls whisper + voice models into `data/speech/`
  (HF cache); first Chatterbox start pulls ~4 GB into `data/chatterbox/`.

### Kokoro swap (2026-12-06): MausBot's voice now runs on `speech`

Chatterbox remains installed but **idle** on loopback `:8004`. MausBot's
voice path moved to Kokoro after Chatterbox burned too often in real use —
measured, not guessed:

- **The tail disturbance is a model-level bug, not configuration.** After text
  alignment completes the sampler keeps emitting — a junk burst ~0.5 s after
  the sentence (speech ends → gap → full-volume burst → cut). Reported upstream
  and still open: resemble-ai/chatterbox **#287** (canonical), #388, #271.
  Sampling knobs do not mitigate (measured failure rates on the same text:
  stock 1/5, `temperature 0.6` 0/6 burst + 1/6 hard-cut, `cfg_weight 0.8` 2/5).
  A generation-side trim at the analyzer's own `completed_at` fixed 5/5 in
  testing — deliberately **not** applied here (no patches on a pinned
  dependency); revisit if upstream wants it.
- **Intermittent HTTP 500 on longer replies.** The OpenAI endpoint derives
  `chunk_seed = seed + i`, so chunk 2 of any >120-char request gets a *fixed*
  seed; a sampler runaway at that seed (force-EOS at exactly step 391 every
  time) overruns the mel past the vocoder's MPS limit
  (`NotImplementedError: Output channels > 65536`) and fails the whole request
  — 5/5 measured. `PYTORCH_ENABLE_MPS_FALLBACK=1` does **not** cover that
  shape check (verified on torch 2.5.1, env var present in the process).
- **Latency:** 15–45 s per reply on MPS (Air thermals degrade further under
  sustained use) vs 4–14 s for Kokoro.

What changed:

- **Tailnet:** `tailscale serve --bg --https=8444 http://127.0.0.1:9001` —
  the port MausBot is configured with now proxies `speech`.
- **MausBot config (exactly one field):** provider stays `chatterbox` — that
  client is generic OpenAI-compatible (`POST /v1/audio/speech` +
  `GET /v1/audio/voices`, no key; "running Chatterbox" is only the docs'
  wording). The **model id is now `tts-1`** (repo-tracked alias →
  `speaches-ai/Kokoro-82M-v1.0-ONNX` in `speech/model_aliases.json`; speaches
  404s unknown ids such as the old default `chatterbox-turbo`).
- **Voices are per-language** — 4 Hindi (`hm_omega`/`hm_psi` male,
  `hf_alpha`/`hf_beta` female), 28 English, plus es/fr/it/ja/pt/zh. Circuit
  uses **`hm_omega`**; Chatterbox's `Alexander.wav` is rejected with 422.
  No cloning/emotion; mixed Hinglish keeps Hindi flowing but Hindi-accents
  English words (whisper round-trip confirmed). Kokoro is feedforward, so the
  Chatterbox tail-hallucination class cannot occur.
- **Idle unload:** speaches offloads the model after 300 s idle — the first
  request after a quiet spell pays ~10–20 s warm-up (log: *"Model … scheduling
  offload"*).

**Revert** (two fields + one command): `tailscale serve --bg --https=8444
http://127.0.0.1:8004`, clear MausBot's model id, set the bot voice back to a
Chatterbox voice (e.g. `Alexander.wav`), `archive/chatterbox.sh start`.

**Speed levers for Kokoro (measured 2026-12-11; reverted — voice sees light use):**

- Raising `deploy.limits.cpus: '2' → '4'` gave **2.3×** on synthesis
  (warm 9–10 s → 4.2–4.6 s for a 5.9 s clip; short clips ~2.5 s). Near-linear
  on this 10-core box (4P+6E). First lever to pull if voice latency matters.
- The idle-unload penalty is real but small: ONNX session re-init ≈ 1.5–2 s on
  top of synthesis (first reply after >5 min quiet). To disable it on the
  current image set **`WHISPER__TTL=-1`** — Kokoro's TTL is wired to
  `config.whisper.ttl` (upstream's own `# HACK`, `dependencies.py:63`);
  `TTS_MODEL_TTL=-1` is the documented knob in newer speaches (unknown env
  vars are ignored today, effective after the next image update).
- **GPU access is impossible while containerised** — Docker on macOS runs a
  Linux VM with no Metal/CoreML (no Apple equivalent of `--gpus`; verified:
  the container's onnxruntime offers only `CPUExecutionProvider`). A native
  install *can* reach CoreML — **tested 2026-12-11: it buys nothing.**
  CoreML on: 1.66–1.79 s warm; CoreML excluded: 1.64–1.68 s — identical
  (CoreML lists the provider but falls back to CPU for this model). Native's
  advantage over the container is CPU quota + no VM, not GPU.

**Latency battery (2026-12-11): text→voice target 1–2 s** — same Hindi
sentence (5.9 s audio), warm:

| path | warm | notes |
|---|---|---|
| speaches container, 2 CPU *(as shipped)* | ~9.5 s | current config |
| speaches container, 4 CPU | ~4.5 s | one-line, reverted (light use) |
| native speaches, 10 cores, no VM | **1.65 s** | same API/voices; leaves compose |
| native + CoreML (GPU/ANE) | 1.66–1.79 s | GPU adds ~0% (see above) |
| Piper `hi_IN-priyamvada`, native lib | **0.12 s** (46× realtime) | library only, no server |
| Piper inside speaches container (en voice) | **0.88 s** | exact OpenAI endpoint + `/v1/audio/voices` listing ✓ |

**Piper's one gap: Hindi is unavailable inside speaches.** speaches-ai
publishes 124 piper voice repos on HF — none `hi_IN` — and
`POST /v1/models/rhasspy%2Fpiper-voices` answers `"not found"` (multi-voice
repo not fetchable by id). Two compliant paths if Hindi piper is ever wanted:
(a) upstream request to publish `speaches-ai/piper-hi_IN-priyamvada-medium`
(their pipeline already publishes the rest → zero architecture change), or
(b) one off-the-shelf OpenAI-shaped wrapper service
(`kamilkrawiec/piper-tts-http-server` auto-downloads the voice;
`agjs/voicebox` runs piper+kokoro) — no custom glue.

**Status: Kokoro native + speaches is the leading candidate** (1.65 s, same
API, same voices, same quality) — but undecided, deliberately *not*
implemented; it would be a second native exception alongside Chatterbox.
To recreate the native test: `git clone speaches && uv sync`, then
`HF_HOME=<repo>/data/speech .venv/bin/python -m uvicorn --factory
--host 127.0.0.1 --port 9002 speaches.main:create_app`; for the CPU control
add `UNSTABLE_ORT_OPTS__EXCLUDE_PROVIDERS='["CoreMLExecutionProvider"]'`.
