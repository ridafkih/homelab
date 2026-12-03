#!/usr/bin/env bash
set -euo pipefail
shopt -s inherit_errexit
export LC_ALL=C

readonly max_bytes=512
readonly apps=(voke coop)
readonly word_pattern='^[A-Za-z0-9._:/=@+-]+$'
readonly flag_pattern='^--[a-z]+(-[a-z]+)*$'
readonly value_pattern='^[A-Za-z0-9][A-Za-z0-9_.:/-]*$'

refuse() {
  echo "homelab-ops: refused: $*" >&2
  exit 64
}

parse_arguments() {
  config_dir=""
  state_root=""
  deploy_script=""
  leaf_certificate=""
  root_pass=false
  words=()
  while [ $# -gt 0 ]; do
    case $1 in
      --config-dir) [ $# -ge 2 ] || refuse "--config-dir needs a value"; config_dir=$2; shift 2 ;;
      --state-root) [ $# -ge 2 ] || refuse "--state-root needs a value"; state_root=$2; shift 2 ;;
      --deploy-script) [ $# -ge 2 ] || refuse "--deploy-script needs a value"; deploy_script=$2; shift 2 ;;
      --leaf-certificate) [ $# -ge 2 ] || refuse "--leaf-certificate needs a value"; leaf_certificate=$2; shift 2 ;;
      --) shift; root_pass=true; words=("$@"); break ;;
      *) refuse "unknown argument $1" ;;
    esac
  done
  [ -n "$config_dir" ] && [ -n "$state_root" ] && [ -n "$deploy_script" ] && [ -n "$leaf_certificate" ] ||
    refuse "missing --config-dir, --state-root, --deploy-script or --leaf-certificate"
}

words_from_ssh() {
  local command=${SSH_ORIGINAL_COMMAND-}
  [ -n "$command" ] || refuse "this key only runs operator commands"
  [ "${#command}" -le "$max_bytes" ] || refuse "command is longer than $max_bytes bytes"
  [[ $command =~ ^[A-Za-z0-9._:/=@+-]+(\ [A-Za-z0-9._:/=@+-]+)*$ ]] || refuse "command holds characters or spacing outside the grammar"
  IFS=' ' read -r -a words <<<"$command"
}

config_of() {
  local app=$1
  printf '%s/%s.json' "$config_dir" "$app"
}

known_app() {
  local app=$1 candidate
  for candidate in "${apps[@]}"; do
    if [ "$candidate" = "$app" ] && [ -f "$(config_of "$app")" ]; then return 0; fi
  done
  return 1
}

cli_command_length() {
  local config=$1 longest=0 command count
  shift
  while IFS= read -r command; do
    local -a command_words
    IFS=' ' read -r -a command_words <<<"$command"
    count=${#command_words[@]}
    [ "$count" -le $# ] || continue
    [ "$count" -gt "$longest" ] || continue
    [ "${*:1:count}" = "$command" ] && longest=$count
  done < <(jq -r '.cliCommands[]' "$config")
  printf '%s' "$longest"
}

validate_cli_flags() {
  local seen=" " flag value
  [ $(($# % 2)) -eq 0 ] || refuse "flags must come as --flag value pairs"
  while [ $# -gt 0 ]; do
    flag=$1 value=$2
    shift 2
    [[ $flag =~ $flag_pattern ]] || refuse "$flag is not a --flag"
    [[ $value =~ $value_pattern ]] || refuse "the value of $flag is outside [A-Za-z0-9_.:/-] or does not start with a letter or digit"
    [[ $seen != *" $flag "* ]] || refuse "$flag is given twice"
    seen+="$flag "
  done
}

validate() {
  [ ${#words[@]} -gt 0 ] || refuse "no command"
  local word joined
  for word in "${words[@]}"; do
    [[ $word =~ $word_pattern ]] || refuse "a word holds characters outside the grammar"
  done
  joined="${words[*]}"
  [ "${#joined}" -le "$max_bytes" ] || refuse "command is longer than $max_bytes bytes"

  case ${words[0]} in
    backup|drill|rollback|deploy-now)
      [ ${#words[@]} -eq 2 ] || refuse "${words[0]} takes exactly one app"
      known_app "${words[1]}" || refuse "${words[1]} is not an app"
      ;;
    leaf-expiry)
      [ ${#words[@]} -eq 2 ] || refuse "leaf-expiry takes exactly one app"
      [ "${words[1]}" = voke ] || refuse "${words[1]} has no leaf certificate"
      ;;
    voke-cli)
      known_app voke || refuse "voke is not configured"
      local length
      length=$(cli_command_length "$(config_of voke)" "${words[@]:1}")
      [ "$length" -gt 0 ] || refuse "not an allowlisted voke-cli command"
      validate_cli_flags "${words[@]:$((length + 1))}"
      ;;
    *) refuse "unknown verb ${words[0]}" ;;
  esac
}

run_voke_cli() {
  local config compose service
  config=$(config_of voke)
  mapfile -t compose < <(jq -r '.composeArgv[]' "$config")
  service=$(jq -r '.cliService // ""' "$config")
  [ -n "$service" ] || refuse "voke has no cliService"
  exec "${compose[@]}" --env-file "$state_root/voke/release.env" run --rm -T "$service" "${words[@]:1}"
}

leaf_expiry() {
  if [ ! -s "$leaf_certificate" ]; then
    echo not-rendered
    exit 0
  fi
  exec openssl x509 -in "$leaf_certificate" -noout -serial -enddate -dateopt iso_8601
}

deploy_now() {
  local app=$1 unit="homelab-deploy@$1.service" status=0
  rm -f "$state_root/$app/failed-sha"
  systemctl start "$unit" || status=$?
  journalctl -u "$unit" -n 50 --no-pager -o cat
  exit "$status"
}

run_as_root() {
  [ "$(id -u)" = 0 ] || refuse "the root pass must run as root"
  validate
  local app=${words[1]-}
  case ${words[0]} in
    backup) exec systemctl start --wait "$app-backup.service" ;;
    drill) exec systemd-run --pipe --wait --collect -u "$app-drill-$(date +%s)" app-drill "$app" ;;
    rollback) exec "$deploy_script" --config "$(config_of "$app")" --state-dir "$state_root/$app" rollback ;;
    deploy-now) deploy_now "$app" ;;
    leaf-expiry) leaf_expiry ;;
    voke-cli) run_voke_cli ;;
  esac
}

escalate() {
  words_from_ssh
  validate
  local self
  self=$(readlink -f "${BASH_SOURCE[0]}")
  exec sudo -n "$self" --config-dir "$config_dir" --state-root "$state_root" --deploy-script "$deploy_script" \
    --leaf-certificate "$leaf_certificate" -- "${words[@]}"
}

parse_arguments "$@"
if $root_pass; then run_as_root; else escalate; fi
