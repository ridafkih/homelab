#!/usr/bin/env bash
set -euo pipefail
shopt -s inherit_errexit

usage() {
  cat >&2 <<'USAGE'
usage: bash tests/app-backups.sh [static|rehearsal|all]

Run on the homelab as a sudoer in the docker group, inside
  NIXPKGS_ALLOW_INSECURE=1 nix shell --impure nixpkgs#awscli2 nixpkgs#age nixpkgs#python3 \
    nixpkgs#docker-compose nixpkgs#jq nixpkgs#curl nixpkgs#shellcheck nixpkgs#minio nixpkgs#openssl -c bash tests/app-backups.sh

static     the module (nix eval), the scripts' flag and key checks, shellcheck
rehearsal  real docker: fixture Voke and Coop compose projects, a MinIO off-site stand-in,
           a healthchecks stub and a throwaway age 1.3.2 X25519 keypair
USAGE
  exit 2
}

mode=${1-all}
case $mode in
  static|rehearsal|all) ;;
  *) usage ;;
esac

repo=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd -P)
backup_script=$repo/scripts/app-backup.sh
drill_script=$repo/scripts/app-drill.sh
module=$repo/modules/app-backups.nix
postgres_image=postgres:18.7-trixie@sha256:64c8b0d31e4ab6ea665e8426ea406a94bf52de3c05b3a4a8bf713704eefa9328

need_tools() {
  local tool
  for tool in "$@"; do
    command -v "$tool" >/dev/null 2>&1 || { echo "missing tool: $tool" >&2; exit 2; }
  done
}

need_tools age age-keygen jq sed grep awk sha256sum timeout nix sudo
sudo -n true 2>/dev/null || { echo "app-backups tests need passwordless sudo: the scripts run as root in production" >&2; exit 2; }

ran=0
failures=0
pass() { ran=$((ran + 1)); }
fail() { ran=$((ran + 1)); failures=$((failures + 1)); echo "FAIL: $1"; }
check() { if [ "$2" = "$3" ]; then pass; else fail "$1: expected [$3], got [$2]"; fi; }
expect_true() { if eval "$2"; then pass; else fail "$1"; fi; }
contains() { case $2 in *"$3"*) pass ;; *) fail "$1: [$3] not found in: $(printf '%s' "$2" | tail -c 600)" ;; esac; }
lacks() { case $2 in *"$3"*) fail "$1: [$3] should not appear" ;; *) pass ;; esac; }

scratch=$(mktemp -d -t app-backups-tests.XXXXXX)
chmod 0755 "$scratch"
shm=$(mktemp -d -p /dev/shm app-backups-tests.XXXXXX)
run_id=t15$(od -An -N4 -tx1 /dev/urandom | tr -d ' \n')
cleanups=()

