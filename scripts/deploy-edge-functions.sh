#!/usr/bin/env bash
# The two network steps of the edge-functions deploy. Both exit non-zero unless
# they saw what they wanted.
#
#   scripts/deploy-edge-functions.sh trigger   ask Coolify to deploy $IMAGE
#   scripts/deploy-edge-functions.sh verify    wait for /health to return 200
#
# Env: COOLIFY_WEBHOOK_URL, COOLIFY_API_TOKEN, IMAGE   (trigger)
#      EDGE_FUNCTIONS_HEALTH_URL                       (verify)
#      HEALTH_INITIAL_DELAY=15 HEALTH_ATTEMPTS=30 HEALTH_INTERVAL=10
# Only status codes are printed: the action logs of this repo are public.
set -euo pipefail
die() { echo "ERROR: $*" >&2; exit 1; }
need() { local v; for v in "$@"; do [ -n "${!v:-}" ] || die "$v is not set (Infisical: project dailyok, environment prod)"; done; }

# Prints the status code; 000 when there was no HTTP response.
status() { curl -s -o /dev/null -w '%{http_code}' --connect-timeout 10 "$@" || true; }

case "${1:-}" in
  trigger)
    need COOLIFY_WEBHOOK_URL COOLIFY_API_TOKEN IMAGE
    code="$(status --max-time 60 -X POST "$COOLIFY_WEBHOOK_URL" \
      -H "Authorization: Bearer $COOLIFY_API_TOKEN" \
      -H "Content-Type: application/json" \
      -d "{\"image\": \"$IMAGE\"}")"
    case "$code" in
      2??) echo "Coolify accepted the deploy (HTTP $code)" ;;
      *) die "Coolify did not accept the deploy (HTTP $code)" ;;
    esac
    ;;
  verify)
    need EDGE_FUNCTIONS_HEALTH_URL
    url="${EDGE_FUNCTIONS_HEALTH_URL%/}"; url="${url%/health}/health"
    attempts="${HEALTH_ATTEMPTS:-30}"
    sleep "${HEALTH_INITIAL_DELAY:-15}"
    for ((i = 1; i <= attempts; i++)); do
      code="$(status --max-time 10 "$url")"
      if [ "$code" = 200 ]; then echo "Healthy on attempt $i"; exit 0; fi
      echo "Attempt $i of $attempts: HTTP $code"
      [ "$i" -eq "$attempts" ] || sleep "${HEALTH_INTERVAL:-10}"
    done
    die "/health never returned 200 in $attempts attempts"
    ;;
  *) die "usage: $0 trigger|verify" ;;
esac
