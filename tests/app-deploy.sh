#!/usr/bin/env bash
set -euo pipefail

repo=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd -P)
deploy_script=$repo/scripts/homelab-deploy.sh
ops_script=$repo/scripts/homelab-ops.sh

for tool in git jq openssl sha256sum timeout sed grep; do
  command -v "$tool" >/dev/null 2>&1 || { echo "missing tool: $tool"; exit 2; }
done

for script in "$deploy_script" "$ops_script"; do
  [ -x "$script" ] || { echo "FAIL: ${script#"$repo"/} is missing or not executable"; exit 1; }
done

real_git=$(command -v git)
real_id=$(command -v id)

scratch=$(mktemp -d -t app-deploy-tests.XXXXXX)
trap 'rm -rf "$scratch"' EXIT INT TERM

ran=0
failures=0
pass() { ran=$((ran + 1)); }
fail() { ran=$((ran + 1)); failures=$((failures + 1)); echo "FAIL: $1"; }
check() { if [ "$2" = "$3" ]; then pass; else fail "$1: expected [$3], got [$2]"; fi; }
expect_true() { if eval "$2"; then pass; else fail "$1"; fi; }

export GIT_CONFIG_NOSYSTEM=1
export GIT_CONFIG_GLOBAL=$scratch/gitconfig
export GIT_AUTHOR_NAME=fixture GIT_AUTHOR_EMAIL=fixture@localhost
export GIT_COMMITTER_NAME=fixture GIT_COMMITTER_EMAIL=fixture@localhost
"$real_git" config --global init.defaultBranch main
"$real_git" config --global protocol.file.allow always
"$real_git" config --global advice.detachedHead false

shims=$scratch/shims
mkdir -p "$shims" "$scratch/scenario"
export SHIM_CALLS=$scratch/calls.log
export SHIM_SCENARIO=$scratch/scenario
export SHIM_IMAGES=$scratch/images.tsv
export SHIM_RUNS=$scratch/runs.log
export SHIM_REAL_GIT=$real_git
: > "$SHIM_CALLS"
: > "$SHIM_IMAGES"
: > "$SHIM_RUNS"

cat > "$shims/docker" <<'SHIM'
#!/usr/bin/env bash
set -euo pipefail
line=$(printf '%q ' docker "$@")
printf '%s\n' "${line% }" >> "$SHIM_CALLS"

setting() { if [ -f "$SHIM_SCENARIO/$1" ]; then cat "$SHIM_SCENARIO/$1"; else printf '%s' "$2"; fi; }
unsupported() {
  printf 'UNSUPPORTED docker %s\n' "$*" >> "$SHIM_CALLS"
  echo "docker test shim: unsupported invocation: docker $*" >&2
  exit 99
}
id_of() { printf 'sha256:%s' "$(printf '%s' "$1" | sha256sum | cut -d' ' -f1)"; }

