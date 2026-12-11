#!/usr/bin/env bash
# test-services.sh — Health checks for ClawBots Docker services
# Usage: bash test-services.sh
# Requirements: docker, curl
#
# Candidates (zeroclaw, paperclip, hermes, mausbot) are behind compose profiles: if one is not
# running its checks are skipped with a warning, not counted as failures.

set -euo pipefail

PASS="✅"
FAIL="❌"
WARN="⚠️"
RESULTS=()

log() { echo -e "\n=== $1 ==="; }
result() {
  local status=$1 name=$2 detail=$3
  RESULTS+=("$status $name: $detail")
  echo "$status $name: $detail"
}

# ─── ZeroClaw (candidate #1) ───────────────────────────────────

log "ZeroClaw (candidate #1)"

# Allow overriding container name via env (default to zeroclaw, fallback to zeroclaw-test)
ZEROCLAW_CONTAINER="${ZEROCLAW_CONTAINER:-}"
if [ -z "$ZEROCLAW_CONTAINER" ]; then
  if docker ps --format '{{.Names}}' | grep -q '^zeroclaw$'; then
    ZEROCLAW_CONTAINER="zeroclaw"
  elif docker ps --format '{{.Names}}' | grep -q '^zeroclaw-test$'; then
    ZEROCLAW_CONTAINER="zeroclaw-test"
  fi
fi

if [ -n "$ZEROCLAW_CONTAINER" ] && docker ps --format '{{.Names}}' | grep -q "^${ZEROCLAW_CONTAINER}$"; then
  result "$PASS" "Container" "running ($ZEROCLAW_CONTAINER)"

  if docker exec "$ZEROCLAW_CONTAINER" zeroclaw status >/dev/null 2>&1; then
    result "$PASS" "zeroclaw status" "exit code 0"
  else
    result "$FAIL" "zeroclaw status" "non-zero exit"
  fi

  if docker exec "$ZEROCLAW_CONTAINER" test -f /zeroclaw-data/.zeroclaw/config.toml 2>/dev/null; then
    result "$PASS" "Config mount" "config.toml exists"
  else
    result "$WARN" "Config mount" "config.toml not found"
  fi
else
  result "$WARN" "Container" "not running (enable with: docker compose --profile zeroclaw up -d)"
fi

# ─── Paperclip (candidate #2) ──────────────────────────────────

log "Paperclip (candidate #2)"

if docker ps --format '{{.Names}}' | grep -q '^paperclip$'; then
  result "$PASS" "Container" "running"

  PAPERCLIP_CODE=$(curl -s -o /dev/null -w "%{http_code}" http://localhost:3100/ 2>/dev/null) || PAPERCLIP_CODE="000"
  if [ "$PAPERCLIP_CODE" = "200" ]; then
    result "$PASS" "Web UI" "HTTP $PAPERCLIP_CODE"
  else
    result "$FAIL" "Web UI" "HTTP $PAPERCLIP_CODE"
  fi

  if docker exec paperclip sh -c 'ls /paperclip >/dev/null 2>&1'; then
    result "$PASS" "Data mount" "/paperclip accessible"
  else
    result "$WARN" "Data mount" "could not verify /paperclip"
  fi
else
  result "$WARN" "Container" "not running (enable with: docker compose --profile paperclip up -d)"
fi

# ─── Hermes (candidate #3) ────────────────────────────────────

log "Hermes (candidate #3)"

if docker ps --format '{{.Names}}' | grep -q '^hermes$'; then
  result "$PASS" "Container" "running"

  HEALTH_CODE=$(curl -s -o /dev/null -w "%{http_code}" http://localhost:8642/health 2>/dev/null) || HEALTH_CODE="000"
  if [ "$HEALTH_CODE" = "200" ]; then
    result "$PASS" "Health endpoint" "HTTP $HEALTH_CODE"
  else
    result "$FAIL" "Health endpoint" "HTTP $HEALTH_CODE (API server enabled + HERMES_API_SERVER_KEY set?)"
  fi

  DASH_CODE=$(curl -s -o /dev/null -w "%{http_code}" http://localhost:9119/ 2>/dev/null) || DASH_CODE="000"
  case "$DASH_CODE" in
    200|302|303|401) result "$PASS" "Dashboard" "HTTP $DASH_CODE" ;;
    000)             result "$WARN" "Dashboard" "unreachable (needs HERMES_DASHBOARD=1 + basic auth vars)" ;;
    *)               result "$FAIL" "Dashboard" "HTTP $DASH_CODE" ;;
  esac

  if docker exec hermes test -d /opt/data 2>/dev/null; then
    result "$PASS" "Data mount" "/opt/data accessible"
  else
    result "$WARN" "Data mount" "could not verify /opt/data"
  fi
else
  result "$WARN" "Container" "not running (enable with: docker compose --profile hermes up -d)"
fi

# ─── MausBot (candidate #4) ───────────────────────────────────

