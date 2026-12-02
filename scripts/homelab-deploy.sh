#!/usr/bin/env bash
set -euo pipefail
shopt -s inherit_errexit
umask 077

readonly probe_image=curlimages/curl:8.17.0@sha256:935d9100e9ba842cdb060de42472c7ca90cfe9a7c96e4dacb55e79e560b3ff40
readonly build_cache_cap=2gb
readonly build_headroom_gb=4
readonly health_attempts=30
readonly health_interval=10
readonly sha_pattern='^[0-9a-f]{40}$'
readonly image_id_pattern='^sha256:[0-9a-f]{64}$'
readonly config_keys='["app","cliCommands","cliService","composeArgv","deployKeyPath","healthServices","images","installBundleRoot","migrateService","pingUrlFile","probes","ref","repo","unit"]'
readonly image_keys='["buildArgs","buildContexts","dockerfile","key","tag","target"]'

usage() {
  echo "usage: homelab-deploy.sh --config FILE --state-dir DIR [--build-root DIR --min-free-gb N] deploy|rollback" >&2
  exit 64
}

log() { printf 'homelab-deploy: %s\n' "$*" >&2; }
die() { log "$*"; exit 1; }
refuse() { log "refusing: $*"; ping_check /fail; exit 1; }

parse_arguments() {
  config=""
  state_dir=""
  action=""
  build_root=""
  min_free_gb=""
  while [ $# -gt 0 ]; do
    case $1 in
      --config) [ $# -ge 2 ] || usage; config=$2; shift 2 ;;
      --state-dir) [ $# -ge 2 ] || usage; state_dir=$2; shift 2 ;;
      --build-root) [ $# -ge 2 ] || usage; build_root=$2; shift 2 ;;
      --min-free-gb) [ $# -ge 2 ] || usage; min_free_gb=$2; shift 2 ;;
      deploy|rollback) [ -z "$action" ] || usage; action=$1; shift ;;
      *) usage ;;
    esac
  done
  [ -n "$config" ] && [ -n "$state_dir" ] && [ -n "$action" ] || usage
  [ -f "$config" ] || die "no config at $config"
  [ -d "$state_dir" ] || die "no state directory at $state_dir"
  if [ -n "$build_root$min_free_gb" ]; then
    [ -n "$build_root" ] && [ -n "$min_free_gb" ] || usage
    [[ $min_free_gb =~ ^[0-9]+$ ]] || usage
    [ -d "$build_root" ] || die "no build root at $build_root"
  else
    build_root=$state_dir
  fi
}

load_config() {
  jq -e --argjson want "$config_keys" --argjson image "$image_keys" '
    keys == ($want | sort)
    and (.images | type == "array" and length > 0 and all(keys == ($image | sort)))
    and (.composeArgv | type == "array" and length > 0)
    and (.healthServices | type == "array")
    and (.probes | type == "array" and all(keys == ["network", "url"]))
  ' "$config" >/dev/null || die "$config does not have the AppDeployConfig shape"

  app=$(jq -r .app "$config")
  repo=$(jq -r .repo "$config")
  deploy_key=$(jq -r .deployKeyPath "$config")
  ref=$(jq -r .ref "$config")
  unit=$(jq -r .unit "$config")
  ping_url_file=$(jq -r .pingUrlFile "$config")
  migrate_service=$(jq -r '.migrateService // ""' "$config")
  install_root=$(jq -r '.installBundleRoot // ""' "$config")
  mapfile -t compose < <(jq -r '.composeArgv[]' "$config")
  mapfile -t health_services < <(jq -r '.healthServices[]' "$config")
  mapfile -t probes < <(jq -r '.probes[] | "\(.network) \(.url)"' "$config")

  [[ $app =~ ^[a-z]+$ ]] || die "app name $app is not lowercase letters"
  [ "$unit" = "$app-compose.service" ] || die "unit $unit is not $app's own compose unit"
  [ -f "$ping_url_file" ] || die "no ping URL file at $ping_url_file"
}

release_file="" previous_file="" next_file=""
set_paths() {
  release_file=$state_dir/release.env
  previous_file=$state_dir/release.env.previous
  next_file=$state_dir/release.env.next
  mirror=$state_dir/mirror.git
}

