#!/usr/bin/env bash
# The two network steps of the edge-functions deploy. Both exit non-zero unless
# they saw what they wanted.
#
#   scripts/deploy-edge-functions.sh trigger   ask Coolify to deploy $IMAGE
#   scripts/deploy-edge-functions.sh verify    wait for /health to report $EXPECTED_COMMIT
#
# Env: COOLIFY_WEBHOOK_URL, COOLIFY_API_TOKEN, IMAGE   (trigger)
#      EDGE_FUNCTIONS_HEALTH_URL, EXPECTED_COMMIT      (verify)
#      HEALTH_INITIAL_DELAY=15 HEALTH_ATTEMPTS=60 HEALTH_INTERVAL=10
# Only status codes and commit ids are printed: the action logs of this repo are
# public. A 200 alone proves nothing, because the container being replaced
# answers 200 too, so verify compares the commit the image was built from.
set -euo pipefail
die() { echo "ERROR: $*" >&2; exit 1; }
need() { local v; for v in "$@"; do [ -n "${!v:-}" ] || die "$v is not set (Infisical: project dailyok, environment prod)"; done; }

# Prints the status code; 000 when there was no HTTP response.
status() { curl -s -w '%{http_code}' --connect-timeout 10 "$@" || true; }

case "${1:-}" in
  trigger)
    need COOLIFY_WEBHOOK_URL COOLIFY_API_TOKEN IMAGE
    code="$(status --max-time 60 -o /dev/null -X POST "$COOLIFY_WEBHOOK_URL" \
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
    [[ "${EXPECTED_COMMIT:-}" =~ ^[0-9a-f]{40}$ ]] || die "EXPECTED_COMMIT must be a full commit id"
    body="$(mktemp)"; trap 'rm -f "$body"' EXIT
    url="${EDGE_FUNCTIONS_HEALTH_URL%/}"; url="${url%/health}/health"
    attempts="${HEALTH_ATTEMPTS:-60}"
    sleep "${HEALTH_INITIAL_DELAY:-15}"
    for ((i = 1; i <= attempts; i++)); do
      : > "$body"
      code="$(status --max-time 10 -o "$body" "$url")"
      running="$(jq -r '.commit // empty' "$body" 2>/dev/null || true)"
      [[ "$running" =~ ^[0-9a-f]{7,40}$ ]] || running="not reported"
      if [ "$code" = 200 ] && [ "$running" = "$EXPECTED_COMMIT" ]; then
        echo "Healthy on attempt $i, running $running"; exit 0
      fi
      echo "Attempt $i of $attempts: HTTP $code, commit $running"
      [ "$i" -eq "$attempts" ] || sleep "${HEALTH_INTERVAL:-10}"
    done
    die "/health never returned 200 from $EXPECTED_COMMIT in $attempts attempts (last: HTTP $code, commit $running). See docs/runbooks/edge-functions-image.md"
    ;;
  *) die "usage: $0 trigger|verify" ;;
esac
