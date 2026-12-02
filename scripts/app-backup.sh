#!/usr/bin/env bash
set -euo pipefail
shopt -s inherit_errexit
umask 077

readonly kept_local_copies=7
readonly x25519_recipient='^age1[qpzry9x8gf2tvdw0s3jn54khce6mua7l]{58}$'
readonly age_header='age-encryption.org/v1'

log() { printf 'app-backup: %s\n' "$*" >&2; }
refuse() { log "$*"; exit 64; }
die() { log "$*"; exit 1; }

usage() {
  refuse "usage: app-backup.sh --env-file FILE... --deploy-config FILE --release-env FILE --backup-dir DIR voke|coop"
}

env_files=()
deploy_config=""
release_env=""
backup_dir=""
app=""

parse_arguments() {
  while [ $# -gt 0 ]; do
    case $1 in
      --env-file) [ $# -ge 2 ] || usage; env_files+=("$2"); shift 2 ;;
      --deploy-config) [ $# -ge 2 ] || usage; deploy_config=$2; shift 2 ;;
      --release-env) [ $# -ge 2 ] || usage; release_env=$2; shift 2 ;;
      --backup-dir) [ $# -ge 2 ] || usage; backup_dir=$2; shift 2 ;;
      -*) usage ;;
      *) [ -z "$app" ] || usage; app=$1; shift ;;
    esac
  done
  case $app in
    voke|coop) ;;
    "") usage ;;
    *) refuse "unknown app $app: only voke and coop are backed up" ;;
  esac
  [ ${#env_files[@]} -gt 0 ] || refuse "--env-file is required"
  [ -n "$deploy_config" ] || refuse "--deploy-config is required"
  [ -n "$release_env" ] || refuse "--release-env is required"
  [ -n "$backup_dir" ] || refuse "--backup-dir is required"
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
endpoint="" bucket="" region="" recipient="" hc_url=""

load_settings() {
  local file
  for file in "${env_files[@]}"; do load_env_file "$file"; done
  upper=${app^^}
  endpoint=$(setting "${upper}_BACKUP_S3_ENDPOINT")
  bucket=$(setting "${upper}_BACKUP_S3_BUCKET")
  region=$(setting "${upper}_BACKUP_S3_REGION")
  recipient=$(setting "${upper}_BACKUP_AGE_RECIPIENT")
  if [ "$app" = coop ]; then
    setting COOP_BACKUP_S3_ACCESS_KEY_ID >/dev/null
    setting COOP_BACKUP_S3_SECRET_ACCESS_KEY >/dev/null
  fi
  hc_url=$(setting "HC_PING_${upper}_BACKUP")
  [[ $recipient =~ $x25519_recipient ]] || refuse "${upper}_BACKUP_AGE_RECIPIENT must be an X25519 age1 recipient"
  [ -f "$deploy_config" ] || refuse "no deploy config at $deploy_config"
  [ -f "$release_env" ] || refuse "no release env at $release_env"
  [ -d "$backup_dir" ] || refuse "no backup dir at $backup_dir"
  [ -d "$TMPDIR" ] || refuse "TMPDIR $TMPDIR is not a directory"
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

stage="" run_name="" pinged=false
finished_keys=()

finish() {
  local status=$?
  set +e
  [ -z "$child" ] || kill "$child" 2>/dev/null
  [ -z "$run_name" ] || docker rm -f "$run_name" >/dev/null 2>&1
  [ -z "$stage" ] || rm -rf "$stage"
  rm -f "$backup_dir"/*.partial
  if [ "$pinged" = true ]; then
    if [ "$status" -eq 0 ]; then ping ""; else ping "/$status"; fi
  fi
  exit "$status"
}

service_json() {
  "${compose[@]}" --profile '*' config --format json | jq -c --arg service "$1" '.services[$service] // empty'
}

service_user() {
  local user
  user=$(jq -r '.user // "0"' <<<"$1")
  [[ $user == *:* ]] || user=$user:$user
  printf '%s' "$user"
}

counts_sql="
BEGIN ISOLATION LEVEL REPEATABLE READ READ ONLY;
SELECT coalesce(json_object_agg(n.nspname || '.' || c.relname,
  (xpath('/row/c/text()', query_to_xml(format('SELECT count(*) AS c FROM %I.%I', n.nspname, c.relname), false, true, '')))[1]::text::bigint
  ORDER BY n.nspname, c.relname), '{}')
FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
WHERE c.relkind IN ('r', 'p') AND n.nspname NOT IN ('information_schema') AND n.nspname NOT LIKE 'pg\\_%';
COMMIT;
"

table_counts() {
  "${compose[@]}" exec -T postgres sh -c \
    "PGPASSWORD=\$POSTGRES_PASSWORD exec psql -X -q -At -v ON_ERROR_STOP=1 -U \"\$POSTGRES_USER\" -d \"\$POSTGRES_DB\"" \
    <<<"$counts_sql" | jq -ce 'select(type == "object")'
}

timestamp() { date -u +%Y-%m-%dT%H:%M:%S.%3NZ; }

dump_voke() {
  local service user
  service=$(service_json backup)
  [ -n "$service" ] || die "the voke compose project has no backup service"
  user=$(service_user "$service")
  chown "$user" "$stage"
  run_name=app-backup-voke-$(od -An -N4 -tx1 /dev/urandom | tr -d ' \n')
  in_background "${compose[@]}" run --rm -T --name "$run_name" \
    -e BACKUP_TARGET=directory -e BACKUP_DIRECTORY=/app-backup -e "AGE_RECIPIENT=$recipient" \
    -v "$stage:/app-backup" backup backup >&2 || die "the voke backup image's dump failed"
  run_name=""
}

dump_coop() {
  local service user
  service=$(service_json migrator)
  [ -n "$service" ] || die "the coop compose project has no migrator service"
  user=$(service_user "$service")
  chown "$user" "$stage"
  run_name=app-backup-coop-$(od -An -N4 -tx1 /dev/urandom | tr -d ' \n')
  in_background "${compose[@]}" run --rm -T --name "$run_name" \
    -e TMPDIR=/run/coop -e "COOP_DUMP_AGE_RECIPIENT=$recipient" \
    -v "$stage:/app-backup" migrator dump "file:///app-backup/coop-$(timestamp).dump.age" >&2 ||
    die "the coop migrator's dump failed"
  run_name=""
}

new_dump_key() {
  local found=()
  mapfile -t found < <(find "$stage" -maxdepth 1 -type f -name "$app-*.dump.age" -printf '%f\n')
  [ ${#found[@]} -eq 1 ] || die "expected one $app dump in the staging dir, found ${#found[@]}"
  [[ ${found[0]} =~ ^$app-[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9:.]+Z\.dump\.age$ ]] || die "the dump ${found[0]} is not named <app>-<UTC timestamp>.dump.age"
  [ "$(head -c ${#age_header} "$stage/${found[0]}")" = "$age_header" ] || die "the dump ${found[0]} is not an age file"
  printf '%s' "${found[0]}"
}

write_manifest() {
  local key=$1 before=$2 after=$3
  jq -cnS --argjson before "$before" --argjson after "$after" '
    if ($before | keys) != ($after | keys) then
      error("the table set changed while the dump ran")
    else
      $before | with_entries(.value = [([.value, $after[.key]] | min), ([.value, $after[.key]] | max)])
    end' | age --encrypt --recipient "$recipient" > "$stage/$key.counts.age"
}

keep_locally() {
  local name
  for name in "$@"; do
    cp "$stage/$name" "$backup_dir/$name.partial"
    mv "$backup_dir/$name.partial" "$backup_dir/$name"
  done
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
    "${aws_env[@]}" aws "$@"
}

upload() {
  local key=$1 size remote_size
  local -a encryption=()
  [[ $endpoint =~ ^https://([a-z0-9.-]+\.)?amazonaws\.com(/|$) ]] && encryption=(--sse AES256)
  in_background aws_call s3 cp "$stage/$key" "s3://$bucket/$key" --endpoint-url "$endpoint" --region "$region" \
    --only-show-errors "${encryption[@]}" || die "uploading $key to $bucket failed"
  size=$(stat -c %s "$stage/$key")
  remote_size=$(aws_call s3api head-object --bucket "$bucket" --key "$key" --endpoint-url "$endpoint" --region "$region" \
    --output json | jq -r .ContentLength) || die "$key is not in $bucket after the upload"
  [ "$remote_size" = "$size" ] || die "$bucket holds $remote_size bytes for $key, expected $size"
}

prune_local_copies() {
  local dumps=() dump
  mapfile -t dumps < <(find "$backup_dir" -maxdepth 1 -type f -name "$app-*.dump.age" -printf '%f\n' | LC_ALL=C sort)
  [ ${#dumps[@]} -gt "$kept_local_copies" ] || return 0
  for dump in "${dumps[@]:0:${#dumps[@]}-kept_local_copies}"; do
    rm -f "$backup_dir/$dump" "$backup_dir/$dump.counts.age" "$backup_dir/$dump.verify.json" "$backup_dir/$dump.sha256"
  done
}

main() {
  parse_arguments "$@"
  load_settings
  load_compose
  trap finish EXIT
  trap 'exit 143' TERM
  trap 'exit 130' INT
  pinged=true
  ping /start
  stage=$(mktemp -d "$TMPDIR/app-backup-$app.XXXXXX")

  local before after key name
  before=$(table_counts) || die "counting $app's tables before the dump failed"
  "dump_$app"
  after=$(table_counts) || die "counting $app's tables after the dump failed"
  key=$(new_dump_key)
  write_manifest "$key" "$before" "$after" || die "writing the counts manifest for $key failed"

  finished_keys=("$key" "$key.counts.age")
  for name in "$key.verify.json" "$key.sha256"; do
    [ ! -f "$stage/$name" ] || finished_keys+=("$name")
  done
  keep_locally "${finished_keys[@]}"

  "${app}_credentials"
  upload "$key"
  upload "$key.counts.age"
  prune_local_copies
  log "$key is in $backup_dir and s3://$bucket"
}

main "$@"