cleanup() {
  local index
  set +e
  for ((index = ${#cleanups[@]} - 1; index >= 0; index--)); do
    eval "${cleanups[index]}" >/dev/null 2>&1
  done
  sudo -n rm -rf "$scratch" "$shm"
}
trap cleanup EXIT
trap 'exit 130' INT TERM

shims=$scratch/shims
calls=$scratch/calls
mkdir -p "$shims" "$calls"
export T15_CALLS=$calls
: > "$calls/docker.log"
: > "$calls/aws.log"
: > "$calls/curl.log"
chmod 0666 "$calls"/*.log

real_docker=$(command -v docker || true)
real_aws=$(command -v aws || true)
real_curl=$(command -v curl || true)
export T15_REAL_DOCKER=$real_docker T15_REAL_AWS=$real_aws T15_REAL_CURL=$real_curl

cat > "$shims/docker" <<'SHIM'
#!/usr/bin/env bash
set -euo pipefail
line=$(printf '%q ' docker "$@")
printf '%s\n' "${line% }" >> "$T15_CALLS/docker.log"
[ -n "$T15_REAL_DOCKER" ] || { echo "docker shim: no real docker" >&2; exit 97; }
exec "$T15_REAL_DOCKER" "$@"
SHIM

cat > "$shims/curl" <<'SHIM'
#!/usr/bin/env bash
set -euo pipefail
line=$(printf '%q ' curl "$@")
printf '%s\n' "${line% }" >> "$T15_CALLS/curl.log"
[ -n "$T15_REAL_CURL" ] || { echo "curl shim: no real curl" >&2; exit 97; }
exec "$T15_REAL_CURL" "$@"
SHIM

cat > "$shims/aws" <<'SHIM'
#!/usr/bin/env bash
set -euo pipefail
endpoint=""
args=("$@")
for ((i = 0; i < ${#args[@]}; i++)); do
  case ${args[i]} in
    --endpoint-url) endpoint=${args[i + 1]-} ;;
    --endpoint-url=*) endpoint=${args[i]#--endpoint-url=} ;;
  esac
done
line=$(printf '%q ' aws "$@")
printf 'request=%s response=%s | %s\n' "${AWS_REQUEST_CHECKSUM_CALCULATION-unset}" "${AWS_RESPONSE_CHECKSUM_VALIDATION-unset}" "${line% }" >> "$T15_CALLS/aws.log"
if [[ $endpoint == *amazonaws.com* ]]; then
  case "${1-} ${2-}" in
    "s3 cp")
      source_file="" destination=""
      for ((i = 2; i < ${#args[@]}; i++)); do
        case ${args[i]} in
          s3://*) destination=${args[i]} ;;
          -*) ;;
          *) [ -f "${args[i]}" ] && source_file=${args[i]} ;;
        esac
      done
      [ -n "$source_file" ] && [ -n "$destination" ] || { echo "fake aws: cp needs a local file and an s3:// destination" >&2; exit 98; }
      printf '%s %s\n' "$destination" "$(wc -c < "$source_file" | tr -d ' ')" >> "$T15_CALLS/fake-aws-objects"
      exit 0
      ;;
    "s3api head-object")
      bucket="" key=""
      for ((i = 2; i < ${#args[@]}; i++)); do
        case ${args[i]} in
          --bucket) bucket=${args[i + 1]} ;;
          --key) key=${args[i + 1]} ;;
        esac
      done
      size=$(awk -v uri="s3://$bucket/$key" '$1 == uri { size = $2 } END { print size }' "$T15_CALLS/fake-aws-objects" 2>/dev/null)
      [ -n "$size" ] || { echo "An error occurred (404) when calling the HeadObject operation: Not Found" >&2; exit 254; }
      printf '{"ContentLength": %s, "ServerSideEncryption": "AES256", "ETag": "\\"fixture\\""}\n' "$size"
      exit 0
      ;;
    *) echo "fake aws: unsupported $*" >&2; exit 98 ;;
  esac
fi
[ -n "$T15_REAL_AWS" ] || { echo "aws shim: no real aws" >&2; exit 97; }
exec "$T15_REAL_AWS" "$@"
SHIM
chmod 0755 "$shims"/*

clear_calls() {
  local log
  for log in docker aws curl; do : > "$calls/$log.log"; done
}

as_root() {
  sudo -n env "PATH=$shims:$PATH" "T15_CALLS=$calls" "T15_REAL_DOCKER=$real_docker" "T15_REAL_AWS=$real_aws" \
    "T15_REAL_CURL=$real_curl" "TMPDIR=${T15_TMPDIR-/tmp}" "$@"
}

age-keygen -o "$shm/identity.txt" 2>/dev/null
recipient=$(age-keygen -y "$shm/identity.txt")
identity_secret=$(grep '^AGE-SECRET-KEY-' "$shm/identity.txt")
other_identity=$shm/other-identity.txt
age-keygen -o "$other_identity" 2>/dev/null
pq_recipient="age1pq1$(printf 'q%.0s' $(seq 1952))"

check "the throwaway keypair is age 1.3.2" "$(age --version)" "v1.3.2"

write_lines() {
  local file=$1
  shift
  printf '%s\n' "$@" > "$file"
}

voke_backup_keys=(VOKE_BACKUP_S3_ENDPOINT VOKE_BACKUP_S3_BUCKET VOKE_BACKUP_S3_REGION VOKE_BACKUP_AGE_RECIPIENT HC_PING_VOKE_BACKUP)
coop_backup_keys=(COOP_BACKUP_S3_ENDPOINT COOP_BACKUP_S3_BUCKET COOP_BACKUP_S3_REGION COOP_BACKUP_AGE_RECIPIENT
  COOP_BACKUP_S3_ACCESS_KEY_ID COOP_BACKUP_S3_SECRET_ACCESS_KEY HC_PING_COOP_BACKUP)
voke_drill_keys=(VOKE_BACKUP_S3_ENDPOINT VOKE_BACKUP_S3_BUCKET VOKE_BACKUP_S3_REGION HC_PING_VOKE_DRILL)
coop_drill_keys=(COOP_BACKUP_S3_ENDPOINT COOP_BACKUP_S3_BUCKET COOP_BACKUP_S3_REGION
  COOP_BACKUP_S3_ACCESS_KEY_ID COOP_BACKUP_S3_SECRET_ACCESS_KEY HC_PING_COOP_DRILL)

write_settings() {
  local app=$1 file=$2 endpoint=$3 bucket=$4 region=$5 upper
  upper=$(printf '%s' "$app" | tr a-z A-Z)
  write_lines "$file" \
    "${upper}_BACKUP_S3_ENDPOINT=$endpoint" \
    "${upper}_BACKUP_S3_BUCKET=$bucket" \
    "${upper}_BACKUP_S3_REGION=$region" \
    "${upper}_BACKUP_AGE_RECIPIENT=$recipient"
}

write_secrets() {
  local file=$1 hc=$2 access=$3 secret=$4
  write_lines "$file" \
    "COOP_BACKUP_S3_ACCESS_KEY_ID=$access" \
    "COOP_BACKUP_S3_SECRET_ACCESS_KEY=$secret" \
    "HC_PING_VOKE_BACKUP=$hc/voke-backup" \
    "HC_PING_COOP_BACKUP=$hc/coop-backup" \
    "HC_PING_VOKE_DRILL=$hc/voke-drill" \
    "HC_PING_COOP_DRILL=$hc/coop-drill"
}

without_key() {
  local source=$1 key=$2 target=$3 blank=$4
  if [ "$blank" = blank ]; then
    sed "s/^$key=.*/$key=/" "$source" > "$target"
  else
    grep -v "^$key=" "$source" > "$target" || true
  fi
}

no_comments() {
  local file=$1
  [ -f "$file" ] || return 1
  ! tail -n +2 "$file" | grep -qE '^[[:space:]]*#'
}

static_suite() {
  echo "== static: scripts"
  expect_true "scripts/app-backup.sh exists and is executable" '[ -x "$backup_script" ]'
  expect_true "scripts/app-drill.sh exists and is executable" '[ -x "$drill_script" ]'
  expect_true "modules/app-backups.nix exists" '[ -f "$module" ]'
  local file
  for file in "$backup_script" "$drill_script" "$module"; do
    expect_true "${file#"$repo"/} has no comments" 'no_comments "$file"'
    expect_true "${file#"$repo"/} has no shell fallbacks" '[ -f "$file" ] && ! grep -qE "\\$\\{[A-Za-z_][A-Za-z0-9_]*:[-=]" "$file"'
    expect_true "${file#"$repo"/} never holds an age identity" '[ -f "$file" ] && ! grep -qE "AGE-SECRET-KEY-1[0-9A-Z]{50,}" "$file"'
  done
  expect_true "app-backup.sh is strict bash with umask 077" \
    '[ -f "$backup_script" ] && grep -q "set -euo pipefail" "$backup_script" && grep -q "umask 077" "$backup_script"'
  expect_true "app-drill.sh is strict bash with umask 077" \
    '[ -f "$drill_script" ] && grep -q "set -euo pipefail" "$drill_script" && grep -q "umask 077" "$drill_script"'
  expect_true "neither script mentions Garage" '! grep -qi garage "$backup_script" "$drill_script" 2>/dev/null'
  if command -v shellcheck >/dev/null 2>&1; then
    expect_true "shellcheck passes on app-backup.sh" '[ -f "$backup_script" ] && shellcheck -x "$backup_script" >/dev/null'
    expect_true "shellcheck passes on app-drill.sh" '[ -f "$drill_script" ] && shellcheck -x "$drill_script" >/dev/null'
  else
    fail "shellcheck is not on PATH"
  fi

  echo "== static: missing configuration fails fast"
  local static_dir=$scratch/static
  mkdir -p "$static_dir"
  write_settings voke "$static_dir/voke.env" https://s3.ca-west-1.amazonaws.com voke-backups-fixture ca-west-1
  write_settings coop "$static_dir/coop.env" https://s3.ca-east-006.backblazeb2.com coop-backups-fixture ca-east-006
  write_secrets "$static_dir/secrets.env" http://127.0.0.1:9 fixture-access fixture-secret
  printf '{"app":"%s","unit":"%s-compose.service","composeArgv":["docker","compose","-p","%s-never","-f","%s/none.yaml"]}\n' \
    voke voke "$run_id" "$static_dir" > "$static_dir/voke.json"
  printf '{"app":"%s","unit":"%s-compose.service","composeArgv":["docker","compose","-p","%s-never","-f","%s/none.yaml"]}\n' \
    coop coop "$run_id" "$static_dir" > "$static_dir/coop.json"
  printf 'VOKE_BACKUP_IMAGE=homelab/voke-backup:never\nRELEASE_SHA=0000000000000000000000000000000000000000\n' > "$static_dir/voke-release.env"
  printf 'COOP_MIGRATOR_IMAGE=homelab/coop-migrator:never\nRELEASE_SHA=0000000000000000000000000000000000000000\n' > "$static_dir/coop-release.env"
  mkdir -p "$static_dir/backups-voke" "$static_dir/backups-coop"
  local drill_root
  drill_root=$(mktemp -d -p /dev/shm app-drill-static.XXXXXX)
  cleanups+=("sudo -n rm -rf '$drill_root'")

  run_backup_static() {
    local app=$1 settings=$2
    as_root bash "$backup_script" --env-file "$settings" --env-file "$static_dir/secrets.env" \
      --deploy-config "$static_dir/$app.json" --release-env "$static_dir/$app-release.env" \
      --backup-dir "$static_dir/backups-$app" "$app"
  }
  run_drill_static() {
    local app=$1 settings=$2 identity=$3
    as_root bash "$drill_script" --env-file "$settings" --env-file "$static_dir/secrets.env" \
      --deploy-config "$static_dir/$app.json" --release-env "$static_dir/$app-release.env" \
      --work-root "$drill_root" "$app" < "$identity"
  }

  local app key status output blank
  for app in voke coop; do
    local backup_keys drill_keys
    eval "backup_keys=(\"\${${app}_backup_keys[@]}\")"
    eval "drill_keys=(\"\${${app}_drill_keys[@]}\")"
    for blank in absent blank; do
      for key in "${backup_keys[@]}"; do
        clear_calls
        cp "$static_dir/secrets.env" "$static_dir/secrets.full"
        if grep -q "^$key=" "$static_dir/$app.env"; then
          without_key "$static_dir/$app.env" "$key" "$static_dir/$app.missing" "$blank"
        else
          cp "$static_dir/$app.env" "$static_dir/$app.missing"
          without_key "$static_dir/secrets.full" "$key" "$static_dir/secrets.env" "$blank"
        fi
        status=0
        output=$(run_backup_static "$app" "$static_dir/$app.missing" 2>&1) || status=$?
        mv "$static_dir/secrets.full" "$static_dir/secrets.env"
        check "$app backup with $key $blank exits 64" "$status" 64
        contains "$app backup with $key $blank names the key" "$output" "$key"
        check "$app backup with $key $blank calls no docker" "$(cat "$calls/docker.log")" ""
        check "$app backup with $key $blank calls no aws" "$(cat "$calls/aws.log")" ""
        check "$app backup with $key $blank sends no ping" "$(cat "$calls/curl.log")" ""
      done
      for key in "${drill_keys[@]}"; do
        clear_calls
        cp "$static_dir/secrets.env" "$static_dir/secrets.full"
        if grep -q "^$key=" "$static_dir/$app.env"; then
          without_key "$static_dir/$app.env" "$key" "$static_dir/$app.missing" "$blank"
        else
          cp "$static_dir/$app.env" "$static_dir/$app.missing"
          without_key "$static_dir/secrets.full" "$key" "$static_dir/secrets.env" "$blank"
        fi
        status=0
        output=$(run_drill_static "$app" "$static_dir/$app.missing" "$shm/identity.txt" 2>&1) || status=$?
        mv "$static_dir/secrets.full" "$static_dir/secrets.env"
        check "$app drill with $key $blank exits 64" "$status" 64
        contains "$app drill with $key $blank names the key" "$output" "$key"
        check "$app drill with $key $blank calls no docker" "$(cat "$calls/docker.log")" ""
        check "$app drill with $key $blank sends no ping" "$(cat "$calls/curl.log")" ""
        check "$app drill with $key $blank leaves the work root empty" "$(sudo -n ls -A "$drill_root")" ""
      done
    done

    clear_calls
    sed "s|^$(printf '%s' "$app" | tr a-z A-Z)_BACKUP_AGE_RECIPIENT=.*|$(printf '%s' "$app" | tr a-z A-Z)_BACKUP_AGE_RECIPIENT=$pq_recipient|" \
      "$static_dir/$app.env" > "$static_dir/$app.pq"
    status=0
    output=$(run_backup_static "$app" "$static_dir/$app.pq" 2>&1) || status=$?
    check "$app backup refuses a post-quantum recipient" "$status" 64
    contains "$app backup names the recipient key it refused" "$output" "_BACKUP_AGE_RECIPIENT"
    check "$app backup with a post-quantum recipient calls no docker" "$(cat "$calls/docker.log")" ""

    clear_calls
    status=0
    output=$(as_root bash "$backup_script" --env-file "$static_dir/$app.env" --env-file "$static_dir/secrets.env" \
      --release-env "$static_dir/$app-release.env" --backup-dir "$static_dir/backups-$app" "$app" 2>&1) || status=$?
    check "$app backup without --deploy-config exits 64" "$status" 64
    contains "$app backup names the missing flag" "$output" "--deploy-config"
    check "$app backup without --deploy-config calls no docker" "$(cat "$calls/docker.log")" ""

    clear_calls
    status=0
    output=$(as_root bash "$backup_script" --env-file "$static_dir/$app.env" --env-file "$static_dir/secrets.env" \
      --deploy-config "$static_dir/absent.json" --release-env "$static_dir/$app-release.env" \
      --backup-dir "$static_dir/backups-$app" "$app" 2>&1) || status=$?
    check "$app backup with an absent deploy config exits 64" "$status" 64
    contains "$app backup names the absent deploy config" "$output" "absent.json"

    clear_calls
    status=0
    output=$(as_root bash "$backup_script" --env-file "$static_dir/$app.env" --env-file "$static_dir/secrets.env" \
      --deploy-config "$static_dir/$app.json" --release-env "$static_dir/$app-release.env" "$app" 2>&1) || status=$?
    check "$app backup without --backup-dir exits 64" "$status" 64
    contains "$app backup names --backup-dir" "$output" "--backup-dir"

    clear_calls
    status=0
    output=$(run_drill_static "$app" "$static_dir/$app.env" /dev/null 2>&1) || status=$?
    check "$app drill with nothing on stdin exits 64" "$status" 64
    contains "$app drill says the identity is missing" "$output" "identity"
    check "$app drill with nothing on stdin calls no docker" "$(cat "$calls/docker.log")" ""

    printf 'not an age identity\n' > "$shm/garbage.txt"
    clear_calls
    status=0
    output=$(run_drill_static "$app" "$static_dir/$app.env" "$shm/garbage.txt" 2>&1) || status=$?
    check "$app drill with a malformed identity exits 64" "$status" 64
    check "$app drill with a malformed identity calls no docker" "$(cat "$calls/docker.log")" ""
    check "$app drill with a malformed identity leaves the work root empty" "$(sudo -n ls -A "$drill_root")" ""

    local disk_root=$scratch/disk-root-$app
    mkdir -p "$disk_root"
    clear_calls
    status=0
    output=$(as_root bash "$drill_script" --env-file "$static_dir/$app.env" --env-file "$static_dir/secrets.env" \
      --deploy-config "$static_dir/$app.json" --release-env "$static_dir/$app-release.env" \
      --work-root "$disk_root" "$app" < "$shm/identity.txt" 2>&1) || status=$?
    check "$app drill refuses a work root that is not tmpfs" "$status" 64
    contains "$app drill says the work root must be tmpfs" "$output" "tmpfs"
    check "$app drill writes nothing into a disk work root" "$(sudo -n ls -A "$disk_root")" ""
    check "$app drill on a disk work root calls no docker" "$(cat "$calls/docker.log")" ""
  done

  clear_calls
  status=0
  output=$(as_root bash "$backup_script" --env-file "$static_dir/voke.env" --env-file "$static_dir/secrets.env" \
    --deploy-config "$static_dir/voke.json" --release-env "$static_dir/voke-release.env" \
    --backup-dir "$static_dir/backups-voke" keeper 2>&1) || status=$?
  check "app-backup.sh refuses an unknown app" "$status" 64
  contains "app-backup.sh names the unknown app" "$output" "keeper"
  check "app-backup.sh with an unknown app calls no docker" "$(cat "$calls/docker.log")" ""
  clear_calls
  status=0
  output=$(as_root bash "$drill_script" --env-file "$static_dir/voke.env" --env-file "$static_dir/secrets.env" \
    --deploy-config "$static_dir/voke.json" --release-env "$static_dir/voke-release.env" \
    --work-root "$drill_root" keeper < "$shm/identity.txt" 2>&1) || status=$?
  check "app-drill.sh refuses an unknown app" "$status" 64
  contains "app-drill.sh names the unknown app" "$output" "keeper"
  check "app-drill.sh with an unknown app calls no docker" "$(cat "$calls/docker.log")" ""

  echo "== static: module (nix eval)"
  nix_suite
}

nix_suite() {
  local result
  result=$(T15_REPO="path:$repo" T15_RECIPIENT="$recipient" T15_PQ="$pq_recipient" \
    nix eval --impure --json --expr '
let
  flake = builtins.getFlake (builtins.getEnv "T15_REPO");
  lib = flake.inputs.nixpkgs.lib;
  recipient = builtins.getEnv "T15_RECIPIENT";
  pq = builtins.getEnv "T15_PQ";
  testModule = flake.outPath + "/secrets/test-module.nix";
  base = flake.nixosConfigurations.homelab.extendModules { modules = [ testModule ]; };
  settings = {
    voke = {
      enable = true;
      endpoint = "https://s3.ca-west-1.amazonaws.com";
      bucket = "voke-backups-cw1";
      region = "ca-west-1";
      inherit recipient;
    };
    coop = {
      enable = true;
      endpoint = "https://s3.ca-east-006.backblazeb2.com";
      bucket = "coop-backups-fixture";
      region = "ca-east-006";
      inherit recipient;
    };
  };
  enabled = base.extendModules { modules = [ { homelab.appBackups = settings; } ]; };
  withVoke = override: base.extendModules { modules = [ { homelab.appBackups.voke = override; } ]; };
  missingBucket = withVoke (builtins.removeAttrs settings.voke [ "bucket" ]);
  missingRecipient = withVoke (builtins.removeAttrs settings.voke [ "recipient" ]);
  pqRecipient = withVoke (settings.voke // { recipient = pq; });

  cfg = enabled.config;
  baseCfg = base.config;
  listOf = value: if builtins.isList value then value else lib.splitString " " (toString value);
  safe = value: let r = builtins.tryEval (builtins.deepSeq value value); in if r.success then r.value else false;
  evaluates = value: (builtins.tryEval (builtins.deepSeq value true)).success;
  backupUnitsOf = config: app: builtins.deepSeq [
    config.systemd.services."${app}-backup".serviceConfig.ExecStart or (throw "no ${app}-backup service")
    config.environment.etc."app-backups/${app}.env".text or (throw "no app-backups/${app}.env")
  ] true;

  appChecks = app: onCalendar:
    let
      service = cfg.systemd.services."${app}-backup" or { };
      timer = cfg.systemd.timers."${app}-backup" or { };
      execStart = toString (service.serviceConfig.ExecStart or "");
      envText = cfg.environment.etc."app-backups/${app}.env".text or "";
      upper = lib.toUpper app;
      template = cfg.homelab.secrets.templates."app-backups.env" or "/no/app-backups/template";
      rules = cfg.systemd.tmpfiles.rules;
    in {
      "${app}TimerSchedule" = (timer.timerConfig.OnCalendar or null) == onCalendar;
      "${app}TimerPersistent" = (timer.timerConfig.Persistent or null) == true;
      "${app}TimerWanted" = builtins.elem "timers.target" (timer.wantedBy or [ ]);
      "${app}ServiceOneshot" = (service.serviceConfig.Type or null) == "oneshot";
      "${app}RequiresMounts" = lib.all (path: builtins.elem path (listOf (service.unitConfig.RequiresMountsFor or [ ]))) [ "/var/lib/${app}" "/data" ];
      "${app}AssertsVolumeMounted" = builtins.elem "/var/lib/${app}" (listOf (service.unitConfig.AssertPathIsMountPoint or [ ]));
      "${app}AfterCompose" = builtins.elem "${app}-compose.service" (service.after or [ ]);
      "${app}RequiresCompose" = builtins.elem "${app}-compose.service" (service.requires or [ ]);
      "${app}Nice" = (service.serviceConfig.Nice or null) == 10;
      "${app}IdleIo" = (service.serviceConfig.IOSchedulingClass or null) == "idle";
      "${app}Tmpdir" = (service.environment.TMPDIR or null) == "/var/lib/${app}/tmp";
      "${app}ExecSettings" = lib.hasInfix "/etc/app-backups/${app}.env" execStart;
      "${app}ExecSecrets" = lib.hasInfix template execStart;
      "${app}ExecDeployConfig" = lib.hasInfix "/etc/homelab-deploy/${app}.json" execStart;
      "${app}ExecReleaseEnv" = lib.hasInfix "/var/lib/homelab-deploy/${app}/release.env" execStart;
      "${app}ExecBackupDir" = lib.hasInfix "/data/app-backups/${app}" execStart;
      "${app}ExecApp" = lib.hasSuffix " ${app}" execStart;
      "${app}EnvEndpoint" = lib.hasInfix "${upper}_BACKUP_S3_ENDPOINT=${settings.${app}.endpoint}\n" envText;
      "${app}EnvBucket" = lib.hasInfix "${upper}_BACKUP_S3_BUCKET=${settings.${app}.bucket}\n" envText;
      "${app}EnvRegion" = lib.hasInfix "${upper}_BACKUP_S3_REGION=${settings.${app}.region}\n" envText;
      "${app}EnvRecipient" = lib.hasInfix "${upper}_BACKUP_AGE_RECIPIENT=${recipient}\n" envText;
      "${app}EnvHasNoSecrets" = !(lib.hasInfix "SECRET" envText) && !(lib.hasInfix "HC_PING" envText);
      "${app}LocalDir0700" = lib.any (rule: lib.hasPrefix "d /data/app-backups/${app} 0700 root root" rule) rules;
    };

  resticPaths = name: baseCfg.services.restic.backups.${name}.paths or [ ];
  resticMounts = name: listOf (baseCfg.systemd.services."restic-backups-${name}".unitConfig.RequiresMountsFor or [ ]);
  excludesText = builtins.readFile (flake.outPath + "/modules/backup-excludes.txt");
  packageNames = map (pkg: pkg.name or "") cfg.environment.systemPackages;
  basePackageNames = map (pkg: pkg.name or "") baseCfg.environment.systemPackages;

  checks = appChecks "voke" "*-*-* 03:30 America/Edmonton" // appChecks "coop" "*-*-* 03:45 America/Edmonton" // {
    defaultOffNoTimers = !(baseCfg.systemd.timers ? voke-backup) && !(baseCfg.systemd.timers ? coop-backup);
    defaultOffNoServices = !(baseCfg.systemd.services ? voke-backup) && !(baseCfg.systemd.services ? coop-backup);
    defaultOffNoDrill = !(builtins.elem "app-drill" basePackageNames);
    enableFlagIsFalseByDefault = (baseCfg.homelab.appBackups.voke.enable or null) == false && (baseCfg.homelab.appBackups.coop.enable or null) == false;
    drillOnPath = builtins.elem "app-drill" packageNames;
    drillRunRoot = lib.any (rule: lib.hasPrefix "d /run/app-drill 0700 root root" rule) cfg.systemd.tmpfiles.rules;
    noDrillTimers = !(cfg.systemd.timers ? voke-drill) && !(cfg.systemd.timers ? coop-drill);
    enabledEvaluates = evaluates (backupUnitsOf cfg "voke") && evaluates (backupUnitsOf cfg "coop");
    missingBucketFailsEval = evaluates (backupUnitsOf cfg "voke") && !(evaluates (backupUnitsOf missingBucket.config "voke"));
    missingRecipientFailsEval = evaluates (backupUnitsOf cfg "voke") && !(evaluates (backupUnitsOf missingRecipient.config "voke"));
    pqRecipientFailsEval = evaluates (backupUnitsOf cfg "voke") && !(evaluates (backupUnitsOf pqRecipient.config "voke"));
    resticDisk1Releases = builtins.elem "/srv/coop/releases" (resticPaths "disk1");
    resticDisk2Releases = builtins.elem "/srv/coop/releases" (resticPaths "disk2");
    resticNoData = !(lib.any (path: path == "/data" || lib.hasPrefix "/data/" path) (resticPaths "disk1" ++ resticPaths "disk2"));
    resticDisk1AppMounts = lib.all (path: builtins.elem path (resticMounts "disk1")) [ "/var/lib/voke" "/var/lib/coop" ];
    resticDisk2AppMounts = lib.all (path: builtins.elem path (resticMounts "disk2")) [ "/var/lib/voke" "/var/lib/coop" ];
    resticExcludesPartials = builtins.elem "/srv/coop/releases/install/.partial-*" (lib.splitString "\n" excludesText);
    hostStillBuilds = evaluates cfg.system.build.toplevel.drvPath;
  };
in
lib.mapAttrs (_: value: safe value) checks // {
  drillPackage = safe (lib.findFirst (pkg: (pkg.name or "") == "app-drill") { drvPath = ""; } cfg.environment.systemPackages).drvPath;
}' 2>"$scratch/nix-eval.err") || { fail "nix eval of the app-backups expectations failed: $(tail -n 5 "$scratch/nix-eval.err")"; return; }

  local name
  while IFS= read -r name; do
    check "module: $name" "$(jq -r --arg n "$name" '.[$n]' <<<"$result")" true
  done < <(jq -r 'to_entries[] | select(.key != "drillPackage") | .key' <<<"$result")

  local drill_package
  drill_package=$(jq -r '.drillPackage' <<<"$result")
  if [ "$drill_package" != false ] && [ -n "$drill_package" ]; then
    local built
    built=$(nix build --no-link --print-out-paths "$drill_package^out" 2>/dev/null || true)
    expect_true "module: the app-drill on PATH works under /run/app-drill" \
      '[ -n "$built" ] && grep -rq "/run/app-drill" "$built/bin/"'
    expect_true "module: the app-drill on PATH reads the backup settings" \
      '[ -n "$built" ] && grep -rq "/etc/app-backups" "$built/bin/"'
  else
    fail "module: no app-drill package to inspect"
  fi

  if command -v systemd-analyze >/dev/null 2>&1; then
    expect_true "the Voke schedule parses" 'systemd-analyze calendar "*-*-* 03:30 America/Edmonton" >/dev/null 2>&1'
    expect_true "the Coop schedule parses" 'systemd-analyze calendar "*-*-* 03:45 America/Edmonton" >/dev/null 2>&1'
  fi
}

free_port() {
  python3 -c 'import socket; s = socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1]); s.close()'
}

until_ok() {
  local seconds=$1
  shift
  local deadline=$((SECONDS + seconds))
  until "$@" >/dev/null 2>&1; do
    [ "$SECONDS" -lt "$deadline" ] || return 1
    sleep 1
  done
}

minio_aws() {
  AWS_ACCESS_KEY_ID=$minio_user AWS_SECRET_ACCESS_KEY=$minio_password AWS_REQUEST_CHECKSUM_CALCULATION=when_required \
    AWS_RESPONSE_CHECKSUM_VALIDATION=when_required "$real_aws" --endpoint-url "$minio_endpoint" --region ca-west-1 "$@"
}

offsite_keys() {
  minio_aws s3api list-objects-v2 --bucket "$1" --query 'Contents[].Key' --output json 2>/dev/null | jq -r '.[]?' | LC_ALL=C sort
}

start_offsite() {
  need_tools minio python3
  minio_user=t15$(od -An -N6 -tx1 /dev/urandom | tr -d ' \n')
  minio_password=$(od -An -N24 -tx1 /dev/urandom | tr -d ' \n')
  local port console
  port=$(free_port)
  console=$(free_port)
  mkdir -p "$scratch/minio"
  MINIO_ROOT_USER=$minio_user MINIO_ROOT_PASSWORD=$minio_password MINIO_BROWSER=off \
    minio server "$scratch/minio" --address "127.0.0.1:$port" --console-address "127.0.0.1:$console" \
    > "$scratch/minio.log" 2>&1 &
  cleanups+=("kill $!")
  minio_endpoint=http://127.0.0.1:$port
  until_ok 60 "$real_curl" -fsS "$minio_endpoint/minio/health/live" || { echo "setup: MinIO did not start" >&2; tail "$scratch/minio.log" >&2; exit 2; }
  voke_bucket=voke-backups-$run_id
  coop_bucket=coop-backups-$run_id
  minio_aws s3api create-bucket --bucket "$voke_bucket" >/dev/null
  minio_aws s3api create-bucket --bucket "$coop_bucket" >/dev/null
  printf 'probe' > "$scratch/probe"
  minio_aws s3 cp "$scratch/probe" "s3://$voke_bucket/probe" --only-show-errors
  minio_aws s3 rm "s3://$voke_bucket/probe" --only-show-errors
}

start_healthchecks_stub() {
  local port
  port=$(free_port)
  hc_log=$scratch/hc.log
  : > "$hc_log"
  cat > "$scratch/hc.py" <<'PY'
import http.server, sys
log = sys.argv[2]
class Handler(http.server.BaseHTTPRequestHandler):
    def record(self):
        length = int(self.headers.get("Content-Length") or 0)
        if length:
            self.rfile.read(length)
        with open(log, "a") as handle:
            handle.write(self.path + "\n")
        self.send_response(200)
        self.end_headers()
        self.wfile.write(b"OK")
    do_GET = record
    do_POST = record
    do_HEAD = record
    def log_message(self, *args):
        pass
http.server.ThreadingHTTPServer(("127.0.0.1", int(sys.argv[1])), Handler).serve_forever()
PY
  python3 "$scratch/hc.py" "$port" "$hc_log" &
  cleanups+=("kill $!")
  hc_base=http://127.0.0.1:$port
  until_ok 20 "$real_curl" -fsS "$hc_base/ready" || { echo "setup: healthchecks stub did not start" >&2; exit 2; }
  : > "$hc_log"
}

hc_paths() { sed 's/?.*//' "$hc_log" | grep "^/$1" || true; }
clear_hc() { : > "$hc_log"; }

fixture_trust_anchor=arn:aws:rolesanywhere:ca-west-1:000000000000:trust-anchor/11111111-1111-1111-1111-111111111111
fixture_profile=arn:aws:rolesanywhere:ca-west-1:000000000000:profile/22222222-2222-2222-2222-222222222222
fixture_role=arn:aws:iam::000000000000:role/voke-backup-fixture
canary_account=33333333-3333-4333-8333-333333333333

build_fixture_images() {
  local age_bin
  age_bin=$(readlink -f "$(command -v age)")
  fixture_age=$age_bin
  local context=$scratch/images/voke
  mkdir -p "$context"
  cat > "$context/entry" <<'ENTRY'
#!/bin/sh
set -eu
log() { printf '%s\n' "$*" >> /calls/voke-backup.log; }
require() {
  for name in "$@"; do
    eval "value=\${$name-}"
    [ -n "$value" ] || { echo "fixture voke-backup: $name must be set" >&2; exit 78; }
  done
}
case "${1-}" in
  backup)
    require BACKUP_TARGET BACKUP_DIRECTORY AGE_RECIPIENT DATABASE_DIRECT_URL
    [ "$BACKUP_TARGET" = directory ] || { echo "fixture voke-backup: only the directory target is rehearsed" >&2; exit 78; }
    case "$AGE_RECIPIENT" in age1pq1*) echo "fixture voke-backup: post-quantum recipient" >&2; exit 78 ;; esac
    [ -f /scenario/backup-fails ] && { echo "fixture voke-backup: pg_dump failed (scenario)" >&2; exit 1; }
    key="voke-$(date -u +%Y-%m-%dT%H:%M:%S.000Z).dump.age"
    pg_dump --format=custom --no-owner --no-privileges --dbname="$DATABASE_DIRECT_URL" |
      "$FIXTURE_AGE" --encrypt --recipient "$AGE_RECIPIENT" > "$BACKUP_DIRECTORY/$key.partial"
    mv "$BACKUP_DIRECTORY/$key.partial" "$BACKUP_DIRECTORY/$key"
    log "backup $key uid=$(id -u)"
    ;;
  drill)
    require BACKUP_TARGET BACKUP_DIRECTORY AGE_IDENTITY_FILE DRILL_ADMIN_URL CANARY_ACCOUNT_ID DATABASE_DIRECT_URL
    [ "$BACKUP_TARGET" = directory ] || { echo "fixture voke-backup: only the directory target is rehearsed" >&2; exit 78; }
    log "drill started uid=$(id -u)"
    [ -f /scenario/drill-sleeps ] && sleep 600
    [ -r "$AGE_IDENTITY_FILE" ] || { echo "fixture voke-backup: cannot read AGE_IDENTITY_FILE" >&2; exit 1; }
    newest=$(ls "$BACKUP_DIRECTORY" | grep '^voke-.*\.dump\.age$' | LC_ALL=C sort | tail -n 1)
    [ -n "$newest" ] || { echo "fixture voke-backup: no backup in $BACKUP_DIRECTORY" >&2; exit 1; }
    scratch_db="fixture_canary_$(od -An -N4 -tx1 /dev/urandom | tr -d ' \n')"
    psql -X -q -v ON_ERROR_STOP=1 "$DRILL_ADMIN_URL" -c "CREATE DATABASE $scratch_db" >&2
    restore_url=$(printf '%s' "$DRILL_ADMIN_URL" | sed "s|/[^/?]*\$|/$scratch_db|; s|/[^/?]*?|/$scratch_db?|")
    "$FIXTURE_AGE" --decrypt --identity "$AGE_IDENTITY_FILE" "$BACKUP_DIRECTORY/$newest" |
      pg_restore --no-owner --no-privileges --exit-on-error --dbname="$restore_url"
    wrapped=$(psql -X -At -v ON_ERROR_STOP=1 "$restore_url" -c "SELECT wrapped FROM backup_canary WHERE account_id = '$CANARY_ACCOUNT_ID'")
    [ ! -f /scenario/canary-fails ] || { echo "fixture voke-backup: KMS refused to unwrap the canary data key (fake-KMS scenario)" >&2; exit 1; }
    [ "$wrapped" = "fake-kms:$CANARY_ACCOUNT_ID" ] || { echo "fixture voke-backup: canary unwrap failed (fake KMS)" >&2; exit 1; }
    log "drill ok $newest"
    ;;
  *) echo "fixture voke-backup: unknown command ${1-}" >&2; exit 64 ;;
