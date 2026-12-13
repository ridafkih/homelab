{ config, lib, pkgs, ... }:
let
  docker = config.virtualisation.docker.package;
  tailscale = config.services.tailscale.package;

  container = "metaharness-node";
  image = "metaharness-node:deployed";
  port = "7717";
  nodeName = "homelab";
  stateDir = "/var/lib/metaharness";
  poolDir = "/var/lib/metaharness-node";

  privileges = [
    "--cgroupns" "private"
    "--cap-add" "SYS_ADMIN"
    "--cap-add" "NET_ADMIN"
    "--device" "/dev/loop-control"
    "--device-cgroup-rule" "b 7:* rwm"
    "--security-opt" "seccomp=unconfined"
    "--security-opt" "apparmor=unconfined"
    "--security-opt" "systempaths=unconfined"
  ];

  waitForTailnet = pkgs.writeShellScript "metaharness-node-wait-for-tailnet" ''
    for _ in $(seq 120); do
      [ -n "$(tailscale ip -4 2>/dev/null)" ] && exit 0
      sleep 1
    done
    echo "tailscale ip -4 never returned an address" >&2
    exit 1
  '';

  poolValue = file: ''
    [ -s ${poolDir}/${file} ] || { echo "${poolDir}/${file} is missing or empty" >&2; exit 1; }
    ${lib.replaceStrings [ "-" ] [ "_" ] file}=$(cat ${poolDir}/${file})
  '';

  start = pkgs.writeShellScript "metaharness-node-start" ''
    set -eu
    address=$(tailscale ip -4 | head -n 1)
    ${poolValue "hooks-url"}
    ${poolValue "plugin-host"}
    exec docker run --rm --pull never --init --name ${container} \
      ${lib.escapeShellArgs privileges} \
      --volume ${stateDir}:${stateDir} \
      --publish "$address:${port}:${port}" \
      ${image} serve \
      --hostname 0.0.0.0 \
      --port ${port} \
      --node-name ${nodeName} \
      --allow-host "$address" \
      --allow-host ${nodeName} \
      --swarms relay \
      --hooks-url "$hooks_url" \
      --plugin-host "$plugin_host"
  '';
in
{
  systemd.tmpfiles.rules = [
    "d ${stateDir} 0700 root root -"
    "d ${poolDir} 0700 root root -"
  ];

  systemd.services.metaharness-node = {
    description = "Metaharness node serving gVisor sandboxes to the pool";
    wantedBy = [ "multi-user.target" ];
    after = [ "docker.service" "tailscaled.service" "network-online.target" ];
    requires = [ "docker.service" ];
    wants = [ "tailscaled.service" "network-online.target" ];
    path = [ docker tailscale pkgs.coreutils ];
    unitConfig.RequiresMountsFor = [ stateDir ];
    serviceConfig = {
      ExecStartPre = [
        waitForTailnet
        "-${docker}/bin/docker rm --force ${container}"
      ];
      ExecStart = start;
      ExecStop = "${docker}/bin/docker stop --time 30 ${container}";
      Restart = "always";
      RestartSec = "5s";
      TimeoutStartSec = "5min";
      TimeoutStopSec = "1min";
    };
  };
}
