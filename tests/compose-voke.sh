#!/usr/bin/env bash
set -euo pipefail

usage() {
  echo "usage: compose-voke.sh --static" >&2
  echo "       compose-voke.sh --release-env FILE --rehearsal-env FILE" >&2
  exit 2
}

mode=
release_input=
rehearsal_input=
while [ "$#" -ge 1 ]; do
  case $1 in
    --static)
      mode=static
      shift
      ;;
    --release-env)
      [ "$#" -ge 2 ] || usage
      release_input=$2
      shift 2
      ;;
    --rehearsal-env)
      [ "$#" -ge 2 ] || usage
      rehearsal_input=$2
      shift 2
      ;;
    *) usage ;;
  esac
done
if [ "$mode" = static ]; then
  [ -z "$release_input" ] && [ -z "$rehearsal_input" ] || usage
else
  [ -n "$release_input" ] && [ -n "$rehearsal_input" ] || usage
  [ -f "$release_input" ] || { echo "release env not found: $release_input" >&2; exit 2; }
  [ -f "$rehearsal_input" ] || { echo "rehearsal env not found: $rehearsal_input" >&2; exit 2; }
  mode=live
fi

for tool in docker docker-compose jq openssl xxd curl sha256sum base64 timeout awk sed grep nix sudo unshare; do
  command -v "$tool" >/dev/null 2>&1 || { echo "missing tool: $tool" >&2; exit 2; }
done

repo=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd -P)
app=$repo/apps/voke
keys=$repo/secrets/keys.tsv
lint=$repo/scripts/compose-lint.sh

curl_image=curlimages/curl:8.17.0@sha256:935d9100e9ba842cdb060de42472c7ca90cfe9a7c96e4dacb55e79e560b3ff40
server_public=d839ec13b1744be7996c7c4d94282f0f
server_dsn=https://${server_public}@errors.voke.co/2
rehearsal_project=voke-rehearsal
production_services="backup caddy cli cloudflared dbinit errors-init glitchtip glitchtip-postgres migrate postgres server worker"
long_running="postgres server worker glitchtip-postgres glitchtip caddy cloudflared"
aws_services="server worker cli backup"
tunnels="qt-api qt-auth qt-app qt-mcp qt-errors qt-whoami"
rehearsal_only="local-kms dynamodb-local fake-apple whoami $tunnels"

ran=0
failures=0
pass() { ran=$((ran + 1)); }
fail() { ran=$((ran + 1)); failures=$((failures + 1)); echo "FAIL: $1"; }
check() { if [ "$2" = "$3" ]; then pass; else fail "$1: expected [$3], got [$2]"; fi; }
check_match() { if printf '%s' "$2" | grep -Eq -- "$3"; then pass; else fail "$1: [$2] does not match /$3/"; fi; }
finish() {
  if [ "$failures" -gt 0 ]; then
    echo "compose-voke: $failures of $ran checks failed"
    exit 1
  fi
  echo "compose-voke: $ran checks passed"
  exit 0
}

for file in compose.yaml compose.rehearsal.yaml voke.env cloudflared.yaml Caddyfile; do
  if [ -f "$app/$file" ]; then pass; else fail "apps/voke/$file is missing"; fi
done
[ "$failures" -eq 0 ] || finish

if [ "$mode" = live ]; then
  mkdir -p /data/rehearsal
  scratch=$(mktemp -d /data/rehearsal/voke.XXXXXX)
else
  scratch=$(mktemp -d -t compose-voke.XXXXXX)
fi
secrets=$scratch/secrets
voke_mount=$(mktemp -d -t compose-voke-mount.XXXXXX)
mkdir -p "$secrets"
chmod 0700 "$scratch" "$secrets"
remove_scratch() {
  sudo -n rm -rf "$voke_mount"
  rm -rf "$scratch"
}

hex() { openssl rand -hex "$1"; }
flat_pem() { openssl genpkey -algorithm EC -pkeyopt ec_paramgen_curve:P-256 2>/dev/null | tr '\n' ' ' | sed 's/ $//'; }
digest_of() { printf '%s' "$1" | sha256sum | cut -c1-64; }
pinned() { printf 'homelab/%s:%s@sha256:%s' "$1" "$(digest_of "sha-$1" | cut -c1-40)" "$(digest_of "id-$1")"; }

voke_admin_password=$(hex 24)
voke_app_password=$(hex 24)
voke_migrate_password=$(hex 24)
glitchtip_password=$(hex 24)

secret_value() {
  case $1/$2 in
    voke.env/DATABASE_URL | voke.env/DATABASE_DIRECT_URL) printf 'postgres://voke_app:%s@postgres:5432/voke?sslmode=disable' "$voke_app_password" ;;
    voke.env/DATABASE_MIGRATE_URL) printf 'postgres://voke_migrate:%s@postgres:5432/voke?sslmode=disable' "$voke_migrate_password" ;;
    voke.env/POSTGRES_PASSWORD | voke.env/VOKE_DB_ADMIN_PASSWORD) printf '%s' "$voke_admin_password" ;;
    voke.env/BETTER_AUTH_SECRET | voke.env/MCP_REQUEST_STATE_KEY | voke.env/OPS_TOKEN) hex 32 ;;
    voke.env/INVITE_TOKEN_PEPPER | voke.env/DIRECTORY_PEPPER) openssl rand -base64 32 ;;
    voke.env/APPLE_TEAM_ID | voke.env/APNS_TEAM_ID) printf 'REHEARSAL1' ;;
    voke.env/APPLE_KEY_ID | voke.env/APNS_KEY_ID) printf 'REHEARSAL2' ;;
    voke.env/APPLE_SIWA_P8 | voke.env/APNS_PRIVATE_KEY) flat_pem ;;
    voke.env/AI_GATEWAY_API_KEY) printf 'rehearsal-ai-gateway-%s' "$(hex 8)" ;;
    voke.env/CANARY_ACCOUNT_ID) cat /proc/sys/kernel/random/uuid ;;
    voke.env/GOOGLE_CLIENT_ID) printf 'rehearsal-google-client-id.apps.local' ;;
    voke.env/GOOGLE_CLIENT_SECRET) printf 'rehearsal-google-client-secret-%s' "$(hex 8)" ;;
    voke.env/GOOGLE_WEBHOOK_AUTHORIZATION) printf 'Bearer rehearsal-%s' "$(hex 16)" ;;
    voke.env/GOOGLE_HEALTH_PROJECT_NUMBER) printf '123456789012' ;;
    voke.env/GOOGLE_WIF_AUDIENCE) printf '//iam.googleapis.com/projects/123456789012/locations/global/workloadIdentityPools/voke-aws/providers/aws' ;;
    voke.env/GOOGLE_SUBSCRIPTIONS_SERVICE_ACCOUNT) printf '%s@%s' voke-subscriptions voke-rehearsal.iam.gserviceaccount.com ;;
    voke-glitchtip.env/POSTGRES_PASSWORD | voke-glitchtip.env/DATABASE_PASSWORD) printf '%s' "$glitchtip_password" ;;
    voke-glitchtip.env/SECRET_KEY | voke-glitchtip.env/DJANGO_SUPERUSER_PASSWORD) hex 32 ;;
    voke-tunnel.env/TUNNEL_TOKEN) printf 'rehearsal-never-dialled-%s' "$(hex 16)" ;;
    *)
      echo "compose-voke: no rehearsal value for $2 in $1; add one to tests/compose-voke.sh" >&2
      exit 1
      ;;
  esac
}