lookup_image() {
  local ref=$1
  if [[ $ref == *@sha256:* ]]; then
    local digest=sha256:${ref##*@sha256:}
    awk -v d="$digest" '$2 == d { print $2; exit }' "$SHIM_IMAGES"
    return
  fi
  awk -v r="$ref" '$1 == r || $2 == r { print $2; exit }' "$SHIM_IMAGES"
}

apply_format() {
  local format=$1 json=$2
  if [ "$format" = json ]; then
    jq -c . <<<"$json"
  elif [[ $format =~ ^\{\{[[:space:]]*json[[:space:]]+\.([A-Za-z.]*)[[:space:]]*\}\}$ ]]; then
    jq -c ".${BASH_REMATCH[1]}" <<<"$json"
  elif [[ $format =~ ^\{\{[[:space:]]*\.([A-Za-z.]+)[[:space:]]*\}\}$ ]]; then
    jq -r ".${BASH_REMATCH[1]} // \"<no value>\"" <<<"$json"
  else
    unsupported "--format $format"
  fi
}

live_release_value() {
  local state
  state=$(setting state-dir "")
  [ -n "$state" ] && [ -f "$state/release.env" ] || return 0
  sed -n "s/^$1=//p" "$state/release.env" | tail -n 1
}

service_json() {
  local service=$1 key config_image image_id state health
  key=$(setting "key-$service" "")
  state=$(setting "state-$service" running)
  health=$(setting "health-$service" healthy)
  if [ -n "$key" ]; then
    if [ "$(setting image-mode release)" = stale ]; then
      config_image="homelab/stale-$service:0000000000000000000000000000000000000000@sha256:$(printf 'e%.0s' $(seq 64))"
    else
      config_image=$(live_release_value "$key")
    fi
    image_id=sha256:${config_image##*@sha256:}
  else
    config_image="$service:pinned@sha256:$(printf 'a%.0s' $(seq 64))"
    image_id="sha256:$(printf 'b%.0s' $(seq 64))"
  fi
  local running=false
  [ "$state" = running ] && running=true
  local healthchecked=false
  grep -qx "$service" "$SHIM_SCENARIO/healthchecked" 2>/dev/null && healthchecked=true
  jq -cn --arg id "ctr-$service" --arg service "$service" --arg cfg "$config_image" --arg image "$image_id" \
    --arg state "$state" --argjson running "$running" --arg health "$health" --argjson hc "$healthchecked" '
    {Id: $id, Name: ("/fixture-" + $service + "-1"), Image: $image,
     Config: {Image: $cfg, Labels: {"com.docker.compose.service": $service}},
     State: ({Status: $state, Running: $running} + (if $hc then {Health: {Status: $health}} else {} end))}'
}

ps_json() {
  local service=$1 json
  json=$(service_json "$service")
  jq -c --arg service "$service" '{ID: .Id, Name: (.Name | ltrimstr("/")), Service: $service, State: .State.Status,
    Health: (.State.Health.Status // ""), Image: .Config.Image}' <<<"$json"
}

inspect() {
  local format="" targets=()
  while [ $# -gt 0 ]; do
    case $1 in
      -f|--format) format=$2; shift 2 ;;
      --format=*) format=${1#--format=}; shift ;;
      --type) shift 2 ;;
      --type=*|-s|--size) shift ;;
      -*) unsupported "inspect $1" ;;
      *) targets+=("$1"); shift ;;
    esac
  done
  local objects=() target
  for target in "${targets[@]}"; do
    if [[ $target == ctr-* ]]; then
      objects+=("$(service_json "${target#ctr-}")")
    else
      local found
      found=$(lookup_image "$target")
      [ -n "$found" ] || { echo "Error: No such object: $target" >&2; exit 1; }
      objects+=("$(jq -cn --arg id "$found" --arg ref "$target" '{Id: $id, RepoTags: [$ref]}')")
    fi
  done
  if [ -z "$format" ]; then
    printf '%s\n' "${objects[@]}" | jq -s .
  else
    local object
    for object in "${objects[@]}"; do apply_format "$format" "$object"; done
  fi
}

build() {
  local tag="" dockerfile="" iidfile="" positional=()
  while [ $# -gt 0 ]; do
    case $1 in
      -t|--tag) tag=$2; shift 2 ;;
      --tag=*) tag=${1#--tag=}; shift ;;
      -f|--file) dockerfile=$2; shift 2 ;;
      --file=*) dockerfile=${1#--file=}; shift ;;
      --iidfile) iidfile=$2; shift 2 ;;
      --iidfile=*) iidfile=${1#--iidfile=}; shift ;;
      --target|--build-arg|--build-context|--platform|--label|--network|--progress|--secret|--ssh|--cache-from|--cache-to|--output|-o|--provenance|--sbom) shift 2 ;;
      --*=*|--pull|--no-cache|-q|--quiet|--load|--rm|--force-rm) shift ;;
      -*) unsupported "build $1" ;;
      *) positional+=("$1"); shift ;;
    esac
  done
  [ ${#positional[@]} -eq 1 ] || unsupported "build with context arguments: ${positional[*]}"
  local context=${positional[0]}
  [ -n "$tag" ] || unsupported "build without -t"
  [ -n "$dockerfile" ] || dockerfile=$context/Dockerfile
  [ -f "$dockerfile" ] || { echo "docker build: no Dockerfile at $dockerfile" >&2; exit 1; }
  [ -f "$context/VERSION" ] || { echo "docker build: context $context holds no VERSION" >&2; exit 1; }
  printf 'build %s version=%s\n' "$tag" "$(cat "$context/VERSION")" >> "$SHIM_RUNS"
  local rc
  rc=$(setting build-rc 0)
  [ "$rc" = 0 ] || exit "$rc"
  local image_id
  image_id=$(id_of "$tag")
  awk -v r="$tag" '$1 != r' "$SHIM_IMAGES" > "$SHIM_IMAGES.tmp"
  mv "$SHIM_IMAGES.tmp" "$SHIM_IMAGES"
  printf '%s %s\n' "$tag" "$image_id" >> "$SHIM_IMAGES"
  [ -z "$iidfile" ] || printf '%s' "$image_id" > "$iidfile"
}

compose() {
  local env_files=() project=""
  while [ $# -gt 0 ]; do
    case $1 in
      --env-file) env_files+=("$2"); shift 2 ;;
      --env-file=*) env_files+=("${1#--env-file=}"); shift ;;
      -p|--project-name) project=$2; shift 2 ;;
      --project-directory|-f|--file|--profile|--ansi|--progress|--parallel) shift 2 ;;
      --*=*) shift ;;
      -*) unsupported "compose $1" ;;
      *) break ;;
    esac
  done
  [ $# -gt 0 ] || unsupported "compose without a command"
  local command=$1
  shift
  case $command in
    run)
      while [ $# -gt 0 ]; do
        case $1 in
          --rm|-T|--no-TTY|--no-deps|-d|--detach|--quiet-pull|--remove-orphans|--service-ports|--use-aliases) shift ;;
          -e|--env|--name|--entrypoint|-u|--user|-v|--volume|-w|--workdir|-l|--label|--pull) shift 2 ;;
          --*=*) shift ;;
          -*) unsupported "compose run $1" ;;
          *) break ;;
        esac
      done
      local service=$1 release=none file
      for file in "${env_files[@]}"; do
        if [ -f "$file" ] && grep -q '^RELEASE_SHA=' "$file"; then
          release=$(sed -n 's/^RELEASE_SHA=//p' "$file" | tail -n 1)
        fi
      done
      printf 'compose-run project=%s service=%s env-release=%s live-release=%s\n' \
        "$project" "$service" "$release" "$(live_release_value RELEASE_SHA)" >> "$SHIM_RUNS"
      if [ "$service" = "$(setting migrate-service migrate)" ]; then exit "$(setting migrate-rc 0)"; fi
      ;;
    ps)
      local quiet=false format="" services=()
      while [ $# -gt 0 ]; do
        case $1 in
          -q|--quiet) quiet=true; shift ;;
          -a|--all) shift ;;
          --format) format=$2; shift 2 ;;
          --format=*) format=${1#--format=}; shift ;;
          --status|--filter) shift 2 ;;
          --status=*|--filter=*) shift ;;
          -*) unsupported "compose ps $1" ;;
          *) services+=("$1"); shift ;;
        esac
      done
      [ ${#services[@]} -gt 0 ] || read -r -a services <<<"$(setting services "")"
      local service
      for service in "${services[@]}"; do
        if $quiet; then
          echo "ctr-$service"
        elif [ "$format" = json ] || [[ $format =~ ^\{\{[[:space:]]*json[[:space:]]+\.[[:space:]]*\}\}$ ]]; then
          ps_json "$service"
        elif [ -n "$format" ]; then
          apply_format "$format" "$(ps_json "$service")"
        else
          unsupported "compose ps without -q or --format"
        fi
      done
      ;;
    config|version|ls|images) ;;
    *) unsupported "compose $command" ;;
  esac
}

image_ls() {
  local format="" filters=()
  while [ $# -gt 0 ]; do
    case $1 in
      --format) format=$2; shift 2 ;;
      --format=*) format=${1#--format=}; shift ;;
      --filter|-f) filters+=("$2"); shift 2 ;;
      --filter=*) filters+=("${1#--filter=}"); shift ;;
      -q|--quiet) format='{{.ID}}'; shift ;;
      -a|--all|--no-trunc) shift ;;
      -*) unsupported "image ls $1" ;;
      *) filters+=("reference=$1"); shift ;;
    esac
  done
  local reference repository tag image_id filter wanted
  while read -r reference image_id; do
    [ -n "$reference" ] || continue
    repository=${reference%:*}
    tag=${reference##*:}
    wanted=true
    for filter in "${filters[@]}"; do
      case $filter in
        reference=*)
          local pattern=${filter#reference=}
          [[ $reference == $pattern || $repository == $pattern ]] || wanted=false
          ;;
        dangling=false) ;;
        *) unsupported "image ls --filter $filter" ;;
      esac
    done
    $wanted || continue
    local json
    json=$(jq -cn --arg r "$repository" --arg t "$tag" --arg i "$image_id" '{Repository: $r, Tag: $t, ID: $i}')
    if [ -z "$format" ]; then
      printf '%s %s %s\n' "$repository" "$tag" "$image_id"
    elif [ "$format" = json ] || [[ $format =~ ^\{\{[[:space:]]*json[[:space:]]+\.[[:space:]]*\}\}$ ]]; then
      printf '%s\n' "$json"
    else
      local out=$format
      out=${out//'{{.Repository}}'/$repository}
      out=${out//'{{.Tag}}'/$tag}
      out=${out//'{{.ID}}'/$image_id}
      out=${out//'{{.Id}}'/$image_id}
      out=${out//'{{.Digest}}'/<none>}
      [[ $out != *'{{'* ]] || unsupported "image ls --format $format"
      out=${out//\\t/$'\t'}
      printf '%s\n' "$out"
    fi
  done < "$SHIM_IMAGES"
}

image_rm() {
  local target found
  for target in "$@"; do
    case $target in -f|--force|--no-prune) continue ;; -*) unsupported "image rm $target" ;; esac
    found=$(lookup_image "$target")
    [ -n "$found" ] || { echo "Error: No such image: $target" >&2; exit 1; }
    if [[ $target == sha256:* ]]; then
      awk -v d="$target" '$2 != d' "$SHIM_IMAGES" > "$SHIM_IMAGES.tmp"
    else
      awk -v r="${target%@sha256:*}" '$1 != r' "$SHIM_IMAGES" > "$SHIM_IMAGES.tmp"
    fi
    mv "$SHIM_IMAGES.tmp" "$SHIM_IMAGES"
  done
}

[ $# -gt 0 ] || unsupported "no arguments"
case $1 in
  build) shift; build "$@" ;;
  buildx)
    shift
    case ${1-} in
      build) shift; build "$@" ;;
      prune) ;;
      *) unsupported "buildx ${1-}" ;;
    esac
    ;;
  builder)
    case ${2-} in prune) ;; *) unsupported "builder ${2-}" ;; esac
    ;;
  image)
    case ${2-} in
      build) shift 2; build "$@" ;;
      inspect) shift 2; inspect "$@" ;;
      ls|list) shift 2; image_ls "$@" ;;
      rm|remove) shift 2; image_rm "$@" ;;
      prune)
        shift 2
        for arg in "$@"; do case $arg in -a|--all) unsupported "image prune --all removes images of other projects" ;; esac; done
        ;;
      *) unsupported "image ${2-}" ;;
    esac
    ;;
  images) shift; image_ls "$@" ;;
  rmi) shift; image_rm "$@" ;;
  inspect) shift; inspect "$@" ;;
  container)
    case ${2-} in inspect) shift 2; inspect "$@" ;; *) unsupported "container ${2-}" ;; esac
    ;;
  compose) shift; compose "$@" ;;
  run) exit "$(setting probe-rc 0)" ;;
  info)
    shift
    info='{"Driver":"overlayfs","DriverStatus":[["driver-type","io.containerd.snapshotter.v1"]],"ServerVersion":"29.9.2"}'
    if [ $# -ge 2 ] && { [ "$1" = -f ] || [ "$1" = --format ]; }; then apply_format "$2" "$info"
    elif [[ ${1-} == --format=* ]]; then apply_format "${1#--format=}" "$info"
    else jq . <<<"$info"; fi
    ;;
  version) echo "29.9.2" ;;
  *) unsupported "$1" ;;
