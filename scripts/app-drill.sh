#!/usr/bin/env bash
set -euo pipefail
shopt -s inherit_errexit
umask 077

readonly scratch_image=postgres:18.7-trixie@sha256:64c8b0d31e4ab6ea665e8426ea406a94bf52de3c05b3a4a8bf713704eefa9328
readonly scratch_label=homelab.app-drill
readonly identity_line='^AGE-SECRET-KEY-1[0-9A-Z]{58}$'
readonly ready_seconds=120

log() { printf 'app-drill: %s\n' "$*" >&2; }
refuse() { log "$*"; exit 64; }
die() { log "$*"; exit 1; }

usage() {
  refuse "usage: app-drill.sh --env-file FILE... --deploy-config FILE --release-env FILE --work-root DIR voke|coop < identity"
}

env_files=()
deploy_config=""
release_env=""
work_root=""
app=""

parse_arguments() {
  while [ $# -gt 0 ]; do
    case $1 in
      --env-file) [ $# -ge 2 ] || usage; env_files+=("$2"); shift 2 ;;
      --deploy-config) [ $# -ge 2 ] || usage; deploy_config=$2; shift 2 ;;
      --release-env) [ $# -ge 2 ] || usage; release_env=$2; shift 2 ;;
      --work-root) [ $# -ge 2 ] || usage; work_root=$2; shift 2 ;;
      -*) usage ;;
      *) [ -z "$app" ] || usage; app=$1; shift ;;
    esac
  done
  case $app in
    voke|coop) ;;
    "") usage ;;
    *) refuse "unknown app $app: only voke and coop are drilled" ;;
  esac
  [ ${#env_files[@]} -gt 0 ] || refuse "--env-file is required"
  [ -n "$deploy_config" ] || refuse "--deploy-config is required"
  [ -n "$release_env" ] || refuse "--release-env is required"
  [ -n "$work_root" ] || refuse "--work-root is required"
}

declare -A settings=()

load_env_file() {
  local file=$1 line key value
  [ -f "$file" ] || refuse "no env file at $file"
  while IFS= read -r line || [ -n "$line" ]; do
    [[ $line =~ ^[[:space:]]*(#|$) ]] && continue
    [[ $line =~ ^([A-Z_][A-Z0-9_]*)=(.*)$ ]] || refuse "$file has a line that is not KEY=value"
    key=${BASH_REMATCH[1]}
    value=${BASH_REMATCH[2]}
    if [[ $value =~ ^\'(.*)\'$ ]]; then value=${BASH_REMATCH[1]}; fi
    settings[$key]=$value
  done < "$file"
}

setting() {
  local key=$1
  [ -n "${settings[$key]-}" ] || refuse "$key is not set in ${env_files[*]}"
  printf '%s' "${settings[$key]}"
}

upper=""
endpoint="" bucket="" region="" hc_url=""

load_settings() {
  local file
  for file in "${env_files[@]}"; do load_env_file "$file"; done
  upper=${app^^}
  endpoint=$(setting "${upper}_BACKUP_S3_ENDPOINT")
  bucket=$(setting "${upper}_BACKUP_S3_BUCKET")
  region=$(setting "${upper}_BACKUP_S3_REGION")
  if [ "$app" = coop ]; then
    setting COOP_BACKUP_S3_ACCESS_KEY_ID >/dev/null
    setting COOP_BACKUP_S3_SECRET_ACCESS_KEY >/dev/null
  fi
  hc_url=$(setting "HC_PING_${upper}_DRILL")
  [ -f "$deploy_config" ] || refuse "no deploy config at $deploy_config"
  [ -f "$release_env" ] || refuse "no release env at $release_env"
  [ -d "$work_root" ] || refuse "no work root at $work_root"
  [ "$(stat -f -c %T "$work_root")" = tmpfs ] || refuse "the work root $work_root must be on tmpfs so the identity never reaches a disk"
}

identity=""

read_identity() {
  local line keys=0 lines=()
  identity=$(cat)
  [ -n "$identity" ] || refuse "no age identity on stdin"
  mapfile -t lines < <(printf '%s\n' "$identity")
  for line in "${lines[@]}"; do
    [[ $line =~ ^[[:space:]]*(#|$) ]] && continue
    [[ $line =~ $identity_line ]] || refuse "stdin is not an X25519 age identity"
    keys=$((keys + 1))
  done
  lines=()
  [ "$keys" -gt 0 ] || refuse "no age identity on stdin"
}

compose=()

load_compose() {
  mapfile -t compose < <(jq -r '.composeArgv[]' "$deploy_config")
  [ ${#compose[@]} -gt 0 ] || refuse "$deploy_config has no composeArgv"
  compose+=(--env-file "$release_env")
}

ping() {
  curl -fsS -m 10 --retry 5 -o /dev/null "$hc_url$1" || log "healthcheck ping $1 did not go through"
}

child=""
in_background() {
  local status=0
  "$@" &
  child=$!
  wait "$child" || status=$?
  child=""
  return "$status"
}

work="" run_id="" scratch_name="" canary_name="" pinged=false

leftovers() {
  [ ! -e "$work" ] || printf 'work dir %s\n' "$work"
  docker ps -aq --filter "label=$scratch_label=$app-$run_id"
  [ -z "$canary_name" ] || docker ps -aq --filter "name=^$canary_name\$"
}

finish() {
  local status=$?
  set +e
  [ -z "$child" ] || kill "$child" 2>/dev/null
  [ -z "$canary_name" ] || docker rm -f "$canary_name" >/dev/null 2>&1
  [ -z "$scratch_name" ] || docker rm -f "$scratch_name" >/dev/null 2>&1
  [ -z "$work" ] || rm -rf "$work"
  if [ -n "$run_id" ] && [ -n "$(leftovers)" ]; then
    log "the drill could not wipe everything: $(leftovers | tr '\n' ' ')"
    [ "$status" -ne 0 ] || status=70
  fi
  if [ "$pinged" = true ]; then
    if [ "$status" -eq 0 ]; then ping ""; else ping "/$status"; fi
  fi
  exit "$status"
}

write_identity() {
  work=$(mktemp -d -p "$work_root" "$app-drill.XXXXXX")
  printf '%s\n' "$identity" > "$work/identity"
  chmod 0400 "$work/identity"
  identity=""
}

service_json() {
  "${compose[@]}" --profile '*' config --format json | jq -c --arg service "$1" '.services[$service] // empty'
}

aws_env=()

voke_credentials() {
  local service helper anchor profile role certificate private_key credentials
  service=$(service_json backup)
  helper=$(jq -r '.environment.VOKE_AWS_SIGNING_HELPER_PATH // empty' <<<"$service")
  anchor=$(jq -r '.environment.VOKE_ROLES_ANYWHERE_TRUST_ANCHOR_ARN // empty' <<<"$service")
  profile=$(jq -r '.environment.VOKE_ROLES_ANYWHERE_PROFILE_ARN // empty' <<<"$service")
  role=$(jq -r '.environment.VOKE_ROLES_ANYWHERE_ROLE_ARN // empty' <<<"$service")
  certificate=$(jq -r '.environment.VOKE_ROLES_ANYWHERE_CERTIFICATE_PATH // empty' <<<"$service")
  private_key=$(jq -r '.environment.VOKE_ROLES_ANYWHERE_PRIVATE_KEY_PATH // empty' <<<"$service")
  [ -n "$helper" ] && [ -n "$anchor" ] && [ -n "$profile" ] && [ -n "$role" ] && [ -n "$certificate" ] && [ -n "$private_key" ] ||
    die "the voke backup service does not carry the Roles Anywhere settings"
  credentials=$("${compose[@]}" run --rm -T --no-deps --entrypoint "$helper" backup credential-process \
    --certificate "$certificate" --private-key "$private_key" \
    --trust-anchor-arn "$anchor" --profile-arn "$profile" --role-arn "$role") ||
    die "aws_signing_helper in the voke backup image could not get credentials"
  jq -e '.Version == 1 and (.AccessKeyId | length > 0) and (.SecretAccessKey | length > 0)' <<<"$credentials" >/dev/null ||
    die "aws_signing_helper did not return Version 1 credentials"
  aws_env=(
    "AWS_ACCESS_KEY_ID=$(jq -r .AccessKeyId <<<"$credentials")"
    "AWS_SECRET_ACCESS_KEY=$(jq -r .SecretAccessKey <<<"$credentials")"
  )
  if jq -e '.SessionToken | length > 0' <<<"$credentials" >/dev/null; then
    aws_env+=("AWS_SESSION_TOKEN=$(jq -r .SessionToken <<<"$credentials")")
  fi
}

coop_credentials() {
  aws_env=(
    "AWS_ACCESS_KEY_ID=${settings[COOP_BACKUP_S3_ACCESS_KEY_ID]}"
    "AWS_SECRET_ACCESS_KEY=${settings[COOP_BACKUP_S3_SECRET_ACCESS_KEY]}"
  )
}

aws_call() {
  env -u AWS_PROFILE -u AWS_DEFAULT_PROFILE -u AWS_SESSION_TOKEN \
    AWS_CONFIG_FILE=/dev/null AWS_SHARED_CREDENTIALS_FILE=/dev/null AWS_EC2_METADATA_DISABLED=true \
    AWS_REQUEST_CHECKSUM_CALCULATION=when_required AWS_RESPONSE_CHECKSUM_VALIDATION=when_required \
    "${aws_env[@]}" aws "$@" --endpoint-url "$endpoint" --region "$region"
}

newest_key() {
  aws_call s3api list-objects-v2 --bucket "$bucket" --prefix "$app-" --output json |
    jq -r --arg app "$app" '[.Contents[]?.Key | select(startswith($app + "-") and endswith(".dump.age"))] | sort | last // empty'
}

fetch() {
  local key=$1
  in_background aws_call s3 cp "s3://$bucket/$key" "$work/$key" --only-show-errors ||
    die "fetching s3://$bucket/$key failed"
}

scratch_sql() {
  docker exec -i "$scratch_name" psql -X -q -At -v ON_ERROR_STOP=1 -U postgres -d "$1"
}

start_scratch() {
  local network=$1 password deadline
  scratch_name=app-drill-$app-$run_id
  password=$(od -An -N16 -tx1 /dev/urandom | tr -d ' \n')
  POSTGRES_PASSWORD=$password docker run -d --rm --name "$scratch_name" --label "$scratch_label=$app-$run_id" \
    --network "$network" --tmpfs /var/lib/postgresql -e POSTGRES_PASSWORD "$scratch_image" >/dev/null ||
    die "starting the scratch postgres failed"
  deadline=$((SECONDS + ready_seconds))
  until docker exec "$scratch_name" pg_isready -q -h 127.0.0.1 -U postgres; do
    [ "$SECONDS" -lt "$deadline" ] || die "the scratch postgres was not ready within ${ready_seconds}s"
    sleep 1
  done
  scratch_admin_url=$(printf 'postgresql://%s:%s@%s:5432/%s' postgres "$password" "$scratch_name" postgres)
  scratch_sql postgres <<<"CREATE DATABASE drill;" >/dev/null
}

restore_counts() {
  local key=$1 statuses
  set +e
  age --decrypt --identity "$work/identity" "$work/$key" |
    docker exec -i "$scratch_name" pg_restore -U postgres -d drill --no-owner --no-privileges --exit-on-error
  statuses=("${PIPESTATUS[@]}")
  set -e
  [ "${statuses[0]}" -eq 0 ] || die "age could not decrypt $key"
  [ "${statuses[1]}" -eq 0 ] || die "pg_restore could not restore $key"
}

counts_sql="
SELECT coalesce(json_object_agg(n.nspname || '.' || c.relname,
  (xpath('/row/c/text()', query_to_xml(format('SELECT count(*) AS c FROM %I.%I', n.nspname, c.relname), false, true, '')))[1]::text::bigint
  ORDER BY n.nspname, c.relname), '{}')
FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
WHERE c.relkind IN ('r', 'p') AND n.nspname NOT IN ('information_schema') AND n.nspname NOT LIKE 'pg\\_%';
"

check_counts() {
  local key=$1 manifest restored problems
  manifest=$(age --decrypt --identity "$work/identity" "$work/$key.counts.age" | jq -ce 'select(type == "object")') ||
    die "age could not decrypt the counts manifest $key.counts.age"
  restored=$(scratch_sql drill <<<"$counts_sql" | jq -ce 'select(type == "object")') ||
    die "counting the restored tables failed"
  problems=$(jq -rn --argjson manifest "$manifest" --argjson restored "$restored" '
    ($manifest | keys - ($restored | keys) | map("\(.) is in the manifest but missing from the restore"))
    + ($restored | keys - ($manifest | keys) | map("\(.) was restored but is not in the manifest"))
    + [$manifest | to_entries[] | select($restored[.key] != null)
        | select($restored[.key] < .value[0] or $restored[.key] > .value[1])
        | "\(.key) restored \($restored[.key]) rows, outside the manifest range [\(.value[0]),\(.value[1])]"]
    | .[]')
  [ -z "$problems" ] || die "the restore of $key does not match its counts manifest: $(tr '\n' ';' <<<"$problems")"
  log "$key restored with $(jq 'length' <<<"$restored") tables inside the manifest ranges"
}

service_network() {
  local config service network
  config=$("${compose[@]}" --profile '*' config --format json)
  service=$1
  network=$(jq -r --arg service "$service" '.services[$service].networks // {} | keys_unsorted[0] // empty' <<<"$config")
  [ -n "$network" ] || die "the $app $service service joins no network"
  jq -r --arg network "$network" '.networks[$network].name // empty' <<<"$config"
}

voke_canary() {
  local key=$1 service user
  service=$(service_json backup)
  user=$(jq -r '.user // "0"' <<<"$service")
  [[ $user == *:* ]] || user=$user:$user
  install -d -m 0700 -o "${user%%:*}" -g "${user##*:}" "$work/canary"
  mv "$work/$key" "$work/canary/$key"
  chown "$user" "$work/canary/$key" "$work/identity"
  canary_name=app-drill-voke-canary-$run_id
  DRILL_ADMIN_URL=$scratch_admin_url in_background "${compose[@]}" run --rm -T --no-deps --name "$canary_name" \
    -e BACKUP_TARGET=directory -e BACKUP_DIRECTORY=/app-drill/backups -e AGE_IDENTITY_FILE=/app-drill/identity \
    -e DRILL_ADMIN_URL -v "$work/canary:/app-drill/backups:ro" -v "$work/identity:/app-drill/identity:ro" \
    backup drill >&2 || die "the voke backup image's drill failed, so the KMS canary did not unwrap from $key"
  canary_name=""
  log "the voke KMS canary unwrapped from $key"
}

main() {
  parse_arguments "$@"
  load_settings
  read_identity
  load_compose
  run_id=$(od -An -N4 -tx1 /dev/urandom | tr -d ' \n')
  trap finish EXIT
  trap 'exit 143' TERM
  trap 'exit 130' INT
  write_identity
  pinged=true
  ping /start

  local key network
  "${app}_credentials"
  key=$(newest_key) || die "listing s3://$bucket failed"
  [ -n "$key" ] || die "s3://$bucket holds no $app dump"
  log "drilling $key"
  fetch "$key"
  fetch "$key.counts.age"

  if [ "$app" = voke ]; then network=$(service_network backup); else network=none; fi
  start_scratch "$network"
  in_background restore_counts "$key"
  check_counts "$key"
  if [ "$app" = voke ]; then voke_canary "$key"; fi
}

main "$@"
