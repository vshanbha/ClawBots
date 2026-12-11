#!/usr/bin/env bash
# chatterbox.sh — native Chatterbox TTS server (GPU/MPS) for ClawBots
#
# Why native and NOT in compose: Docker on macOS runs containers in a Linux VM
# that never sees the Apple GPU (no Metal passthrough, no NVIDIA-toolkit
# equivalent), so a containerised Chatterbox reproduces the prod numbers
# (~15 s per short reply — docs/OPERATIONS.md §Voice). Native + MPS runs it
# at 2–3× CPU speed.
#
# Usage: archive/chatterbox.sh setup|run|start|stop|status|logs
#   setup  first-time install (clones pinned release, builds venv via uv)
#   run    foreground server (what launchd invokes)
#   start  load the launchd agent (survives reboots)
#   stop   unload the launchd agent
#   status agent + HTTP check
#   logs   tail the server log
set -euo pipefail

DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
STATE="$DIR/data/chatterbox"
SERVER="$STATE/server"                 # devnen/Chatterbox-TTS-Server clone + venv
VENV="$SERVER/.venv"
PORT="${CHATTERBOX_PORT:-8004}"
TAG="v2.0.0"                           # pinned release — upstream moves fast
REPO="https://github.com/devnen/Chatterbox-TTS-Server.git"
LABEL="dev.clawbots.chatterbox"
PLIST="$HOME/Library/LaunchAgents/$LABEL.plist"
LOG="$STATE/logs/server.log"

die() { echo "error: $*" >&2; exit 1; }

ensure_dirs() {
  mkdir -p "$STATE"/{logs,voices,outputs,reference_audio,hf_cache}
}

# ── setup ──────────────────────────────────────────────────────
cmd_setup() {
  ensure_dirs

  # System audio libs (native install only — containers bundled them)
  for bin in ffmpeg; do
    command -v "$bin" >/dev/null || die "$bin missing — brew install $bin"
  done
  brew --prefix libsndfile >/dev/null 2>&1 || echo "note: libsndfile not found via brew (brew install libsndfile) — soundfile may fail"

  if [ ! -d "$SERVER/.git" ]; then
    echo "cloning Chatterbox-TTS-Server $TAG …"
    git clone --depth 1 --branch "$TAG" "$REPO" "$SERVER"
  fi

  # Python 3.10 is REQUIRED upstream (only version with pre-built wheels for
  # torch/torchvision/onnx). uv installs it into its own managed location —
  # nothing touches brew or system Python.
  command -v uv >/dev/null || die "uv missing — brew install uv"
  [ -d "$VENV" ] || uv venv --python 3.10 "$VENV"

  echo "installing server deps (MPS-capable torch wheels on macOS) …"
  uv pip install --python "$VENV/bin/python" -r "$SERVER/requirements.txt"
  # chatterbox with --no-deps (upstream rule: prevents torch downgrades),
  # then its real deps explicitly — same list as Dockerfile.cpu
  uv pip install --python "$VENV/bin/python" --no-deps \
    "git+https://github.com/devnen/chatterbox-v2.git@master" \
    "s3tokenizer==0.3.0" "onnx==1.16.0" "protobuf>=4.25.0"

  # Fix chatterbox-v2 bug: multilingual ve.pt/s3gen.pt checkpoints are CUDA-
  # serialized and load without map_location — instant crash on any non-CUDA
  # machine (MPS included). Idempotent sed; re-applied after every reinstall.
  MTL="$VENV/lib/python3.10/site-packages/chatterbox/mtl_tts.py"
  if [ -f "$MTL" ]; then
    sed -i '' \
      -e 's/torch.load(ckpt_dir \/ "ve.pt", weights_only=True)/torch.load(ckpt_dir \/ "ve.pt", weights_only=True, map_location="cpu")/' \
      -e 's/torch.load(ckpt_dir \/ "s3gen.pt", weights_only=True)/torch.load(ckpt_dir \/ "s3gen.pt", weights_only=True, map_location="cpu")/' \
      "$MTL"
  fi
  # Second fix: MPS conv1d can't run torchaudio's sinc-resample kernel and
  # PYTORCH_ENABLE_MPS_FALLBACK doesn't engage for it — force the reference
  # resample onto CPU (tiny op). Idempotent seds.
  S3="$VENV/lib/python3.10/site-packages/chatterbox/models/s3gen/s3gen.py"
  if [ -f "$S3" ]; then
    sed -i '' \
      -e 's/return ta.transforms.Resample(src_sr, dst_sr).to(device)/return ta.transforms.Resample(src_sr, dst_sr)/' \
      -e 's/get_resampler(ref_sr, S3GEN_SR, device)(ref_wav)$/get_resampler(ref_sr, S3GEN_SR, device)(ref_wav.cpu())/' \
      -e 's/get_resampler(ref_sr, S3_SR, device)(ref_wav)$/get_resampler(ref_sr, S3_SR, device)(ref_wav.cpu()).to(device)/' \
      "$S3"
    find "$VENV/lib/python3.10/site-packages/chatterbox" -name '__pycache__' -exec rm -rf {} + 2>/dev/null || true
  fi

  # config.yaml: host/loopback + port + MPS (auto-detect would pick mps too;
  # written only if missing so user tweaks survive re-runs)
  if [ ! -f "$SERVER/config.yaml" ]; then
    cat > "$SERVER/config.yaml" <<'YAML'
server:
  host: 127.0.0.1
  port: 8004
tts_engine:
  # auto-detect resolves to mps on Apple Silicon; cpu is the fallback
  device: auto
YAML
  fi

  echo ""
  echo "setup done. Next:"
  echo "  archive/chatterbox.sh start     # launchd agent (survives reboots)"
  echo "  # tailnet exposure:"
  echo "  tailscale serve --bg --https=8444 http://127.0.0.1:$PORT"
}