read_state() { if [ -f "$state_dir/$1" ]; then tr -d '[:space:]' < "$state_dir/$1"; fi; }

write_file() {
  local target=$1 temporary
  temporary=$(mktemp "$target.XXXXXX")
  cat > "$temporary"
  mv -f "$temporary" "$target"
}

write_state() { printf '%s\n' "$2" | write_file "$state_dir/$1"; }
clear_state() { rm -f "$state_dir/$1"; }

release_sha_of() { sed -n 's/^RELEASE_SHA=//p' "$1" | tail -n 1; }

ping_check() {
  local suffix=$1 url
  url=$(tr -d '[:space:]' < "$ping_url_file")
  if [ -z "$url" ]; then
    log "no ping URL in $ping_url_file yet; skipping the deploy check ping"
    return 0
  fi
  curl -fsS -m 10 --retry 3 -o /dev/null "$url$suffix" || log "ping to the deploy check failed"
}

git_remote() {
  GIT_SSH_COMMAND="ssh -i $(printf '%q' "$deploy_key") -o User=git -o IdentitiesOnly=yes -o BatchMode=yes -o StrictHostKeyChecking=yes -o UserKnownHostsFile=/dev/null" \
    GIT_TERMINAL_PROMPT=0 git "$@"
}

remote_sha() {
  local sha
  sha=$(git_remote ls-remote --exit-code "$repo" "$ref" | awk 'NR == 1 { print $1 }')
  [[ $sha =~ $sha_pattern ]] || die "ls-remote of $ref returned no commit"
  printf '%s' "$sha"
}

fetch_and_verify() {
  local sha=$1 fetched
  [ -d "$mirror" ] || git init -q --bare "$mirror"
  git_remote -C "$mirror" fetch -q --no-tags --force "$repo" \
    "+refs/heads/main:refs/remotes/origin/main" "+$ref:refs/remotes/origin/deploy" || refuse "fetch from $repo failed"
  fetched=$(git -C "$mirror" rev-parse --verify -q 'refs/remotes/origin/deploy^{commit}')
  [ "$fetched" = "$sha" ] || refuse "fetched $ref is $fetched but ls-remote said $sha"
  git -C "$mirror" merge-base --is-ancestor "$sha" refs/remotes/origin/main \
    || refuse "$sha is not an ancestor of origin/main"
}

bundle_dir=""
verify_bundle() {
  local sha=$1
  bundle_dir=""
  [ -n "$install_root" ] || return 0
  local candidate=$install_root/$sha
  if [ ! -d "$candidate" ]; then
    log "waiting: no install bundle at $candidate yet"
    exit 0
  fi
  [ -f "$candidate/SHA256SUMS" ] || refuse "$candidate has no SHA256SUMS"
  (cd "$candidate" && sha256sum -c --strict --quiet SHA256SUMS) || refuse "$candidate fails sha256sum -c"
  local stray listed present
  stray=$(cd "$candidate" && find . -mindepth 1 ! -type d ! -type f)
  [ -z "$stray" ] || refuse "$candidate holds entries that are not regular files"
  listed=$(sed -E 's/^[0-9a-f]{64} [ *]//' "$candidate/SHA256SUMS" | sed 's|^\./||' | sort)
  present=$(cd "$candidate" && find . -type f ! -path ./SHA256SUMS | sed 's|^\./||' | sort)
  [ "$listed" = "$present" ] || refuse "$candidate holds files SHA256SUMS does not list"
  bundle_dir=$candidate
}

require_containerd_store() {
  docker info --format '{{json .DriverStatus}}' | grep -q 'io.containerd.snapshotter.v1' \
    || refuse "Docker is not using the containerd image store, so image IDs cannot address releases"
}

free_gb() { df --output=avail -BG "$1" | tail -n 1 | tr -dc '0-9'; }

space_allows() {
  local headroom=$1 path free
  [ -n "$min_free_gb" ] || return 0
  for path in "$(docker info --format '{{.DockerRootDir}}')" "$build_root"; do
    free=$(free_gb "$path")
    [[ $free =~ ^[0-9]+$ ]] || { log "cannot read free space at $path"; return 1; }
    if ((free < min_free_gb + headroom)); then
      log "$path has ${free} GB free, under the ${min_free_gb} GB floor plus ${headroom} GB"
      return 1
    fi
  done
}

