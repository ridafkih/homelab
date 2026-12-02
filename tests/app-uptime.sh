#!/usr/bin/env bash
set -euo pipefail

repo=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd -P)
script=$repo/scripts/app-uptime.sh
module=$repo/modules/app-uptime.nix

for tool in curl jq python3 timeout grep sed; do
  command -v "$tool" >/dev/null 2>&1 || { echo "missing tool: $tool"; exit 2; }
done

ran=0
failures=0
pass() { ran=$((ran + 1)); }
fail() { ran=$((ran + 1)); failures=$((failures + 1)); echo "FAIL: $1"; }
check() { if [ "$2" = "$3" ]; then pass; else fail "$1: expected [$3], got [$2]"; fi; }
expect_true() { if eval "$2"; then pass; else fail "$1"; fi; }

summary() {
  echo "app-uptime: $ran checks, $failures failed"
  [ "$failures" -eq 0 ]
}

[ -f "$script" ] && [ -x "$script" ] || fail "scripts/app-uptime.sh is missing or not executable"
[ -f "$module" ] || fail "modules/app-uptime.nix is missing"
if [ ! -x "$script" ]; then
  summary
  exit 1
fi

scratch=$(mktemp -d -t app-uptime-tests.XXXXXX)
server_pid=
cleanup() {
  [ -n "$server_pid" ] && kill "$server_pid" 2>/dev/null || true
  rm -rf "$scratch"
}
trap cleanup EXIT INT TERM

real_curl=$(command -v curl)
shims=$scratch/shims
mkdir -p "$shims"
export CURL_ARGV_LOG=$scratch/curl-argv.log
export REAL_CURL=$real_curl
: > "$CURL_ARGV_LOG"
printf '#!%s\n' "$(command -v bash)" > "$shims/curl"
cat >> "$shims/curl" <<'SHIM'
printf '%s\n' "$*" >> "$CURL_ARGV_LOG"
exec "$REAL_CURL" "$@"
SHIM
chmod +x "$shims/curl"

export ROUTES=$scratch/routes.json
export REQUESTS=$scratch/requests.log
: > "$REQUESTS"
echo '{}' > "$ROUTES"

cat > "$scratch/stub.py" <<'PY'
import http.server, json, os, sys

class Handler(http.server.BaseHTTPRequestHandler):
    def handle_request(self):
        with open(os.environ["REQUESTS"], "a") as log:
            log.write(json.dumps({"method": self.command, "path": self.path, "authorization": self.headers.get("Authorization")}) + "\n")
        with open(os.environ["ROUTES"]) as source:
            routes = json.load(source)
        route = routes.get(self.path)
        if route is None and self.path.startswith("/ping/"):
            route = {"status": 200, "type": "text/plain", "body": "OK"}
        if route is None:
            route = {"status": 404, "type": "text/plain", "body": "not found"}
        body = route["body"].encode()
        self.send_response(route["status"])
        self.send_header("Content-Type", route["type"])
        for name, value in route.get("headers", {}).items():
            self.send_header(name, value)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        if self.command != "HEAD":
            self.wfile.write(body)

    do_GET = handle_request
    do_HEAD = handle_request
    do_POST = handle_request

    def log_message(self, *args):
        pass

server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
with open(sys.argv[1], "w") as port_file:
    port_file.write(str(server.server_address[1]))
server.serve_forever()
PY

python3 "$scratch/stub.py" "$scratch/port" &
server_pid=$!
for _ in $(seq 100); do
  [ -s "$scratch/port" ] && break
  sleep 0.05
done
[ -s "$scratch/port" ] || { echo "stub server did not start"; exit 2; }
port=$(cat "$scratch/port")
base=http://127.0.0.1:$port

dead_port=$(python3 -c 'import socket; s = socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1]); s.close()')
dead=http://127.0.0.1:$dead_port

token=fixture-ops-token-4f1c9a7e
voke_ping_secret=voke-check
coop_ping_secret=coop-check