esac
ENTRY
  cat > "$context/aws_signing_helper" <<HELPER
#!/bin/sh
set -eu
[ "\${1-}" = credential-process ] || { echo "fixture signing helper: only credential-process" >&2; exit 2; }
shift
certificate= private_key= anchor= profile= role=
while [ \$# -gt 0 ]; do
  case \$1 in
    --certificate) certificate=\$2; shift 2 ;;
    --private-key) private_key=\$2; shift 2 ;;
    --trust-anchor-arn) anchor=\$2; shift 2 ;;
    --profile-arn) profile=\$2; shift 2 ;;
    --role-arn) role=\$2; shift 2 ;;
    *) shift ;;
  esac
done
grep -q "BEGIN CERTIFICATE" "\$certificate" || { echo "fixture signing helper: no leaf certificate at \$certificate" >&2; exit 1; }
grep -q "fixture leaf key" "\$private_key" || { echo "fixture signing helper: no leaf key at \$private_key" >&2; exit 1; }
[ "\$anchor" = "$fixture_trust_anchor" ] || { echo "fixture signing helper: wrong trust anchor" >&2; exit 1; }
[ "\$profile" = "$fixture_profile" ] || { echo "fixture signing helper: wrong profile" >&2; exit 1; }
[ "\$role" = "$fixture_role" ] || { echo "fixture signing helper: wrong role" >&2; exit 1; }
printf '{"Version":1,"AccessKeyId":"%s","SecretAccessKey":"%s","Expiration":"%s"}\n' \
  "$minio_user" "$minio_password" "\$(date -u -d '+1 hour' +%Y-%m-%dT%H:%M:%SZ)"