log "MausBot (candidate #4)"

if docker ps --format '{{.Names}}' | grep -q '^mausbot$'; then
  result "$PASS" "Container" "running"

  HEALTH=$(curl -s -m 5 http://localhost:8080/api/health 2>/dev/null || echo "")
  if echo "$HEALTH" | grep -q "openmausbot"; then
    result "$PASS" "Health endpoint" "openmausbot reports healthy"
  else
    result "$FAIL" "Health endpoint" "no openmausbot health at :8080/api/health"
  fi

  PAIR_CODE=$(curl -s -o /dev/null -w "%{http_code}" -m 5 http://localhost:8080/ 2>/dev/null) || PAIR_CODE="000"
  case "$PAIR_CODE" in
    200|302|401) result "$PASS" "Web UI / pairing" "HTTP $PAIR_CODE" ;;
    *)           result "$FAIL" "Web UI / pairing" "HTTP $PAIR_CODE" ;;
  esac

  if docker exec mausbot test -d /data/.openmausbot 2>/dev/null; then
    result "$PASS" "Data mount" "/data/.openmausbot exists (persists at ./data/mausbot)"
  else
    result "$WARN" "Data mount" "/data/.openmausbot not created yet (first boot?)"
  fi
else
  result "$WARN" "Container" "not running (enable with: docker compose --profile mausbot up -d)"
fi

# ─── SearXNG (shared infrastructure) ───────────────────────────

log "SearXNG (shared infrastructure)"

if docker ps --format '{{.Names}}' | grep -q '^searxng$'; then
  result "$PASS" "Container" "running"

  SEARCH_RESULT=$(curl -sf "http://localhost:5321/search?q=hello+world&format=json" 2>/dev/null || echo "FAIL")
  if echo "$SEARCH_RESULT" | grep -qi '"results"'; then
    RESULT_COUNT=$(echo "$SEARCH_RESULT" | grep -o '"url"' | wc -l | tr -d ' ' || true)
    if [ "$RESULT_COUNT" -gt 0 ]; then
      result "$PASS" "Search endpoint" "returned $RESULT_COUNT results"
    else
      result "$WARN" "Search endpoint" "0 results (engines may be rate-limited/blocked)"
    fi
  else
    result "$FAIL" "Search endpoint" "no results or unreachable"
  fi
else
  result "$FAIL" "Container" "not running (shared infra: docker compose up -d)"
fi

# ─── Speech — STT + TTS (shared infrastructure) ────────────────

log "Speech (shared infrastructure, STT + TTS)"

if docker ps --format '{{.Names}}' | grep -q '^speech$'; then
  result "$PASS" "Container" "running"

  MODELS_CODE=$(curl -s -o /dev/null -w "%{http_code}" -m 10 http://localhost:9001/v1/models 2>/dev/null) || MODELS_CODE="000"
  if [ "$MODELS_CODE" = "200" ]; then
    result "$PASS" "Models endpoint" "HTTP $MODELS_CODE"
  else
    result "$FAIL" "Models endpoint" "HTTP $MODELS_CODE (first request may still be pulling models)"
  fi

  if docker exec speech test -d /var/cache/speaches 2>/dev/null; then
    result "$PASS" "Model cache mount" "/var/cache/speaches accessible (data/speech persists)"
  else
    result "$WARN" "Model cache mount" "could not verify /var/cache/speaches"
  fi
else
  result "$FAIL" "Container" "not running (shared infra: docker compose up -d)"
fi

# ─── Chatterbox (native host process, voice cloning / emotion) ─

log "Chatterbox (native host process)"

CHATTERBOX_CODE=$(curl -s -o /dev/null -w "%{http_code}" -m 5 http://localhost:8004/api/ui/initial-data 2>/dev/null) || CHATTERBOX_CODE="000"
case "$CHATTERBOX_CODE" in
  200) result "$PASS" "Server" "HTTP 200 on :8004" ;;
  000) result "$WARN" "Server" "not running (start with: archive/chatterbox.sh start)" ;;
  *)   result "$FAIL" "Server" "HTTP $CHATTERBOX_CODE on :8004" ;;
esac

# ─── Summary ───────────────────────────────────────────────────

log "Summary"

TOTAL=${#RESULTS[@]}
PASSED=$(printf '%s\n' "${RESULTS[@]}" | grep -c "^✅" || true)
FAILED=$(printf '%s\n' "${RESULTS[@]}" | grep -c "^❌" || true)
WARNED=$(printf '%s\n' "${RESULTS[@]}" | grep -c "^⚠️" || true)

echo "Total: $TOTAL | Pass: $PASSED | Fail: $FAILED | Warn: $WARNED"

if [ "$FAILED" -gt 0 ]; then
  echo ""
  echo "Some services failed. Check the output above."
  exit 1
else
  echo ""
  echo "All services healthy."
  exit 0
fi