write_env() {
  umask 077
  {
    printf 'VOKE_OPS_TOKEN=%s\n' "$token"
    printf 'HC_PING_VOKE=%s/ping/%s\n' "$base" "$voke_ping_secret"
    printf 'HC_PING_COOP=%s/ping/%s\n' "$base" "$coop_ping_secret"
  } > "$scratch/app-uptime.env"
}

write_targets() {
  local coop_origin=$1
  cat > "$scratch/targets" <<EOF
voke voke-ops $base/ops/health
voke http $base/voke-app/healthz
voke http $base/voke-errors/
coop coop-health $coop_origin/v1/health
coop http $base/docs/
EOF
}

ops_body() {
  jq -cn --argjson db "$1" --argjson kms "$2" --argjson ok "$3" '{
    ok: $ok, sha: "0000000000000000000000000000000000000000",
    checks: [{name: "database", ok: true, detail: "reachable"}],
    facts: {databaseReachable: $db, migrationVersion: "0042", kmsRoundTripOk: $kms,
      oldestQueuedJobAgeMs: null, failedJobCount: 0, lastGoogleWebhookAt: null,
      linkedGoogleConnections: null, lastBackupAt: null, lastDrillPassed: null}}'
}

healthy_routes() {
  jq -n --arg ops "$(ops_body true true true)" '{
    "/ops/health": {status: 200, type: "application/json", body: $ops},
    "/voke-app/healthz": {status: 200, type: "application/json", body: "{\"ok\":true}"},
    "/voke-errors/": {status: 200, type: "text/html; charset=utf-8", body: "<!doctype html><title>errors</title>"},
    "/v1/health": {status: 200, type: "application/json", body: "{\"service\":\"control-plane\",\"version\":\"fixture\"}"},
    "/docs/": {status: 200, type: "text/html; charset=utf-8", body: "<!doctype html><title>docs</title>"}
  }'
}

set_routes() { printf '%s\n' "$1" > "$ROUTES"; }

with_route() {
  local path=$1 status=$2 type=$3 body=$4 headers=$5
  set_routes "$(jq -c --arg path "$path" --argjson status "$status" --arg type "$type" --arg body "$body" --argjson headers "$headers" \
    '.[$path] = {status: $status, type: $type, body: $body, headers: $headers}' "$ROUTES")"
}

last_status=0
last_output=
run_uptime() {
  : > "$REQUESTS"
  : > "$CURL_ARGV_LOG"
  set +e
  last_output=$(PATH="$shims:$PATH" timeout 60 "$script" "$scratch/targets" "$scratch/app-uptime.env" 2>&1)
  last_status=$?
  set -e
}

pings_for() { jq -r --arg path "/ping/$1" 'select(.path == $path) | .path' "$REQUESTS" | wc -l | tr -d ' '; }
all_pings() { jq -r 'select(.path | startswith("/ping/")) | .path' "$REQUESTS" | wc -l | tr -d ' '; }

scenario() {
  write_env
  write_targets "$1"
  set_routes "$(healthy_routes)"
}

scenario "$base"
run_uptime
check "all healthy: exit status" "$last_status" 0
check "all healthy: pings Voke once" "$(pings_for "$voke_ping_secret")" 1
check "all healthy: pings Coop once" "$(pings_for "$coop_ping_secret")" 1
check "all healthy: probes the ops health with the bearer token" \
  "$(jq -r 'select(.path == "/ops/health") | .authorization' "$REQUESTS" | head -n 1)" "Bearer $token"
check "all healthy: probes every target" \
  "$(jq -r 'select(.path | startswith("/ping/") | not) | .path' "$REQUESTS" | sort -u | tr '\n' ' ')" \
  "/docs/ /ops/health /v1/health /voke-app/healthz /voke-errors/ "
expect_true "the ops token never appears in a curl argv" "! grep -qF -- '$token' '$CURL_ARGV_LOG'"
expect_true "curl from PATH does the probing" "[ -s '$CURL_ARGV_LOG' ]"
expect_true "all healthy: output never shows the ops token" "! grep -qF -- '$token' <<<\"\$last_output\""
expect_true "all healthy: output never shows a ping URL" "! grep -qE -- '$voke_ping_secret|$coop_ping_secret' <<<\"\$last_output\""