templates="voke.env voke-glitchtip.env voke-tunnel.env"
for template in $templates; do
  : > "$secrets/$template"
  for key in $(awk -F '\t' -v t="$template" '$1 == t && $2 != "-" { print $2 }' "$keys"); do
    printf "%s='%s'\n" "$key" "$(secret_value "$template" "$key")" >> "$secrets/$template"
  done
  chmod 0600 "$secrets/$template"
done
export HOMELAB_SECRETS_DIR=$secrets

if [ "$mode" = live ]; then
  release=$release_input
  rehearsal_images=$rehearsal_input
else
  release=$scratch/release.env
  {
    printf 'VOKE_SERVER_IMAGE=%s\n' "$(pinned voke-server)"
    printf 'VOKE_CLI_IMAGE=%s\n' "$(pinned voke-cli)"
    printf 'VOKE_BACKUP_IMAGE=%s\n' "$(pinned voke-backup)"
    printf 'RELEASE_SHA=%s\n' "$(digest_of release | cut -c1-40)"
  } > "$release"
  rehearsal_images=$scratch/rehearsal-images.env
  printf 'VOKE_FAKE_APPLE_IMAGE=%s\n' "$(pinned voke-fake-apple)" > "$rehearsal_images"
fi

origins=$scratch/origins.env
write_origins() {
  {
    printf 'VOKE_API_ORIGIN=https://%s\n' "$1"
    printf 'VOKE_AUTH_ORIGIN=https://%s\n' "$2"
    printf 'VOKE_WEB_ORIGIN=https://%s\n' "$3"
    printf 'VOKE_MCP_RESOURCE=https://%s/mcp\n' "$4"
  } > "$origins"
}
write_origins api.rehearsal.invalid auth.rehearsal.invalid app.rehearsal.invalid mcp.rehearsal.invalid

secret_env_args=()
for template in $templates; do secret_env_args+=(--env-file "$secrets/$template"); done

production() {
  docker compose -p voke --project-directory "$app" -f "$app/compose.yaml" \
    --env-file "$app/voke.env" "${secret_env_args[@]}" --env-file "$release" "$@"
}

rehearsal() {
  docker compose -p "$rehearsal_project" --project-directory "$app" -f "$app/compose.yaml" -f "$app/compose.rehearsal.yaml" \
    --env-file "$app/voke.env" "${secret_env_args[@]}" --env-file "$origins" --env-file "$rehearsal_images" --env-file "$release" "$@"
}

lint_args=(--env-file "$app/voke.env")
for template in $templates; do lint_args+=(--secret-env "$template"); done

if (cd "$repo" && sh "$lint" "${lint_args[@]}" --release-env "$release" apps/voke/compose.yaml) > "$scratch/lint.out" 2>&1; then
  pass
else
  fail "compose-lint --release-env on apps/voke/compose.yaml"
  sed 's/^/    | /' "$scratch/lint.out"
fi

if rehearsal --profile '*' config --no-interpolate --no-path-resolution > "$scratch/merged.yaml" 2> "$scratch/merged.err"; then
  pass
  if (cd "$app" && sh "$lint" "${lint_args[@]}" --env-file "$origins" --release-env "$rehearsal_images" --release-env "$release" "$scratch/merged.yaml") > "$scratch/lint.out" 2>&1; then
    pass
  else
    fail "compose-lint --release-env on compose.yaml plus compose.rehearsal.yaml"
    sed 's/^/    | /' "$scratch/lint.out"
  fi
else
  fail "compose.yaml plus compose.rehearsal.yaml does not merge"
  sed 's/^/    | /' "$scratch/merged.err"
fi

if bash "$repo/tests/exposure.sh" "$repo" > "$scratch/exposure.out" 2>&1; then
  pass
else
  fail "tests/exposure.sh flags the tree"
  sed 's/^/    | /' "$scratch/exposure.out"
fi

for file in compose.yaml compose.rehearsal.yaml; do
  for pattern in '^[[:space:]]*ports:' '^[[:space:]]*build:' 'container_name' 'homelab-network' 'homelab_homelab' ':-' 'AWS_CONTAINER_CREDENTIALS'; do
    if grep -Eq -- "$pattern" "$app/$file"; then fail "apps/voke/$file contains /$pattern/"; else pass; fi
  done
done
for file in compose.yaml compose.rehearsal.yaml cloudflared.yaml; do
  if grep -Eiq 'httpHostHeader|http-host-header|originServerName|origin-server-name' "$app/$file"; then
    fail "apps/voke/$file sets a tunnel host header or origin server name"
  else
    pass
  fi
done
if grep -Eiq '[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}' "$app/cloudflared.yaml"; then
  fail "apps/voke/cloudflared.yaml names a tunnel UUID"
else
  pass
fi

