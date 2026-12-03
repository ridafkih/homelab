#!/usr/bin/env bash
set -euo pipefail

usage() {
  echo "usage: compose-coop.sh static" >&2
  echo "       compose-coop.sh rehearsal --release-env FILE --coop-source DIR" >&2
  exit 2
}

[ "$#" -ge 1 ] || usage
mode=$1
shift
release_input=
coop_source=
case $mode in
  static) [ "$#" -eq 0 ] || usage ;;
  rehearsal)
    while [ "$#" -gt 0 ]; do
      case $1 in
        --release-env) [ "$#" -ge 2 ] || usage; release_input=$2; shift 2 ;;
        --coop-source) [ "$#" -ge 2 ] || usage; coop_source=$2; shift 2 ;;
        *) usage ;;
      esac
    done
    [ -n "$release_input" ] && [ -n "$coop_source" ] || usage
    ;;
  *) usage ;;
esac

static_tools="docker docker-compose jq grep sed awk nix"
rehearsal_tools="curl ssh ssh-keygen ssh-keyscan ss sha256sum tailscale timeout ip"
tools=$static_tools
[ "$mode" = static ] || tools="$static_tools $rehearsal_tools"
for tool in $tools; do
  command -v "$tool" >/dev/null 2>&1 || { echo "missing tool: $tool"; exit 2; }
done

root=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd -P)
app="$root/apps/coop"
keys="$root/secrets/keys.tsv"

bun_image=oven/bun:1.4.3@sha256:ec06c3b6cea04192ae6770c434f668ca41d343ad19fa6472216c7b48be39c598
curl_image=curlimages/curl:8.11.1@sha256:c1fe1679c34d9784c1b0d1e5f62ac0a79fca01fb6377cdd33e90473c6f9f9a69
rehearsal_project=coop-rehearsal
fixture_bind=100.64.0.7

ran=0
failures=0
unmet=()

pass() { ran=$((ran + 1)); }
fail() { ran=$((ran + 1)); failures=$((failures + 1)); echo "FAIL: $1"; }
check() {
  local message=$1
  shift
  if "$@" >/dev/null 2>&1; then pass; else fail "$message"; fi
}
refute() {
  local message=$1
  shift
  if "$@" >/dev/null 2>&1; then fail "$message"; else pass; fi
}
equal() { if [ "$2" = "$3" ]; then pass; else fail "$1: expected [$3], got [$2]"; fi; }

work=$(mktemp -d -t compose-coop.XXXXXX)
chmod 0755 "$work"

stack_started=
finish() {
  local status=$?
  if [ -n "$stack_started" ]; then
    rehearsal_compose down -v --remove-orphans >/dev/null 2>&1 || true
  fi
  rm -rf "$work"
  exit "$status"
}
trap finish EXIT INT TERM

for file in compose.yaml compose.rehearsal.yaml coop.env cloudflared.yaml; do
  if [ ! -f "$app/$file" ]; then
    echo "FAIL: apps/coop/$file does not exist"
    exit 1
  fi
done

hex() { od -An -N"$1" -tx1 /dev/urandom | tr -d ' \n'; }

fake_sha=$(printf 'a%.0s' $(seq 40))
fake_digest() { printf 'sha256:%s' "$(printf "$1%.0s" $(seq 64))"; }
fake_release="$work/release.env"
cat > "$fake_release" <<EOF
COOP_PLANE_IMAGE=homelab/coop-plane:$fake_sha@$(fake_digest 1)
COOP_MIGRATOR_IMAGE=homelab/coop-migrator:$fake_sha@$(fake_digest 2)
COOP_SSH_GATEWAY_IMAGE=homelab/coop-ssh-gateway:$fake_sha@$(fake_digest 3)
COOP_DOCS_IMAGE=homelab/coop-docs:$fake_sha@$(fake_digest 4)
RELEASE_SHA=$fake_sha
EOF
release_value() { sed -n "s/^$1=//p" "$2"; }

fake_secrets="$work/fake-secrets"
mkdir -p "$fake_secrets"
for template in coop.env coop-tunnel.env; do
  awk -F '\t' -v t="$template" '$1 == t { print $2 "='"'"'fixture'"'"'" }' "$keys" > "$fake_secrets/$template"
done
sed -i "s/^COOP_SSH_GATEWAY_BIND_ADDRESS=.*/COOP_SSH_GATEWAY_BIND_ADDRESS='$fixture_bind'/" "$fake_secrets/coop.env"
grep -q '^COOP_SSH_GATEWAY_BIND_ADDRESS=' "$fake_secrets/coop.env" || {
  echo "FAIL: secrets/keys.tsv has no coop.env row for COOP_SSH_GATEWAY_BIND_ADDRESS"
  exit 1
}

