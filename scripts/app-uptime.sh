#!/usr/bin/env bash
set -euo pipefail

die() {
  echo "app-uptime: $1" >&2
  exit 2
}

[ $# -eq 2 ] || die "usage: app-uptime.sh TARGETS_FILE ENV_FILE"
targets_file=$1
env_file=$2

for tool in curl jq; do
  command -v "$tool" >/dev/null 2>&1 || die "missing tool: $tool"
done
[ -f "$targets_file" ] || die "missing targets file $targets_file"
[ -f "$env_file" ] || die "missing env file $env_file"

declare -A env
while IFS= read -r line || [ -n "$line" ]; do
  [[ $line =~ ^([A-Z_][A-Z0-9_]*)=(.*)$ ]] || continue
  key=${BASH_REMATCH[1]}
  value=${BASH_REMATCH[2]}
  [[ $value =~ ^\'(.*)\'$ ]] && value=${BASH_REMATCH[1]}
  env[$key]=$value
done < "$env_file"

require() {
  [ -v "env[$1]" ] && [ -n "${env[$1]}" ] || die "$env_file has no $1"
  printf '%s' "${env[$1]}"
}

ping_key() {
  local app=${1^^}
  printf 'HC_PING_%s' "${app//-/_}"
}

apps=()
kinds=()
urls=()
declare -A ping_urls
needs_ops_token=false
while read -r line || [ -n "$line" ]; do
  read -r -a fields <<< "$line"
  [ ${#fields[@]} -gt 0 ] || continue
  [ ${#fields[@]} -eq 3 ] || die "bad target line in $targets_file: $line"
  app=${fields[0]}
  kind=${fields[1]}
  url=${fields[2]}
  [[ $app =~ ^[a-z][a-z0-9-]*$ ]] || die "bad app name in $targets_file: $app"
  case $kind in
    voke-ops) needs_ops_token=true ;;
    coop-health | http) ;;
    *) die "unknown target kind $kind for $app" ;;
  esac
  [ -v "ping_urls[$app]" ] || ping_urls[$app]=$(require "$(ping_key "$app")")
  apps+=("$app")
  kinds+=("$kind")
  urls+=("$url")
done < "$targets_file"
[ ${#apps[@]} -gt 0 ] || die "$targets_file lists no targets"
if $needs_ops_token; then
  ops_token=$(require VOKE_OPS_TOKEN)
fi

scratch=$(mktemp -d -t app-uptime.XXXXXX)
trap 'rm -rf "$scratch"' EXIT INT TERM
umask 077

if $needs_ops_token; then
  printf 'Authorization: Bearer %s\n' "$ops_token" > "$scratch/ops-header"
fi

host_of() {
  local rest=${1#*://}
  printf '%s' "${rest%%/*}"
}

report() {
  echo "app-uptime: $1 $2 $(host_of "$3") down: $4"
}

fetch() {
  local url=$1
  shift
  curl -sS -m 10 -o "$scratch/body" -D "$scratch/headers" -w '%{http_code} %{content_type}' "$@" "$url" 2> "$scratch/error"
}

challenged() {
  grep -qi '^cf-mitigated:' "$scratch/headers"
}

is_json() {
  [[ ${1,,} == application/json* ]]
}

probe() {
  local kind=$1 url=$2 written code type
  local -a extra=()
  [ "$kind" = voke-ops ] && extra=(-H "@$scratch/ops-header")
  if ! written=$(fetch "$url" "${extra[@]}"); then
    echo "unreachable ($(head -c 200 "$scratch/error" | tr '\n' ' '))"
    return 1
  fi
  code=${written%% *}
  type=${written#* }
  if challenged; then
    echo "Cloudflare challenge (HTTP $code)"
    return 1
  fi
  case $kind in
    voke-ops)
      is_json "$type" || { echo "HTTP $code with content type ${type}"; return 1; }
      jq -e '.facts.databaseReachable == true and .facts.kmsRoundTripOk == true' "$scratch/body" >/dev/null 2>&1 ||
        { echo "HTTP $code, databaseReachable and kmsRoundTripOk are not both true"; return 1; }
      ;;
    coop-health)
      [[ $code == 2?? ]] || { echo "HTTP $code"; return 1; }
      is_json "$type" || { echo "content type ${type}"; return 1; }
      jq -e '.service == "control-plane"' "$scratch/body" >/dev/null 2>&1 || { echo "not the control plane"; return 1; }
      ;;
    http)
      [[ $code == 2?? ]] || { echo "HTTP $code"; return 1; }
      ;;
  esac
}

declare -A healthy
for app in "${apps[@]}"; do
  healthy[$app]=true
done

for index in "${!apps[@]}"; do
  app=${apps[$index]}
  kind=${kinds[$index]}
  url=${urls[$index]}
  if ! reason=$(probe "$kind" "$url"); then
    report "$app" "$kind" "$url" "$reason"
    healthy[$app]=false
  fi
done

status=0
for app in "${!healthy[@]}"; do
  ${healthy[$app]} || continue
  printf 'url = "%s"\n' "${ping_urls[$app]}" > "$scratch/ping"
  if ! curl -fsS -m 10 -o /dev/null -K "$scratch/ping" 2>/dev/null; then
    echo "app-uptime: $app ping failed"
    status=1
  fi
done
exit "$status"
