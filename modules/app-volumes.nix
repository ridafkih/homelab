{ config, lib, pkgs, ... }:
let
  volumes = {
    voke = "10G";
    coop = "5G";
  };

  volumesDir = "/var/lib/app-volumes";
  minimumFreeBytes = 50000000000;

  backingFileOf = name: "${volumesDir}/${name}.luks";
  mountPointOf = name: "/var/lib/${name}";
  cryptsetupUnitOf = name: "systemd-cryptsetup@${name}.service";

  crypttab = lib.concatStrings (
    lib.mapAttrsToList (name: _: "${name} ${backingFileOf name} none tpm2-device=auto,headless=true,nofail\n") volumes
  );

  mountOf = name: {
    device = "/dev/mapper/${name}";
    fsType = "ext4";
    options = [
      "nofail"
      "noatime"
      "nodev"
      "nosuid"
      "x-systemd.requires=${cryptsetupUnitOf name}"
      "x-systemd.device-timeout=30s"
    ];
  };

  sizeCases = lib.concatStrings (lib.mapAttrsToList (name: size: "    ${name}) size=${size} ;;\n") volumes);

  volumeInit = pkgs.writeShellApplication {
    name = "homelab-app-volume-init";
    runtimeInputs = [
      config.systemd.package
      pkgs.coreutils
      pkgs.cryptsetup
      pkgs.e2fsprogs
      pkgs.gnugrep
      pkgs.util-linux
    ];
    text = ''
      umask 077

      readonly volumes_dir=${volumesDir}
      readonly minimum_free_bytes=${toString minimumFreeBytes}

      fail() {
        echo "homelab-app-volume-init: $*" >&2
        exit 1
      }

      [[ $# -eq 1 ]] || fail "usage: homelab-app-volume-init <${lib.concatStringsSep "|" (lib.attrNames volumes)}> < passphrase"
      [[ $EUID -eq 0 ]] || fail "must run as root"

      name=$1
      case "$name" in
      ${sizeCases}    *) fail "unknown volume $name" ;;
      esac

      container="$volumes_dir/$name.luks"
      mount_point="/var/lib/$name"
      mapping="app-volume-init-$name"

      install -d -m 0700 "$volumes_dir"
      backing_dir=$(realpath "$volumes_dir")
      case "$backing_dir" in
        /data | /data/* | /mnt | /mnt/*) fail "$backing_dir is on the USB data disks" ;;
      esac
      backing_source=$(findmnt -no SOURCE --target "$backing_dir")
      root_source=$(findmnt -no SOURCE --target /)
      [[ $backing_source == /dev/nvme* && $backing_source == "$root_source" ]] ||
        fail "$backing_dir is on $backing_source, not the NVMe root"

      [[ ! -e $container ]] || fail "$container already exists"
      ! mountpoint -q "$mount_point" || fail "$mount_point is already mounted"
      if [[ -e $mount_point ]]; then
        [[ -d $mount_point && -z $(ls -A "$mount_point") ]] || fail "$mount_point exists and is not an empty directory"
      fi

      size_bytes=$(numfmt --from=iec "$size")
      free_bytes=$(df -B1 --output=avail "$backing_dir" | tail -n 1 | tr -d ' ')
      (( free_bytes - size_bytes >= minimum_free_bytes )) ||
        fail "allocating $size would leave $(( (free_bytes - size_bytes) / 1000000000 )) GB free on root, under the 50 GB floor"

      IFS= read -r passphrase || [[ -n $passphrase ]]
      [[ ''${#passphrase} -ge 20 ]] || fail "the recovery passphrase on stdin must be at least 20 characters"

      key_file=$(mktemp -p /run "app-volume-$name.XXXXXX")
      finished=false
      cleanup() {
        cryptsetup close "$mapping" 2>/dev/null || true
        shred -u "$key_file"
        [[ $finished == true ]] || rm -f "$container"
      }
      trap cleanup EXIT

      printf '%s' "$passphrase" > "$key_file"
      unset passphrase

      fallocate -l "$size" "$container"
      chmod 0600 "$container"
      cryptsetup luksFormat --batch-mode --type luks2 --key-file="$key_file" "$container"
      systemd-cryptenroll --unlock-key-file="$key_file" --tpm2-device=auto --tpm2-pcrs= "$container"
      cryptsetup open --key-file="$key_file" "$container" "$mapping"
      mkfs.ext4 -q -L "$name" "/dev/mapper/$mapping"
      cryptsetup close "$mapping"

      install -d -m 0755 "$mount_point"
      chattr +i "$mount_point"
      finished=true

      echo "homelab-app-volume-init: $container ready, $mount_point is immutable until mounted"
    '';
  };
in
{
  assertions = map (name: {
    assertion = lib.hasPrefix "${volumesDir}/" (backingFileOf name);
    message = "app volume ${name} must live under ${volumesDir}";
  }) (lib.attrNames volumes);

  environment.etc.crypttab.text = crypttab;

  fileSystems = lib.mapAttrs' (name: _: lib.nameValuePair (mountPointOf name) (mountOf name)) volumes;

  systemd.tmpfiles.rules = [ "d ${volumesDir} 0700 root root -" ];

  environment.systemPackages = [ pkgs.cryptsetup volumeInit ];
}
