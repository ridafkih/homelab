# Homelab

The NixOS configuration and Docker Compose apps for my home server, `homelab`.

## Hardware

A Ryzen 7 7800X3D with 64 GB of RAM and an RTX 4080 Super, used headless for Jellyfin transcodes. NixOS runs from a 2 TB NVMe. Two hard drives (12 TB and 16 TB) are pooled at `/data` with mergerfs. Details, disk IDs and the USB port rule are in [docs/hardware.md](./docs/hardware.md).

## What runs

NixOS runs the host: networking, Tailscale, the NVIDIA driver, storage, backups, the egress policy, sign-in (Pocket ID and Tinyauth) and a Paper Minecraft server. Everything else is a Docker Compose app under `apps/`:

- `caddy`: reverse proxy and TLS for the `rida.sh` subdomains, with Cloudflare DNS challenges
- `authentik`: single sign-on, reached from outside through its own Cloudflare tunnel
- `adguard`: DNS for the box and the tailnet
- `jellyfin`: media server, with NVENC on the 4080
- `media`: Prowlarr, Sonarr, Radarr, Bazarr, qBittorrent, qui and Jellyseerr
- `seafile`: file sync and sharing, with SeaDoc
- `open-webui`: Open WebUI
- `observability`: SigNoz, fed by an OpenTelemetry Collector behind a Tailscale Funnel for OTLP; ClickHouse keeps a year of telemetry on `/mnt/disk1/signoz/clickhouse`
- `ridash`: the Cloudflare tunnel for `rida.sh`
- `openseo`: OpenSEO, as its own Compose project
- `windows`: a Windows 11 VM, as its own Compose project
- `pc`: [pc.rida.sh](https://pc.rida.sh), its Postgres and its own Cloudflare tunnel, as its own Compose project

## Layout

```text
flake.nix          the flake; nixosConfigurations.homelab and the checks
flake.lock         pinned nixpkgs, sops-nix and disko
hosts/homelab/     the host: hardware, disko layout, secrets wiring, the test VM
modules/           one NixOS module per concern (backup, egress, storage, DNS, ...)
apps/              one directory per Compose app, plus its config files
compose.yaml       the homelab project, which includes the apps under apps/
homelab.env        non-secret settings shared by the Compose apps
secrets/           sops-encrypted secrets and the map from secrets to env files
scripts/           Compose lint and the VM smoke run
tests/             flake checks (VM tests, eval checks, shell suites) and their fixtures
docs/              hardware, restore, cutover and decision records
migration/         Arch-to-NixOS tooling, deleted after cutover
.github/           CI: evaluates the flake and builds the host
```

## Deploy

On the box, from the checkout:

```bash
sudo nixos-rebuild switch --flake .#homelab
```

Each Compose project runs as a systemd unit: `homelab-compose` (everything in `compose.yaml`), `openseo-compose` and `windows-compose`. A switch reloads a unit when its secrets change. To pick up a Compose change or restart one app:

```bash
sudo systemctl reload homelab-compose
sudo docker restart jellyfin
journalctl -u homelab-compose
```

Images are pinned by digest, except `pc:deployed`, which `scripts/build-image.sh` in the pc repo builds on the box. After building it, run `sudo systemctl reload pc`. The database password and tunnel token are in `/var/lib/pc/pc.env`, readable only by root and not in this repo.

## Tests

- `nix flake check` runs every check in `tests/`: the NixOS VM tests (they need KVM), the eval checks, the shell suites in `tests/shell-suites.nix` (the CI workflow's steps, Compose lint, the public-repo exposure scan, `.gitignore`, the README and restore guide), and the host build.
- `bash tests/secrets-repo.sh` scans the whole git history for secrets. It needs the history, so it runs in CI rather than in the sandbox.
- `scripts/hooks/pre-push` runs the exposure scan, with a denylist of names that must not be published from a file kept outside the repo, over each pushed tree and over the messages and added lines of every new commit. Turn it on in each clone that pushes with `git config core.hooksPath scripts/hooks` and `git config homelab.exposureDenylist <file>`; without the file it refuses the push. `tests/pre-push.sh` checks the hook in `nix flake check`.
- `bash tests/app-backups.sh` checks the nightly Voke and Coop backups and the weekly restore drill against fixture compose projects, a MinIO stand-in and a throwaway age key. It needs docker and sudo, so it runs by hand.
- `bash tests/ci-workflow-lint.sh` lints the CI workflow with actionlint. It needs docker, so it runs by hand.
- `bash tests/compose-coop.sh static` checks the Coop compose project and its tunnel ingress, and `bash tests/compose-coop.sh rehearsal --release-env <file> --coop-source <checkout>` brings it up as `coop-rehearsal` with fixture data behind a quick tunnel and tears it down. Both need docker, and the rehearsal needs the built release images and tailscale, so they run by hand.
- `bash tests/compose-voke.sh --static` checks the Voke compose project, its rehearsal overlay and the tunnel ingress. `bash tests/compose-voke.sh --release-env FILE --rehearsal-env FILE` also brings the whole stack up as `voke-rehearsal` behind quick tunnels on synthetic data and tears it down. It needs docker, so it runs by hand on the box.
- `bash tests/secrets-values.sh` (with `SOPS_AGE_KEY_FILE` set to the admin key) and `bash tests/secrets-age-keys.sh <vault> <token-file> <admin-key-file>` check the real secrets and the keys in 1Password, so they run by hand.
- `scripts/vm-smoke.sh core|media|obs` boots the whole host as a VM and checks every container and route. Run it from a separate build clone (the script says which directory it accepts), never the live checkout, on a host with a writable `/dev/kvm`, 16 GiB of free memory and 150 GiB of free disk; it runs the VM at the lowest CPU and IO priority.
- CI (`.github/workflows/nix.yml`) runs the history scan, evaluates the flake, builds `.#checks-novm` (every check not listed in `vmChecks` in `flake.nix`) and builds the host.

## Secrets

Secrets live in `secrets/homelab.yaml`, encrypted with sops to two post-quantum age keys (`age-keygen -pq`, ML-KEM-768 + X25519): the host's (`/var/lib/sops-nix/key.txt` on the box) and an admin key. Both private keys are kept in 1Password. Nothing secret is ever committed in plaintext. sops-nix decrypts them at boot, and `secrets/keys.tsv` says which env file under `/run/secrets/rendered` each one lands in. To edit:

```bash
sops secrets/homelab.yaml
```

`secrets/vm.yaml` and `secrets/test-age.key` are throwaway values for the test VM.

## Backups

Backups are on-disk only, with restic, every night at 03:30. There is no off-site copy for now. The two repos are crossed, so each disk's Seafile half is backed up onto the other disk:

- `/mnt/disk2/backup/restic` holds disk1's Seafile half
- `/mnt/disk1/backup/restic` holds disk2's Seafile half

Both also hold `/etc`, `/root`, the checkout and its app data, Tailscale's, Pocket ID's and Tinyauth's state, a few Docker volumes and nightly dumps of the Authentik, Pocket ID, Seafile and OpenSEO databases. The media library (`/data/media`) is never backed up: if it goes, it goes. The Windows VM disk is excluded too.

Restoring files, Seafile and the databases is in [docs/restore.md](./docs/restore.md).

## Minecraft

`modules/minecraft.nix` runs a Paper server for Java Edition on port 25565, open on the tailnet only. It runs in online mode with an enforced whitelist; to let someone in, add their username and UUID to `players` and switch. The world lives in `/var/lib/minecraft` and is capped by `max-world-size`. Paper ships with pausing off, so the module sets `pause-when-empty-seconds` to 60: the server stops ticking a minute after the last player leaves and resumes when someone joins. Before every start the module links the pinned jars in `plugins` into `/var/lib/minecraft/plugins` (Back gives everyone `/back` to their last death) and merges `bukkitSettings` into `bukkit.yml`, which keeps the connection throttle off; hand edits to those keys don't survive a restart. Every day at 10:00 UTC `minecraft-backup` flushes the world, archives it to `/mnt/disk1/backup/minecraft` and keeps the newest seven. To restore one, stop `minecraft-server`, unpack the archive into `/var/lib/minecraft` as the `minecraft` user and start it again.

## Egress

The whole box, host and containers, goes out through Mullvad via a Tailscale exit node. `mullvad-exit` checks every minute that the exit node is a Mullvad relay in the most preferred location that has one online, and moves to it if it isn't (or clears the exit node when no Mullvad relay is online), so a tailnet machine that advertises itself as an exit node can never carry the box's traffic. The locations are `homelab.egress.mullvadExitPreferences` in `hosts/homelab/default.nix`, in order: Vancouver, Seattle, anywhere in Canada, anywhere in the USA. With none of them online it takes Tailscale's suggestion or the highest-priority Mullvad relay. The egress policy is a kill switch: if Tailscale or the exit node is down, traffic fails closed instead of leaking to the ISP. LAN and Docker traffic stay local.

There is one exception: the Cloudflare tunnels (Authentik, `rida.sh` and `pc.rida.sh`) connect straight to Cloudflare's tunnel edge, because Cloudflare refuses tunnel connections from Mullvad's relays. Only Cloudflare's published tunnel-edge prefixes skip Mullvad, and Cloudflare already knows the box from the tunnel tokens.

## Not carried over

Pi-hole, Ollama and Keeper.sh no longer run here. The rest of what was left behind is listed in [docs/hardware.md](./docs/hardware.md#not-carried-over).

## Moving the box over

[docs/cutover.md](./docs/cutover.md) is the runbook for installing this config on the box, and for rolling back.

## License

[MIT](./LICENSE)
