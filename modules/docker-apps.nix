{ config, lib, pkgs, ... }:
let
  inherit (lib) mkOption types;
  cfg = config.homelab.compose;
  checkout = config.homelab.checkoutDir;
  secrets = config.homelab.secrets;
  docker = config.virtualisation.docker.package;

  templateNames = lib.unique (
    builtins.filter (name: name != "" && name != "-") (
      map (line: builtins.head (lib.splitString "\t" line)) (lib.splitString "\n" (builtins.readFile ../secrets/keys.tsv))
    )
  );
  ownTemplates = app: builtins.filter (name: name == "${app}.env" || lib.hasPrefix "${app}-" name) templateNames;
  hostTemplates = [ "homelab-deploy.env" "app-backups.env" "app-uptime.env" ];
  homelabTemplates = lib.subtractLists (hostTemplates ++ lib.concatMap ownTemplates [ "openseo" "voke" "coop" ]) templateNames;

  appProject = app: {
    directory = "${checkout}/apps/${app}";
    envFiles = [ "${checkout}/apps/${app}/${app}.env" ] ++ map (template: secrets.templates.${template}) (ownTemplates app);
    templates = ownTemplates app;
    mounts = [ ];
    dataMount = "/var/lib/${app}";
    releaseEnv = "/var/lib/homelab-deploy/${app}/release.env";
  };

  waitForAddress = template: key: pkgs.writeShellScript "wait-for-${lib.toLower key}" ''
    address=$(${pkgs.gnused}/bin/sed -n "s/^${key}='\(.*\)'$/\1/p" ${secrets.templates.${template}})
    [ -n "$address" ] || { echo "${key} is empty in ${template}" >&2; exit 1; }
    for _ in $(${pkgs.coreutils}/bin/seq 120); do
      ${pkgs.iproute2}/bin/ip -o addr show | ${pkgs.gnugrep}/bin/grep -qF " $address/" && exit 0
      sleep 1
    done
    echo "${key} $address never appeared on an interface" >&2
    exit 1
  '';

  projects = {
    homelab = {
      directory = checkout;
      envFiles = [ "${checkout}/homelab.env" ];
      templates = homelabTemplates;
      mounts = [ ];
    };
    openseo = {
      directory = "${checkout}/apps/openseo";
      envFiles = [ "${checkout}/apps/openseo/openseo.env" secrets.templates."openseo.env" ];
      templates = [ "openseo.env" ];
      mounts = [ ];
    };
    windows = {
      directory = "${checkout}/apps/windows";
      envFiles = [ ];
      templates = [ ];
      mounts = [ "/data/windows" ];
    };
    voke = appProject "voke" // {
      dataDirs = [
        { path = "postgres"; owner = "999"; mode = "0700"; }
        { path = "glitchtip"; owner = "0"; mode = "0755"; }
        { path = "glitchtip/postgres"; owner = "999"; mode = "0700"; }
        { path = "glitchtip/uploads"; owner = "5000"; mode = "0700"; }
      ];
    };
    coop = appProject "coop" // {
      awaits = { unit = "tailscaled.service"; template = "coop.env"; key = "COOP_SSH_GATEWAY_BIND_ADDRESS"; };
    };
  };

  makeDataDirs = project: pkgs.writeShellScript "make-data-dirs" (
    lib.concatMapStrings
      (dir: "${pkgs.coreutils}/bin/install -d -o ${dir.owner} -g ${dir.owner} -m ${dir.mode} ${project.dataMount}/${dir.path}\n")
      project.dataDirs
  );

  unitOf = name: "${name}-compose.service";

  envFilesOf = project: project.envFiles ++ lib.optional (project ? releaseEnv) project.releaseEnv;
  sharesData = project: !(project ? dataMount);

  composeCommand = name: project: verb:
    lib.escapeShellArgs (
      [ "${docker}/bin/docker" "compose" "-p" name "--project-directory" project.directory "-f" "${project.directory}/compose.yaml" ]
      ++ lib.concatMap (file: [ "-f" "${file}" ]) (cfg.extraFiles.${name} or [ ])
      ++ lib.concatMap (file: [ "--env-file" file ]) (envFilesOf project)
      ++ verb
    );

  upVerb = name: [ "up" "-d" "--pull" "missing" "--remove-orphans" ] ++ (cfg.services.${name} or [ ]);

  mkComposeUnit = name: project: {
    description = "Docker Compose project ${name}";
    wantedBy = [ "multi-user.target" ] ++ lib.optional (sharesData project) "data.mount";
    after = [ "docker.service" "network-online.target" ] ++ lib.optional (project ? awaits) project.awaits.unit;
    requires = [ "docker.service" ];
    wants = [ "network-online.target" ] ++ lib.optional (project ? awaits) project.awaits.unit;
    path = [ docker ];
    environment = {
      HOMELAB_DATA_DIR = config.homelab.dataDir;
      HOMELAB_SECRETS_DIR = secrets.envDir;
    };
    reloadTriggers = cfg.extraFiles.${name} or [ ];
    unitConfig = {
      RequiresMountsFor = lib.optional (sharesData project) "/data" ++ [ checkout ] ++ project.mounts
        ++ lib.optional (project ? dataMount) project.dataMount;
      AssertPathExists = lib.unique (envFilesOf project ++ map (template: secrets.templates.${template}) project.templates);
    } // lib.optionalAttrs (project ? dataMount) {
      AssertPathIsMountPoint = project.dataMount;
    } // lib.optionalAttrs (project ? releaseEnv) {
      ConditionPathExists = project.releaseEnv;
    };
    serviceConfig = {
      ExecStartPre = lib.optional (project ? awaits) (waitForAddress project.awaits.template project.awaits.key)
        ++ lib.optional (project ? dataDirs) (makeDataDirs project);
      Type = "oneshot";
      RemainAfterExit = true;
      ExecStart = composeCommand name project (upVerb name);
      ExecReload = composeCommand name project (upVerb name);
      ExecStop = composeCommand name project [ "down" "--remove-orphans" ];
      TimeoutStartSec = "1h";
      TimeoutStopSec = "5min";
    };
  };

  templateConsumers = lib.concatLists (
    lib.mapAttrsToList (name: project: map (template: { inherit template; unit = unitOf name; }) project.templates) projects
  );

  ownedDataDirs = [ config.homelab.dataDir ] ++ map (path: "${config.homelab.dataDir}/${path}") [ "jellyfin" "jellyfin/config" "jellyfin/cache" "jellyseerr" "jellyseerr/config" ];

  hostGateway = "172.17.0.1";
  committedEnv = builtins.listToAttrs (
    map
      (line: let parts = lib.splitString "=" line; in lib.nameValuePair (builtins.head parts) (lib.concatStringsSep "=" (builtins.tail parts)))
      (builtins.filter (line: line != "") (lib.splitString "\n" (builtins.readFile ../homelab.env)))
  );

  autoAllocatedPools = [
    { base = "172.17.0.0/16"; size = 16; }
    { base = "172.18.0.0/16"; size = 16; }
    { base = "172.21.0.0/16"; size = 16; }
    { base = "172.22.0.0/15"; size = 16; }
    { base = "172.24.0.0/14"; size = 16; }
    { base = "172.28.0.0/14"; size = 16; }
    { base = "192.168.0.0/16"; size = 20; }
  ];