esac
SHIM

cat > "$shims/systemctl" <<'SHIM'
#!/usr/bin/env bash
line=$(printf '%q ' systemctl "$@")
printf '%s\n' "${line% }" >> "$SHIM_CALLS"
case ${1-} in
  is-active) echo active ;;
  is-failed) echo inactive; exit 1 ;;
esac
if [ -f "$SHIM_SCENARIO/systemctl-rc" ]; then exit "$(cat "$SHIM_SCENARIO/systemctl-rc")"; fi
SHIM

cat > "$shims/curl" <<'SHIM'
#!/usr/bin/env bash
line=$(printf '%q ' curl "$@")
printf '%s\n' "${line% }" >> "$SHIM_CALLS"
SHIM

cat > "$shims/journalctl" <<'SHIM'
#!/usr/bin/env bash
line=$(printf '%q ' journalctl "$@")
printf '%s\n' "${line% }" >> "$SHIM_CALLS"
echo "JOURNAL-TAIL fixture"
SHIM

cat > "$shims/systemd-run" <<'SHIM'
#!/usr/bin/env bash
line=$(printf '%q ' systemd-run "$@")
printf '%s\n' "${line% }" >> "$SHIM_CALLS"
cat > "$SHIM_SCENARIO/drill-stdin"
SHIM

cat > "$shims/sudo" <<'SHIM'
#!/usr/bin/env bash
line=$(printf '%q ' sudo "$@")
printf '%s\n' "${line% }" >> "$SHIM_CALLS"
[ "${1-}" = -n ] || { echo "sudo test shim: expected -n first" >&2; exit 1; }
shift
unset SSH_ORIGINAL_COMMAND
export FAKE_UID=0
exec "$@"
SHIM

cat > "$shims/fake-homelab-deploy" <<'SHIM'
#!/usr/bin/env bash
line=$(printf '%q ' homelab-deploy "$@")
printf '%s\n' "${line% }" >> "$SHIM_CALLS"
SHIM

cat > "$shims/git" <<'SHIM'
#!/usr/bin/env bash
for arg in "$@"; do
  if [ "$arg" = ls-remote ] && [ -f "$SHIM_SCENARIO/ls-remote-sha" ]; then
    printf '%s\trefs/heads/deploy/prod\n' "$(cat "$SHIM_SCENARIO/ls-remote-sha")"
    exit 0
  fi
done
exec "$SHIM_REAL_GIT" "$@"
SHIM

cat > "$shims/sleep" <<'SHIM'
#!/usr/bin/env bash
exit 0
SHIM

cat > "$shims/id" <<SHIM
#!/usr/bin/env bash
if [ "\${1-}" = -u ]; then echo "\${FAKE_UID:?the id test shim needs FAKE_UID}"; exit 0; fi
exec $real_id "\$@"
SHIM

