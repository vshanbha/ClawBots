# Restore — recompose the prod stack from a nightly backup

Compiled 2026-12-19 from the runbook shipped inside every archive
(`prod/backup.sh`, "README that ships inside the backup"), `prod/NOTES.md`,
`prod/backups/README.md`, `docs/OPERATIONS.md`, and `AGENTS.md`.

**Scope:** restore `/home/vishal/workspace/blog-space/clawbot/clawbot-container/prod`
on this or a fresh host from `/mnt/router/nas/ClawBots/prod-backup-<UTC>/`.

> Status: documented, **not restore-tested**. No full restore drill is recorded in
> `prod/NOTES.md`. Do a dry run into a throwaway directory before trusting any of
> this in anger. Nothing in this file has been executed by the assistant.

---

## 1. Pick an archive and verify it first

The newest 10 archives live on the NAS (`prod-backup-*`, UTC name). The local logs
are in `prod/backups/log/backup-YYYY-MM-DD.log` (14 days kept). Most recent at the
time of writing:

| Archive | `prod.tar.gz` | Total folder |
|---|---|---|
| `prod-backup-20261219T023001Z` | 2,854,455,193 B (~2.7 GiB) | ~2.8 GiB |
| `prod-backup-20261218T023001Z` | 2,833,291,911 B (~2.7 GiB) | ~2.7 GiB |

Verify **before** restoring:

```bash
cd /mnt/router/nas/ClawBots/prod-backup-20261219T023001Z
sha256sum -c SHA256SUMS.txt
```

Known CIFS problem: the share often refuses to reopen files it just wrote
(`Stale file handle`). If that happens, remount the share and retry:

```bash
sudo umount /mnt/router && sudo mount /mnt/router
```

Every run since 2026-12-11 has fallen back to a size-only comparison and is
marked `content verification: PENDING` — so **content verification has not been
proved** on any recent archive until this command succeeds.

---

## 2. What you get, and what you must supply

Inside each archive:

| File | Contents |
|---|---|
| `prod.tar.gz` | whole `prod/` tree: compose, `.env`, scripts, and every bot's data |
| `MANIFEST.txt` | every file in `prod.tar.gz` |
| `tailscale-state.tar.gz` | `/var/lib/tailscale` captured from inside the container |
| `README.md`, `SKIPPED.txt`, `context.txt`, `docker-ps.txt`, `compose-services*.txt` | the runbook, exclusions, and machine state at backup time |
| `SHA256SUMS.txt`, `filelist.txt` | checksums and the input list |

Deliberately **not** in `prod.tar.gz`:

- **Docker images** — `zeroclaw` (locally built), `searxng`, `speech`, `mausbot`,
  `mausbot-caddy`, `tailscale`. Restored via `docker compose pull` / `build`.
- **`data/speech/`** (~4.6 GB whisper/Kokoro HuggingFace cache, `HF_HOME`) —
  re-downloaded on the first STT/TTS request. `whisper/model_aliases.json` *is* in
  the archive, so ids like `tts-1` / `ggml-small` still resolve. HuggingFace must
  be reachable.
- **`chatterbox/hf_cache/`** (~3.8 GB) — re-downloaded on first start, if
  Chatterbox is ever brought back.
- **`data/tailscale/`** — root-owned on the host, unreadable by this user; use
  `tailscale-state.tar.gz` instead.
- **`backups/`** — local state snapshots, excluded so they don't nest.

---

## 3. Full restore on a fresh machine

This is the runbook from the in-backup `README.md`, with the stale parts called out.

```bash
# 1. The directory MUST be named `prod`.
mkdir -p <dest>/clawbot-container/prod
cd <dest>/clawbot-container/prod
tar -xzf <archive>/prod.tar.gz -C .

# 2. Edit .env for the new host BEFORE starting anything (see caveats below).
#    In dev/, .env.example is the source of truth; never edit dev/.env by hand.

# 3. Images and the locally built one.
cd <dest>/clawbot-container
docker compose -f prod/docker-compose.yml --project-directory prod pull
docker compose -f prod/docker-compose.yml --project-directory prod build zeroclaw
docker compose -f prod/docker-compose.yml --project-directory prod up -d

# 4. Tailscale identity: keep node name `clawbot-prod` and its tailnet IP.
#    Untar tailscale-state.tar.gz into ${TS_STATE_DIR} before/around starting tailscale.

# 5. Chatterbox — SKIP unless deliberately resurrecting it (see caveats).
cd prod/chatterbox && docker compose -p chatterbox up -d
```

