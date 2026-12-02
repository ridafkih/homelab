{ config, lib, pkgs, ... }:
let
  inherit (lib) mkOption types;
  cfg = config.homelab.appBackups;
  docker = config.virtualisation.docker.package;

  apps = {
    voke.onCalendar = "*-*-* 03:30 America/Edmonton";
    coop.onCalendar = "*-*-* 03:45 America/Edmonton";
  };

  enabledApps = lib.filterAttrs (app: _: cfg.${app}.enable) apps;

  secretsFile = config.homelab.secrets.templates."app-backups.env";
  settingsFile = app: "/etc/app-backups/${app}.env";
  deployConfig = app: "/etc/homelab-deploy/${app}.json";
  releaseEnv = app: "/var/lib/homelab-deploy/${app}/release.env";
  backupDir = app: "/data/app-backups/${app}";
  volume = app: "/var/lib/${app}";
  tmpDir = app: "${volume app}/tmp";
  drillRoot = "/run/app-drill";

  withoutShebang = path: lib.concatStringsSep "\n" (lib.drop 1 (lib.splitString "\n" (builtins.readFile path)));

  runtimeInputs = [
    docker
    pkgs.age
    pkgs.awscli2
    pkgs.coreutils
    pkgs.curl
    pkgs.findutils
    pkgs.gnugrep
    pkgs.jq
  ];

  backupScript = pkgs.writeShellApplication {
    name = "app-backup";
    inherit runtimeInputs;
    text = withoutShebang ../scripts/app-backup.sh;
  };

  drillScript = pkgs.writeShellApplication {
    name = "app-drill-run";
    inherit runtimeInputs;
    text = withoutShebang ../scripts/app-drill.sh;
  };

  sharedFlags = app: [
    "--env-file" (settingsFile app)
    "--env-file" secretsFile
    "--deploy-config" (deployConfig app)
    "--release-env" (releaseEnv app)
  ];

  drillCase = app: ''
    ${app}) exec ${drillScript}/bin/app-drill-run ${lib.escapeShellArgs (sharedFlags app ++ [ "--work-root" drillRoot app ])} ;;
  '';

  drillCommand = pkgs.writeShellApplication {
    name = "app-drill";
    text = ''
      [ $# -eq 1 ] || { echo "usage: app-drill ${lib.concatStringsSep "|" (lib.attrNames enabledApps)} < identity" >&2; exit 64; }
      case $1 in
      ${lib.concatMapStrings drillCase (lib.attrNames enabledApps)}  *) echo "app-drill: backups are not enabled for $1" >&2; exit 64 ;;
      esac
    '';
  };

  appOptions = app: {
    enable = lib.mkEnableOption "nightly off-site backups of ${app} and its weekly restore drill";
    endpoint = mkOption {
      type = types.strMatching "https://[a-z0-9.-]+";
      description = "S3-compatible endpoint URL for ${app}'s off-site bucket.";
    };
    bucket = mkOption {
      type = types.strMatching "[a-z0-9][a-z0-9-]{1,61}[a-z0-9]";
      description = "Off-site bucket for ${app}'s dumps.";
    };
    region = mkOption {
      type = types.strMatching "[a-z0-9-]+";
      description = "Region of ${app}'s off-site bucket.";
    };
    recipient = mkOption {
      type = types.strMatching "age1[qpzry9x8gf2tvdw0s3jn54khce6mua7l]{58}";
      description = "X25519 age recipient the dumps are encrypted to; the identity stays in 1Password.";
    };
  };

  settingsText = app:
    let
      upper = lib.toUpper app;
      settings = cfg.${app};
    in
    ''
      ${upper}_BACKUP_S3_ENDPOINT=${settings.endpoint}
      ${upper}_BACKUP_S3_BUCKET=${settings.bucket}
      ${upper}_BACKUP_S3_REGION=${settings.region}
      ${upper}_BACKUP_AGE_RECIPIENT=${settings.recipient}
    '';

  backupService = app: _: {
    description = "Nightly ${app} dump, kept locally and uploaded off-site";
    after = [ "docker.service" "${app}-compose.service" ];
    requires = [ "docker.service" "${app}-compose.service" ];
    environment.TMPDIR = tmpDir app;
    unitConfig = {
      RequiresMountsFor = [ (volume app) "/data" ];
      AssertPathIsMountPoint = [ (volume app) ];
    };
    serviceConfig = {
      Type = "oneshot";
      ExecStartPre = "${pkgs.coreutils}/bin/install -d -m 0700 ${tmpDir app}";
      ExecStart = lib.escapeShellArgs (
        [ "${backupScript}/bin/app-backup" ] ++ sharedFlags app ++ [ "--backup-dir" (backupDir app) app ]
      );
      Nice = 10;
      IOSchedulingClass = "idle";
      TimeoutStartSec = "2h";
    };
  };

  backupTimer = _: settings: {
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnCalendar = settings.onCalendar;
      Persistent = true;
    };
  };

  resticPaths = [ "/srv/coop/releases" ];
  resticMounts = [ (volume "voke") (volume "coop") ];
in
{
  options.homelab.appBackups = lib.mapAttrs (app: _: appOptions app) apps;

  config = lib.mkMerge [
    {
      services.restic.backups.disk1.paths = resticPaths;
      services.restic.backups.disk2.paths = resticPaths;
      systemd.services.restic-backups-disk1.unitConfig.RequiresMountsFor = resticMounts;
      systemd.services.restic-backups-disk2.unitConfig.RequiresMountsFor = resticMounts;
    }
    (lib.mkIf (enabledApps != { }) {
      environment.etc = lib.mapAttrs' (app: _: lib.nameValuePair "app-backups/${app}.env" {
        text = settingsText app;
        mode = "0444";
      }) enabledApps;

      systemd.services = lib.mapAttrs' (app: value: lib.nameValuePair "${app}-backup" (backupService app value)) enabledApps;
      systemd.timers = lib.mapAttrs' (app: value: lib.nameValuePair "${app}-backup" (backupTimer app value)) enabledApps;

      systemd.tmpfiles.rules = [
        "d /data/app-backups 0700 root root -"
        "d ${drillRoot} 0700 root root -"
      ] ++ map (app: "d ${backupDir app} 0700 root root -") (lib.attrNames enabledApps);

      environment.systemPackages = [ drillCommand ];
    })
  ];
}