# ── run (launchd entrypoint) ───────────────────────────────────
cmd_run() {
  [ -x "$VENV/bin/python" ] || { echo "not set up — run: archive/chatterbox.sh setup" >&2; exit 1; }
  ensure_dirs
  # All model state stays under data/chatterbox (gitignored, backed up) —
  # without this HF would default to ~/.cache/huggingface (learned here).
  export HF_HOME="$STATE/hf_cache"
  # MPS can't run torchaudio's sinc-resample conv1d (>65536 out channels);
  # this env sends just that op to CPU while synthesis stays on the GPU.
  # Required: several MPS ops (incl. some synthesis convs) have no MPS kernel;
  # the reference sinc-resample is separately patched to CPU in setup.
  export PYTORCH_ENABLE_MPS_FALLBACK=1
  cd "$SERVER"
  exec "$VENV/bin/python" server.py
}

# ── launchd lifecycle ──────────────────────────────────────────
cmd_start() {
  [ -x "$VENV/bin/python" ] || die "not set up — run: archive/chatterbox.sh setup first"
  mkdir -p "$HOME/Library/LaunchAgents" "$STATE/logs"
  cat > "$PLIST" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>$LABEL</string>
  <key>ProgramArguments</key>
  <array>
    <string>$DIR/archive/chatterbox.sh</string>
    <string>run</string>
  </array>
  <key>WorkingDirectory</key><string>$SERVER</string>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><true/>
  <key>StandardOutPath</key><string>$LOG</string>
  <key>StandardErrorPath</key><string>$LOG</string>
</dict>
</plist>
PLIST
  launchctl bootout "gui/$(id -u)/$LABEL" 2>/dev/null || true
  launchctl bootstrap "gui/$(id -u)" "$PLIST"
  echo "agent loaded ($LABEL) — logs: $LOG"
  echo "first start downloads ~4 GB of models into data/chatterbox/hf_cache/"
}

cmd_stop() {
  launchctl bootout "gui/$(id -u)/$LABEL" 2>/dev/null && echo "agent stopped" || echo "agent not loaded"
}

cmd_status() {
  if launchctl print "gui/$(id -u)/$LABEL" >/dev/null 2>&1; then
    echo "launchd: loaded"
  else
    echo "launchd: not loaded"
  fi
  local code
  code=$(curl -s -o /dev/null -w "%{http_code}" -m 5 "http://127.0.0.1:$PORT/api/ui/initial-data" 2>/dev/null || echo 000)
  echo "http :$PORT -> $code (200 = ready; 000 = not running / still loading)"
}

cmd_logs() { tail -n 100 -f "$LOG"; }

case "${1:-}" in
  setup)  cmd_setup ;;
  run)    cmd_run ;;
  start)  cmd_start ;;
  stop)   cmd_stop ;;
  status) cmd_status ;;
  logs)   cmd_logs ;;
  *)      grep -E '^# (Usage|   )' "$0" | sed 's/^# \?//'; exit 1 ;;
esac