env_value() { sed -n "s/^$1=//p" "$app/voke.env" | tail -1; }
check "voke.env NODE_ENV" "$(env_value NODE_ENV)" production
check "voke.env VOKE_REGION" "$(env_value VOKE_REGION)" ca
check "voke.env AWS_REGION" "$(env_value AWS_REGION)" ca-central-1
check "voke.env VOKE_AWS_ENDPOINT_KIND" "$(env_value VOKE_AWS_ENDPOINT_KIND)" roles-anywhere
check "voke.env VOKE_ROLES_ANYWHERE_CERTIFICATE_PATH" "$(env_value VOKE_ROLES_ANYWHERE_CERTIFICATE_PATH)" /run/voke/roles-anywhere/leaf.pem
check "voke.env VOKE_ROLES_ANYWHERE_PRIVATE_KEY_PATH" "$(env_value VOKE_ROLES_ANYWHERE_PRIVATE_KEY_PATH)" /run/voke/roles-anywhere/leaf.key
check "voke.env VOKE_AWS_SIGNING_HELPER_PATH" "$(env_value VOKE_AWS_SIGNING_HELPER_PATH)" /usr/local/bin/aws_signing_helper
check "voke.env VOKE_API_ORIGIN" "$(env_value VOKE_API_ORIGIN)" https://api.voke.co
check "voke.env VOKE_AUTH_ORIGIN" "$(env_value VOKE_AUTH_ORIGIN)" https://auth.voke.co
check "voke.env VOKE_WEB_ORIGIN" "$(env_value VOKE_WEB_ORIGIN)" https://app.voke.co
check "voke.env VOKE_MCP_RESOURCE" "$(env_value VOKE_MCP_RESOURCE)" https://mcp.voke.co/mcp
check "voke.env GLITCHTIP_HOST" "$(env_value GLITCHTIP_HOST)" errors.voke.co
check "voke.env GLITCHTIP_SERVER_PUBLIC_KEY" "$(env_value GLITCHTIP_SERVER_PUBLIC_KEY)" "$server_public"
mobile_public=$(env_value GLITCHTIP_MOBILE_PUBLIC_KEY)
check_match "voke.env GLITCHTIP_MOBILE_PUBLIC_KEY" "$mobile_public" '^[0-9a-f]{32}$'
for key in $(awk -F '\t' '$1 != "-" && $2 != "-" { print $2 }' "$keys" | sort -u); do
  if grep -q "^$key=" "$app/voke.env"; then fail "voke.env sets $key, which secrets/keys.tsv owns"; else pass; fi
done

if production --profile '*' config --format json > "$scratch/production.json" 2> "$scratch/production.err"; then
  pass
else
  fail "compose.yaml does not render with voke.env, the secret templates and the release file"
  sed 's/^/    | /' "$scratch/production.err"
  finish
fi

q() { jq -r "$@" "$scratch/production.json"; }
svc_env() { q --arg s "$1" --arg k "$2" '.services[$s].environment[$k] // "<unset>"'; }
release_value() { sed -n "s/^$1=//p" "$release" | tail -1; }

check "production service set" "$(q '.services | keys | join(" ")')" "$production_services"
check "no service publishes ports" "$(q '[.services[] | select(.ports != null and (.ports | length) > 0)] | length')" 0
check "no service sets container_name" "$(q '[.services[] | select(.container_name != null)] | length')" 0
check "no service builds" "$(q '[.services[] | select(.build != null)] | length')" 0
check "no external networks" "$(q '[.networks // {} | .[] | select(.external == true)] | length')" 0
check "network db is internal" "$(q '.networks.db.internal // false')" true
check "network app is declared" "$(q '.networks | has("app")')" true
check "network app is a plain bridge" "$(q '.networks.app.internal // false')" false

check_match "postgres image" "$(q '.services.postgres.image')" '^postgres:18\.7-trixie@sha256:[0-9a-f]{64}$'
check_match "glitchtip-postgres image" "$(q '.services["glitchtip-postgres"].image')" '^postgres:18\.7-trixie@sha256:[0-9a-f]{64}$'
check_match "glitchtip image" "$(q '.services.glitchtip.image')" '^glitchtip/glitchtip:6\.2\.6@sha256:[0-9a-f]{64}$'
check "errors-init runs the glitchtip image" "$(q '.services["errors-init"].image')" "$(q '.services.glitchtip.image')"
check_match "caddy image" "$(q '.services.caddy.image')" '^caddy:2\.11\.7-alpine@sha256:[0-9a-f]{64}$'
check_match "cloudflared image" "$(q '.services.cloudflared.image')" '^cloudflare/cloudflared:2026\.11\.2@sha256:[0-9a-f]{64}$'
for service in migrate server worker; do
  check "$service image" "$(q --arg s "$service" '.services[$s].image')" "$(release_value VOKE_SERVER_IMAGE)"
done
for service in dbinit cli; do
  check "$service image" "$(q --arg s "$service" '.services[$s].image')" "$(release_value VOKE_CLI_IMAGE)"
done
check "backup image" "$(q '.services.backup.image')" "$(release_value VOKE_BACKUP_IMAGE)"

check "postgres data bind" "$(q '[.services.postgres.volumes[] | select(.type == "bind" and .source == "/var/lib/voke/postgres" and .target == "/var/lib/postgresql")] | length')" 1
check_match "glitchtip-postgres data bind" "$(q '[.services["glitchtip-postgres"].volumes[] | select(.type == "bind" and .target == "/var/lib/postgresql") | .source] | join(" ")')" '^/var/lib/voke/[^ ]+$'
check "every bind sets create_host_path false" "$(q '[.services[] | .volumes // [] | .[] | select(.type == "bind" and .bind.create_host_path != false)] | length')" 0
check "every data bind sits on the voke mount, the secrets or the app directory" \
  "$(q --arg app "$app" '[.services[] | .volumes // [] | .[] | select(.type == "bind") | .source | select((startswith("/var/lib/voke/") or startswith("/run/secrets/") or startswith($app + "/")) | not)] | join(" ")')" ""
