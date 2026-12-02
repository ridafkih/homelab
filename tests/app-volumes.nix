{ pkgs, self, lib }:
let
  modulePath = self + "/modules/app-volumes.nix";
  moduleExists = builtins.pathExists modulePath;

  host = self.nixosConfigurations.homelab;
  cfg = host.config;
  without = (host.extendModules { modules = [ { disabledModules = [ modulePath ]; } ]; }).config;

  volumes = {
    voke = "10G";
    coop = "5G";
  };
  names = lib.attrNames volumes;
  backingFile = name: "/var/lib/app-volumes/${name}.luks";
  crypttabOptions = [ "tpm2-device=auto" "headless=true" "nofail" ];
  mountOptions = name: [
    "nofail"
    "noatime"
    "nodev"
    "nosuid"
    "x-systemd.requires=systemd-cryptsetup@${name}.service"
    "x-systemd.device-timeout=30s"
  ];
  untouchedUnits = [
    "docker.service"
    "docker.socket"
    "docker-prune.service"
    "homelab-compose.service"
    "jellyfin-sso.service"
    "openseo-compose.service"
    "windows-compose.service"
    "voke-compose.service"
    "coop-compose.service"
  ];

  evaluates = value: (builtins.tryEval (builtins.deepSeq value true)).success;
  holds = value: let result = builtins.tryEval value; in result.success && result.value == true;
  includesAll = wanted: present: builtins.all (item: builtins.elem item present) wanted;
  words = line: builtins.filter (word: word != "") (lib.splitString " " (builtins.replaceStrings [ "\t" ] [ " " ] line));

  crypttabEntry = cfg.environment.etc.crypttab or null;
  crypttabText = if crypttabEntry == null then "" else crypttabEntry.text;
  crypttabLines = builtins.filter (line: words line != [ ] && !(lib.hasPrefix "#" (lib.trim line))) (lib.splitString "\n" crypttabText);
  crypttabFields = map words crypttabLines;
  crypttabFor = name: lib.findFirst (fields: builtins.head fields == name) null crypttabFields;
  optionsOf = fields: lib.splitString "," (builtins.elemAt fields 3);
  crypttabLineHolds = name:
    let fields = crypttabFor name; in
    fields != null
    && builtins.length fields == 4
    && builtins.elemAt fields 1 == backingFile name
    && builtins.elemAt fields 2 == "none"
    && lib.sort lib.lessThan (optionsOf fields) == lib.sort lib.lessThan crypttabOptions;

  fsOf = name: cfg.fileSystems."/var/lib/${name}" or null;
  mountHolds = name:
    let fs = fsOf name; in
    fs != null
    && fs.device == "/dev/mapper/${name}"
    && fs.fsType == "ext4"
    && includesAll (mountOptions name) fs.options;

  appVolumesDir = "/var/lib/app-volumes";
  tmpfilesRuleHolds = builtins.any (rule: words rule == [ "d" appVolumesDir "0700" "root" "root" ] || words rule == [ "d" appVolumesDir "0700" "root" "root" "-" ]) cfg.systemd.tmpfiles.rules;
  tmpfilesSettingHolds = builtins.any (
    group:
    let entry = (group.${appVolumesDir} or { }).d or null; in
    entry != null && (entry.mode or null) == "0700" && (entry.user or "root") == "root" && (entry.group or "root") == "root"
  ) (lib.attrValues cfg.systemd.tmpfiles.settings);

  packageNamed = name: lib.findFirst (package: lib.getName package == name) null cfg.environment.systemPackages;
  initPackage = packageNamed "homelab-app-volume-init";

  unitText = config: unit: (config.systemd.units.${unit} or { text = null; }).text or null;
  unitUnchanged = unit: unitText cfg unit == unitText without unit;

  ownedSources = [ "modules/app-volumes.nix" "tests/app-volumes.nix" ];
  sourceOf = name: let path = self + "/${name}"; in if builtins.pathExists path then builtins.readFile path else "";
  commentLine = line: lib.hasPrefix "#" (lib.trim line);
  moduleSource = sourceOf "modules/app-volumes.nix";

  expectations = {
    moduleExists = moduleExists;
    crypttabPublished = crypttabEntry != null && (crypttabEntry.enable or true);
    crypttabOnlyVokeAndCoop = lib.sort lib.lessThan (map builtins.head crypttabFields) == lib.sort lib.lessThan names;
    crypttabVoke = crypttabLineHolds "voke";
    crypttabCoop = crypttabLineHolds "coop";
    crypttabUsesTpm2DeviceSpelling = !(lib.hasInfix "tpm-device=" crypttabText);
    crypttabHasNoDiscard = !(lib.hasInfix "discard" crypttabText);
    crypttabNeverOnUsbDisks = !(lib.hasInfix "/data" crypttabText) && !(lib.hasInfix "/mnt" crypttabText);
    crypttabBackingUnderAppVolumes = builtins.all (fields: builtins.length fields > 1 && lib.hasPrefix "${appVolumesDir}/" (builtins.elemAt fields 1)) crypttabFields;

    vokeMount = mountHolds "voke";
    coopMount = mountHolds "coop";
    appVolumesDirPrivate = tmpfilesRuleHolds || tmpfilesSettingHolds;

    cryptsetupOnPath = packageNamed "cryptsetup" != null;
    initScriptOnPath = initPackage != null;
    moduleSizesVoke = lib.hasInfix ''"10G"'' moduleSource;
    moduleSizesCoop = lib.hasInfix ''"5G"'' moduleSource;

    dockerAndComposeUnitsUntouched = builtins.all unitUnchanged untouchedUnits;
    dockerStillEnabled = cfg.virtualisation.docker.enable;

    noComments = builtins.all (name: !(builtins.any commentLine (lib.splitString "\n" (sourceOf name)))) ownedSources;
  };

  failed = lib.attrNames (lib.filterAttrs (_: passed: !(evaluates passed) || !(holds passed)) expectations);

  init = "${initPackage}/bin/homelab-app-volume-init";