render() {
  local secrets=$1 out=$2
  shift 2
  HOMELAB_SECRETS_DIR=$secrets docker compose -p coop --project-directory "$app" -f "$app/compose.yaml" \
    --env-file "$app/coop.env" --env-file "$secrets/coop-tunnel.env" --env-file "$secrets/coop.env" --env-file "$fake_release" \
    "$@" config --format json > "$out"
}

static_checks() {
  local base="$work/base.json" ops="$work/ops.json"
  if ! render "$fake_secrets" "$base" 2> "$work/render.err"; then
    cat "$work/render.err"
    fail "docker compose config cannot render apps/coop/compose.yaml"
    return
  fi
  render "$fake_secrets" "$ops" --profile ops 2> "$work/render.err" || { cat "$work/render.err"; fail "docker compose config --profile ops cannot render apps/coop/compose.yaml"; return; }

  if (cd "$root" && sh scripts/compose-lint.sh --env-file apps/coop/coop.env --secret-env coop.env --secret-env coop-tunnel.env --release-env "$fake_release" apps/coop/compose.yaml) > "$work/lint.out" 2>&1; then
    pass
  else
    cat "$work/lint.out"
    fail "compose-lint rejects apps/coop/compose.yaml"
  fi
  if sh "$root/tests/exposure.sh" "$root" > "$work/exposure.out" 2>&1; then pass; else cat "$work/exposure.out"; fail "tests/exposure.sh finds private details in the tree"; fi

  qcheck() {
    local message=$1 expression=$2
    shift 2
    if jq -e "$@" "$expression" "$base" >/dev/null 2>&1; then pass; else fail "$message"; fi
  }

  equal "project name" "$(jq -r '.name' "$base")" coop
  equal "default-profile services" "$(jq -r '.services | keys | join(" ")' "$base")" "cloudflared docs plane postgres ssh-gateway"
  equal "ops-profile services" "$(jq -r '.services | keys | join(" ")' "$ops")" "cloudflared docs migrator plane postgres ssh-gateway"
  equal "migrator profiles" "$(jq -r '.services.migrator.profiles // [] | join(",")' "$ops")" ops

  equal "plane image" "$(jq -r '.services.plane.image' "$base")" "$(release_value COOP_PLANE_IMAGE "$fake_release")"
  equal "ssh-gateway image" "$(jq -r '.services["ssh-gateway"].image' "$base")" "$(release_value COOP_SSH_GATEWAY_IMAGE "$fake_release")"
  equal "docs image" "$(jq -r '.services.docs.image' "$base")" "$(release_value COOP_DOCS_IMAGE "$fake_release")"
  equal "migrator image" "$(jq -r '.services.migrator.image' "$ops")" "$(release_value COOP_MIGRATOR_IMAGE "$fake_release")"
  qcheck "postgres image is postgres:18.N-trixie (N >= 6) pinned by digest" \
    '.services.postgres.image | capture("^(docker\\.io/library/)?postgres:18\\.(?<minor>[0-9]+)-trixie@sha256:[0-9a-f]{64}$") | .minor | tonumber >= 6'
  qcheck "cloudflared image is cloudflare/cloudflared:2026.11.2 pinned by digest" \
    '.services.cloudflared.image | test("^(docker\\.io/)?cloudflare/cloudflared:2026\\.11\\.2@sha256:[0-9a-f]{64}$")'

  qcheck "no service builds, names its container, runs privileged or shares the host network" \
    '[.services[] | select(.build != null or .container_name != null or .privileged == true or (.network_mode // "" | test("^host$")))] | length == 0'
  qcheck "exactly one published port, on ssh-gateway" \
    '[.services | to_entries[] | select((.value.ports // []) | length > 0) | .key] == ["ssh-gateway"] and (.services["ssh-gateway"].ports | length == 1)'
  qcheck "the gateway port is <bind address>:2222:2222/tcp" \
    '.services["ssh-gateway"].ports[0] | .host_ip == $bind and .target == 2222 and (.published | tostring) == "2222" and .protocol == "tcp"' --arg bind "$fixture_bind"
  qcheck "postgres binds /var/lib/coop/... at /var/lib/postgresql with create_host_path false" \
    '[.services.postgres.volumes[] | select(.target == "/var/lib/postgresql")] | length == 1 and (.[0].type == "bind") and (.[0].source | startswith("/var/lib/coop/")) and (.[0].bind.create_host_path == false)'
  qcheck "no volume targets /var/lib/postgresql/data" \
    '[.services[] | (.volumes // [])[] | select(.target == "/var/lib/postgresql/data")] | length == 0'
  qcheck "every bind has create_host_path false" \
    '[.services[] | (.volumes // [])[] | select(.type == "bind") | select(.bind.create_host_path != false)] | length == 0'
  qcheck "no bind reaches into /data" \
    '[.services[] | (.volumes // [])[] | select(.type == "bind") | select(.source | test("^/data(/|$)"))] | length == 0'
  qcheck "postgres sets POSTGRES_DB, POSTGRES_USER coop and a password" \
    '.services.postgres.environment | .POSTGRES_DB == "coop" and .POSTGRES_USER == "coop" and (.POSTGRES_PASSWORD | length > 0)'
  qcheck "postgres carries the RDS logging flags" \
    '.services.postgres.command | join(" ") | test("log_min_duration_statement=500") and test("log_parameter_max_length=0") and test("log_parameter_max_length_on_error=0")'
  qcheck "postgres has a pg_isready healthcheck" '.services.postgres.healthcheck.test | join(" ") | test("pg_isready")'

  local env='.services.plane.environment'
  qcheck "plane listens on 0.0.0.0:4100" "$env"' | .COOP_CONTROL_PLANE_HOSTNAME == "0.0.0.0" and .COOP_CONTROL_PLANE_PORT == "4100"'
  qcheck "plane COOP_API_ORIGINS is https://coop.dev,http://plane:4100" "$env"'.COOP_API_ORIGINS == "https://coop.dev,http://plane:4100"'
  qcheck "plane dashboard and install origins are https://coop.dev" "$env"' | .COOP_DASHBOARD_ORIGIN == "https://coop.dev" and .COOP_INSTALL_ORIGIN == "https://coop.dev"'
  qcheck "plane serves the webhook" "$env"' | .COOP_PLANE_SERVES_WEBHOOK == "true" and .COOP_WEBHOOK_ALLOWED_HOSTS == "coop.dev" and .COOP_WEBHOOK_HOSTNAME == "0.0.0.0" and .COOP_WEBHOOK_PORT == "4101"'
  qcheck "plane serves the baked-in bundle and web root" "$env"' | .COOP_RELEASE_DIRECTORY == "/app/install" and .COOP_WEB_ROOT == "/app/web"'
  qcheck "plane GitHub settings match the task definition" "$env"' | .COOP_GITHUB_APP_FILE == "/run/coop/github-app/app.json" and .COOP_GITHUB_API_ORIGIN == "https://api.github.com" and .COOP_GITHUB_RECONCILE_INTERVAL_SECONDS == "60" and (.COOP_GITHUB_REPOS | length > 0)'
  qcheck "plane carries the gateway address and host key" "$env"' | (.COOP_SSH_GATEWAY | length > 0) and (.COOP_SSH_GATEWAY_HOST_KEY | startswith("ssh-ed25519 "))'
  qcheck "plane carries operator and gateway public keys" "$env"' | (.COOP_OPERATOR_PUBLIC_KEYS | length > 0) and (.COOP_GATEWAY_PUBLIC_KEYS | startswith("ssh-ed25519 "))'
  qcheck "plane reads COOP_DATABASE_URL from the coop.env template" "$env"'.COOP_DATABASE_URL == "fixture"'
  qcheck "plane runs as uid 1000, read-only, with a tmpfs at /run/coop" \
    '.services.plane | (.user == "1000" or .user == "1000:1000") and .read_only == true and ((.tmpfs // []) | map(split(":")[0]) | index("/run/coop") != null)'
  qcheck "plane waits for a healthy postgres" '.services.plane.depends_on.postgres.condition == "service_healthy"'
  qcheck "plane health-checks /v1/health" '.services.plane.healthcheck.test | join(" ") | test("/v1/health")'
  qcheck "plane stops within 30s" '.services.plane.stop_grace_period == "30s"'

  qcheck "ssh-gateway listens on 0.0.0.0:2222 and reaches the plane internally" \
    '.services["ssh-gateway"].command | join(" ") | test("--listen 0\\.0\\.0\\.0:2222") and test("--control-plane http://plane:4100( |$)") and test("--host-key ") and test("--service-key ") and test("--control-plane-timeout ")'
  qcheck "ssh-gateway runs as uid 1000, read-only" '.services["ssh-gateway"] | (.user == "1000" or .user == "1000:1000") and .read_only == true'

  qcheck "cloudflared runs a named tunnel from /etc/cloudflared/config.yaml" \
    '.services.cloudflared.command | join(" ") | test("(^| )tunnel ") and test("--no-autoupdate") and test("--config /etc/cloudflared/config.yaml") and test(" run$") and (test("--url") | not)'
  qcheck "cloudflared reads TUNNEL_TOKEN from coop-tunnel.env" '.services.cloudflared.environment | has("TUNNEL_TOKEN")'
  qcheck "cloudflared runs the tunnel post-quantum over QUIC" '.services.cloudflared.environment.TUNNEL_POST_QUANTUM == "true" and (.services.cloudflared.command | join(" ") | test("--protocol (http2|auto)") | not)'
  qcheck "cloudflared mounts apps/coop/cloudflared.yaml read-only" \
    '[.services.cloudflared.volumes[] | select(.target == "/etc/cloudflared/config.yaml" and .source == $file and .read_only == true)] | length == 1' --arg file "$app/cloudflared.yaml"

  qcheck "the project declares one network, coop_coop, not external" \
    '(.networks | keys) == ["coop"] and .networks.coop.name == "coop_coop" and (.networks.coop.external != true)'
  qcheck "every service joins only the coop network" '[.services[] | (.networks // {"default": null}) | keys == ["coop"]] | all'
  qcheck "every long-running service restarts unless-stopped with rotated json-file logs" \
    '[.services | to_entries[] | select(.key != "migrator") | .value | .restart == "unless-stopped" and .logging.driver == "json-file" and (.logging.options["max-size"] | length > 0)] | all'

  refute "apps/coop sets httpHostHeader or originServerName" grep -rqE 'httpHostHeader|originServerName' "$app"
  refute "cloudflared.yaml names a tunnel or credentials file" grep -qE '^[[:space:]]*(tunnel|credentials-file)[[:space:]]*:' "$app/cloudflared.yaml"
  refute "apps/coop holds a tunnel UUID" grep -rqiE '[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}' "$app"
  refute "apps/coop holds a tailnet address" grep -rqE '(^|[^0-9.])100\.(6[4-9]|[7-9][0-9]|1[01][0-9]|12[0-7])\.[0-9]{1,3}\.[0-9]{1,3}' "$app"
  refute "the committed coop.env sets COOP_SSH_GATEWAY_BIND_ADDRESS" grep -q '^COOP_SSH_GATEWAY_BIND_ADDRESS=' "$app/coop.env"
  local shared
  shared=$(comm -12 <(sed -n 's/^\([A-Za-z_][A-Za-z0-9_]*\)=.*/\1/p' "$app/coop.env" | LC_ALL=C sort -u) <(awk -F '\t' '$2 != "-" { print $2 }' "$keys" | LC_ALL=C sort -u))
  equal "keys in both the committed coop.env and secrets/keys.tsv" "$shared" ""

  check "tests/shell-suites.nix wires compose-coop.sh" grep -qF '"compose-coop.sh"' "$root/tests/shell-suites.nix"
  check "the README lists tests/compose-coop.sh" grep -qF 'tests/compose-coop.sh' "$root/README.md"

  local sops="$work/sops-secrets.json" unreadable
  if (cd "$root" && nix eval --json .#nixosConfigurations.homelab.config.sops.secrets \
    --apply 'secrets: builtins.attrValues (builtins.mapAttrs (name: secret: { inherit name; inherit (secret) path mode uid; }) secrets)') > "$sops" 2> "$work/sops.err"; then
    unreadable=$(jq -r --slurpfile sops "$sops" '
      . as $config
      | [.services | to_entries[] | select((.value.secrets // []) | length > 0)
        | .key as $service
        | (.value.user // "0" | split(":")[0] | tonumber) as $uid
        | .value.secrets[] | .source as $source
        | ($config.secrets[$source].file) as $file
        | ($sops[0] | map(select(.path == $file)) | first) as $secret
        | select($secret == null or ($secret.uid != $uid and (($secret.mode | .[-1:] | tonumber) % 8) < 4))
        | "\($service) uid \($uid) cannot read \($file)"]
      | join("; ")' "$base")
    equal "container secrets render readable by the service user" "$unreadable" ""
  else
    cat "$work/sops.err"
    fail "nix eval of the sops secrets fails"
  fi

  local cloudflared_image
  cloudflared_image=$(jq -r '.services.cloudflared.image' "$base")
  if docker run --rm --network none -v "$app/cloudflared.yaml:/etc/cloudflared/config.yaml:ro" "$cloudflared_image" \
    tunnel --config /etc/cloudflared/config.yaml ingress validate > "$work/ingress.out" 2>&1; then
    pass
  else
    cat "$work/ingress.out"
    fail "cloudflared ingress validate rejects cloudflared.yaml"
  fi
  local url expected matched
  while read -r url expected; do
    matched=$(docker run --rm --network none -v "$app/cloudflared.yaml:/etc/cloudflared/config.yaml:ro" "$cloudflared_image" \
      tunnel --config /etc/cloudflared/config.yaml ingress rule "$url" 2>&1 | sed -n 's/^[[:space:]]*service:[[:space:]]*//p' | head -n 1)
    equal "ingress for $url" "$matched" "$expected"
  done <<'EOF'
https://coop.dev/install.sh http://plane:4100
https://coop.dev/github http://plane:4100
https://coop.dev/v1/agent?agentId=x http://plane:4100
https://docs.coop.dev/ http://docs:8080
https://www.coop.dev/pricing http://docs:8080
https://app.coop.dev/ http_status:404
https://ssh.coop.dev/ http_status:404
https://evil.example/ http_status:404
EOF
}

rehearsal_static_checks() {
  local merged="$work/rehearsal.json" fixtures=$1
  if ! rehearsal_compose config --format json > "$merged" 2> "$work/render.err"; then
    cat "$work/render.err"
    fail "docker compose config cannot render compose.yaml with compose.rehearsal.yaml"
    return 1
  fi
  m() { if jq -e "$2" "$merged" >/dev/null 2>&1; then pass; else fail "rehearsal: $1"; fi; }
  equal "rehearsal project name" "$(jq -r '.name' "$merged")" "$rehearsal_project"
  m "the only published port is the gateway on <tailnet ip>:12222" \
    '[.services | to_entries[] | select((.value.ports // []) | length > 0) | .key] == ["ssh-gateway"] and (.services["ssh-gateway"].ports | length == 1) and (.services["ssh-gateway"].ports[0] | .target == 2222 and (.published | tostring) == "12222" and .host_ip != "" and .host_ip != "0.0.0.0")'
  m "postgres keeps its data in a named volume at /var/lib/postgresql" \
    '[.services.postgres.volumes[] | select(.target == "/var/lib/postgresql")] | length == 1 and .[0].type == "volume"'
  m "nothing binds /var/lib/coop" '[.services[] | (.volumes // [])[] | select(.type == "bind") | select(.source | startswith("/var/lib/coop"))] | length == 0'
  jq -e --arg f "$fixtures" --arg a "$app" '[.services[] | (.volumes // [])[] | select(.type == "bind") | select((.source | startswith($f)) or (.source | startswith($a)) | not)] | length == 0' "$merged" >/dev/null 2>&1 \
    && pass || fail "rehearsal: every bind comes from the fixtures or apps/coop"
  jq -e --arg f "$fixtures/install" '[.services.plane.volumes[] | select(.source == $f and .target == "/app/install" and .read_only == true)] | length == 1' "$merged" >/dev/null 2>&1 \
    && pass || fail "rehearsal: the fixture bundle is mounted read-only over /app/install"
  m "cloudflared runs a quick tunnel to http://plane:4100" '.services.cloudflared.command | join(" ") | test("--url http://plane:4100")'
  m "the quick tunnel runs post-quantum over QUIC" '.services.cloudflared.environment.TUNNEL_POST_QUANTUM == "true" and (.services.cloudflared.command | join(" ") | test("--protocol (http2|auto)") | not)'
  m "postgres and cloudflared keep the production images" "$(printf '.services.postgres.image == %s and .services.cloudflared.image == %s' "$(jq '.services.postgres.image' "$work/base.json")" "$(jq '.services.cloudflared.image' "$work/base.json")")"
}

if [ "$mode" = static ]; then
  static_checks
  echo "compose-coop static: $ran checks, $failures failed"
  [ "$failures" -eq 0 ]
  exit
fi

[ -f "$release_input" ] || { echo "release env not found: $release_input"; exit 2; }
[ -d "$coop_source/packages/trust/src/http-signature" ] || { echo "not a Coop checkout: $coop_source"; exit 2; }
[ -d "$coop_source/node_modules" ] || { echo "the Coop checkout at $coop_source has no node_modules; run bun install there first"; exit 2; }
coop_source=$(CDPATH='' cd -- "$coop_source" && pwd -P)
release_input=$(CDPATH='' cd -- "$(dirname -- "$release_input")" && pwd -P)/$(basename -- "$release_input")
for key in COOP_PLANE_IMAGE COOP_SSH_GATEWAY_IMAGE COOP_DOCS_IMAGE COOP_MIGRATOR_IMAGE; do
  image=$(release_value "$key" "$release_input")
  [ -n "$image" ] || { echo "$key is missing from $release_input"; exit 2; }
  docker image inspect "$image" >/dev/null 2>&1 || { echo "$key image $image is not on this host"; exit 2; }
done

static_checks

tailnet_ip=$(tailscale ip -4 | head -n 1)
[ -n "$tailnet_ip" ] || { echo "tailscale has no IPv4 address"; exit 2; }
lan_ips=$(ip -4 -o addr show scope global | awk '$2 != "tailscale0" && $2 != "docker0" && $2 !~ /^br-/ && $2 !~ /^veth/ { sub(/\/.*/, "", $4); print $4 }')

fixtures="$work/fixtures"
secrets="$fixtures/secrets"
mkdir -p "$fixtures/install" "$fixtures/github-app" "$fixtures/gateway" "$secrets"

cat > "$work/driver.ts" <<'EOF'
import { createPrivateKey, createPublicKey, generateKeyPairSync, randomUUID, sign } from "node:crypto";
import { readFileSync, writeFileSync } from "node:fs";
import {
  buildSignatureBase,
  coopSignatureLabel,
  coopSignatureParameters,
  deriveComponents,
  serializeContentDigest,
  serializeSignatureParams,
} from "/coop/packages/trust/src/http-signature/index.ts";
import { fingerprintOfEd25519 } from "/coop/packages/protocol/src/principal.ts";
import { decodeBase64Url } from "/coop/packages/protocol/src/bytes.ts";

const [command, ...args] = process.argv.slice(2);

const rawPublicKey = (key: ReturnType<typeof createPublicKey>) => {
  const raw = key.export({ format: "jwk" }).x;
  if (!raw) throw new Error("ed25519 key without a public component");
  return raw;
};

if (command === "operator-key") {
  const { privateKey, publicKey } = generateKeyPairSync("ed25519");
  writeFileSync(args[0]!, privateKey.export({ type: "pkcs8", format: "pem" }));
  console.log(rawPublicKey(publicKey));
} else if (command === "github-app") {
  const { privateKey } = generateKeyPairSync("rsa", { modulusLength: 2048 });
  const pem = privateKey.export({ type: "pkcs1", format: "pem" }).toString();
  writeFileSync(args[0]!, JSON.stringify({ id: 1, slug: "coop-rehearsal", clientId: "Iv23liCoopRehearsal", webhookSecret: randomUUID(), pem }));
} else if (command === "operator-call") {
  const [keyFile, signedOrigin, sendTo, path] = args as [string, string, string, string];
  const privateKey = createPrivateKey(readFileSync(keyFile));
  const fingerprint = fingerprintOfEd25519(decodeBase64Url(rawPublicKey(createPublicKey(privateKey)))!);
  const headers: Record<string, string> = { "content-digest": serializeContentDigest("sha-256", new Uint8Array()) };
  const covered = ["@method", "@target-uri", "content-digest"];
  const created = Math.floor(Date.now() / 1000);
  const params = coopSignatureParameters({ created, expires: created + 300, nonce: randomUUID(), keyid: fingerprint });
  const base = buildSignatureBase(deriveComponents({ method: "GET", url: `${signedOrigin}${path}`, headers }, covered), params);
  const signature = sign(null, new TextEncoder().encode(base), privateKey).toString("base64");
  const response = await fetch(`${sendTo}${path}`, {
    headers: {
      ...headers,
      "signature-input": `${coopSignatureLabel}=${serializeSignatureParams(covered, params)}`,
      signature: `${coopSignatureLabel}=:${signature}:`,
    },
  });
  console.log(response.status);
} else {
  throw new Error(`unknown driver command ${command}`);
}
EOF

driver() {
  local network=$1
  shift
  docker run --rm --network "$network" -u "$(id -u):$(id -g)" -e HOME=/tmp -e BUN_RUNTIME_TRANSPILER_CACHE_PATH=0 \
    -v "$coop_source:/coop:ro" -v "$work:/work" -w /work "$bun_image" bun /work/driver.ts "$@"
}

operator_public_key=$(driver none operator-key /work/operator.pem)
driver none github-app /work/fixtures/github-app/app.json
ssh-keygen -q -t ed25519 -N '' -C coop-rehearsal-host -f "$fixtures/gateway/host_ed25519"
ssh-keygen -q -t ed25519 -N '' -C coop-gateway -f "$fixtures/gateway/service_ed25519"
ssh-keygen -q -t ed25519 -N '' -C coop-rehearsal-probe -f "$work/probe"
mv "$fixtures/gateway/host_ed25519.pub" "$work/host.pub"
mv "$fixtures/gateway/service_ed25519.pub" "$work/service.pub"

head -c 65536 /dev/urandom > "$fixtures/install/coop-agent"
agent_sum=$(sha256sum "$fixtures/install/coop-agent" | cut -d ' ' -f 1)
printf '{"meta":{"version":"rehearsal"},"entries":[{"path":"coop-agent","sha256":"%s"}]}' "$agent_sum" > "$fixtures/install/manifest.json"
(cd "$fixtures/install" && sha256sum coop-agent manifest.json > SHA256SUMS)

password=$(hex 32)
cat > "$secrets/coop.env" <<EOF
COOP_DATABASE_ADMIN_PASSWORD='$password'
COOP_DATABASE_URL='$(printf 'postgres://%s:%s@%s:5432/%s' coop "$password" postgres coop)'
COOP_SSH_GATEWAY_BIND_ADDRESS='$tailnet_ip'
POSTGRES_PASSWORD='$password'
EOF
printf "TUNNEL_TOKEN=''\n" > "$secrets/coop-tunnel.env"
chmod -R go-w "$fixtures"

rehearsal_env="$work/rehearsal.env"
write_rehearsal_env() {
  cat > "$rehearsal_env" <<EOF
COOP_REHEARSAL_FIXTURES=$fixtures
COOP_REHEARSAL_ORIGIN=$1
COOP_REHEARSAL_OPERATOR_PUBLIC_KEYS=$operator_public_key
COOP_REHEARSAL_GATEWAY_PUBLIC_KEYS=$(cat "$work/service.pub")
COOP_REHEARSAL_GATEWAY_HOST_KEY=$(cut -d ' ' -f 1,2 "$work/host.pub")
EOF
}
write_rehearsal_env https://pending.invalid

rehearsal_compose() {
  HOMELAB_SECRETS_DIR=$secrets docker compose -p "$rehearsal_project" --project-directory "$app" \
    -f "$app/compose.yaml" -f "$app/compose.rehearsal.yaml" \
    --env-file "$app/coop.env" --env-file "$secrets/coop-tunnel.env" --env-file "$secrets/coop.env" \
    --env-file "$rehearsal_env" --env-file "$release_input" "$@"
}

snapshot() {
  local project
  for project in homelab openseo windows voke coop; do
    docker ps -a --filter "label=com.docker.compose.project=$project" --format '{{.ID}}' | while read -r id; do
      docker inspect -f '{{.Name}} {{.Id}} {{.State.StartedAt}}' "$id"
    done
  done | LC_ALL=C sort
}
snapshot > "$work/before"

if ! rehearsal_static_checks "$fixtures"; then
  echo "compose-coop rehearsal: $ran checks, $failures failed"
  exit 1
fi

quick_tunnel_origin() {
  local since=$1 origin=
  for _ in $(seq 90); do
    origin=$(docker logs --since "$since" "$(service_container cloudflared)" 2>&1 | grep -oE 'https://[a-z0-9-]+\.trycloudflare\.com' | grep -v '^https://api\.' | tail -n 1 || true)
    [ -z "$origin" ] || { await_public_dns "${origin#https://}" && printf '%s\n' "$origin"; return; }
    sleep 1
  done
  return 1
}
await_public_dns() {
  local host=$1
  for _ in $(seq 90); do
    curl -fsS --max-time 10 -H 'accept: application/dns-json' "https://1.1.1.1/dns-query?name=$host&type=A" 2>/dev/null | grep -q '"Answer"' && return 0
    sleep 2
  done
  return 1
}
service_container() {
  docker ps -q --filter "label=com.docker.compose.project=$rehearsal_project" --filter "label=com.docker.compose.service=$1" | head -n 1
}
await_status() {
  local url=$1 want=$2 got=
  for _ in $(seq 90); do
    got=$(curl -s -o /dev/null -w '%{http_code}' --max-time 10 "$url" || true)
    [ "$got" != "$want" ] || return 0
    sleep 2
  done
  echo "  $url answered $got, wanted $want"
  return 1
}

started=$(date -u +%Y-%m-%dT%H:%M:%SZ)
stack_started=1
rehearsal_compose up -d --no-deps cloudflared > "$work/up.out" 2>&1 || { cat "$work/up.out"; fail "the rehearsal cloudflared does not start"; exit 1; }
origin=$(quick_tunnel_origin "$started") || { fail "the rehearsal cloudflared never printed a quick tunnel origin"; exit 1; }
write_rehearsal_env "$origin"
if ! rehearsal_compose up -d --wait --wait-timeout 300 > "$work/up.out" 2>&1; then
  cat "$work/up.out"
  rehearsal_compose ps -a
  rehearsal_compose logs --tail 40
  fail "the rehearsal stack does not come up healthy"
  exit 1
fi
pass

equal "postgres data_directory" "$(rehearsal_compose exec -T postgres psql -U coop -d coop -tAc 'SHOW data_directory' | tr -d '[:space:]')" /var/lib/postgresql/18/docker

check "plane answers /v1/health through the quick tunnel" await_status "$origin/v1/health" 200

download="$work/download"
mkdir -p "$download"
if curl -fsS --max-time 30 "$origin/install.sh" -o "$download/install.sh"; then
  pass
  check "install.sh embeds the rehearsal origin" grep -qF "$origin" "$download/install.sh"
  while read -r sum path; do
    check "install.sh embeds the SHA256SUMS line for $path" grep -qF "$sum  $path" "$download/install.sh"
    check "the tunnel serves $path" curl -fsS --max-time 30 "$origin/v1/releases/$path" -o "$download/$path"
  done < "$fixtures/install/SHA256SUMS"
  cp "$fixtures/install/SHA256SUMS" "$download/SHA256SUMS"
  check "the downloaded bundle passes sha256sum -c --strict" sh -c "cd '$download' && sha256sum -c --strict SHA256SUMS"
else
  fail "the tunnel does not serve /install.sh"
fi

network="${rehearsal_project}_coop"
funnel="/v1/operator/funnel?since=2026-01-01T00:00:00.000Z"
equal "an operator-signed request through the tunnel (Host preserved)" "$(driver "$network" operator-call /work/operator.pem "$origin" "$origin" "$funnel" | tail -n 1)" 200
equal "the same signature sent with Host plane:4100" "$(driver "$network" operator-call /work/operator.pem "$origin" http://plane:4100 "$funnel" | tail -n 1)" 401

in_network() {
  docker run --rm --network "$network" "$curl_image" -s -o /dev/null -w '%{http_code} %header{location} %{content_type}' --max-time 10 "$@"
}
docs_root=$(in_network -H 'Host: docs.coop.dev' http://docs:8080/)
equal "docs.coop.dev/ redirects to /quickstart/" "$(printf '%s' "$docs_root" | cut -d ' ' -f 1,2)" "302 /quickstart/"
for docs_path in /quickstart/ /quickstart; do
  docs_index=$(in_network -H 'Host: docs.coop.dev' "http://docs:8080$docs_path")
  equal "docs.coop.dev$docs_path status" "$(printf '%s' "$docs_index" | cut -d ' ' -f 1)" 200
  check "docs.coop.dev$docs_path is HTML" grep -q 'text/html' <<<"$docs_index"
done
www=$(in_network -H 'Host: www.coop.dev' 'http://docs:8080/pricing?ref=x')
equal "www.coop.dev redirects to the apex with the query kept" "$(printf '%s' "$www" | cut -d ' ' -f 1,2)" "301 https://coop.dev/pricing?ref=x"

host_blob=$(cut -d ' ' -f 2 "$work/host.pub")
scanned=$(ssh-keyscan -T 10 -t ed25519 -p 12222 "$tailnet_ip" 2>/dev/null | awk '!/^#/ { print $3 }' | head -n 1)
equal "ssh-keyscan over the tailnet gets the fixture host key" "$scanned" "$host_blob"
ssh -o BatchMode=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=10 -i "$work/probe" -p 12222 "probe@$tailnet_ip" true >/dev/null 2>&1 || true
sleep 2
check "the plane logs a gateway-signed call after an ssh attempt" sh -c "docker logs '$(service_container plane)' 2>&1 | grep -q '\"principalKind\":\"gateway\"'"
refute "127.0.0.1:12222 accepts connections" timeout 5 bash -c 'exec 3<>/dev/tcp/127.0.0.1/12222'
for lan_ip in $lan_ips; do
  refute "$lan_ip:12222 accepts connections" timeout 5 bash -c "exec 3<>/dev/tcp/$lan_ip/12222"
  refute "$lan_ip:4100 accepts connections" timeout 5 bash -c "exec 3<>/dev/tcp/$lan_ip/4100"
done

published=$(docker ps --filter "label=com.docker.compose.project=$rehearsal_project" --format '{{.Ports}}' | tr ',' '\n' | sed 's/^ *//' | grep -- '->' | LC_ALL=C sort -u)
equal "docker ps shows only the tailnet gateway port" "$published" "$tailnet_ip:12222->2222/tcp"
listeners=$(ss -Hltn | awk '{ print $4 }' | grep -E ':(12222|4100|4101)$' | LC_ALL=C sort -u || true)
equal "host listeners for the rehearsal ports" "$listeners" "$tailnet_ip:12222"

plane_started=$(docker inspect -f '{{.State.StartedAt}}' "$(service_container plane)")
gateway_started=$(docker inspect -f '{{.State.StartedAt}}' "$(service_container ssh-gateway)")
restarted=$(date -u +%Y-%m-%dT%H:%M:%SZ)
sleep 1
docker restart "$(service_container cloudflared)" >/dev/null
if new_origin=$(quick_tunnel_origin "$restarted"); then
  pass
  check "plane answers /v1/health through the restarted tunnel" await_status "$new_origin/v1/health" 200
else
  fail "cloudflared did not come back with a tunnel after docker restart"
fi
equal "plane was not restarted with cloudflared" "$(docker inspect -f '{{.State.StartedAt}}' "$(service_container plane)")" "$plane_started"
equal "ssh-gateway was not restarted with cloudflared" "$(docker inspect -f '{{.State.StartedAt}}' "$(service_container ssh-gateway)")" "$gateway_started"
scanned=$(ssh-keyscan -T 10 -t ed25519 -p 12222 "$tailnet_ip" 2>/dev/null | awk '!/^#/ { print $3 }' | head -n 1)
equal "the gateway still answers over the tailnet after the cloudflared restart" "$scanned" "$host_blob"
unmet+=("agent websocket reconnect and resend after acked_seq across a cloudflared restart: a quick tunnel changes hostname on restart, so it needs a named scratch tunnel and an enrolled fixture host (0675 moves it to the cutover smoke)")

rehearsal_compose down -v --remove-orphans > "$work/down.out" 2>&1 || { cat "$work/down.out"; fail "docker compose down fails for the rehearsal"; }
equal "rehearsal containers left" "$(docker ps -aq --filter "label=com.docker.compose.project=$rehearsal_project")" ""
equal "rehearsal volumes left" "$(docker volume ls -q --filter "label=com.docker.compose.project=$rehearsal_project")" ""
equal "rehearsal networks left" "$(docker network ls -q --filter "label=com.docker.compose.project=$rehearsal_project")" ""
snapshot > "$work/after"
if diff -u "$work/before" "$work/after"; then pass; else fail "containers of other projects changed during the rehearsal"; fi

for item in "${unmet[@]}"; do
  echo "UNMET: $item"
done
echo "compose-coop rehearsal: $ran checks, $failures failed, ${#unmet[@]} unmet"
[ "$failures" -eq 0 ]