HELPER
  cat > "$context/Dockerfile" <<DOCKERFILE
FROM $postgres_image
COPY --chmod=0755 entry /usr/local/bin/fixture-voke-backup
COPY --chmod=0755 aws_signing_helper /usr/local/bin/aws_signing_helper
ENTRYPOINT ["/usr/local/bin/fixture-voke-backup"]
DOCKERFILE
  voke_backup_image=homelab/voke-backup:$run_id
  "$real_docker" build -q -t "$voke_backup_image" "$context" >/dev/null
  cleanups+=("'$real_docker' rmi -f '$voke_backup_image'")

  context=$scratch/images/coop
  mkdir -p "$context"
  cat > "$context/entry" <<'ENTRY'
#!/bin/sh
set -eu
fail() { printf 'coop-migrator: %s\n' "$1" >&2; exit 1; }
[ "$#" -eq 2 ] && [ "$1" = dump ] || { printf 'usage: restore.sh restore|verify|dump <target-uri>\n' >&2; exit 64; }
target=$2
for name in COOP_DATABASE_URL TMPDIR COOP_DUMP_AGE_RECIPIENT; do
  eval "value=\${$name-}"
  [ -n "$value" ] || fail "$name must be set"
done
case "$COOP_DUMP_AGE_RECIPIENT" in age1pq1*) fail "COOP_DUMP_AGE_RECIPIENT must be an X25519 age1 recipient" ;; age1*) ;; *) fail "COOP_DUMP_AGE_RECIPIENT must be an X25519 age1 recipient" ;; esac
case "$target" in file:///?*) ;; *) fail "the dump target must be an s3:// or file:/// URI" ;; esac
[ ! -f /scenario/backup-fails ] || fail "pg_dump failed (scenario)"
destination=${target#file://}
work=$(mktemp -d "$TMPDIR/coop-migrator.XXXXXX")
trap 'rm -rf "$work"' EXIT
pg_dump -Fc --no-owner --no-privileges -f "$work/coop.dump" -d "$COOP_DATABASE_URL" >&2
"$FIXTURE_AGE" -r "$COOP_DUMP_AGE_RECIPIENT" -o "$work/coop.dump.age" "$work/coop.dump"
rm -f "$work/coop.dump"
digest=$(sha256sum "$work/coop.dump.age" | cut -d ' ' -f 1)
size=$(wc -c < "$work/coop.dump.age" | tr -d ' ')
printf '{"ok":true}\n' > "$work/verify.json"
printf '%s  %s\n' "$digest" "${destination##*/}" > "$work/sha256"
cp "$work/coop.dump.age" "$destination.partial" && mv "$destination.partial" "$destination"
cp "$work/verify.json" "$destination.verify.json.partial" && mv "$destination.verify.json.partial" "$destination.verify.json"
cp "$work/sha256" "$destination.sha256.partial" && mv "$destination.sha256.partial" "$destination.sha256"
printf 'dump %s uid=%s\n' "${destination##*/}" "$(id -u)" >> /calls/coop-migrator.log
printf '{"target":"%s","sha256":"%s","size":%s}\n' "$target" "$digest" "$size"
ENTRY
  cat > "$context/Dockerfile" <<DOCKERFILE
FROM $postgres_image
COPY --chmod=0755 entry /usr/local/bin/restore.sh
ENTRYPOINT ["/usr/local/bin/restore.sh"]
DOCKERFILE
  coop_migrator_image=homelab/coop-migrator:$run_id
  "$real_docker" build -q -t "$coop_migrator_image" "$context" >/dev/null
  cleanups+=("'$real_docker' rmi -f '$coop_migrator_image'")
}