scenario "$base"
with_route /ops/health 200 application/json "$(ops_body true false true)" '{}'
run_uptime
check "kmsRoundTripOk false: no Voke ping" "$(pings_for "$voke_ping_secret")" 0
check "kmsRoundTripOk false: Coop still pinged" "$(pings_for "$coop_ping_secret")" 1
expect_true "kmsRoundTripOk false: logs a line naming voke and voke-ops" "grep -E 'voke' <<<\"\$last_output\" | grep -q 'voke-ops'"
expect_true "kmsRoundTripOk false: output never shows the ops token" "! grep -qF -- '$token' <<<\"\$last_output\""

scenario "$base"
with_route /ops/health 200 application/json "$(ops_body true null true)" '{}'
run_uptime
check "kmsRoundTripOk null fails closed: no Voke ping" "$(pings_for "$voke_ping_secret")" 0
check "kmsRoundTripOk null: Coop still pinged" "$(pings_for "$coop_ping_secret")" 1

scenario "$base"
with_route /ops/health 200 application/json "$(ops_body true true true | jq -c 'del(.facts.kmsRoundTripOk)')" '{}'
run_uptime
check "kmsRoundTripOk missing fails closed: no Voke ping" "$(pings_for "$voke_ping_secret")" 0

scenario "$base"
with_route /ops/health 200 application/json "$(ops_body true '"true"' true)" '{}'
run_uptime
check "kmsRoundTripOk as a string is not true: no Voke ping" "$(pings_for "$voke_ping_secret")" 0

scenario "$base"
with_route /ops/health 503 application/json "$(ops_body false true false)" '{}'
run_uptime
check "databaseReachable false: no Voke ping" "$(pings_for "$voke_ping_secret")" 0

scenario "$base"
with_route /ops/health 503 application/json "$(ops_body true true false)" '{}'
run_uptime
check "ops 503 with both facts true (stale queue or backup) still pings Voke" "$(pings_for "$voke_ping_secret")" 1

scenario "$base"
with_route /ops/health 401 application/json '{"error":"unauthenticated"}' '{}'
run_uptime
check "ops 401: no Voke ping" "$(pings_for "$voke_ping_secret")" 0
check "ops 401: Coop still pinged" "$(pings_for "$coop_ping_secret")" 1

scenario "$base"
with_route /ops/health 200 "text/html; charset=utf-8" "<html>$(ops_body true true true)</html>" '{}'
run_uptime
check "ops answering text/html: no Voke ping" "$(pings_for "$voke_ping_secret")" 0

scenario "$base"
with_route /ops/health 200 text/plain "$(ops_body true true true)" '{}'
run_uptime
check "ops answering a non-JSON content type: no Voke ping" "$(pings_for "$voke_ping_secret")" 0

scenario "$base"
with_route /ops/health 200 application/json '{"facts": {"databaseReachable": true, "kmsRoundTripOk": tru' '{}'
run_uptime
check "ops answering invalid JSON: no Voke ping" "$(pings_for "$voke_ping_secret")" 0

scenario "$base"
with_route /voke-app/healthz 530 "text/html; charset=UTF-8" "<html>error code: 1033</html>" '{}'
run_uptime
check "a Voke http target at 530 (tunnel down): no Voke ping" "$(pings_for "$voke_ping_secret")" 0
check "a Voke http target down: Coop still pinged" "$(pings_for "$coop_ping_secret")" 1

scenario "$dead"
run_uptime
check "Coop health refusing connections (tunnel URL down): no Coop ping" "$(pings_for "$coop_ping_secret")" 0
check "Coop tunnel URL down: Voke still pinged" "$(pings_for "$voke_ping_secret")" 1
expect_true "Coop tunnel URL down: logs a line naming coop and coop-health" "grep -E 'coop' <<<\"\$last_output\" | grep -q 'coop-health'"

scenario "$base"
with_route /docs/ 530 "text/html; charset=UTF-8" "<html>error code: 1033</html>" '{}'
run_uptime
check "docs at 530: no Coop ping" "$(pings_for "$coop_ping_secret")" 0

