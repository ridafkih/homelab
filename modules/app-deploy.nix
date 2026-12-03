{ config, lib, pkgs, ... }:
let
  checkout = config.homelab.checkoutDir;
  secrets = config.homelab.secrets;
  docker = config.virtualisation.docker.package;

  stateRoot = "/var/lib/homelab-deploy";
  buildRoot = "/data/homelab-deploy";
  rootFloorGb = 50;
  configDir = "/etc/homelab-deploy";
  releasesRoot = "/srv/coop/releases";
  installRoot = "${releasesRoot}/install";
  tailnetSources = [ "100.64.0.0/10" "fd7a:115c:a1e0::/48" ];
  operatorKey = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIE4rL+jmTr+gpEPOkhl96sOf0KcKE350hYSAi28+hmuW homelab-ops";
  githubHostKey = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOMqqnkVzrm0SdG6UOoqKLsabgH5C9okWi0dh2l9GKJl";
  foreignUnits = [ "homelab-compose" "openseo" "windows" ];

  withoutShebang = path: lib.concatStringsSep "\n" (lib.drop 1 (lib.splitString "\n" (builtins.readFile path)));

  deployScript = pkgs.writeShellApplication {
    name = "homelab-deploy";
    runtimeInputs = [
      docker
      pkgs.coreutils
      pkgs.curl
      pkgs.findutils
      pkgs.gawk
      pkgs.git
      pkgs.gnugrep
      pkgs.gnused
      pkgs.gnutar
      pkgs.jq
      pkgs.openssh
      pkgs.util-linux
      config.systemd.package
    ];
    text = withoutShebang ../scripts/homelab-deploy.sh;
  };

  opsScript = pkgs.writeShellApplication {
    name = "homelab-ops-root";
    runtimeInputs = [ docker pkgs.coreutils pkgs.jq pkgs.openssl config.systemd.package ];
    text = withoutShebang ../scripts/homelab-ops.sh;
  };

  opsArguments = [
    "--config-dir" configDir
    "--state-root" stateRoot
    "--deploy-script" "${deployScript}/bin/homelab-deploy"
    "--leaf-certificate" config.sops.secrets."voke/ROLES_ANYWHERE_LEAF_CERTIFICATE".path
  ];

  opsCommand = pkgs.writeShellScript "homelab-ops" ''
    PATH=/run/wrappers/bin:/run/current-system/sw/bin exec ${opsScript}/bin/homelab-ops-root ${lib.escapeShellArgs opsArguments}
  '';

  secretPath = name: config.sops.secrets."homelab-deploy/${name}".path;

  ownTemplates = app:
    builtins.filter (name: name == "${app}.env" || lib.hasPrefix "${app}-" name) (builtins.attrNames secrets.templates);

  composeArgv = app:
    let
      directory = "${checkout}/apps/${app}";
    in
    [
      "${pkgs.coreutils}/bin/env"
      "HOMELAB_DATA_DIR=${config.homelab.dataDir}"
      "HOMELAB_SECRETS_DIR=${secrets.envDir}"
      "${docker}/bin/docker"
      "compose"
      "-p" app
      "--project-directory" directory
      "-f" "${directory}/compose.yaml"
    ]
    ++ lib.concatMap (file: [ "-f" "${file}" ]) (config.homelab.compose.extraFiles.${app} or [ ])
    ++ lib.concatMap (file: [ "--env-file" file ])
      ([ "${directory}/${app}.env" ] ++ map (template: secrets.templates.${template}) (ownTemplates app));

  image = key: tag: dockerfile: target: buildArgs: {
    inherit key tag dockerfile target buildArgs;
    buildContexts = { };
  };

  vokeCliCommands = [
    "google subscriber list"
    "google subscriber get"
    "google subscriber create"
    "google subscriber patch"
    "google subscriber delete"
    "google subscriptions list"
    "google subscriptions backfill"
    "directory backfill"
    "billing comp grant"
    "billing comp revoke"
    "billing comp grant-identity"
    "billing comp revoke-identity"
    "billing comp list"
    "accounts ids"
    "circles grants count"
    "circles grants restore"
    "e2ee backlog"
    "google backfill status"
    "devices signed-out revoke"
  ];

  vokeRelease = { RELEASE_SHA = "{sha}"; };
  coopRevision = { REVISION = "{sha}"; };

  apps = {
    voke = {
      app = "voke";
      repo = "ssh://github.com/ridafkih/voke.co.git";
      deployKeyPath = secretPath "VOKE_DEPLOY_KEY";
      ref = "refs/heads/deploy/prod";
      unit = "voke-compose.service";
      composeArgv = composeArgv "voke";
      images = [
        (image "VOKE_SERVER_IMAGE" "homelab/voke-server" "apps/server/Dockerfile" "release" (vokeRelease // {
          VOKE_MCP_RESOURCE_CA = "https://mcp.voke.co/mcp";
          VOKE_MCP_RESOURCE_US = "https://mcp.us.voke.co/mcp";
          VOKE_MCP_RESOURCE_EU = "https://mcp.eu.voke.co/mcp";
        }))
        (image "VOKE_CLI_IMAGE" "homelab/voke-cli" "apps/cli/Dockerfile" null vokeRelease)
        (image "VOKE_BACKUP_IMAGE" "homelab/voke-backup" "apps/backup/Dockerfile" null vokeRelease)
      ];
      migrateService = "migrate";
      healthServices = [ "postgres" "server" "worker" "glitchtip" "caddy" "cloudflared" ];
      probes = [ { network = "voke_app"; url = "http://server:8080/healthz"; } ];
      installBundleRoot = null;
      cliService = "cli";
      cliCommands = vokeCliCommands;
      pingUrlFile = secretPath "HC_PING_VOKE_DEPLOY";
    };
    coop = {
      app = "coop";
      repo = "ssh://github.com/ridafkih/coop.dev.git";
      deployKeyPath = secretPath "COOP_DEPLOY_KEY";
      ref = "refs/heads/deploy/prod";
      unit = "coop-compose.service";
      composeArgv = composeArgv "coop";
      images = [
        (image "COOP_PLANE_IMAGE" "homelab/coop-plane" "images/control-plane/Dockerfile" null (coopRevision // {
          COOP_WEB_GA4 = "G-0YB71GQTLE";
        }))
        (image "COOP_MIGRATOR_IMAGE" "homelab/coop-migrator" "images/migrator/Dockerfile" null coopRevision)
        (image "COOP_SSH_GATEWAY_IMAGE" "homelab/coop-ssh-gateway" "images/ssh-gateway/Dockerfile" null coopRevision)
        (image "COOP_DOCS_IMAGE" "homelab/coop-docs" "images/docs/Dockerfile" null (coopRevision // {
          COOP_DOCS_GA4 = "G-0YB71GQTLE";
        }))
      ];
      migrateService = null;
      healthServices = [ "postgres" "plane" "ssh-gateway" "docs" "cloudflared" ];
      probes = [
        { network = "coop_coop"; url = "http://plane:4100/v1/health"; }
        { network = "coop_coop"; url = "http://docs:8080/quickstart/"; }
      ];
      installBundleRoot = installRoot;
      cliService = null;
      cliCommands = [ ];
      pingUrlFile = secretPath "HC_PING_COOP_DEPLOY";
    };
  };

  deployUnitName = app: "homelab-deploy@${app}";

  deployService = app: settings: {
    description = "Pull deploy of ${app} from deploy/prod";
    after = [ "docker.service" "network-online.target" ];
    wants = [ "network-online.target" ];
    requires = [ "docker.service" ];
    environment.HOME = "${stateRoot}/${app}";
    unitConfig = {
      ConditionFileNotEmpty = settings.deployKeyPath;
      ConditionPathExists = "${checkout}/apps/${app}/compose.yaml";
      RequiresMountsFor = [ stateRoot buildRoot ];
    };
    serviceConfig = {
      Type = "oneshot";
      ExecStart = lib.escapeShellArgs [
        "${deployScript}/bin/homelab-deploy"
        "--config" "${configDir}/${app}.json"
        "--state-dir" "${stateRoot}/${app}"
        "--build-root" buildRoot
        "--min-free-gb" (toString rootFloorGb)
        "deploy"
      ];
      Nice = 10;
      IOSchedulingClass = "idle";
      TimeoutStartSec = "1h";
    };
  };

  deployTimer = {
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnCalendar = "minutely";
      Persistent = false;
    };
  };

  stateDirectory = {
    d = {
      user = "root";
      group = "root";
      mode = "0700";
    };
  };

  releasesDirectory = {
    d = {
      user = config.homelab.user;
      group = "users";
      mode = "0755";
    };
  };

  deployText = builtins.toJSON apps
    + lib.concatMapStrings (app: config.systemd.services.${deployUnitName app}.serviceConfig.ExecStart) (builtins.attrNames apps)
    + builtins.readFile ../scripts/homelab-deploy.sh;
  foreignReferences = builtins.filter (name: lib.hasInfix name deployText) foreignUnits;
  dockerFeatures = config.virtualisation.docker.daemon.settings.features or { };