make_fixture_projects() {
  local password
  password=$(od -An -N16 -tx1 /dev/urandom | tr -d ' \n')
  fixture_calls=$scratch/fixture-calls
  fixture_scenario=$scratch/fixture-scenario
  mkdir -p "$fixture_calls" "$fixture_scenario" "$scratch/certs"
  chmod 0777 "$fixture_calls"
  printf -- '-----BEGIN CERTIFICATE-----\nfixture leaf certificate\n-----END CERTIFICATE-----\n' > "$scratch/certs/leaf.pem"
  printf 'fixture leaf key\n' > "$scratch/certs/leaf.key"
  chmod 0644 "$scratch/certs/leaf.pem" "$scratch/certs/leaf.key"

  voke_dir=$scratch/projects/voke
  voke_project=$run_id-voke
  mkdir -p "$voke_dir"
  cat > "$voke_dir/compose.yaml" <<'YAML'
services:
  postgres:
    image: ${FIXTURE_POSTGRES_IMAGE:?}
    environment:
      POSTGRES_HOST_AUTH_METHOD: scram-sha-256
      POSTGRES_INITDB_ARGS: --auth-host=scram-sha-256 --auth-local=scram-sha-256
      POSTGRES_USER: ${VOKE_DB_ADMIN_USER:?}
      POSTGRES_PASSWORD: ${VOKE_DB_ADMIN_PASSWORD:?}
      POSTGRES_DB: ${VOKE_DATABASE_NAME:?}
    tmpfs: [/var/lib/postgresql]
    networks: [db]
    healthcheck:
      test: [CMD, pg_isready, -h, 127.0.0.1, -U, "${VOKE_DB_ADMIN_USER:?}", -d, "${VOKE_DATABASE_NAME:?}"]
      interval: 2s
      timeout: 5s
      retries: 30
  backup:
    image: ${VOKE_BACKUP_IMAGE:?}
    profiles: [run]
    user: "65532:65532"
    environment:
      DATABASE_DIRECT_URL: ${DATABASE_DIRECT_URL:?}
      CANARY_ACCOUNT_ID: ${CANARY_ACCOUNT_ID:?}
      VOKE_AWS_ENDPOINT_KIND: roles-anywhere
      VOKE_ROLES_ANYWHERE_TRUST_ANCHOR_ARN: ${VOKE_ROLES_ANYWHERE_TRUST_ANCHOR_ARN:?}
      VOKE_ROLES_ANYWHERE_PROFILE_ARN: ${VOKE_ROLES_ANYWHERE_PROFILE_ARN:?}
      VOKE_ROLES_ANYWHERE_ROLE_ARN: ${VOKE_ROLES_ANYWHERE_ROLE_ARN:?}
      VOKE_ROLES_ANYWHERE_CERTIFICATE_PATH: ${VOKE_ROLES_ANYWHERE_CERTIFICATE_PATH:?}
      VOKE_ROLES_ANYWHERE_PRIVATE_KEY_PATH: ${VOKE_ROLES_ANYWHERE_PRIVATE_KEY_PATH:?}
      VOKE_AWS_SIGNING_HELPER_PATH: ${VOKE_AWS_SIGNING_HELPER_PATH:?}
      FIXTURE_AGE: ${FIXTURE_AGE:?}
    volumes:
      - { type: bind, source: /nix/store, target: /nix/store, read_only: true }
      - { type: bind, source: "${FIXTURE_CERTS:?}/leaf.pem", target: "${VOKE_ROLES_ANYWHERE_CERTIFICATE_PATH:?}", read_only: true }
      - { type: bind, source: "${FIXTURE_CERTS:?}/leaf.key", target: "${VOKE_ROLES_ANYWHERE_PRIVATE_KEY_PATH:?}", read_only: true }
      - { type: bind, source: "${FIXTURE_CALLS:?}", target: /calls }
      - { type: bind, source: "${FIXTURE_SCENARIO:?}", target: /scenario, read_only: true }
    networks: [db, app]
    restart: "no"
networks:
  db:
    internal: true
  app: {}
YAML
  cat > "$voke_dir/fixture.env" <<ENV
FIXTURE_POSTGRES_IMAGE=$postgres_image
VOKE_DB_ADMIN_USER=postgres
VOKE_DB_ADMIN_PASSWORD=$password
VOKE_DATABASE_NAME=voke
DATABASE_DIRECT_URL=$(printf 'postgresql://%s:%s@%s:5432/%s' postgres "$password" postgres voke)
CANARY_ACCOUNT_ID=$canary_account
VOKE_ROLES_ANYWHERE_TRUST_ANCHOR_ARN=$fixture_trust_anchor
VOKE_ROLES_ANYWHERE_PROFILE_ARN=$fixture_profile
VOKE_ROLES_ANYWHERE_ROLE_ARN=$fixture_role
VOKE_ROLES_ANYWHERE_CERTIFICATE_PATH=/run/voke/roles-anywhere/leaf.pem
VOKE_ROLES_ANYWHERE_PRIVATE_KEY_PATH=/run/voke/roles-anywhere/leaf.key
VOKE_AWS_SIGNING_HELPER_PATH=/usr/local/bin/aws_signing_helper
FIXTURE_AGE=$fixture_age
FIXTURE_CERTS=$scratch/certs
FIXTURE_CALLS=$fixture_calls
FIXTURE_SCENARIO=$fixture_scenario
ENV
  printf 'VOKE_BACKUP_IMAGE=%s\nRELEASE_SHA=%s\n' "$voke_backup_image" "$(printf '%040d' 0)" > "$voke_dir/release.env"
  jq -n --arg dir "$voke_dir" --arg project "$voke_project" --arg docker docker '{
    app: "voke", unit: "voke-compose.service",
    composeArgv: [$docker, "compose", "-p", $project, "--project-directory", $dir, "-f", ($dir + "/compose.yaml"), "--env-file", ($dir + "/fixture.env")]
  }' > "$voke_dir/deploy.json"

  coop_dir=$scratch/projects/coop
  coop_project=$run_id-coop
  mkdir -p "$coop_dir"
  cat > "$coop_dir/compose.yaml" <<'YAML'