scenario "$base"
with_route /docs/ 403 "text/html; charset=UTF-8" "<html>Just a moment...</html>" '{"cf-mitigated": "challenge"}'
run_uptime
check "a Cloudflare challenge page (403, cf-mitigated): no Coop ping" "$(pings_for "$coop_ping_secret")" 0

scenario "$base"
with_route /docs/ 200 "text/html; charset=UTF-8" "<html>Just a moment...</html>" '{"cf-mitigated": "challenge"}'
run_uptime
check "a 200 carrying cf-mitigated is still a challenge: no Coop ping" "$(pings_for "$coop_ping_secret")" 0

scenario "$base"
with_route /v1/health 200 "text/html; charset=UTF-8" "<!doctype html><title>Attention Required</title>" '{}'
run_uptime
check "Coop health answering text/html: no Coop ping" "$(pings_for "$coop_ping_secret")" 0

scenario "$base"
with_route /v1/health 200 application/json '{"service":"something-else","version":"fixture"}' '{}'
run_uptime
check "Coop health from another service: no Coop ping" "$(pings_for "$coop_ping_secret")" 0

scenario "$base"
with_route /docs/ 302 text/html "" '{"Location": "/elsewhere"}'
run_uptime
check "a redirect is not 2xx: no Coop ping" "$(pings_for "$coop_ping_secret")" 0

scenario "$base"
with_route /voke-errors/ 404 text/plain "not found" '{}'
run_uptime
check "a 404 Voke http target: no Voke ping" "$(pings_for "$voke_ping_secret")" 0

for missing in VOKE_OPS_TOKEN HC_PING_VOKE HC_PING_COOP; do
  scenario "$base"
  sed -i "/^$missing=/d" "$scratch/app-uptime.env"
  run_uptime
  expect_true "missing $missing: exits non-zero" "[ $last_status -ne 0 ]"
  check "missing $missing: no curl runs" "$(wc -l < "$CURL_ARGV_LOG" | tr -d ' ')" 0
  expect_true "missing $missing: names the key" "grep -qF -- '$missing' <<<\"\$last_output\""
done

scenario "$base"
sed -i 's/^HC_PING_COOP=.*/HC_PING_COOP=/' "$scratch/app-uptime.env"
run_uptime
expect_true "empty HC_PING_COOP: exits non-zero" "[ $last_status -ne 0 ]"
check "empty HC_PING_COOP: no curl runs" "$(wc -l < "$CURL_ARGV_LOG" | tr -d ' ')" 0

scenario "$base"
rm -f "$scratch/app-uptime.env"
run_uptime
expect_true "missing env file: exits non-zero" "[ $last_status -ne 0 ]"
check "missing env file: no curl runs" "$(wc -l < "$CURL_ARGV_LOG" | tr -d ' ')" 0

scenario "$base"
rm -f "$scratch/targets"
run_uptime
expect_true "missing targets file: exits non-zero" "[ $last_status -ne 0 ]"
check "missing targets file: no curl runs" "$(wc -l < "$CURL_ARGV_LOG" | tr -d ' ')" 0

scenario "$base"
printf 'coop tcp %s/v1/health\n' "$base" >> "$scratch/targets"
run_uptime
expect_true "an unknown target kind: exits non-zero" "[ $last_status -ne 0 ]"
check "an unknown target kind: no pings" "$(all_pings)" 0

scenario "$base"
printf 'billing http %s/docs/\n' "$base" >> "$scratch/targets"
run_uptime
expect_true "an app with no HC_PING key: exits non-zero" "[ $last_status -ne 0 ]"
check "an app with no HC_PING key: no pings" "$(all_pings)" 0

module_text=$(cat "$module" 2>/dev/null || true)
for target in voke-ops coop-health https://api.voke.co/ops/health https://coop.dev/v1/health https://docs.coop.dev; do
  expect_true "module lists [$target]" "grep -qF -- '$target' <<<\"\$module_text\""
