#!/usr/bin/env bash
# Exercise deploy-edge-functions.sh against a local HTTP server.
set -euo pipefail
cd "$(dirname "$0")/../.."
SCRIPT=scripts/deploy-edge-functions.sh
TMP="$(mktemp -d)"
SERVER=""
trap '[ -z "$SERVER" ] || kill "$SERVER" 2>/dev/null; rm -rf "$TMP"' EXIT

# /status/N answers N. /late/health answers 503 twice, then 200.
cat > "$TMP/server.py" <<'PY'
import http.server, sys
late = 0
class H(http.server.BaseHTTPRequestHandler):
    def go(self):
        global late
        body = self.rfile.read(int(self.headers.get("Content-Length") or 0)).decode()
        code = 200
        if self.path.startswith("/status/"):
            code = int(self.path.split("/")[2])
        elif self.path == "/late/health":
            late += 1
            code = 200 if late > 2 else 503
        with open(sys.argv[1] + "/requests", "a") as f:
            f.write(f"{self.command} {self.path} {self.headers.get('Authorization')} {body}\n")
        self.send_response(code)
        if code == 302:
            self.send_header("Location", "/status/200")
        self.end_headers()
    do_GET = do_POST = go
    def log_message(self, *a): pass
s = http.server.HTTPServer(("127.0.0.1", 0), H)
with open(sys.argv[1] + "/port", "w") as f:
    f.write(str(s.server_port) + "\n")
s.serve_forever()
PY
python3 "$TMP/server.py" "$TMP" & SERVER=$!
for _ in $(seq 50); do [ -s "$TMP/port" ] && break; sleep 0.1; done
BASE="http://127.0.0.1:$(cat "$TMP/port")"
export no_proxy=127.0.0.1 NO_PROXY=127.0.0.1
export COOLIFY_API_TOKEN=test-token IMAGE=example/image:latest
export HEALTH_INITIAL_DELAY=0 HEALTH_INTERVAL=0 HEALTH_ATTEMPTS=4

fails=0
expect() { # expect ok|fail TEXT DESCRIPTION COMMAND...
  local want="$1" text="$2" what="$3" got=ok out; shift 3
  out="$("$@" 2>&1)" || got=fail
  if [ "$got" = "$want" ] && [[ "$out" == *"$text"* ]]; then echo "ok   $what"
  else echo "FAIL $what (exit: $got)"; echo "$out"; fails=1; fi
}
trigger() { COOLIFY_WEBHOOK_URL="$1" "$SCRIPT" trigger; }
verify() { EDGE_FUNCTIONS_HEALTH_URL="$1" "$SCRIPT" verify; }

expect ok   "HTTP 200" "trigger: 200 passes"        trigger "$BASE/status/200"
expect ok   "HTTP 202" "trigger: 202 passes"        trigger "$BASE/status/202"
expect fail "HTTP 302" "trigger: a redirect fails"  trigger "$BASE/status/302"
expect fail "HTTP 401" "trigger: 401 fails"         trigger "$BASE/status/401"
expect fail "HTTP 500" "trigger: 500 fails"         trigger "$BASE/status/500"
expect fail "HTTP 000" "trigger: no server fails"   trigger "http://127.0.0.1:1/"
expect fail "COOLIFY_WEBHOOK_URL is not set" "trigger: missing secret is named" trigger ""
expect ok   "POST /status/200 Bearer test-token {\"image\": \"example/image:latest\"}" \
  "trigger: sends the token and image" cat "$TMP/requests"
expect ok   "attempt 1" "verify: healthy at once"             verify "$BASE"
expect ok   "attempt 1" "verify: URL already ends in /health" verify "$BASE/ok/health"
expect ok   "attempt 3" "verify: waits through 503"           verify "$BASE/late"
expect fail "never returned 200 in 4 attempts" "verify: never healthy fails" verify "$BASE/status/503"
expect fail "HTTP 000" "verify: no server fails"              verify "http://127.0.0.1:1"
exit $fails