services:
  postgres:
    image: ${FIXTURE_POSTGRES_IMAGE:?}
    environment:
      POSTGRES_DB: coop
      POSTGRES_USER: coop
      POSTGRES_PASSWORD: ${POSTGRES_PASSWORD:?}
    tmpfs: [/var/lib/postgresql]
    networks: [coop]
    healthcheck:
      test: [CMD, pg_isready, -U, coop, -d, coop]
      interval: 2s
      timeout: 5s
      retries: 30
  migrator:
    image: ${COOP_MIGRATOR_IMAGE:?}
    profiles: [ops]
    restart: "no"
    user: "1000"
    read_only: true
    tmpfs: ["/run/coop:uid=1000,gid=1000,mode=0700"]
    environment:
      COOP_DATABASE_HOST: postgres
      COOP_DATABASE_ADMIN_USER: coop
      COOP_DATABASE_URL: ${COOP_DATABASE_URL:?}
      COOP_DATABASE_ADMIN_PASSWORD: ${POSTGRES_PASSWORD:?}
      FIXTURE_AGE: ${FIXTURE_AGE:?}
    volumes:
      - { type: bind, source: /nix/store, target: /nix/store, read_only: true }
      - { type: bind, source: "${FIXTURE_CALLS:?}", target: /calls }
      - { type: bind, source: "${FIXTURE_SCENARIO:?}", target: /scenario, read_only: true }
    networks: [coop]
    depends_on:
      postgres: { condition: service_healthy }
networks:
  coop:
    name: ${FIXTURE_COOP_NETWORK:?}
YAML
  cat > "$coop_dir/fixture.env" <<ENV
FIXTURE_POSTGRES_IMAGE=$postgres_image
POSTGRES_PASSWORD=$password
COOP_DATABASE_URL=$(printf 'postgresql://%s:%s@%s:5432/%s' coop "$password" postgres coop)
FIXTURE_AGE=$fixture_age
FIXTURE_CALLS=$fixture_calls
FIXTURE_SCENARIO=$fixture_scenario
FIXTURE_COOP_NETWORK=${coop_project}_coop
ENV
  printf 'COOP_MIGRATOR_IMAGE=%s\nRELEASE_SHA=%s\n' "$coop_migrator_image" "$(printf '%040d' 0)" > "$coop_dir/release.env"
  jq -n --arg dir "$coop_dir" --arg project "$coop_project" --arg docker docker '{
    app: "coop", unit: "coop-compose.service",
    composeArgv: [$docker, "compose", "-p", $project, "--project-directory", $dir, "-f", ($dir + "/compose.yaml"), "--env-file", ($dir + "/fixture.env")]
  }' > "$coop_dir/deploy.json"
}

fixture_compose() {
  local app=$1
  shift
  local dir project
  if [ "$app" = voke ]; then dir=$voke_dir project=$voke_project; else dir=$coop_dir project=$coop_project; fi
  "$real_docker" compose -p "$project" --project-directory "$dir" -f "$dir/compose.yaml" --env-file "$dir/fixture.env" \
    --env-file "$dir/release.env" "$@"
}

fixture_sql() {
  local app=$1 sql=$2
  if [ "$app" = voke ]; then
    fixture_compose voke exec -T postgres sh -c 'PGPASSWORD=$POSTGRES_PASSWORD exec psql -X -q -At -v ON_ERROR_STOP=1 -U "$POSTGRES_USER" -d "$POSTGRES_DB"' <<<"$sql"
  else
    fixture_compose coop exec -T postgres sh -c 'PGPASSWORD=$POSTGRES_PASSWORD exec psql -X -q -At -v ON_ERROR_STOP=1 -U "$POSTGRES_USER" -d "$POSTGRES_DB"' <<<"$sql"
  fi
}

start_fixture_projects() {
  cleanups+=("fixture_compose voke --profile '*' down -v --remove-orphans")
  cleanups+=("fixture_compose coop --profile '*' down -v --remove-orphans")
  fixture_compose voke up -d --wait postgres >/dev/null 2>&1 || { echo "setup: fixture voke postgres did not start" >&2; exit 2; }
  fixture_compose coop up -d --wait postgres >/dev/null 2>&1 || { echo "setup: fixture coop postgres did not start" >&2; exit 2; }
  fixture_sql voke "
CREATE SCHEMA audit;
CREATE TABLE accounts (id int PRIMARY KEY, name text NOT NULL);
INSERT INTO accounts SELECT g, 'account ' || g FROM generate_series(1, 5) g;
CREATE TABLE backup_canary (account_id uuid PRIMARY KEY, wrapped text NOT NULL);
INSERT INTO backup_canary VALUES ('$canary_account', 'fake-kms:$canary_account');
CREATE TABLE audit.events (id bigint PRIMARY KEY, kind text NOT NULL);
INSERT INTO audit.events SELECT g, 'event' FROM generate_series(1, 12) g;
CREATE TABLE empty_table (id int PRIMARY KEY);
" >/dev/null
  fixture_sql coop "
CREATE TABLE pools (id int PRIMARY KEY, name text NOT NULL);
INSERT INTO pools SELECT g, 'pool ' || g FROM generate_series(1, 3) g;
CREATE TABLE hosts (id int PRIMARY KEY, pool_id int NOT NULL REFERENCES pools(id));
INSERT INTO hosts SELECT g, 1 + g % 3 FROM generate_series(1, 4) g;
CREATE TABLE empty_table (id int PRIMARY KEY);
" >/dev/null
}

expected_voke_counts='{"audit.events":[12,12],"public.accounts":[5,5],"public.backup_canary":[1,1],"public.empty_table":[0,0]}'
expected_coop_counts='{"public.empty_table":[0,0],"public.hosts":[4,4],"public.pools":[3,3]}'

prepare_configs() {
  config_dir=$scratch/config
  mkdir -p "$config_dir"
  write_settings voke "$config_dir/voke.env" "$minio_endpoint" "$voke_bucket" ca-west-1
  write_settings coop "$config_dir/coop.env" "$minio_endpoint" "$coop_bucket" ca-west-1
  write_secrets "$config_dir/secrets.env" "$hc_base" "$minio_user" "$minio_password"
  backup_root=$scratch/local-backups
  mkdir -p "$backup_root/voke" "$backup_root/coop"
  sudo -n chown root:root "$backup_root/voke" "$backup_root/coop"
  sudo -n chmod 0700 "$backup_root/voke" "$backup_root/coop"
  T15_TMPDIR=$scratch/app-tmp
  mkdir -p "$T15_TMPDIR"
  drill_root=$(mktemp -d -p /dev/shm app-drill-rehearsal.XXXXXX)
  sudo -n chown root:root "$drill_root"
  sudo -n chmod 0700 "$drill_root"
  cleanups+=("sudo -n rm -rf '$drill_root'")
}

app_dir() { if [ "$1" = voke ]; then printf '%s' "$voke_dir"; else printf '%s' "$coop_dir"; fi; }

run_backup() {
  local app=$1 settings=${2-$config_dir/$1.env}
  as_root bash "$backup_script" --env-file "$settings" --env-file "$config_dir/secrets.env" \
    --deploy-config "$(app_dir "$app")/deploy.json" --release-env "$(app_dir "$app")/release.env" \
    --backup-dir "$backup_root/$app" "$app"
}

run_drill() {
  local app=$1 identity=${2-$shm/identity.txt}
  as_root bash "$drill_script" --env-file "$config_dir/$app.env" --env-file "$config_dir/secrets.env" \
    --deploy-config "$(app_dir "$app")/deploy.json" --release-env "$(app_dir "$app")/release.env" \
    --work-root "$drill_root" "$app" < "$identity"
}

local_dumps() { sudo -n ls -1 "$backup_root/$1" | grep -E "^$1-.*\\.dump\\.age\$" | LC_ALL=C sort || true; }
newest_offsite() { offsite_keys "$1" | grep -E '\.dump\.age$' | tail -n 1 || true; }
scratch_containers() { "$real_docker" ps -aq --filter "label=homelab.app-drill" | tr '\n' ' '; }
drill_root_contents() { sudo -n find "$drill_root" -mindepth 1 2>/dev/null | head -n 5; }
age_header() { head -c 21 "$1" | tr -d '\000'; }