done
expect_true "module runs app-uptime.sh" "grep -qF 'app-uptime.sh' <<<\"\$module_text\""
expect_true "module has a minutely timer" "grep -qE 'OnCalendar *= *\"minutely\"' <<<\"\$module_text\""
expect_true "module runs under DynamicUser" "grep -qE 'DynamicUser *= *true' <<<\"\$module_text\""
expect_true "module loads app-uptime.env as a credential" "grep -qF 'LoadCredential' <<<\"\$module_text\" && grep -qF 'app-uptime.env' <<<\"\$module_text\""
expect_true "module never puts the env file in the unit environment" "! grep -qF 'EnvironmentFile' <<<\"\$module_text\""

script_text=$(cat "$script")
expect_true "script has no shell fallbacks" "! grep -qE '\\$\\{[A-Za-z_]+:-' <<<\"\$script_text\""
expect_true "script never retries" "! grep -qE -- '--retry' <<<\"\$script_text\""
expect_true "script never pings /fail" "! grep -qF '/fail' <<<\"\$script_text\""

if [ -v APP_UPTIME_REHEARSAL_TARGETS ]; then
  : "${APP_UPTIME_REHEARSAL_OPS_TOKEN_FILE:?set it to a file holding the rehearsal OPS_TOKEN}"
  [ -f "$APP_UPTIME_REHEARSAL_TARGETS" ] || { fail "rehearsal targets file $APP_UPTIME_REHEARSAL_TARGETS is missing"; summary; exit 1; }
  rehearsal_targets=$scratch/rehearsal-targets
  cp "$APP_UPTIME_REHEARSAL_TARGETS" "$rehearsal_targets"
  first_url=$(awk 'NR == 1 { print $3 }' "$rehearsal_targets")
  if ! "$real_curl" -sS -o /dev/null -m 10 "$first_url"; then
    echo "SKIP: rehearsal stacks unreachable at $first_url; the rehearsal checks did not run"
    fail "rehearsal requested but the stacks are down"
  else
    {
      printf 'VOKE_OPS_TOKEN=%s\n' "$(cat "$APP_UPTIME_REHEARSAL_OPS_TOKEN_FILE")"
      printf 'HC_PING_VOKE=%s/ping/%s\n' "$base" "$voke_ping_secret"
      printf 'HC_PING_COOP=%s/ping/%s\n' "$base" "$coop_ping_secret"
    } > "$scratch/app-uptime.env"
    cp "$rehearsal_targets" "$scratch/targets"
    run_uptime
    echo "$last_output"
    check "rehearsal all healthy: Voke pinged" "$(pings_for "$voke_ping_secret")" 1
    check "rehearsal all healthy: Coop pinged" "$(pings_for "$coop_ping_secret")" 1

    sed -E 's#(https://)[^/ ]+#\1app-uptime-dead-tunnel.trycloudflare.com#' "$rehearsal_targets" > "$scratch/targets"
    run_uptime
    check "rehearsal tunnel URL down: no pings" "$(all_pings)" 0

    if [ -v APP_UPTIME_REHEARSAL_BREAK_KMS ]; then
      : "${APP_UPTIME_REHEARSAL_RESTORE_KMS:?set it alongside APP_UPTIME_REHEARSAL_BREAK_KMS}"
      cp "$rehearsal_targets" "$scratch/targets"
      bash -c "$APP_UPTIME_REHEARSAL_BREAK_KMS"
      run_uptime
      bash -c "$APP_UPTIME_REHEARSAL_RESTORE_KMS"
      check "rehearsal KMS down (kmsRoundTripOk false): no Voke ping" "$(pings_for "$voke_ping_secret")" 0
      check "rehearsal KMS down: Coop still pinged" "$(pings_for "$coop_ping_secret")" 1
    else
      echo "SKIP: rehearsal KMS-down check needs APP_UPTIME_REHEARSAL_BREAK_KMS and APP_UPTIME_REHEARSAL_RESTORE_KMS"
    fi
  fi
else
  echo "SKIP: rehearsal checks against the T13/T14 stacks; set APP_UPTIME_REHEARSAL_TARGETS and APP_UPTIME_REHEARSAL_OPS_TOKEN_FILE to run them"
fi

summary