sed -i "1s:^#!/usr/bin/env bash$:#!$BASH:" "$shims"/*
chmod +x "$shims"/*
export PATH="$shims:$PATH"

cli_commands='[
  "google subscriber list", "google subscriber get", "google subscriber create", "google subscriber patch",
  "google subscriber delete", "google subscriptions list", "google subscriptions backfill", "directory backfill",
  "billing comp grant", "billing comp revoke", "billing comp grant-identity", "billing comp revoke-identity",
  "billing comp list", "accounts ids", "circles grants count", "circles grants restore", "e2ee backlog",
  "google backfill status", "devices signed-out revoke"
]'

keys=$scratch/keys
mkdir -p "$keys"
for app in voke coop; do
  printf 'fixture deploy key for %s\n' "$app" > "$keys/$app-deploy-key"
  printf 'https://hc.example.invalid/ping/%s-deploy\n' "$app" > "$keys/$app-ping"
  chmod 0400 "$keys/$app-deploy-key" "$keys/$app-ping"
done

install_root=$scratch/srv/coop/releases/install
mkdir -p "$install_root"

compose_argv_of() {
  jq -cn --arg app "$1" --arg dir "$scratch/apps/$1" '["docker", "compose", "-p", $app, "--project-directory", $dir,
    "-f", ($dir + "/compose.yaml"), "--env-file", ($dir + "/" + $app + ".env")]'
}

write_voke_config() {
  jq -n --arg repo "file://$scratch/voke.git" --arg key "$keys/voke-deploy-key" --arg ping "$keys/voke-ping" \
    --argjson argv "$(compose_argv_of voke)" --argjson cli "$cli_commands" '{
    app: "voke", repo: $repo, deployKeyPath: $key, ref: "refs/heads/deploy/prod", unit: "voke-compose.service",
    composeArgv: $argv,
    images: [
      {key: "VOKE_SERVER_IMAGE", tag: "homelab/voke-server", dockerfile: "apps/server/Dockerfile", target: "release",
       buildArgs: {BUN_VERSION: "1.4.2"}, buildContexts: {}},
      {key: "VOKE_CLI_IMAGE", tag: "homelab/voke-cli", dockerfile: "apps/cli/Dockerfile", target: null,
       buildArgs: {}, buildContexts: {}}
    ],
    migrateService: "migrate", healthServices: ["postgres", "server"],
    probes: [{network: "voke_app", url: "http://server:8080/healthz"}],
    installBundleRoot: null, cliService: "cli", cliCommands: $cli, pingUrlFile: $ping}' > "$1"
}

write_coop_config() {
  jq -n --arg repo "file://$scratch/coop.git" --arg key "$keys/coop-deploy-key" --arg ping "$keys/coop-ping" \
    --arg install "$install_root" --argjson argv "$(compose_argv_of coop)" '{
    app: "coop", repo: $repo, deployKeyPath: $key, ref: "refs/heads/deploy/prod", unit: "coop-compose.service",
    composeArgv: $argv,
    images: [
      {key: "COOP_PLANE_IMAGE", tag: "homelab/coop-plane", dockerfile: "images/control-plane/Dockerfile", target: null,
       buildArgs: {}, buildContexts: {}},
      {key: "COOP_MIGRATOR_IMAGE", tag: "homelab/coop-migrator", dockerfile: "images/migrator/Dockerfile", target: null,
       buildArgs: {}, buildContexts: {}}
    ],
    migrateService: null, healthServices: ["postgres", "plane"],
    probes: [{network: "coop_coop", url: "http://plane:4100/v1/health"}, {network: "coop_coop", url: "http://docs:8080/quickstart/"}],
    installBundleRoot: $install, cliService: null, cliCommands: [], pingUrlFile: $ping}' > "$1"
}

new_app_repo() {
  local app=$1 work=$scratch/work-$1
  "$real_git" init -q --bare "$scratch/$app.git"
  "$real_git" init -q "$work"
  "$real_git" -C "$work" remote add origin "$scratch/$app.git"
  shift
  local dockerfile
  for dockerfile in "$@"; do
    mkdir -p "$work/$(dirname "$dockerfile")"
    printf 'FROM scratch\n' > "$work/$dockerfile"
  done
}

commit_version() {
  local app=$1 version=$2 work=$scratch/work-$1
  printf '%s\n' "$version" > "$work/VERSION"
  "$real_git" -C "$work" add -A
  "$real_git" -C "$work" commit -q -m "$version"
  "$real_git" -C "$work" rev-parse HEAD
}

push_main() { "$real_git" -C "$scratch/work-$1" push -q origin HEAD:refs/heads/main; }
promote() { "$real_git" -C "$scratch/$1.git" update-ref refs/heads/deploy/prod "$2"; }

image_value() { printf '%s:%s@sha256:%s' "$1" "$2" "$(printf '%s' "$1:$2" | sha256sum | cut -d' ' -f1)"; }
release_value() { sed -n "s/^$2=//p" "$1/release.env" 2>/dev/null | tail -n 1; }
previous_value() { sed -n "s/^$2=//p" "$1/release.env.previous" 2>/dev/null | tail -n 1; }
state_file() { if [ -f "$1/$2" ]; then tr -d '[:space:]' < "$1/$2"; fi; }
count_calls() { grep -cE "$1" "$SHIM_CALLS" || true; }
count_runs() { grep -cE "$1" "$SHIM_RUNS" || true; }

all_calls=$scratch/all-deploy-calls.log
: > "$all_calls"

deploy_rc=0
deploy_out=""
run_deploy() {
  local config=$1 state=$2 action=${3-deploy}
  : > "$SHIM_CALLS"
  : > "$SHIM_RUNS"
  printf '%s' "$state" > "$SHIM_SCENARIO/state-dir"
  deploy_rc=0
  deploy_out=$(timeout 300 "$deploy_script" --config "$config" --state-dir "$state" "$action" 2>&1) || deploy_rc=$?
  cat "$SHIM_CALLS" >> "$all_calls"
  if grep -q '^UNSUPPORTED' "$SHIM_CALLS"; then
    fail "homelab-deploy.sh made a docker call the test shim does not model: $(grep '^UNSUPPORTED' "$SHIM_CALLS" | head -n 1)"
  fi
}

show_output() { printf '%s\n' "$deploy_out" | sed 's/^/    | /'; }

reset_scenario() {
  find "$SHIM_SCENARIO" -mindepth 1 -delete
  printf 'postgres\n' > "$SHIM_SCENARIO/healthchecked"
}

voke_scenario() {
  reset_scenario
  printf 'postgres server' > "$SHIM_SCENARIO/services"
  printf 'VOKE_SERVER_IMAGE' > "$SHIM_SCENARIO/key-server"
  printf 'migrate' > "$SHIM_SCENARIO/migrate-service"
}

coop_scenario() {
  reset_scenario
  printf 'postgres plane' > "$SHIM_SCENARIO/services"
  printf 'COOP_PLANE_IMAGE' > "$SHIM_SCENARIO/key-plane"
  printf 'no-migrate-service' > "$SHIM_SCENARIO/migrate-service"
}

expect_no_build() {
  check "$1: docker build calls" "$(count_calls '^docker( buildx| image)? build ')" 0
}

expect_release() {
  local name=$1 state=$2 sha=$3
  shift 3
  check "$name: RELEASE_SHA in release.env" "$(release_value "$state" RELEASE_SHA)" "$sha"
  local pair key tag
  for pair in "$@"; do
    key=${pair%%=*}
    tag=${pair#*=}
    check "$name: $key in release.env" "$(release_value "$state" "$key")" "$(image_value "$tag" "$sha")"
  done
  check "$name: release.env line count" "$(grep -c . "$state/release.env" 2>/dev/null || echo 0)" "$(($# + 1))"
}

voke_config=$scratch/voke.json
coop_config=$scratch/coop.json
write_voke_config "$voke_config"
write_coop_config "$coop_config"

new_app_repo voke apps/server/Dockerfile apps/cli/Dockerfile
voke_a=$(commit_version voke voke-a)
push_main voke
voke_side=$("$real_git" -C "$scratch/work-voke" checkout -q -b side && commit_version voke voke-side)
"$real_git" -C "$scratch/work-voke" push -q origin side:refs/heads/side
"$real_git" -C "$scratch/work-voke" checkout -q main
voke_b=$(commit_version voke voke-b)
voke_c=$(commit_version voke voke-c)
voke_d=$(commit_version voke voke-d)
push_main voke

voke_images=("VOKE_SERVER_IMAGE=homelab/voke-server" "VOKE_CLI_IMAGE=homelab/voke-cli")
voke_state=$scratch/state/voke
mkdir -p "$voke_state"
chmod 0700 "$voke_state"

printf 'jellyfin/jellyfin:10.11.0 sha256:%s\n' "$(printf '1%.0s' $(seq 64))" >> "$SHIM_IMAGES"
printf 'homelab/coop-plane:keepme sha256:%s\n' "$(printf '2%.0s' $(seq 64))" >> "$SHIM_IMAGES"

voke_scenario
promote voke "$voke_a"
run_deploy "$voke_config" "$voke_state"
check "first deploy exit" "$deploy_rc" 0
[ "$deploy_rc" = 0 ] || show_output
expect_release "first deploy" "$voke_state" "$voke_a" "${voke_images[@]}"
check "first deploy: deployed-sha" "$(state_file "$voke_state" deployed-sha)" "$voke_a"
check "first deploy: release.env mode" "$(stat -c %a "$voke_state/release.env" 2>/dev/null)" 600
check "first deploy: builds" "$(count_calls '^docker( buildx| image)? build ')" 2
check "first deploy: every build targets linux/amd64" \
  "$(grep -E '^docker( buildx| image)? build ' "$SHIM_CALLS" | grep -cvE -- '--platform[ =]linux/amd64' || true)" 0
expect_true "first deploy: server built with -t homelab/voke-server:<sha>" \
  "grep -E '^docker( buildx| image)? build ' \"\$SHIM_CALLS\" | grep -qE -- '(-t|--tag)[ =]homelab/voke-server:$voke_a( |\$)'"
expect_true "first deploy: server built with --target release" \
  "grep -E '^docker( buildx| image)? build .*homelab/voke-server:' \"\$SHIM_CALLS\" | grep -qE -- '--target[ =]release( |\$)'"
expect_true "first deploy: server built with --build-arg BUN_VERSION=1.4.2" \
  "grep -E '^docker( buildx| image)? build .*homelab/voke-server:' \"\$SHIM_CALLS\" | grep -qE -- '--build-arg[ =]BUN_VERSION=1\\.4\\.2( |\$)'"
expect_true "first deploy: server built from apps/server/Dockerfile" \
  "grep -E '^docker( buildx| image)? build .*homelab/voke-server:' \"\$SHIM_CALLS\" | grep -qE -- '(-f|--file)[ =][^ ]*apps/server/Dockerfile( |\$)'"
expect_true "first deploy: cli built with no --target" \
  "! grep -E '^docker( buildx| image)? build .*homelab/voke-cli:' \"\$SHIM_CALLS\" | grep -qE -- '--target'"
check "first deploy: build contexts hold the archive of the deployed SHA" \
  "$(grep '^build ' "$SHIM_RUNS" | sed 's/.*version=//' | sort -u | tr '\n' ' ')" "voke-a "
check "first deploy: migrate runs against the new release before promotion" \
  "$(grep '^compose-run .*service=migrate ' "$SHIM_RUNS" | sed 's/.*env-release=\([^ ]*\) live-release=\(.*\)$/\1 \2/')" "$voke_a "
check "first deploy: reloads" "$(count_calls '^systemctl reload ')" 1
check "first deploy: reload target" "$(grep '^systemctl reload' "$SHIM_CALLS" | head -n 1)" "systemctl reload voke-compose.service"
expect_true "first deploy: probe runs on voke_app against http://server:8080/healthz" \
  "grep -E '^docker run ' \"\$SHIM_CALLS\" | grep -E -- '--network[ =]voke_app( |\$)' | grep -qF 'http://server:8080/healthz'"
expect_true "first deploy: probe uses a digest-pinned curlimages/curl" \
  "grep -E '^docker run ' \"\$SHIM_CALLS\" | grep -qE 'curlimages/curl(:[^ @]+)?@sha256:[0-9a-f]{64}'"
expect_true "first deploy: success ping hits the deploy check URL" \
  "grep '^curl ' \"\$SHIM_CALLS\" | tr ' ' '\n' | grep -qx 'https://hc.example.invalid/ping/voke-deploy'"
expect_true "first deploy: build cache pruned with a size bound" \
  "grep -E '^docker (builder|buildx) prune ' \"\$SHIM_CALLS\" | grep -qE -- '--(max-used-space|keep-storage)[ =]?'"
expect_true "first deploy: the prune comes after the builds" \
  "[ \"\$(grep -nE '^docker (builder|buildx) prune ' \"\$SHIM_CALLS\" | tail -n 1 | cut -d: -f1)\" -gt \"\$(grep -nE '^docker( buildx| image)? build ' \"\$SHIM_CALLS\" | tail -n 1 | cut -d: -f1)\" ]"

run_deploy "$voke_config" "$voke_state"
check "unchanged ref exit" "$deploy_rc" 0
check "unchanged ref: docker calls" "$(count_calls '^docker ')" 0
check "unchanged ref: systemctl calls" "$(count_calls '^systemctl ')" 0
expect_release "unchanged ref" "$voke_state" "$voke_a" "${voke_images[@]}"

promote voke "$voke_side"
run_deploy "$voke_config" "$voke_state"
expect_no_build "non-ancestor SHA"
check "non-ancestor SHA: reloads" "$(count_calls '^systemctl ')" 0
expect_release "non-ancestor SHA" "$voke_state" "$voke_a" "${voke_images[@]}"
check "non-ancestor SHA: deployed-sha" "$(state_file "$voke_state" deployed-sha)" "$voke_a"

promote voke "$voke_c"
printf '%s' "$voke_b" > "$SHIM_SCENARIO/ls-remote-sha"
run_deploy "$voke_config" "$voke_state"
expect_no_build "fetched SHA differs from ls-remote"
check "fetched SHA differs from ls-remote: systemctl calls" "$(count_calls '^systemctl ')" 0
expect_release "fetched SHA differs from ls-remote" "$voke_state" "$voke_a" "${voke_images[@]}"
rm -f "$SHIM_SCENARIO/ls-remote-sha"

promote voke "$voke_b"
printf '1' > "$SHIM_SCENARIO/migrate-rc"
run_deploy "$voke_config" "$voke_state"
check "failed migrate: migrate ran" "$(count_runs '^compose-run .*service=migrate ')" 1
check "failed migrate: reloads" "$(count_calls '^systemctl (reload|restart|start|stop|try-restart|reload-or-restart) ')" 0
expect_release "failed migrate" "$voke_state" "$voke_a" "${voke_images[@]}"
check "failed migrate: deployed-sha" "$(state_file "$voke_state" deployed-sha)" "$voke_a"
rm -f "$SHIM_SCENARIO/migrate-rc" "$voke_state/failed-sha"

run_deploy "$voke_config" "$voke_state"
check "second deploy exit" "$deploy_rc" 0
[ "$deploy_rc" = 0 ] || show_output
expect_release "second deploy" "$voke_state" "$voke_b" "${voke_images[@]}"
check "second deploy: release.env.previous holds the first release" "$(previous_value "$voke_state" RELEASE_SHA)" "$voke_a"
check "second deploy: previous server image" "$(previous_value "$voke_state" VOKE_SERVER_IMAGE)" "$(image_value homelab/voke-server "$voke_a")"
check "second deploy: deployed-sha" "$(state_file "$voke_state" deployed-sha)" "$voke_b"
check "second deploy: migrate saw the new release while the old one was live" \
  "$(grep '^compose-run .*service=migrate ' "$SHIM_RUNS" | sed 's/.*env-release=\([^ ]*\) live-release=\(.*\)$/\1 \2/')" "$voke_b $voke_a"

health_failure() {
  local name=$1 setup=$2
  promote voke "$voke_c"
  voke_scenario
  eval "$setup"
  run_deploy "$voke_config" "$voke_state"
  check "$name: exit is non-zero" "$([ "$deploy_rc" != 0 ] && echo nonzero || echo zero)" nonzero
  expect_release "$name: release.env rolled back" "$voke_state" "$voke_b" "${voke_images[@]}"
  check "$name: reloads (deploy, then restore)" "$(count_calls '^systemctl reload voke-compose\.service$')" 2
  check "$name: failed-sha" "$(state_file "$voke_state" failed-sha)" "$voke_c"
  check "$name: deployed-sha unchanged" "$(state_file "$voke_state" deployed-sha)" "$voke_b"
  expect_true "$name: /fail ping" \
    "grep '^curl ' \"\$SHIM_CALLS\" | tr ' ' '\n' | grep -qx 'https://hc.example.invalid/ping/voke-deploy/fail'"
  expect_true "$name: build cache pruned with a size bound" \
    "grep -E '^docker (builder|buildx) prune ' \"\$SHIM_CALLS\" | grep -qE -- '--(max-used-space|keep-storage)'"
  voke_scenario
  run_deploy "$voke_config" "$voke_state"
  check "$name: next tick does not rebuild the failed SHA" "$(count_calls '^docker( buildx| image)? build ')" 0
  check "$name: next tick reloads nothing" "$(count_calls '^systemctl ')" 0
  rm -f "$voke_state/failed-sha"
}

health_failure "unhealthy postgres" "printf unhealthy > \"\$SHIM_SCENARIO/health-postgres\""
health_failure "exited server" "printf exited > \"\$SHIM_SCENARIO/state-server\""
health_failure "server runs a stale image" "printf stale > \"\$SHIM_SCENARIO/image-mode\""
health_failure "failed probe" "printf 7 > \"\$SHIM_SCENARIO/probe-rc\""

voke_scenario
promote voke "$voke_c"
run_deploy "$voke_config" "$voke_state"
check "third deploy exit" "$deploy_rc" 0
[ "$deploy_rc" = 0 ] || show_output
expect_release "third deploy" "$voke_state" "$voke_c" "${voke_images[@]}"
check "third deploy: previous" "$(previous_value "$voke_state" RELEASE_SHA)" "$voke_b"
check "retention: release images kept" \
  "$(grep -cE "^homelab/voke-(server|cli):($voke_b|$voke_c) " "$SHIM_IMAGES" || true)" 4
check "retention: images older than release.env.previous removed" \
  "$(grep -cE "^homelab/voke-[a-z]+:$voke_a " "$SHIM_IMAGES" || true)" 0
check "retention: other apps' images kept" "$(grep -cE '^(jellyfin/jellyfin:10\.11\.0|homelab/coop-plane:keepme) ' "$SHIM_IMAGES" || true)" 2

run_deploy "$voke_config" "$voke_state" rollback
check "rollback exit" "$deploy_rc" 0
[ "$deploy_rc" = 0 ] || show_output
expect_release "rollback" "$voke_state" "$voke_b" "${voke_images[@]}"
check "rollback: previous now holds the rolled-back release" "$(previous_value "$voke_state" RELEASE_SHA)" "$voke_c"
check "rollback: held-sha" "$(state_file "$voke_state" held-sha)" "$voke_c"
check "rollback: reloads" "$(count_calls '^systemctl reload voke-compose\.service$')" 1
expect_no_build "rollback"

run_deploy "$voke_config" "$voke_state"
check "held SHA: next tick builds nothing" "$(count_calls '^docker( buildx| image)? build ')" 0
check "held SHA: next tick reloads nothing" "$(count_calls '^systemctl ')" 0
expect_release "held SHA" "$voke_state" "$voke_b" "${voke_images[@]}"

promote voke "$voke_d"
run_deploy "$voke_config" "$voke_state"
check "deploy after the ref moves past a hold: exit" "$deploy_rc" 0
[ "$deploy_rc" = 0 ] || show_output
expect_release "deploy after the ref moves past a hold" "$voke_state" "$voke_d" "${voke_images[@]}"

new_app_repo coop images/control-plane/Dockerfile images/migrator/Dockerfile
coop_a=$(commit_version coop coop-a)
coop_b=$(commit_version coop coop-b)
push_main coop
coop_images=("COOP_PLANE_IMAGE=homelab/coop-plane" "COOP_MIGRATOR_IMAGE=homelab/coop-migrator")
coop_state=$scratch/state/coop
mkdir -p "$coop_state"
chmod 0700 "$coop_state"

write_bundle() {
  local bundle=$install_root/$1
  rm -rf "$bundle"
  mkdir -p "$bundle/darwin-arm64"
  printf 'coop binary %s\n' "$1" > "$bundle/darwin-arm64/coop"
  printf 'install script\n' > "$bundle/install.sh"
  (cd "$bundle" && sha256sum darwin-arm64/coop install.sh > SHA256SUMS)
}

bundle_refused() {
  local name=$1 setup=$2
  coop_scenario
  rm -rf "${install_root:?}/$coop_a"
  eval "$setup"
  run_deploy "$coop_config" "$coop_state"
  expect_no_build "$name"
  check "$name: systemctl calls" "$(count_calls '^systemctl ')" 0
  check "$name: no release.env" "$([ -e "$coop_state/release.env" ] && echo present || echo absent)" absent
  check "$name: SHA not marked failed, so the next tick retries" "$(state_file "$coop_state" failed-sha)" ""
}

promote coop "$coop_a"
bundle_refused "missing Coop bundle" ":"
bundle_refused "Coop bundle without SHA256SUMS" "write_bundle \"\$coop_a\"; rm \"\$install_root/\$coop_a/SHA256SUMS\""
bundle_refused "Coop bundle with a checksum mismatch" "write_bundle \"\$coop_a\"; printf 'tampered\n' >> \"\$install_root/\$coop_a/install.sh\""
bundle_refused "Coop bundle with an unlisted file" "write_bundle \"\$coop_a\"; printf 'extra\n' > \"\$install_root/\$coop_a/darwin-arm64/extra\""
bundle_refused "Coop bundle for another SHA only" "write_bundle \"\$coop_b\""

coop_scenario
write_bundle "$coop_a"
run_deploy "$coop_config" "$coop_state"
check "Coop deploy once the bundle lands: exit" "$deploy_rc" 0
[ "$deploy_rc" = 0 ] || show_output
expect_release "Coop deploy" "$coop_state" "$coop_a" "${coop_images[@]}"
expect_true "Coop deploy: plane built with the install bundle as build context" \
  "grep -E '^docker( buildx| image)? build .*homelab/coop-plane:' \"\$SHIM_CALLS\" | grep -qE -- '--build-context[ =]install=$install_root/$coop_a/?( |\$)'"
check "Coop deploy: no migrate run" "$(count_runs '^compose-run ')" 0
check "Coop deploy: reload target" "$(grep '^systemctl ' "$SHIM_CALLS" | grep -E ' (reload|restart|start|stop) ' | sort -u | tr '\n' ' ')" "systemctl reload coop-compose.service "
check "Coop deploy: probes" "$(grep -E '^docker run ' "$SHIM_CALLS" | grep -E -- '--network[ =]coop_coop( |$)' | grep -cE 'http://(plane:4100/v1/health|docs:8080/quickstart/)' || true)" 2
expect_true "Coop deploy: success ping" \
  "grep '^curl ' \"\$SHIM_CALLS\" | tr ' ' '\n' | grep -qx 'https://hc.example.invalid/ping/coop-deploy'"

check "isolation: no deploy call touches another unit or project" \
  "$(grep -iE 'homelab-compose|openseo|windows|jellyfin|signoz' "$all_calls" | grep -v '^docker image' | grep -v '^docker images' | grep -v '^docker rmi' | head -n 1)" ""
check "isolation: every systemctl unit action targets the app's own compose unit" \
  "$(grep -E '^systemctl ' "$all_calls" | grep -vE '^systemctl (is-active|is-failed|show|status) ' | grep -vE '^systemctl reload (voke|coop)-compose\.service$' | head -n 1)" ""
check "isolation: compose is only driven through the app's own project" \
  "$(grep -E '^docker compose ' "$all_calls" | grep -vE "^docker compose -p (voke|coop) --project-directory $scratch/apps/(voke|coop) " | head -n 1)" ""
check "isolation: compose up, down, restart and stop are left to the unit" \
  "$(grep -E '^docker compose .* (up|down|restart|stop|kill|rm)( |$)' "$all_calls" | head -n 1)" ""
check "isolation: no container is stopped, restarted or removed directly" \
  "$(grep -E '^docker (stop|restart|kill|rm|container (stop|restart|kill|rm)) ' "$all_calls" | head -n 1)" ""
check "isolation: images are only removed under homelab/<app>-" \
  "$(grep -E '^docker (rmi|image rm|image remove) ' "$all_calls" | tr ' ' '\n' | grep -vE '^(docker|rmi|image|rm|remove|-f|--force|sha256:[0-9a-f]{64}|homelab/(voke|coop)-[a-z-]+:[A-Za-z0-9._-]+(@sha256:[0-9a-f]{64})?)$' | head -n 1)" ""

ops=$scratch/ops
ops_config=$ops/config
ops_state=$ops/state
mkdir -p "$ops_config" "$ops_state/voke" "$ops_state/coop"
write_voke_config "$ops_config/voke.json"
write_coop_config "$ops_config/coop.json"
printf '%s\n' "$voke_c" > "$ops_state/voke/failed-sha"

ops_rc=0
ops_out=""
ops_run() {
  local stdin=$1
  shift
  : > "$SHIM_CALLS"
  rm -f "$SHIM_SCENARIO/drill-stdin"
  ops_rc=0
  ops_out=$(printf '%s' "$stdin" | timeout 60 "$@" 2>&1) || ops_rc=$?
}

leaf_certificate=$ops/leaf/ROLES_ANYWHERE_LEAF_CERTIFICATE
mkdir -p "$ops/leaf"
ops_args=(--config-dir "$ops_config" --state-root "$ops_state" --deploy-script "$shims/fake-homelab-deploy"
  --leaf-certificate "$leaf_certificate")

ssh_command() {
  local command=$1 stdin=${2-}
  ops_run "$stdin" env FAKE_UID=1000 SSH_ORIGINAL_COMMAND="$command" "$ops_script" "${ops_args[@]}"
}

root_pass() {
  ops_run "" env -u SSH_ORIGINAL_COMMAND FAKE_UID="$1" "$ops_script" "${ops_args[@]}" -- "${@:2}"
}

expect_ops_ok() {
  local name=$1 words=$2
  check "ops $name: exit" "$ops_rc" 0
  [ "$ops_rc" = 0 ] || printf '%s\n' "$ops_out" | sed 's/^/    | /'
  check "ops $name: the unprivileged pass only calls sudo" "$(head -n 1 "$SHIM_CALLS" | cut -d' ' -f1-2)" "sudo -n"
  expect_true "ops $name: sudo carries the validated words after --" \
    "head -n 1 \"\$SHIM_CALLS\" | grep -qE -- ' -- $words\$'"
  check "ops $name: one sudo hop" "$(count_calls '^sudo ')" 1
}

expect_root_call() {
  check "ops $1: root argv" "$(grep -vE '^(sudo|journalctl) ' "$SHIM_CALLS" | tr '\n' '|')" "$2|"
}

voke_argv_line=$(jq -r 'join(" ")' <<<"$(compose_argv_of voke)")

ssh_command "backup voke"
expect_ops_ok "backup voke" "backup voke"
expect_root_call "backup voke" "systemctl start --wait voke-backup.service"

ssh_command "backup coop"
expect_ops_ok "backup coop" "backup coop"
expect_root_call "backup coop" "systemctl start --wait coop-backup.service"

ssh_command "drill coop" "AGE-SECRET-KEY-1FIXTURESTDIN"
expect_ops_ok "drill coop" "drill coop"
expect_true "ops drill coop: transient unit with stdin piped" \
  "grep -vE '^sudo ' \"\$SHIM_CALLS\" | grep -qE '^systemd-run --pipe --wait --collect -u coop-drill-[0-9]+ app-drill coop\$'"
check "ops drill coop: stdin reaches the drill" "$(cat "$SHIM_SCENARIO/drill-stdin" 2>/dev/null)" "AGE-SECRET-KEY-1FIXTURESTDIN"
check "ops drill coop: stdin never lands in the state or config directories" \
  "$(grep -rl 'AGE-SECRET-KEY-1FIXTURESTDIN' "$ops" 2>/dev/null | head -n 1)" ""

ssh_command "rollback coop"
expect_ops_ok "rollback coop" "rollback coop"
expect_root_call "rollback coop" "homelab-deploy --config $ops_config/coop.json --state-dir $ops_state/coop rollback"

ssh_command "deploy-now voke"
expect_ops_ok "deploy-now voke" "deploy-now voke"
check "ops deploy-now voke: failed-sha cleared" "$([ -e "$ops_state/voke/failed-sha" ] && echo present || echo absent)" absent
expect_true "ops deploy-now voke: starts the deploy unit" \
  "grep -vE '^(sudo|journalctl) ' \"\$SHIM_CALLS\" | grep -qE '^systemctl start( --[a-z-]+)* homelab-deploy@voke\\.service\$'"
check "ops deploy-now voke: nothing else is started" "$(grep -vE '^(sudo|journalctl) ' "$SHIM_CALLS" | grep -c . || true)" 1
expect_true "ops deploy-now voke: journal tail of the deploy unit" \
  "grep -qE '^journalctl .*-u homelab-deploy@voke\\.service' \"\$SHIM_CALLS\" && printf '%s' \"\$ops_out\" | grep -q 'JOURNAL-TAIL fixture'"

expect_leaf_expiry() {
  local name=$1 output=$2
  expect_ops_ok "leaf-expiry $name" "leaf-expiry voke"
  expect_true "ops leaf-expiry $name: sudo passes the leaf certificate path" \
    "head -n 1 \"\$SHIM_CALLS\" | grep -qF -- '--leaf-certificate $leaf_certificate --'"
  check "ops leaf-expiry $name: nothing but sudo is called" "$(grep -vcE '^sudo ' "$SHIM_CALLS" || true)" 0
  check "ops leaf-expiry $name: output" "$ops_out" "$output"
}

ssh_command "leaf-expiry voke"
expect_leaf_expiry "before the certificate is rendered" "not-rendered"

: > "$leaf_certificate"
ssh_command "leaf-expiry voke"
expect_leaf_expiry "with an empty certificate file" "not-rendered"

openssl req -x509 -newkey ed25519 -nodes -keyout "$ops/leaf/key.pem" -out "$leaf_certificate" \
  -subj /OU=voke/CN=voke-homelab -set_serial 0x0F1E2D3C4B5A69788796A5B4C3D2E1F00F1E2D3C \
  -not_after 20281201001645Z 2>/dev/null
ssh_command "leaf-expiry voke"
expect_leaf_expiry "with the rendered leaf" $'serial=0F1E2D3C4B5A69788796A5B4C3D2E1F00F1E2D3C\nnotAfter=2028-12-01 00:16:45Z'
check "ops leaf-expiry: the private key is never read" "$(printf '%s' "$ops_out" | grep -c 'PRIVATE' || true)" 0

printf 'not a certificate\n' > "$leaf_certificate"
ssh_command "leaf-expiry voke"
check "ops leaf-expiry with an unreadable certificate: exit" "$([ "$ops_rc" != 0 ] && echo nonzero || echo zero)" nonzero
check "ops leaf-expiry with an unreadable certificate: no notAfter" "$(printf '%s' "$ops_out" | grep -c '^notAfter=' || true)" 0
rm -f "$leaf_certificate"

ssh_command "voke-cli google subscriber get --subscriber-id voke-prod"
expect_ops_ok "voke-cli get" "voke-cli google subscriber get --subscriber-id voke-prod"
expect_root_call "voke-cli get" \
  "$voke_argv_line --env-file $ops_state/voke/release.env run --rm -T cli google subscriber get --subscriber-id voke-prod"

ssh_command "voke-cli billing comp grant-identity --account acct_1 --reason beta --expires 2026-12-31"
expect_ops_ok "voke-cli grant-identity" "voke-cli billing comp grant-identity --account acct_1 --reason beta --expires 2026-12-31"
expect_root_call "voke-cli grant-identity" \
  "$voke_argv_line --env-file $ops_state/voke/release.env run --rm -T cli billing comp grant-identity --account acct_1 --reason beta --expires 2026-12-31"

ssh_command "voke-cli accounts ids"
expect_ops_ok "voke-cli accounts ids" "voke-cli accounts ids"
expect_root_call "voke-cli accounts ids" "$voke_argv_line --env-file $ops_state/voke/release.env run --rm -T cli accounts ids"

longest=$(printf 'voke-cli google backfill status --account %s' "$(printf 'a%.0s' $(seq 470))")
longest=${longest:0:512}
ssh_command "$longest"
check "ops 512-byte command accepted" "$ops_rc" 0

expect_refused() {
  local name=$1
  check "ops refuses $name: exit" "$([ "$ops_rc" != 0 ] && echo nonzero || echo zero)" nonzero
  check "ops refuses $name: no calls" "$(grep -c . "$SHIM_CALLS" || true)" 0
}

refuse_ssh() { ssh_command "$1"; expect_refused "${2-[$1]}"; }

ops_run "" env -u SSH_ORIGINAL_COMMAND FAKE_UID=1000 "$ops_script" "${ops_args[@]}"
expect_refused "a bare login with no command"

too_long=$(printf 'voke-cli google backfill status --account %s' "$(printf 'a%.0s' $(seq 480))")
too_long=${too_long:0:513}

newline=$'deploy-now voke\nid'
tab=$'deploy-now\tvoke'
for command in \
  "" " " "bash" "sh -c id" "rm -rf /" "shutdown voke" "id" "scp -t /tmp" \
  "backup" "backup jellyfin" "backup signoz" "backup homelab" "backup voke coop" "backup VOKE" "backup ../voke" \
  "drill deployfixture" "deploy-now deployfixture" "deploy-now" "rollback" "rollback ../voke" "rollback voke/../coop" \
  "deploy-now voke;id" "deploy-now voke ; id" "deploy-now voke | id" "deploy-now voke & id" "deploy-now voke && id" \
  'deploy-now $(id)' 'deploy-now voke$(id)' 'deploy-now `id`' "deploy-now 'voke'" 'deploy-now "voke"' \
  "deploy-now voke > /tmp/x" "deploy-now voke < /etc/passwd" "backup *" "backup voke*" "deploy-now voke#" "deploy-now ~" \
  'deploy-now voke\' "deploy-now {voke,coop}" "deploy-now voke!" " backup voke" "backup  voke" "backup voke " \
  "voke-cli" "voke-cli accounts" "voke-cli accounts delete" "voke-cli google subscriber" "voke-cli google" \
  "voke-cli accounts ids extra" "voke-cli accounts ids --account" "voke-cli google subscriber get subscriber-id voke-prod" \
  "voke-cli google subscriber get --subscriber-id .hidden" "voke-cli google subscriber get --subscriber-id a=b" \
  "voke-cli google subscriber get --subscriber-id a@b" "voke-cli google subscriber get --subscriber-id a+b" \
  "voke-cli google subscriber get --subscriber-id -x" "voke-cli google subscriber get --Subscriber-id x" \
  "voke-cli google subscriber get --subscriber-id voke-prod --policy" "voke-cli google subscriber get -- voke-prod" \
  "voke-cli google subscriber get --subscriber_id x" "voke-cli bash" "voke-cli ../../bin/sh" \
  "coop-cli accounts ids" "backup voke --wait" "deploy-now voke --no-block" \
  "leaf-expiry" "leaf-expiry coop" "leaf-expiry jellyfin" "leaf-expiry voke coop" "leaf-expiry ../voke" "leaf-expiry voke --path" \
  "leaf-expiry /run/secrets/voke/ROLES_ANYWHERE_LEAF_KEY"; do
  refuse_ssh "$command"
done
refuse_ssh "$newline" "a newline"
refuse_ssh "$tab" "a tab"
refuse_ssh "$too_long" "a 513-byte command"
refuse_ssh "deploy-now voke$(printf '\001')" "a control character"
refuse_ssh "deploy-now vokeé" "a non-ASCII character"

root_pass 1000 backup voke
expect_refused "the root pass when not root"
root_pass 0 backup "voke;id"
expect_refused "the root pass with a metacharacter"
root_pass 0 rm -rf /
expect_refused "the root pass with an unknown verb"
root_pass 0 voke-cli accounts delete
expect_refused "the root pass with an off-list voke-cli command"
root_pass 0 deploy-now jellyfin
expect_refused "the root pass with an unknown app"
root_pass 0 backup "voke coop"
expect_refused "the root pass with a word holding a space"
ops_run "" env -u SSH_ORIGINAL_COMMAND FAKE_UID=0 "$ops_script" --config-dir "$ops_config" --state-root "$ops_state" \
  --deploy-script "$shims/fake-homelab-deploy" -- leaf-expiry voke
expect_refused "the root pass without --leaf-certificate"
root_pass 0 leaf-expiry coop
expect_refused "the root pass asking for a leaf Coop does not have"
root_pass 0 backup voke
check "the root pass runs a valid command itself: exit" "$ops_rc" 0
check "the root pass runs a valid command itself: argv" "$(tr '\n' '|' < "$SHIM_CALLS")" "systemctl start --wait voke-backup.service|"

if [ "$failures" -gt 0 ]; then
  echo "app-deploy: $failures of $ran checks failed"
  exit 1
fi
echo "app-deploy: $ran checks passed"