`prod/docker-compose.yml` has no profiles; all its services start with `up -d`.
The `dev/` tree is a blueprint with profiles — see `AGENTS.md`.

### `.env` fields to check on a new host

- `SHARED_WORKSPACE_HOST` — absolute host path bind-mounted into zeroclaw; must
  exist or zeroclaw will not start.
- `UID` / `GID` — must match the new host user or mausbot writes wrong-owned files.
- Ports `8799`, `5321`, `8004`, `8080`, … must be free.
- `TS_AUTHKEY` — only needed if you *don't* restore the Tailscale state; otherwise
  `.env` re-auths as a brand-new node and the old one lingers logged out.

Secrets travel with this archive: `.env` (`TS_AUTHKEY`) and
`data/mausbot/.openmausbot/config.json` (ElevenLabs and OpenCode keys). Treat the
archive accordingly.

---

## 4. Restore state only (same machine)

For a config/DB regression without rebuilding the stack:

```bash
cd <repo>/prod
docker compose stop mausbot
# extract selectively from prod.tar.gz, then:
docker compose up -d mausbot
```

MausBot's own rolling config backups (last 10) are a safer first stop:

```bash
docker compose exec mausbot openmausbot config backups   # list
docker compose stop mausbot
docker compose exec mausbot openmausbot config restore latest
docker compose up -d mausbot
```

There is also a one-off local state snapshot at
`prod/backups/mausbot-state-2026-12-02-v0.1.192.tar.gz` with its own instructions
in `prod/backups/README.md` (restore with `tar -xzf ... -C data/mausbot/.openmausbot`).

### Caveat: the shipped state-only one-liner

The archived README literally says:

```bash
tar -xzf prod.tar.gz -C data/mausbot/.openmausbot ./data/mausbot/.openmausbot
```

Because the tar stores `./data/...` paths, this looks likely to create a *nested*
`data/mausbot/.openmausbot/data/mausbot/.openmausbot/...` tree rather than replace
the state in place. Before using it, inspect the paths:

```bash
tar -tzf <archive>/prod.tar.gz | grep '^./data/mausbot/.openmausbot/' | head
```

Safer pattern (extract to a staging dir, review, then copy the contents):

```bash
mkdir -p /tmp/omb-state-restore
tar -xzf <archive>/prod.tar.gz -C /tmp/omb-state-restore ./data/mausbot/.openmausbot
# review, then:
cp -a /tmp/omb-state-restore/data/mausbot/.openmausbot/. data/mausbot/.openmausbot/
```

This has **not** been test-restored. Verify first; don't overwrite live state
without a separate copy.

---

## 5. Post-restore verification

```bash
cd <repo>/clawbot-container
bash tests/test-services.sh                 # prod baseline: 21 pass / 0 fail / 1 warn
docker compose -f prod/docker-compose.yml --project-directory prod ps
curl -s http://127.0.0.1:8080/api/health                       # -> openmausbot
curl -s https://clawbot-prod.taila105b9.ts.net/api/health      # through Serve
```

`/hooks/*` must reach the webhook **receiver**, not the SPA. A 200 here is a
routing bug; 401/403/404 is the expected receiver response:

```bash
curl -s -X POST http://127.0.0.1:8080/hooks/api/bots/<id>/messages \
  -H 'content-type: application/json' -d '{"text":"x"}'
```

Other checks:

- `/api/health` reports the expected MausBot version; doctor run is clean
  (`checked` / `fixed` / `problems`).
- Paired devices (desktop app, phone) live in `data/mausbot` — no re-pairing needed.
- Voice: current `config.json` has `tts.provider: "chatterbox"` (a generic
  OpenAI-compatible client) with `model: "tts-1"` → Kokoro via the `speech`
  service; `live.provider` is `elevenlabs` with an agent id. **Check the config
  inside your chosen archive** — older notes describe an earlier ElevenLabs-only
  setup. The first STT/TTS request re-downloads a model (a few GB, slow once).
- Container logs are UTC, host is CET; don't chase an "hour off" as a fault.

### If a root-owned directory blocks you

Use a throwaway root container, not `sudo`:

```bash
docker run --rm --entrypoint sh -v "$PWD":/w alpine/socat:latest \
  -c 'rm -rf /w/the-root-owned-dir'
```