decrypt_counts() {
  local file=$1
  age --decrypt --identity "$shm/identity.txt" "$file" 2>/dev/null | jq -cS . 2>/dev/null || true
}

assert_backup_landed() {
  local app=$1 bucket=$2 expected=$3 dumps newest_local newest_remote
  dumps=$(local_dumps "$app")
  newest_local=$(printf '%s\n' "$dumps" | tail -n 1)
  expect_true "$app backup wrote a dump into the local copy dir" '[ -n "$newest_local" ]'
  [ -n "$newest_local" ] || return 0
  expect_true "$app dump key is <app>-<UTC timestamp>.dump.age" '[[ $newest_local =~ ^$app-[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9:.]+Z\.dump\.age$ ]]'
  sudo -n cat "$backup_root/$app/$newest_local" > "$scratch/$app.local.dump.age"
  check "$app local dump starts with the age v1 header" "$(age_header "$scratch/$app.local.dump.age")" "age-encryption.org/v1"
  expect_true "$app local dump decrypts and is a pg custom archive" \
    'age --decrypt --identity "$shm/identity.txt" "$scratch/$app.local.dump.age" | head -c 5 | grep -q PGDMP'
  expect_true "$app local counts manifest sits beside the dump" 'sudo -n test -f "$backup_root/$app/$newest_local.counts.age"'
  sudo -n cat "$backup_root/$app/$newest_local.counts.age" > "$scratch/$app.local.counts.age" 2>/dev/null || : > "$scratch/$app.local.counts.age"
  check "$app local counts manifest starts with the age v1 header" "$(age_header "$scratch/$app.local.counts.age")" "age-encryption.org/v1"
  check "$app counts manifest holds every table's [min,max]" "$(decrypt_counts "$scratch/$app.local.counts.age")" "$expected"
  check "$app local copy dir is 0700" "$(sudo -n stat -c %a "$backup_root/$app")" 700
  check "$app local copy dir holds no .partial" "$(sudo -n find "$backup_root/$app" -name '*.partial*' | wc -l | tr -d ' ')" 0
  check "$app local copy dir holds only age files and the migrator's sidecars" \
    "$(sudo -n find "$backup_root/$app" -type f ! -name '*.age' ! -name '*.dump.age.verify.json' ! -name '*.dump.age.sha256' | wc -l | tr -d ' ')" 0
  newest_remote=$(newest_offsite "$bucket")
  check "$app off-site newest object is the same key" "$newest_remote" "$newest_local"
  minio_aws s3 cp "s3://$bucket/$newest_local" "$scratch/$app.remote.dump.age" --only-show-errors 2>/dev/null || : > "$scratch/$app.remote.dump.age"
  check "$app off-site object is the same bytes as the local copy" \
    "$(sha256sum < "$scratch/$app.remote.dump.age" | cut -d' ' -f1)" "$(sha256sum < "$scratch/$app.local.dump.age" | cut -d' ' -f1)"
  minio_aws s3 cp "s3://$bucket/$newest_local.counts.age" "$scratch/$app.remote.counts.age" --only-show-errors 2>/dev/null || : > "$scratch/$app.remote.counts.age"
  check "$app off-site counts manifest starts with the age v1 header" "$(age_header "$scratch/$app.remote.counts.age")" "age-encryption.org/v1"
  check "$app off-site counts manifest decrypts to the same counts" "$(decrypt_counts "$scratch/$app.remote.counts.age")" "$expected"
  check "$app healthcheck saw start then success" "$(hc_paths "$app-backup" | tr '\n' ' ')" "/$app-backup/start /$app-backup "
  local aws_lines
  aws_lines=$(grep -E " s3 cp | s3api put-object " "$calls/aws.log" || true)
  expect_true "$app uploads go through awscli with --endpoint-url and --region" \
    '[ -n "$aws_lines" ] && ! grep -v -- "--endpoint-url" <<<"$aws_lines" | grep -q . && ! grep -v -- "--region" <<<"$aws_lines" | grep -q .'
  expect_true "$app every aws call sets both checksum variables to when_required" \
    '[ -s "$calls/aws.log" ] && ! grep -v "^request=when_required response=when_required " "$calls/aws.log" | grep -q .'
  expect_true "$app upload is confirmed with head-object" 'grep -q " s3api head-object " "$calls/aws.log"'
  expect_true "$app uploads to MinIO do not ask for SSE-S3" '! grep -q -- "--sse" "$calls/aws.log"'
}