require_build_space() {
  space_allows "$build_headroom_gb" && return 0
  prune
  space_allows "$build_headroom_gb" || refuse "not enough free disk to build; the release stays as it is"
}

build_dir=""
cleanup() {
  [ -z "$build_dir" ] || rm -rf "$build_dir"
  rm -f "$next_file"
}

build_images() {
  local sha=$1 index count
  build_dir=$(mktemp -d "$build_root/$app-build.XXXXXX")
  mkdir "$build_dir/context"
  git -C "$mirror" archive --format=tar "$sha" | tar -x -C "$build_dir/context" || return 1
  count=$(jq '.images | length' "$config")
  : > "$build_dir/release.env"
  for ((index = 0; index < count; index++)); do
    build_image "$sha" "$index" >> "$build_dir/release.env" || return 1
    space_allows 0 || return 1
  done
  printf 'RELEASE_SHA=%s\n' "$sha" >> "$build_dir/release.env"
  write_file "$next_file" < "$build_dir/release.env"
}

build_image() {
  local sha=$1 index=$2 image key tag dockerfile target context iid_file image_id
  image=$(jq -c --argjson i "$index" '.images[$i]' "$config")
  key=$(jq -r .key <<<"$image")
  tag=$(jq -r .tag <<<"$image")
  dockerfile=$(jq -r .dockerfile <<<"$image")
  target=$(jq -r '.target // ""' <<<"$image")
  context=$build_dir/context
  iid_file=$build_dir/$key.iid

  local arguments=(build --platform linux/amd64 -f "$context/$dockerfile" -t "$tag:$sha" --iidfile "$iid_file")
  [ -z "$target" ] || arguments+=(--target "$target")
  local name value
  while IFS=$'\t' read -r name value; do
    [ -n "$name" ] || continue
    arguments+=(--build-arg "$name=${value//\{sha\}/$sha}")
  done < <(jq -r '.buildArgs | to_entries[] | "\(.key)\t\(.value)"' <<<"$image")
  while IFS=$'\t' read -r name value; do
    [ -n "$name" ] || continue
    [[ $value == *://* ]] || value=$context/$value
    arguments+=(--build-context "$name=$value")
  done < <(jq -r '.buildContexts | to_entries[] | "\(.key)\t\(.value)"' <<<"$image")
  [ -z "$bundle_dir" ] || arguments+=(--build-context "install=$bundle_dir")
  arguments+=("$context")

  log "building $tag:$sha"
  docker "${arguments[@]}" >&2 || return 1
  image_id=$(cat "$iid_file") || return 1
  [[ $image_id =~ $image_id_pattern ]] || { log "build of $tag:$sha wrote no image ID"; return 1; }
  printf '%s=%s:%s@%s\n' "$key" "$tag" "$sha" "$image_id"
}

compose_with() { "${compose[@]}" --env-file "$1" "${@:2}"; }

run_migrations() {
  [ -n "$migrate_service" ] || return 0
  log "running $migrate_service against the new release"
  compose_with "$next_file" run --rm -T "$migrate_service" >&2
}

promote() {
  if [ -f "$release_file" ]; then write_file "$previous_file" < "$release_file"; fi
  mv -f "$next_file" "$release_file"
}

restore_previous() {
  if [ -f "$previous_file" ]; then
    write_file "$release_file" < "$previous_file"
    return 0
  fi
  rm -f "$release_file"
  return 1
}

swap_releases() {
  local current
  current=$(mktemp "$state_dir/swap.XXXXXX")
  cat "$release_file" > "$current"
  write_file "$release_file" < "$previous_file"
  mv -f "$current" "$previous_file"
}

reload_unit() {
  if systemctl is-active --quiet "$unit"; then
    systemctl reload "$unit"
  else
    systemctl start "$unit"
  fi
}

release_values() { cut -d= -f2- "$release_file" | grep -E '@sha256:' || true; }

service_ready() {
  local service=$1 containers container state running health configured image
  containers=$(compose_with "$release_file" ps -q "$service")
  [ -n "$containers" ] || { log "$service has no container yet"; return 1; }
  for container in $containers; do
    state=$(docker container inspect "$container" | jq -c '.[0]')
    running=$(jq -r '.State.Running' <<<"$state")
    health=$(jq -r '.State.Health.Status // "none"' <<<"$state")
    configured=$(jq -r '.Config.Image' <<<"$state")
    image=$(jq -r '.Image' <<<"$state")
    [ "$running" = true ] || { log "$service is not running"; return 1; }
    [ "$health" = none ] || [ "$health" = healthy ] || { log "$service is $health"; return 1; }
    if [[ $configured == homelab/* ]]; then
      release_values | grep -qxF "$configured" || { log "$service runs $configured, which release.env does not name"; return 1; }
      [ "$image" = "sha256:${configured##*@sha256:}" ] || { log "$service runs image $image, not $configured"; return 1; }
    fi
  done
}

probe_passes() {
  local network=$1 url=$2
  docker run --rm --network "$network" "$probe_image" -fsS -o /dev/null --max-time 10 "$url" >&2 \
    || { log "probe $url on $network failed"; return 1; }
}

release_healthy() {
  local service probe
  for service in "${health_services[@]}"; do service_ready "$service" || return 1; done
  for probe in "${probes[@]}"; do probe_passes "${probe%% *}" "${probe#* }" || return 1; done
}

health_gate() {
  local attempt
  for ((attempt = 1; attempt <= health_attempts; attempt++)); do
    if release_healthy; then return 0; fi
    sleep "$health_interval"
  done
  return 1
}

prune() {
  docker builder prune -f --max-used-space "$build_cache_cap" >&2 || log "build cache prune failed"
  local keep reference
  local kept=() file
  for file in "$release_file" "$previous_file"; do [ ! -f "$file" ] || kept+=("$file"); done
  keep=""
  [ ${#kept[@]} -eq 0 ] || keep=$(cut -d= -f2- "${kept[@]}" | sed 's/@sha256:.*//')
  while read -r reference; do
    [[ $reference =~ ^homelab/$app-[a-z-]+:[0-9a-f]{40}$ ]] || continue
    grep -qxF "$reference" <<<"$keep" && continue
    docker image rm "$reference" >&2 || log "could not remove $reference"
  done < <(docker image ls --format '{{.Repository}}:{{.Tag}}' --filter "reference=homelab/$app-*")
}

fail_release() {
  local sha=$1 reason=$2
  log "$reason; $sha is marked failed"
  write_state failed-sha "$sha"
  ping_check /fail
  prune
  exit 1
}

deploy() {
  exec 9>"$state_dir/lock"
  flock -n 9 || { log "another run holds $state_dir/lock"; exit 0; }

  local sha
  sha=$(remote_sha)
  if [ "$sha" = "$(read_state deployed-sha)" ] || [ "$sha" = "$(read_state failed-sha)" ] || [ "$sha" = "$(read_state held-sha)" ]; then
    exit 0
  fi

  log "deploying $sha"
  fetch_and_verify "$sha"
  verify_bundle "$sha"
  require_containerd_store
  require_build_space

  trap cleanup EXIT
  build_images "$sha" || fail_release "$sha" "build failed"
  run_migrations || fail_release "$sha" "migration failed"
  promote
  if reload_unit && health_gate; then
    write_state deployed-sha "$sha"
    clear_state failed-sha
    clear_state held-sha
    log "deployed $sha"
    ping_check ""
    prune
    return 0
  fi

  if restore_previous; then
    log "restoring $(release_sha_of "$release_file")"
    reload_unit || log "reload of the restored release failed"
  else
    log "no previous release to restore"
  fi
  fail_release "$sha" "health gate failed"
}

rollback() {
  exec 9>"$state_dir/lock"
  flock 9

  [ -f "$release_file" ] || die "no release.env to roll back"
  [ -f "$previous_file" ] || die "no release.env.previous to roll back to"
  local current previous
  current=$(release_sha_of "$release_file")
  previous=$(release_sha_of "$previous_file")
  log "rolling back from $current to $previous"
  swap_releases
  write_state held-sha "$current"
  write_state deployed-sha "$previous"
  if reload_unit && health_gate; then
    log "rolled back to $previous; $current is held until $ref moves"
    ping_check ""
    return 0
  fi
  log "the rolled-back release $previous failed its health gate"
  ping_check /fail
  exit 1
}

parse_arguments "$@"
load_config
set_paths
"$action"