---

## 6. Caveats worth knowing before you rely on this

1. **No restore drill on record.** The runbook exists but has not been exercised
   end-to-end; treat this file as a checklist to validate, not a guarantee.
2. **Chatterbox step is stale.** The container was removed from prod on
   2026-12-03; only `chatterbox/compose.yaml` + `.env` remain (inert). It joins
   the external `prod_default` network, so start order (main stack first) matters
   if you do resurrect it.
3. **Live-copy databases.** Services run during the snapshot, so `*.db` /
   `*.db-wal` may be mid-write. For a consistent backup: `docker compose stop
   mausbot`, run `backup.sh`, `docker compose up -d mausbot`.
4. **CIFS share is flaky.** `rename()` → `EACCES` (hence `rsync --inplace`),
   reopening written files → `Stale file handle`, no symlink support (so no
   file-level mirror). `sudo umount /mnt/router && sudo mount /mnt/router`
   clears all of these.
5. **Recent history:** the 2026-12-12 run never happened (no log/archive);
   verification has been PENDING since 2026-12-11; the Dec 15 `data/speech`
   exclusion brought archives back from ~6.6 GB to ~2.7–2.8 GiB. Older archives
   still contain the models and age out through keep-10 rotation.
6. **prod has no git.** `docker-compose.yml.pre-caddy-frontdoor` is the byte-exact
   pre-change snapshot. `dev/` is the git-tracked blueprint; per `AGENTS.md`,
   edit `.env.example` there, not `.env`, and never modify `data/` during dev.

---

## 7. Adjacent runbooks

### Caddy front door (Bot API over Tailnet)

Forward (executed 2026-12-04):

```bash
cd <repo>/prod
docker compose config --quiet
docker compose up -d --remove-orphans
docker exec tailscale tailscale serve --https=443 off
docker exec tailscale tailscale serve --bg --https=443 http://127.0.0.1:8080
bash tests/test-services.sh
```

Rollback:

```bash
cp docker-compose.yml.pre-caddy-frontdoor docker-compose.yml
docker compose up -d --remove-orphans
docker exec tailscale tailscale serve --https=443 off
docker exec tailscale tailscale serve --bg --https=443 http://127.0.0.1:8801
```

Requirements for cross-server Bot API calls: `OMB_WEBHOOK_PUBLIC_URL` reachable by
peers (prod uses `*.ts.net`), `/hooks/*` routed to the receiver, and a tailnet
identity. Diagnose failed calls from the card's `calls[]` list
(`GET /api/bots/<id>/bot-api`), not the caller's logs. See `docs/OPERATIONS.md`.

### MausBot image upgrade / rollback

GHCR tags lag releases — verify the actual revision before trusting a tag:

```bash
docker inspect ghcr.io/milind-soni/openmausbot:latest \
  --format '{{index .Config.Labels "org.opencontainers.image.revision"}}'
# compare with https://api.github.com/repos/milind-soni/OpenMausBot/git/ref/tags/<tag>
```

Before upgrading: `cp data/mausbot/.openmausbot/config.json
data/mausbot/.openmausbot/config.json.pre-<version>`. Rollback = previous tag or
digest (still in local images) + `docker compose up -d mausbot`; restore the
`.pre-<version>` config first if the schema moved. Last pinned tag: `v0.1.187`.

### Backup job itself (for reference)

- Cron: `30 3 * * *` → `prod/backup.sh`, log
  `prod/backups/log/backup-$(date +\%F).log`.
- Pipeline: NAS preflight → local stage → self-check → `rsync -a --partial
  --inplace` → `sha256sum -c` on the NAS copy (size-only fallback with explicit
  `PENDING`) → retention (newest 10) → 14-day log rotation.
- Knobs: `KEEP_BACKUPS`, `PRUNE_DRY_RUN=1`, `PRUNE_ONLY=1`.
- Every exclusion must be added in six places in `backup.sh` (both `find`
  prunes, `tar --exclude`, self-check grep, `SKIPPED.txt`, in-backup README) or it
  silently leaks back in. `dev/` has no cron yet; port the script when dev gets
  real data to protect.

---

Sources of truth: the `README.md` generated by `prod/backup.sh` (shipped in each
archive), `prod/NOTES.md`, `prod/backups/README.md`, `dev/docs/OPERATIONS.md`,
`dev/AGENTS.md`.