rehearsal_suite() {
  need_tools python3 minio
  [ -n "$real_docker" ] && [ -n "$real_aws" ] && [ -n "$real_curl" ] || { echo "rehearsal needs docker, aws and curl" >&2; exit 2; }
  "$real_docker" image inspect "$postgres_image" >/dev/null 2>&1 || "$real_docker" pull -q "$postgres_image" >/dev/null
  echo "== rehearsal: setup"
  start_offsite
  start_healthchecks_stub
  build_fixture_images
  make_fixture_projects
  start_fixture_projects
  prepare_configs
  local status output app before after

  echo "== rehearsal: nightly backup"
  for app in voke coop; do
    clear_calls
    clear_hc
    status=0
    output=$(run_backup "$app" 2>&1) || status=$?
    check "$app backup exits 0" "$status" 0
    [ "$status" = 0 ] || printf '%s\n' "$output" | tail -n 15
    local bucket expected
    if [ "$app" = voke ]; then bucket=$voke_bucket expected=$expected_voke_counts; else bucket=$coop_bucket expected=$expected_coop_counts; fi
    assert_backup_landed "$app" "$bucket" "$expected"
    expect_true "$app backup made exactly one dump" '[ "$(local_dumps "$app" | wc -l)" -eq 1 ]'
    check "$app backup left no scratch containers" "$(scratch_containers)" ""
    if [ "$app" = voke ]; then
      expect_true "voke backup went through compose run of the backup service" 'grep -q "compose .*-p $voke_project .* run .*backup backup" "$calls/docker.log"'
    else
      expect_true "coop backup went through compose run of the migrator service" 'grep -q "compose .*-p $coop_project .* run .*migrator dump file:///" "$calls/docker.log"'
    fi
  done
  expect_true "voke dump ran in the backup image as its own user" 'grep -qs "^backup voke-.* uid=65532$" "$fixture_calls/voke-backup.log"'
  expect_true "coop dump ran through the migrator's dump mode" 'grep -qs "^dump coop-.*\.dump\.age uid=1000$" "$fixture_calls/coop-migrator.log"'

  echo "== rehearsal: weekly drill"
  fixture_sql voke "INSERT INTO accounts VALUES (100, 'after the dump');" >/dev/null
  fixture_sql coop "INSERT INTO pools VALUES (100, 'after the dump');" >/dev/null
  for app in voke coop; do
    clear_calls
    clear_hc
    status=0
    output=$(run_drill "$app" 2>&1) || status=$?
    check "$app drill passes against the newest off-site object" "$status" 0
    [ "$status" = 0 ] || printf '%s\n' "$output" | tail -n 15
    check "$app drill pinged its healthcheck on success" "$(hc_paths "$app-drill" | grep -vx "/$app-drill/start" | tr '\n' ' ')" "/$app-drill "
    check "$app drill left the work root empty" "$(drill_root_contents)" ""
    check "$app drill left no scratch containers" "$(scratch_containers)" ""
    expect_true "$app drill fetched from the off-site bucket" 'grep -qE " s3 (cp|sync) s3://| s3api get-object " "$calls/aws.log"'
    expect_true "$app drill started a digest-pinned postgres 18.7 scratch server" \
      'grep -q "run .*postgres:18.7.*@sha256:" "$calls/docker.log" && grep -q "homelab.app-drill" "$calls/docker.log"'
    expect_true "$app drill never passes the identity on a command line" '! grep -q "AGE-SECRET-KEY" "$calls/docker.log" "$calls/aws.log" "$calls/curl.log"'
  done
  expect_true "voke drill ran the image's own drill for the KMS canary (fake-KMS seam)" 'grep -qs "^drill ok voke-" "$fixture_calls/voke-backup.log"'
  expect_true "voke drill ran the canary as the backup image's user" 'grep -qs "^drill started uid=65532$" "$fixture_calls/voke-backup.log"'

  echo "== rehearsal: drill failures are loud"
  touch "$fixture_scenario/canary-fails"
  clear_calls
  clear_hc
  status=0
  output=$(run_drill voke 2>&1) || status=$?
  rm -f "$fixture_scenario/canary-fails"
  expect_true "voke drill fails when the canary will not unwrap" '[ "$status" -ne 0 ]'
  contains "voke drill names the canary failure" "$output" "canary"
  expect_true "voke drill pings fail when the canary fails" 'hc_paths voke-drill | grep -qE "^/voke-drill/(fail|[1-9][0-9]*)$"'
  check "voke drill after a canary failure left the work root empty" "$(drill_root_contents)" ""
  check "voke drill after a canary failure left no scratch containers" "$(scratch_containers)" ""

  local newest manifest_key
  for app in voke coop; do
    local bucket
    if [ "$app" = voke ]; then bucket=$voke_bucket; else bucket=$coop_bucket; fi
    newest=$(newest_offsite "$bucket")
    if [ -z "$newest" ] || ! minio_aws s3 cp "s3://$bucket/$newest.counts.age" "$scratch/$app.good.counts.age" --only-show-errors 2>/dev/null; then
      fail "$app has no off-site dump and counts manifest to tamper with, so its count, table-set and corruption drills did not run"
      continue
    fi
    printf '{"public.%s":[99,99]}' "$([ "$app" = voke ] && echo accounts || echo pools)" > "$scratch/wrong.json"
    age --decrypt --identity "$shm/identity.txt" "$scratch/$app.good.counts.age" |
      jq -c --slurpfile wrong "$scratch/wrong.json" '. + $wrong[0]' |
      age --encrypt --recipient "$recipient" > "$scratch/$app.wrong.counts.age"
    minio_aws s3 cp "$scratch/$app.wrong.counts.age" "s3://$bucket/$newest.counts.age" --only-show-errors
    clear_hc
    status=0
    output=$(run_drill "$app" 2>&1) || status=$?
    expect_true "$app drill fails when a table count is outside the manifest range" '[ "$status" -ne 0 ]'
    contains "$app drill names the table whose count is off" "$output" "$([ "$app" = voke ] && echo accounts || echo pools)"
    expect_true "$app drill pings fail on a count mismatch" 'hc_paths "$app-drill" | grep -qE "^/$app-drill/(fail|[1-9][0-9]*)$"'

    age --decrypt --identity "$shm/identity.txt" "$scratch/$app.good.counts.age" |
      jq -c '. + {"public.ghost_table":[0,0]}' |
      age --encrypt --recipient "$recipient" > "$scratch/$app.ghost.counts.age"
    minio_aws s3 cp "$scratch/$app.ghost.counts.age" "s3://$bucket/$newest.counts.age" --only-show-errors
    status=0
    output=$(run_drill "$app" 2>&1) || status=$?
    expect_true "$app drill fails when the table set differs" '[ "$status" -ne 0 ]'
    contains "$app drill names the missing table" "$output" "ghost_table"
    minio_aws s3 cp "$scratch/$app.good.counts.age" "s3://$bucket/$newest.counts.age" --only-show-errors

    minio_aws s3 cp "s3://$bucket/$newest" "$scratch/$app.good.dump.age" --only-show-errors
    cp "$scratch/$app.good.dump.age" "$scratch/$app.corrupt.dump.age"
    local size offset byte
    size=$(wc -c < "$scratch/$app.corrupt.dump.age")
    offset=$((size / 2))
    byte=$(od -An -tu1 -j "$offset" -N1 "$scratch/$app.corrupt.dump.age" | tr -d ' ')
    printf "\\$(printf '%03o' $(((byte + 1) % 256)))" | dd of="$scratch/$app.corrupt.dump.age" bs=1 seek="$offset" conv=notrunc status=none
    minio_aws s3 cp "$scratch/$app.corrupt.dump.age" "s3://$bucket/$newest" --only-show-errors
    clear_hc
    status=0
    output=$(run_drill "$app" 2>&1) || status=$?
    expect_true "$app drill fails on a corrupted object" '[ "$status" -ne 0 ]'
    expect_true "$app drill names the failing stage for a corrupted object" 'grep -qiE "age|decrypt|restore" <<<"$output"'
    expect_true "$app drill pings fail on a corrupted object" 'hc_paths "$app-drill" | grep -qE "^/$app-drill/(fail|[1-9][0-9]*)$"'
    lacks "$app drill does not report success on a corrupted object" "$(hc_paths "$app-drill" | tr '\n' ' ')" "/$app-drill "
    check "$app drill after a corrupted object left the work root empty" "$(drill_root_contents)" ""
    check "$app drill after a corrupted object left no scratch containers" "$(scratch_containers)" ""
    minio_aws s3 cp "$scratch/$app.good.dump.age" "s3://$bucket/$newest" --only-show-errors
  done

  clear_hc
  status=0
  output=$(run_drill voke "$other_identity" 2>&1) || status=$?
  expect_true "voke drill fails with an identity that does not match the recipient" '[ "$status" -ne 0 ]'
  expect_true "voke drill pings fail for the wrong identity" 'hc_paths voke-drill | grep -qE "^/voke-drill/(fail|[1-9][0-9]*)$"'
  check "voke drill with the wrong identity left the work root empty" "$(drill_root_contents)" ""

  echo "== rehearsal: a terminated drill cleans up"
  touch "$fixture_scenario/drill-sleeps"
  local drills_before
  drills_before=$(grep -cs "^drill started" "$fixture_calls/voke-backup.log" || true)
  sudo -n env "PATH=$shims:$PATH" "T15_CALLS=$calls" "T15_REAL_DOCKER=$real_docker" "T15_REAL_AWS=$real_aws" \
    "T15_REAL_CURL=$real_curl" "TMPDIR=$T15_TMPDIR" bash "$drill_script" --env-file "$config_dir/voke.env" \
    --env-file "$config_dir/secrets.env" --deploy-config "$voke_dir/deploy.json" --release-env "$voke_dir/release.env" \
    --work-root "$drill_root" voke < "$shm/identity.txt" > "$scratch/term.out" 2>&1 &
  local drill_pid=$!
  drill_reached_canary() { [ "$(grep -cs "^drill started" "$fixture_calls/voke-backup.log" || true)" -gt "$drills_before" ]; }
  if until_ok 120 drill_reached_canary; then
    sudo -n kill -TERM "$drill_pid" 2>/dev/null || kill -TERM "$drill_pid"
    status=0
    timeout 90 tail --pid="$drill_pid" -f /dev/null || status=$?
    wait "$drill_pid" 2>/dev/null || true
    check "a terminated drill exits within 90 seconds" "$status" 0
    until_ok 30 test -z "$(scratch_containers | tr -d ' ')" || true
    check "a terminated drill left the work root empty" "$(drill_root_contents)" ""
    check "a terminated drill left no scratch containers" "$(scratch_containers)" ""
    check "a terminated drill left no backup-service container running" \
      "$("$real_docker" ps -q --filter "label=com.docker.compose.project=$voke_project" --filter "label=com.docker.compose.service=backup" | tr -d '\n')" ""
  else
    fail "the drill never reached the image's canary step, so it could not be terminated there"
    sudo -n kill -TERM "$drill_pid" 2>/dev/null || true
    wait "$drill_pid" 2>/dev/null || true
  fi
  rm -f "$fixture_scenario/drill-sleeps"

  echo "== rehearsal: no identity rests on disk"
  local leaks
  leaks=$(sudo -n grep -rlF "$identity_secret" "$backup_root" "$T15_TMPDIR" "$fixture_calls" "$drill_root" "$scratch/minio" /var/lib/voke/tmp /var/lib/coop/tmp /tmp 2>/dev/null || true)
  check "the age identity is not written anywhere on disk" "$leaks" ""

  echo "== rehearsal: retention keeps 7 local copies and deletes nothing off-site"
  local day
  for day in 1 2 3 4 5 6 7 8; do
    sudo -n sh -c "printf 'age-encryption.org/v1 old\n' > '$backup_root/voke/voke-2020-01-0${day}T00:00:00.000Z.dump.age' &&
      printf 'age-encryption.org/v1 old\n' > '$backup_root/voke/voke-2020-01-0${day}T00:00:00.000Z.dump.age.counts.age'"
  done
  before=$(offsite_keys "$voke_bucket" | wc -l)
  clear_calls
  clear_hc
  status=0
  run_backup voke >/dev/null 2>&1 || status=$?
  check "voke backup with older copies present exits 0" "$status" 0
  check "the local dir keeps exactly 7 dumps" "$(local_dumps voke | wc -l | tr -d ' ')" 7
  expect_true "retention keeps the newest dump" 'local_dumps voke | tail -n 1 | grep -qv "^voke-2020-"'
  expect_true "retention drops the oldest dumps first" '! local_dumps voke | grep -q "^voke-2020-01-0[1-3]T"'
  check "retention drops each pruned dump's counts manifest with it" \
    "$(sudo -n ls -1 "$backup_root/voke" | grep -c '\.counts\.age$' || true)" 7
  after=$(offsite_keys "$voke_bucket" | wc -l)
  check "off-site gains the dump and its manifest and loses nothing" "$after" "$((before + 2))"
  expect_true "the backup never deletes off-site" '! grep -qE " s3 rm | s3api delete-object" "$calls/aws.log"'

  echo "== rehearsal: a failed backup is loud"
  touch "$fixture_scenario/backup-fails"
  for app in voke coop; do
    clear_hc
    status=0
    output=$(run_backup "$app" 2>&1) || status=$?
    expect_true "$app backup exits non-zero when the dump fails" '[ "$status" -ne 0 ]'
    expect_true "$app backup pings fail when the dump fails" 'hc_paths "$app-backup" | grep -qE "^/$app-backup/(fail|[1-9][0-9]*)$"'
    lacks "$app backup does not report success when the dump fails" "$(hc_paths "$app-backup" | tr '\n' ' ')" "/$app-backup "
    check "$app failed backup leaves no .partial" "$(sudo -n find "$backup_root/$app" -name '*.partial*' | wc -l | tr -d ' ')" 0
  done
  rm -f "$fixture_scenario/backup-fails"

  echo "== rehearsal: an AWS S3 endpoint gets SSE-S3"
  write_settings voke "$config_dir/voke-aws.env" https://s3.ca-west-1.amazonaws.com voke-backups-cw1 ca-west-1
  clear_calls
  clear_hc
  status=0
  output=$(run_backup voke "$config_dir/voke-aws.env" 2>&1) || status=$?
  check "voke backup to an amazonaws.com endpoint exits 0 (fake S3)" "$status" 0
  local aws_cp
  aws_cp=$(grep " s3 cp " "$calls/aws.log" || true)
  expect_true "every upload to S3 asks for SSE-S3 AES256" \
    '[ -n "$aws_cp" ] && ! grep -vE -- "--sse(=| )AES256" <<<"$aws_cp" | grep -q .'
  expect_true "uploads to S3 name the bucket and region" \
    'grep -q "s3://voke-backups-cw1/voke-" <<<"$aws_cp" && ! grep -v -- "--region ca-west-1" <<<"$aws_cp" | grep -q .'
}

if [ "$mode" = static ] || [ "$mode" = all ]; then static_suite; fi
if [ "$mode" = rehearsal ] || [ "$mode" = all ]; then rehearsal_suite; fi

echo "app-backups: $((ran - failures))/$ran passed"
[ "$failures" -eq 0 ]
