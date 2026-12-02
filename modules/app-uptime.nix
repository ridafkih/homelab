{ config, lib, pkgs, ... }:
let
  credential = "app-uptime.env";

  targets = [
    { app = "voke"; kind = "voke-ops"; url = "https://api.voke.co/ops/health"; }
    { app = "voke"; kind = "http"; url = "https://app.voke.co/healthz"; }
    { app = "voke"; kind = "http"; url = "https://auth.voke.co/healthz"; }
    { app = "voke"; kind = "http"; url = "https://mcp.voke.co/healthz"; }
    { app = "voke"; kind = "http"; url = "https://errors.voke.co/_health/"; }
    { app = "coop"; kind = "coop-health"; url = "https://coop.dev/v1/health"; }
    { app = "coop"; kind = "http"; url = "https://docs.coop.dev/"; }
  ];

  targetsFile = pkgs.writeText "app-uptime-targets" (
    lib.concatMapStrings (target: "${target.app} ${target.kind} ${target.url}\n") targets
  );

  uptimeScript = pkgs.writeShellApplication {
    name = "app-uptime";
    runtimeInputs = [ pkgs.coreutils pkgs.curl pkgs.gnugrep pkgs.jq ];
    text = lib.concatStringsSep "\n" (lib.drop 1 (lib.splitString "\n" (builtins.readFile ../scripts/app-uptime.sh)));
  };
in
{
  systemd.services.app-uptime = {
    description = "Probe Voke and Coop through Cloudflare and ping their healthchecks.io dead-man checks";
    wants = [ "network-online.target" ];
    after = [ "network-online.target" ];
    serviceConfig = {
      Type = "oneshot";
      ExecStart = "${uptimeScript}/bin/app-uptime ${targetsFile} %d/${credential}";
      DynamicUser = true;
      LoadCredential = [ "${credential}:${config.homelab.secrets.templates.${credential}}" ];
      ProtectSystem = "strict";
      ProtectHome = true;
      PrivateTmp = true;
      NoNewPrivileges = true;
      CapabilityBoundingSet = "";
      RestrictAddressFamilies = [ "AF_INET" "AF_INET6" ];
      TimeoutStartSec = "90s";
    };
  };

  systemd.timers.app-uptime = {
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnCalendar = "minutely";
      AccuracySec = "5s";
      Persistent = false;
    };
  };
}