in
{
  options.homelab.compose = {
    extraFiles = mkOption {
      type = types.attrsOf (types.listOf types.path);
      default = { };
    };
    services = mkOption {
      type = types.attrsOf (types.listOf types.str);
      default = { };
    };
  };

  config = {
    virtualisation.docker = {
      enable = true;
      package = pkgs.docker_29;
      enableOnBoot = true;
      daemon.settings = {
        log-driver = "json-file";
        log-opts = {
          max-size = "10m";
          max-file = "3";
        };
        bip = "${hostGateway}/16";
        default-address-pools = autoAllocatedPools;
      };
    };

    systemd.services = lib.mkMerge [
      (lib.mapAttrs' (name: project: lib.nameValuePair "${name}-compose" (mkComposeUnit name project)) projects)
      {
        homelab-compose.restartTriggers = [ config.homelab.trust.bundleSource ];
        caddy-reload = {
          description = "Reload Caddy when the Caddyfile changes";
          after = [ (unitOf "homelab") ];
          requires = [ (unitOf "homelab") ];
          wantedBy = [ "multi-user.target" (unitOf "homelab") ];
          restartTriggers = [ ../apps/caddy/Caddyfile ];
          path = [ docker ];
          serviceConfig = {
            Type = "oneshot";
            RemainAfterExit = true;
            ExecStart = pkgs.writeShellScript "caddy-reload" ''
              if [ "$(docker inspect -f '{{.State.Running}}' caddy 2>/dev/null)" = true ]; then
                exec docker exec caddy caddy reload --config /etc/caddy/Caddyfile --adapter caddyfile
              fi
            '';
          };
        };
        openseo-compose = {
          after = [ (unitOf "homelab") ];
          requires = [ (unitOf "homelab") ];
        };
      }
    ];

    systemd.tmpfiles.settings."10-homelab-compose" = lib.genAttrs ownedDataDirs (_: {
      d = {
        user = config.homelab.user;
        group = config.homelab.user;
        mode = "0755";
      };
    });

    assertions = [
      {
        assertion = "${committedEnv.CADDY_HOST_MACHINE_HOSTNAME or "unset"}/16" == (config.virtualisation.docker.daemon.settings.bip or null);
        message = "docker0's address (the Docker daemon bip) must be homelab.env CADDY_HOST_MACHINE_HOSTNAME/16, the address Caddy uses to reach host services";
      }
    ];

    sops.templates = lib.mkMerge (
      map (consumer: { ${consumer.template}.reloadUnits = [ consumer.unit ]; }) templateConsumers
    );
  };
}