check "postgres sits on db only" "$(q '.services.postgres.networks | keys | join(" ")')" db
check "glitchtip-postgres is off the app network" "$(q '.services["glitchtip-postgres"].networks | has("app")')" false
check "cloudflared is off the db network" "$(q '.services.cloudflared.networks | has("db")')" false
for service in server worker; do
  check "$service joins db and app" "$(q --arg s "$service" '.services[$s].networks | [has("db"), has("app")] | join(" ")')" "true true"
done

check "postgres host auth" "$(svc_env postgres POSTGRES_HOST_AUTH_METHOD)" scram-sha-256
postgres_command=$(q '.services.postgres.command // [] | join(" ")')
for flag in password_encryption=scram-sha-256 log_min_duration_statement=500 log_parameter_max_length=0 log_parameter_max_length_on_error=0; do
  if printf ' %s ' "$postgres_command" | grep -q " $flag "; then pass; else fail "postgres command lacks $flag: [$postgres_command]"; fi
done

check "dbinit waits for a healthy postgres" "$(q '.services.dbinit.depends_on.postgres.condition // "<none>"')" service_healthy
check "migrate waits for dbinit" "$(q '.services.migrate.depends_on.dbinit.condition // "<none>"')" service_completed_successfully
check_match "migrate runs voke-migrate" "$(q '.services.migrate.entrypoint // [] | join(" ")')" '(^| )/app/voke-migrate( |$)'
for service in server worker; do
  check "$service waits for migrate" "$(q --arg s "$service" '.services[$s].depends_on.migrate.condition // "<none>"')" service_completed_successfully
done
check "server role" "$(svc_env server VOKE_ROLE)" web
check "worker role" "$(svc_env worker VOKE_ROLE)" worker

for service in $aws_services; do
  check "$service endpoint kind" "$(svc_env "$service" VOKE_AWS_ENDPOINT_KIND)" roles-anywhere
  check "$service certificate path" "$(svc_env "$service" VOKE_ROLES_ANYWHERE_CERTIFICATE_PATH)" /run/voke/roles-anywhere/leaf.pem
  check "$service key path" "$(svc_env "$service" VOKE_ROLES_ANYWHERE_PRIVATE_KEY_PATH)" /run/voke/roles-anywhere/leaf.key
  check "$service signing helper" "$(svc_env "$service" VOKE_AWS_SIGNING_HELPER_PATH)" /usr/local/bin/aws_signing_helper
  check_match "$service trust anchor" "$(svc_env "$service" VOKE_ROLES_ANYWHERE_TRUST_ANCHOR_ARN)" '^arn:aws:rolesanywhere:ca-central-1:[0-9]{12}:trust-anchor/[0-9a-f-]{36}$'
  check_match "$service profile" "$(svc_env "$service" VOKE_ROLES_ANYWHERE_PROFILE_ARN)" '^arn:aws:rolesanywhere:ca-central-1:[0-9]{12}:profile/[0-9a-f-]{36}$'
  check_match "$service role" "$(svc_env "$service" VOKE_ROLES_ANYWHERE_ROLE_ARN)" '^arn:aws:iam::[0-9]{12}:role/'
  check "$service region" "$(svc_env "$service" AWS_REGION)" ca-central-1
  for target in /run/voke/roles-anywhere/leaf.pem /run/voke/roles-anywhere/leaf.key; do
    check "$service mounts $target read-only from the secrets" \
      "$(q --arg s "$service" --arg t "$target" '[.services[$s].volumes // [] | .[] | select(.type == "bind" and .target == $t and .read_only == true and (.source | startswith("/run/secrets/")))] | length')" 1
  done
done
check "nothing sets AWS_CONTAINER_CREDENTIALS_RELATIVE_URI" "$(q '[.services[] | .environment // {} | keys[] | select(startswith("AWS_CONTAINER_CREDENTIALS"))] | length')" 0
for service in server worker; do
  check "$service API origin" "$(svc_env "$service" VOKE_API_ORIGIN)" https://api.voke.co
  check "$service auth origin" "$(svc_env "$service" VOKE_AUTH_ORIGIN)" https://auth.voke.co
  check "$service web origin" "$(svc_env "$service" VOKE_WEB_ORIGIN)" https://app.voke.co
  check "$service MCP resource" "$(svc_env "$service" VOKE_MCP_RESOURCE)" https://mcp.voke.co/mcp
  check "$service node env" "$(svc_env "$service" NODE_ENV)" production
  check "$service crash DSN" "$(svc_env "$service" VOKE_CRASH_REPORTS_DSN)" "$server_dsn"
done

for service in cli backup; do
  check "$service is run-only" "$(q --arg s "$service" '.services[$s].profiles // [] | join(" ")')" run
done
check "only cli and backup carry profiles" "$(q '[.services | to_entries[] | select((.value.profiles // []) | length > 0) | .key] | join(" ")')" "backup cli"
for service in $long_running; do
  check "$service restarts unless stopped" "$(q --arg s "$service" '.services[$s].restart // "<none>"')" unless-stopped
  check "$service logs to rotated json-file" "$(q --arg s "$service" '.services[$s].logging | [.driver, (.options | has("max-size")), (.options | has("max-file"))] | join(" ")')" "json-file true true"
done

check "errors-init seeds the mobile key" "$(svc_env errors-init GLITCHTIP_MOBILE_PUBLIC_KEY)" "$mobile_public"
check "errors-init seeds the server key" "$(svc_env errors-init GLITCHTIP_SERVER_PUBLIC_KEY)" "$server_public"
check "glitchtip role" "$(svc_env glitchtip SERVER_ROLE)" all_in_one
check "glitchtip runs without valkey" "$(svc_env glitchtip VALKEY_URL)" ""
check "glitchtip domain" "$(svc_env glitchtip GLITCHTIP_DOMAIN)" https://errors.voke.co
check "glitchtip keeps registration closed" "$(svc_env glitchtip ENABLE_USER_REGISTRATION)" false
if q '.services.glitchtip.environment | tostring' | grep -qi 's3'; then fail "glitchtip still points at S3 storage"; else pass; fi
check "cloudflared reads the tunnel token template" "$(q '.services.cloudflared.environment | has("TUNNEL_TOKEN")')" true
check "cloudflared runs the tunnel post-quantum" "$(q '.services.cloudflared.environment.TUNNEL_POST_QUANTUM')" true
cloudflared_command=$(q '.services.cloudflared.command // [] | join(" ")')
check_match "cloudflared never self-updates" "$cloudflared_command" '(^| )--no-autoupdate( |$)'
check_match "cloudflared runs the tunnel" "$cloudflared_command" '(^| )run$'
check "cloudflared mounts cloudflared.yaml" "$(q --arg f "$app/cloudflared.yaml" '[.services.cloudflared.volumes // [] | .[] | select(.source == $f and .read_only == true)] | length')" 1
check "caddy mounts the Caddyfile" "$(q --arg f "$app/Caddyfile" '[.services.caddy.volumes // [] | .[] | select(.source == $f and .read_only == true)] | length')" 1