in
if failed != [ ] then
  throw "homelab app-volumes expectations failed: ${lib.concatStringsSep ", " failed}"
else
  pkgs.runCommand "app-volumes" { } ''
    script=${init}
    test -x "$script"
    fail() {
      echo "homelab-app-volume-init: $1" >&2
      exit 1
    }
    has() { grep -Fq -- "$1" "$script"; }
    hasRegex() { grep -Eq -- "$1" "$script"; }

    has fallocate || fail "does not preallocate with fallocate"
    has luksFormat || fail "does not run luksFormat"
    has luks2 || fail "does not format LUKS2"
    has systemd-cryptenroll || fail "does not enroll the TPM with systemd-cryptenroll"
    has --tpm2-device=auto || fail "does not enroll with --tpm2-device=auto"
    hasRegex '--tpm2-pcrs=([^0-9a-z]|$)' || fail "does not enroll with an empty --tpm2-pcrs="
    ! hasRegex '--tpm2-pcrs=[0-9a-z]' || fail "binds the TPM token to PCRs"
    ! has --recovery-key || fail "uses --recovery-key instead of the owner's passphrase in slot 0"
    has --unlock-key-file || fail "does not enroll the TPM with the recovery passphrase as the unlock key"
    has mkfs.ext4 || fail "does not create ext4"
    has 'chattr +i' || fail "does not make the mountpoint immutable"
    has shred || fail "does not shred the passphrase file"
    has /run || fail "does not keep the passphrase on /run"
    has findmnt || fail "does not check the backing filesystem with findmnt"
    has /data || fail "does not refuse /data"
    has /mnt || fail "does not refuse /mnt"
    hasRegex '53687091200|50000000000|50G|50 ?\*' || fail "has no 50 GB free-space floor"
    has /var/lib/app-volumes || fail "does not use /var/lib/app-volumes"
    ! has 'tpm-device=' || fail "spells tpm-device= instead of tpm2-device="

    echo ok > $out
  ''