in
{
  environment.etc = lib.mapAttrs' (app: settings: lib.nameValuePair "homelab-deploy/${app}.json" {
    text = builtins.toJSON settings;
    mode = "0444";
  }) apps;

  systemd.services = lib.mapAttrs' (app: settings: lib.nameValuePair (deployUnitName app) (deployService app settings)) apps;
  systemd.timers = lib.mapAttrs' (app: _: lib.nameValuePair (deployUnitName app) deployTimer) apps;

  systemd.tmpfiles.settings."10-homelab-deploy" = {
    ${stateRoot} = stateDirectory;
    ${buildRoot} = stateDirectory;
    ${releasesRoot} = releasesDirectory;
    ${installRoot} = releasesDirectory;
  } // lib.mapAttrs' (app: _: lib.nameValuePair "${stateRoot}/${app}" stateDirectory) apps;

  programs.ssh.knownHosts.github = {
    hostNames = [ "github.com" ];
    publicKey = githubHostKey;
  };

  users.users.deploy = {
    isSystemUser = true;
    group = "deploy";
    shell = pkgs.bashInteractive;
    openssh.authorizedKeys.keys = [
      ''restrict,from="${lib.concatStringsSep "," tailnetSources}",command="${opsCommand}" ${operatorKey}''
    ];
  };
  users.groups.deploy = { };

  security.sudo.extraRules = [
    {
      users = [ "deploy" ];
      commands = [
        {
          command = "${opsScript}/bin/homelab-ops-root ${lib.escapeShellArgs opsArguments} -- *";
          options = [ "NOPASSWD" ];
        }
      ];
    }
  ];

  assertions = [
    {
      assertion = (dockerFeatures.containerd-snapshotter or true) != false;
      message = "homelab-deploy addresses releases by image ID, which needs Docker's containerd image store; keep features.containerd-snapshotter enabled";
    }
    {
      assertion = foreignReferences == [ ];
      message = "homelab-deploy must only touch its own app's unit, but references ${lib.concatStringsSep ", " foreignReferences}";
    }
    {
      assertion = lib.all (app: apps.${app}.unit == "${app}-compose.service") (builtins.attrNames apps);
      message = "every homelab-deploy app must reload only its own <app>-compose.service";
    }
  ];
}