caddyfile=$(tr -s '[:space:]' ' ' < "$app/Caddyfile")
for directive in 'admin off' 'auto_https off' 'reverse_proxy glitchtip:8000' 'header_up Host {$GLITCHTIP_HOST}' 'header_up X-Forwarded-Proto https'; do
  if printf '%s' "$caddyfile" | grep -qiF "$directive"; then pass; else fail "Caddyfile lacks [$directive]"; fi
done
for header in X-Forwarded-For X-Real-IP Cf-Connecting-IP True-Client-IP Cf-Ipcountry Forwarded; do
  if printf '%s' "$caddyfile" | grep -qiF "header_up -$header"; then pass; else fail "Caddyfile does not strip $header"; fi
done

cloudflared_image=$(q '.services.cloudflared.image')
ingress() {
  docker run --rm --network none -v "$app/cloudflared.yaml:/etc/cloudflared/config.yaml:ro" "$cloudflared_image" \
    tunnel --config /etc/cloudflared/config.yaml ingress "$@" 2>&1
}
if ingress validate > "$scratch/ingress.out"; then pass; else fail "cloudflared ingress validate"; sed 's/^/    | /' "$scratch/ingress.out"; fi
for route in api.voke.co=http://server:8080 auth.voke.co=http://server:8080 mcp.voke.co=http://server:8080 app.voke.co=http://server:8080 errors.voke.co=http://caddy:8080 unknown.voke.co=http_status:404 voke.co=http_status:404; do
  host=${route%%=*}
  want=${route#*=}
  got=$(ingress rule "https://$host/" | sed -n 's/^[[:space:]]*service:[[:space:]]*//p' | head -1)
  check "ingress rule for $host" "$got" "$want"
done

host_config="$repo#nixosConfigurations.homelab.config"
if unit=$(nix build --no-link --print-out-paths "$host_config.systemd.units.\"voke-compose.service\".unit" 2> "$scratch/unit.err"); then
  pass
  sed -n 's/^ExecStartPre=[-+!@:]*//p' "$unit/voke-compose.service" > "$scratch/prepare.lines"
  while read -r -a prepare_command; do
    if sudo -n unshare --mount --propagation private sh -c 'mount --bind "$0" /var/lib/voke && exec "$@"' "$voke_mount" "${prepare_command[@]}" < /dev/null > "$scratch/prepare.out" 2>&1; then
      pass
    else
      fail "voke-compose ExecStartPre ${prepare_command[0]} fails on an empty voke mount"
      sed 's/^/    | /' "$scratch/prepare.out"
    fi
  done < "$scratch/prepare.lines"
  for source in $(q '[.services[] | .volumes // [] | .[] | select(.type == "bind") | .source | select(startswith("/var/lib/voke/"))] | unique[]'); do
    if sudo -n test -d "$voke_mount/${source#/var/lib/voke/}"; then
      pass
    else
      fail "voke-compose leaves $source missing on a fresh voke mount, so the first start fails at container create"
    fi
  done
else
  fail "the voke-compose unit does not build"
  sed 's/^/    | /' "$scratch/unit.err"
fi

secret_access() {
  nix eval --json "$host_config" --apply "c: let s = c.sops.secrets.\"$1\"; in { inherit (s) mode uid path; ownerUid = if s.owner == null then null else c.users.users.\${s.owner}.uid; }" 2> "$scratch/secret.err"
}
readable_by() {
  printf '%s' "$1" | jq -e --argjson reader "$2" '
    (.mode | ltrimstr("0") | explode | map(. - 48)) as $digits
    | (if .ownerUid == null then .uid else .ownerUid end) as $owner
    | (($owner == $reader) and ((($digits[-3] // 0) / 4 | floor) % 2 == 1)) or ((($digits[-1] // 0) / 4 | floor) % 2 == 1)' > /dev/null
}
for service in $aws_services; do
  user=$(q --arg s "$service" '.services[$s].user // "65532"')
  reader=${user%%:*}
  check_match "$service runs as a numeric uid" "$reader" '^[0-9]+$'
  for source in $(q --arg s "$service" '[.services[$s].volumes // [] | .[] | select(.type == "bind" and (.target | startswith("/run/voke/roles-anywhere/"))) | .source] | unique[]'); do
    name=${source#/run/secrets/}
    if access=$(secret_access "$name"); then
      check "sops renders $name at the path $service binds" "$(printf '%s' "$access" | jq -r .path)" "$source"
      if readable_by "$access" "$reader"; then
        pass
      else
        fail "$service runs as uid $reader but sops renders $name as $access, so aws_signing_helper cannot read it"
      fi
    else
      fail "no sops secret $name backs the $service bind $source"
      sed 's/^/    | /' "$scratch/secret.err"
    fi
  done
done

r() { jq -r "$@" "$scratch/rehearsal.json"; }
if rehearsal --profile '*' config --format json > "$scratch/rehearsal.json" 2> "$scratch/rehearsal.err"; then
  pass
  for service in $production_services $rehearsal_only; do
    check "rehearsal defines $service" "$(r --arg s "$service" '.services | has($s)')" true
  done
  check "rehearsal never starts the named tunnel" "$(r '.services.cloudflared.profiles // [] | length > 0')" true
  check "rehearsal publishes no ports" "$(r '[.services[] | select(.ports != null and (.ports | length) > 0)] | length')" 0
  check "rehearsal binds nothing from the voke mount or the secrets" \
    "$(r '[.services[] | .volumes // [] | .[] | select(.type == "bind") | .source | select(startswith("/var/lib/voke") or startswith("/run/secrets"))] | join(" ")')" ""
  for service in server worker; do
    check "rehearsal $service endpoint kind" "$(r --arg s "$service" '.services[$s].environment.VOKE_AWS_ENDPOINT_KIND')" local
    check "rehearsal $service carries no Roles Anywhere keys" \
      "$(r --arg s "$service" '[.services[$s].environment | keys[] | select(startswith("VOKE_ROLES_ANYWHERE_") or . == "VOKE_AWS_SIGNING_HELPER_PATH")] | join(" ")')" ""
    check "rehearsal $service Apple verifier" "$(r --arg s "$service" '.services[$s].environment.AUTH_APPLE_VERIFIER')" fake
    check "rehearsal $service API origin" "$(r --arg s "$service" '.services[$s].environment.VOKE_API_ORIGIN')" https://api.rehearsal.invalid
    check "rehearsal $service MCP resource" "$(r --arg s "$service" '.services[$s].environment.VOKE_MCP_RESOURCE')" https://mcp.rehearsal.invalid/mcp
  done
  for tunnel in qt-api=http://server:8080 qt-auth=http://server:8080 qt-app=http://server:8080 qt-mcp=http://server:8080 qt-errors=http://caddy:8080 qt-whoami=http://whoami; do
    service=${tunnel%%=*}
    target=${tunnel#*=}
    command_line=$(r --arg s "$service" '.services[$s].command // [] | join(" ")')
    check_match "$service is a quick tunnel to $target" "$command_line" "--url $target(:[0-9]+)?( |$)"
    if printf '%s' "$command_line" | grep -qi 'host-header'; then fail "$service sets a host header"; else pass; fi
    check "$service runs the pinned cloudflared" "$(r --arg s "$service" '.services[$s].image')" "$cloudflared_image"
    check "$service runs post-quantum" "$(r --arg s "$service" '.services[$s].environment.TUNNEL_POST_QUANTUM')" true
    check "$service starts without the stack" "$(r --arg s "$service" '.services[$s].depends_on // {} | keys | map(select(. != "whoami")) | join(" ")')" ""
  done
else
  fail "the rehearsal overlay does not render"
  sed 's/^/    | /' "$scratch/rehearsal.err"
fi

if [ "$mode" = static ]; then
  remove_scratch
  finish
fi

container_of() { rehearsal ps -a -q "$1" | head -1; }
state_of() {
  cid=$(container_of "$1")
  [ -n "$cid" ] || { echo missing; return; }
  docker inspect -f '{{.State.Status}} {{.State.ExitCode}}' "$cid"
}
is_state() { [ "$(state_of "$1" | cut -d' ' -f1)" = "$2" ]; }
container_env() { docker inspect -f '{{range .Config.Env}}{{println .}}{{end}}' "$(container_of "$1")" | sed -n "s/^$2=//p" | head -1; }
in_network() { docker run --rm --network "${rehearsal_project}_app" "$curl_image" "$@"; }
psql_voke() {
  rehearsal exec -T postgres sh -c 'PGPASSWORD="$POSTGRES_PASSWORD" psql -h 127.0.0.1 -U "${POSTGRES_USER-postgres}" -d voke -Atc "$0"' "$1"
}
glitchtip_shell() { rehearsal exec -T glitchtip ./manage.py shell -c "$1" 2>/dev/null | tail -1; }
started_at() {
  for project in homelab openseo; do
    docker ps -q --filter "label=com.docker.compose.project=$project" | while read -r cid; do
      docker inspect -f '{{.Name}} {{.State.StartedAt}}' "$cid"
    done
  done | sort
}
leftovers() {
  {
    docker ps -aq --filter "label=com.docker.compose.project=$rehearsal_project"
    docker volume ls -q --filter "label=com.docker.compose.project=$rehearsal_project"
    docker network ls -q --filter "label=com.docker.compose.project=$rehearsal_project"
  } | wc -l | tr -d ' '
}
rehearsal_images_to_prune() {
  jq -r --arg prod "$production_services" '($prod | split(" ")) as $p | [.services | to_entries[] | select(.key as $k | $p | index($k) | not) | .value.image] | unique[]' "$scratch/rehearsal.json" \
    | grep -v -e '^homelab/' -e '^cloudflare/cloudflared:' || true
}
teardown() {
  rehearsal down -v --remove-orphans --timeout 30 > /dev/null 2>&1 || true
  rehearsal_images_to_prune | while read -r image; do docker image rm "$image" > /dev/null 2>&1 || true; done
  remove_scratch
}
trap teardown EXIT INT TERM

until_ok() {
  deadline=$((SECONDS + $1))
  shift
  until "$@"; do
    [ "$SECONDS" -lt "$deadline" ] || return 1
    sleep 3
  done
}

snapshot_before=$(started_at)
check_match "homelab and openseo containers are running before the rehearsal" "$snapshot_before" 'Z'

host_platform=$(docker version -f '{{.Server.Os}}/{{.Server.Arch}}')
for image in $(sed -n 's/^VOKE_[A-Z_]*_IMAGE=//p' "$release" "$rehearsal_images" | sort -u); do
  check "$image is built for $host_platform" "$(docker image inspect -f '{{.Os}}/{{.Architecture}}' "$image" 2>/dev/null || printf missing)" "$host_platform"
done

tunnel_host() {
  cid=$(container_of "$1")
  docker logs --since "$(docker inspect -f '{{.State.StartedAt}}' "$cid")" "$cid" 2>&1 | grep -oE 'https://[a-z0-9-]+\.trycloudflare\.com' | tail -1 | sed 's|https://||'
}
has_tunnel_host() { [ -n "$(tunnel_host "$1")" ]; }
rehearsal up -d --no-deps whoami > /dev/null
for service in $tunnels; do
  rehearsal up -d --no-deps "$service" > /dev/null
  sleep 20
done
hosts=()
for service in qt-api qt-auth qt-app qt-mcp qt-errors qt-whoami; do
  host=
  for attempt in 1 2 3 4 5; do
    if until_ok 90 has_tunnel_host "$service"; then
      host=$(tunnel_host "$service")
      break
    fi
    [ "$attempt" -lt 5 ] || break
    sleep $((attempt * 60))
    rehearsal restart "$service" > /dev/null
  done
  check_match "$service got a quick tunnel" "$host" '\.trycloudflare\.com$'
  [ -n "$host" ] || finish
  hosts+=("$host")
done
api_host=${hosts[0]} auth_host=${hosts[1]} app_host=${hosts[2]} mcp_host=${hosts[3]} errors_host=${hosts[4]} whoami_host=${hosts[5]}
write_origins "$api_host" "$auth_host" "$app_host" "$mcp_host"

rehearsal up -d --no-recreate > "$scratch/up.out" 2>&1 || { fail "rehearsal up"; sed 's/^/    | /' "$scratch/up.out"; finish; }

for service in dbinit migrate errors-init; do
  until_ok 600 is_state "$service" exited || true
  check "$service completed" "$(state_of "$service")" "exited 0"
done
for service in postgres server worker glitchtip-postgres glitchtip caddy local-kms dynamodb-local fake-apple; do
  until_ok 300 is_state "$service" running || true
  check "$service is running" "$(state_of "$service" | cut -d' ' -f1)" running
done

check "password_encryption" "$(psql_voke 'show password_encryption')" scram-sha-256
check "log_min_duration_statement" "$(psql_voke 'show log_min_duration_statement')" 500ms
check "log_parameter_max_length" "$(psql_voke 'show log_parameter_max_length')" 0
check "log_parameter_max_length_on_error" "$(psql_voke 'show log_parameter_max_length_on_error')" 0
check "every pg_hba rule is scram" "$(psql_voke "select count(*) from pg_hba_file_rules where auth_method <> 'scram-sha-256'")" 0
check "postgres runs 18.7" "$(psql_voke 'show server_version' | cut -d' ' -f1)" 18.7

http() {
  out=$1
  shift
  curl -4 -sS --max-time 20 -o "$out" -w '%{http_code}' "$@" 2>/dev/null || printf '000'
}
http_until() {
  want=$1 out=$2
  shift 2
  deadline=$((SECONDS + 180))
  while :; do
    code=$(http "$out" "$@")
    [ "$code" = "$want" ] && { printf '%s' "$code"; return; }
    [ "$SECONDS" -lt "$deadline" ] || { printf '%s' "$code"; return; }
    sleep 5
  done
}

for host in "$api_host" "$auth_host" "$app_host" "$mcp_host"; do
  check "healthz through $host" "$(http_until 200 "$scratch/healthz" "https://$host/healthz")" 200
done

ops_token=$(container_env server OPS_TOKEN)
check "ops health through the api tunnel" "$(http_until 200 "$scratch/ops.json" -H "authorization: Bearer $ops_token" "https://$api_host/ops/health")" 200
check "ops health databaseReachable" "$(jq -r '.facts.databaseReachable' "$scratch/ops.json" 2>/dev/null)" true
check "ops health kmsRoundTripOk" "$(jq -r '.facts.kmsRoundTripOk' "$scratch/ops.json" 2>/dev/null)" true
check "ops health refuses no token" "$(http "$scratch/ops-anon" "https://$api_host/ops/health")" 401
check "mcp metadata through the mcp tunnel" "$(http_until 200 "$scratch/mcp.json" "https://$mcp_host/.well-known/oauth-protected-resource/mcp")" 200
check "mcp metadata names its resource" "$(jq -r '.resource' "$scratch/mcp.json" 2>/dev/null)" "https://$mcp_host/mcp"
check "an unknown host is served healthz" "$(in_network -sS -o /dev/null -w '%{http_code}' -H 'Host: unknown.rehearsal.invalid' http://server:8080/healthz)" 200
check "an unknown host is not served the api" "$(in_network -sS -o /dev/null -w '%{http_code}' -H 'Host: unknown.rehearsal.invalid' http://server:8080/ops/health)" 404

b64url() { base64 -w0 | tr '+/' '-_' | tr -d '='; }
der_to_raw() {
  openssl asn1parse -inform DER | awk -F: '/INTEGER/ { print $NF }' | while read -r part; do
    part=$(printf '%64s' "${part#"${part%%[!0]*}"}" | tr ' ' 0)
    printf '%s' "${part: -64}"
  done | xxd -r -p
}
post_json() {
  out=$1 url=$2 body=$3
  shift 3
  http "$out" -X POST -H 'content-type: application/json' "$@" --data "$body" "$url"
}

device_key=$scratch/device.pem
openssl ecparam -name prime256v1 -genkey -noout -out "$device_key" 2>/dev/null
public_key=$(openssl ec -in "$device_key" -pubout -outform DER 2>/dev/null | tail -c 65 | b64url)
check "device challenge through the auth tunnel" "$(post_json "$scratch/challenge.json" "https://$auth_host/device-key/challenge" "$(jq -cn --arg k "$public_key" '{publicKey: $k}')")" 200
challenge_id=$(jq -r '.challengeId' "$scratch/challenge.json" 2>/dev/null)
challenge=$(jq -r '.challenge' "$scratch/challenge.json" 2>/dev/null)
nonce=$(printf '%s.%s' "$challenge" "$public_key" | sha256sum | cut -c1-64)
issuer=$(container_env server AUTH_FAKE_APPLE_ISSUER)
in_server_netns() { docker run --rm --network "container:$(container_of server)" "$curl_image" "$@"; }
in_server_netns -sS -X POST -H 'content-type: application/json' \
  --data "$(jq -cn --arg sub "rehearsal-$(hex 8)" --arg nonce "$nonce" '{sub: $sub, aud: "co.voke.app", nonce: $nonce}')" \
  "$issuer/issue" > "$scratch/identity.json" 2>/dev/null || true
signature=$(printf 'voke-device-enroll/v1\n%s\n%s\n%s' "$challenge_id" "$challenge" "$public_key" | openssl dgst -sha256 -sign "$device_key" | der_to_raw | b64url)
enroll_body=$(jq -c --arg id "$challenge_id" --arg sig "$signature" --arg key "$public_key" \
  '{challengeId: $id, signature: $sig, publicKey: $key, identityToken: .identityToken, authorizationCode: .authorizationCode, label: "Voke homelab rehearsal"}' "$scratch/identity.json" 2>/dev/null || printf '{}')
check "dev account signs up through the auth tunnel" "$(post_json "$scratch/enroll.json" "https://$auth_host/device-key/enroll" "$enroll_body")" 200
session=$(jq -r '.sessionToken // ""' "$scratch/enroll.json" 2>/dev/null)
check "me through the api tunnel" "$(http "$scratch/me.json" -H "authorization: Bearer $session" "https://$api_host/v1/me")" 200
legal_version=$(jq -r '.legal.currentVersion // ""' "$scratch/me.json" 2>/dev/null)
check "legal acceptance syncs through the api tunnel" \
  "$(http "$scratch/legal.json" -X PUT -H "authorization: Bearer $session" -H 'content-type: application/json' --data "$(jq -cn --arg v "$legal_version" '{version: $v, eligible: true}')" "https://$api_host/v1/me/legal-acceptance")" 200
http "$scratch/me-after.json" -H "authorization: Bearer $session" "https://$api_host/v1/me" > /dev/null
check "the synced record reads back" "$(jq -r '.legal.acceptedVersion // ""' "$scratch/me-after.json" 2>/dev/null)" "$legal_version"

egress=$(curl -4 -sS --max-time 20 https://1.1.1.1/cdn-cgi/trace | sed -n 's/^ip=//p')
check_match "box egress IPv4" "$egress" '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$'
forged=203.0.113.77
http_until 200 "$scratch/whoami.txt" -H "X-Forwarded-For: $forged" "https://$whoami_host/" > /dev/null
whoami_xff=$(sed -n 's/^X-Forwarded-For: //Ip' "$scratch/whoami.txt" | tr -d '\r' | head -1)
check "the tunnel appends the visitor IP last" "$(printf '%s' "$whoami_xff" | awk -F', *' '{ print $NF }')" "$egress"
http "$scratch/preview.json" -X POST -H 'content-type: application/json' -H "X-Forwarded-For: $forged" --data '{}' "https://$api_host/v1/invites/link-preview" > /dev/null
bucket_of() { printf 'postInviteLinkPreview|ip:%s|3600' "$1" | sha256sum | cut -c1-64; }
check "the server throttles the visitor IP" "$(psql_voke "select count(*) from rate_limit_buckets where key_hash = decode('$(bucket_of "$egress")', 'hex')")" 1
check "the server ignores a forged leading X-Forwarded-For" "$(psql_voke "select count(*) from rate_limit_buckets where key_hash = decode('$(bucket_of "$forged")', 'hex')")" 0

event_id=$(hex 16)
envelope=$(printf '%s\n%s\n%s' \
  "$(jq -cn --arg id "$event_id" --arg dsn "$server_dsn" '{event_id: $id, dsn: $dsn}')" \
  '{"type":"event"}' \
  "$(jq -cn --arg id "$event_id" --argjson ts "$(date +%s)" '{event_id: $id, timestamp: $ts, level: "error", platform: "other", message: "voke homelab rehearsal"}')")
check "glitchtip accepts an event through caddy" \
  "$(http_until 200 "$scratch/envelope.json" -X POST -H 'content-type: application/x-sentry-envelope' \
    -H "X-Sentry-Auth: Sentry sentry_version=7, sentry_key=$server_public, sentry_client=voke-rehearsal/1.0" \
    --data-binary "$envelope" "https://$errors_host/api/2/envelope/")" 200
stored() { [ "$(glitchtip_shell "from apps.issue_events.models import IssueEvent; print(IssueEvent.objects.filter(event_id='$event_id', issue__project_id=2).exists())")" = True ]; }
if until_ok 120 stored; then pass; else fail "the event never landed under project 2"; fi
project_line() {
  glitchtip_shell "from apps.projects.models import Project, ProjectKey; p = Project.objects.get(id=$1); print(p.organization.slug, p.slug, ' '.join(sorted(k.public_key.hex for k in ProjectKey.objects.filter(project_id=$1))))"
}
check_match "project 1 is voke/mobile with the shipped key" "$(project_line 1)" "^voke mobile( [0-9a-f]{32})* $mobile_public( |$)"
check_match "project 2 is voke/server with the server key" "$(project_line 2)" "^voke server( [0-9a-f]{32})* $server_public( |$)"

for service in $(q '[.services | to_entries[] | select([.value.volumes // [] | .[] | select(.type == "bind" and (.source | startswith("/var/lib/voke/")) and .read_only != true)] | length > 0) | .key] | join(" ")'); do
  image=$(q --arg s "$service" '.services[$s].image')
  user_args=()
  user=$(q --arg s "$service" '.services[$s].user // ""')
  [ -z "$user" ] || user_args=(--user "$user")
  for bind in $(q --arg s "$service" '[.services[$s].volumes[] | select(.type == "bind" and (.source | startswith("/var/lib/voke/")) and .read_only != true) | "\(.source)=\(.target)"] | join(" ")'); do
    source=${bind%%=*}
    target=${bind#*=}
    if docker run --rm --network none --entrypoint sh "${user_args[@]}" -v "$voke_mount/${source#/var/lib/voke/}:$target" "$image" \
      -c 'touch "$0/.voke-probe" && rm "$0/.voke-probe"' "$target" > "$scratch/probe.out" 2>&1; then
      pass
    else
      fail "$service cannot write $source as prepared by voke-compose"
      sed 's/^/    | /' "$scratch/probe.out"
    fi
  done
done

check "the rehearsal publishes no host ports" "$(docker ps --filter "label=com.docker.compose.project=$rehearsal_project" --format '{{.Ports}}' | grep -c -- '->' || true)" 0
rehearsal stop --timeout 30 > /dev/null 2>&1
rehearsal start > /dev/null 2>&1 || true
check "homelab and openseo keep their start times" "$(started_at)" "$snapshot_before"

trap - EXIT INT TERM
teardown
check "nothing of the rehearsal remains" "$(leftovers)" 0
finish
