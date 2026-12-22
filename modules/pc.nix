{ config, lib, ... }:
let
  docker = config.virtualisation.docker.package;
  directory = "${config.homelab.checkoutDir}/apps/pc";
  stateDir = "/var/lib/pc";
  envFile = "${stateDir}/pc.env";

  compose = verb: lib.escapeShellArgs (
    [ "${docker}/bin/docker" "compose" "-p" "pc" "--project-directory" directory "-f" "${directory}/compose.yaml" "--env-file" envFile ] ++ verb
  );
  up = compose [ "up" "-d" "--pull" "missing" "--remove-orphans" ];
in
{
  systemd.tmpfiles.rules = [ "d ${stateDir} 0700 root root -" ];

  systemd.services.pc = {
    description = "pc.rida.sh and its Cloudflare tunnel";
    wantedBy = [ "multi-user.target" ];
    after = [ "docker.service" "network-online.target" ];
    requires = [ "docker.service" ];
    wants = [ "network-online.target" ];
    path = [ docker ];
    unitConfig = {
      RequiresMountsFor = [ directory ];
      AssertPathExists = [ envFile ];
    };
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      ExecStart = up;
      ExecReload = up;
      ExecStop = compose [ "down" "--remove-orphans" ];
      TimeoutStartSec = "10min";
      TimeoutStopSec = "5min";
    };
  };
}
