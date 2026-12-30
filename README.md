# Podmanix

![Nix](https://img.shields.io/badge/language-Nix-5277C3?logo=nixos)
![License](https://img.shields.io/badge/license-GPL%20v3-blue)

A NixOS module for declaratively managing rootless Podman containers via `podman-compose`. Podmanix handles the full lifecycle of containerized services — automatic updates, firewall rules, and encrypted backups — all driven by a single `services.podmanix` configuration block.

Write your compose file in Nix, or bring your existing `yaml` files.

## Table of Contents

- [Requirements](#requirements)
- [Usage](#usage)
  - [Compose in Nix](#compose-in-nix)
  - [External compose file](#external-compose-file)
  - [Flake Setup](#flake-setup)
- [Options Reference](#options-reference)
  - [Top-level](#top-level)
  - [services.\<name\>](#servicesname)
  - [updates](#updates)
  - [backups](#backups)
- [How It Works](#how-it-works)
- [User & Directory Layout](#user--directory-layout)
- [Rootless Gotchas](#rootless-gotchas)
- [Migrating from 0e30f05 or earlier](#migrating-from-0e30f05-or-earlier)
- [Testing](#testing)
- [License](#license)

## Requirements

- NixOS (26.11+) with flakes enabled

## Usage

### Compose in Nix

`compose` takes the compose document as a Nix attrset; podmanix renders it with `pkgs.formats.yaml`. Paths, ports and versions stay in Nix, and the service is restarted on `switch` whenever the document changes. Because `compose` is a module option, other modules can merge into it (e.g. `services.podmanix.services.myapp.compose.services.web.environment.TZ = "UTC";`).

```nix
{ inputs, ... }:
let
  port = 8080;
  dataDir = "/srv/myapp";
in
{
  imports = [ inputs.podmanix.nixosModules.default ];

  services.podmanix = {
    enable = true;

    services.myapp = {
      enable = true;
      compose.services.web = {
        image = "docker.io/library/nginx:latest";
        ports = [ "${toString port}:80" ];
        volumes = [ "${dataDir}:/usr/share/nginx/html:ro" ];
      };
      # created via tmpfiles, owned by myapp:myapp, required as a mount before start,
      # and used as the default backup source
      dataDirs = [ dataDir ];
      firewall.allowedTCPPorts = [ port ];
      backups.enable = true;
    };

    updates.enable = true;

    backups = {
      enable     = true;
      targetDirs = [ "/mnt/backups" ];
      backupTime = "Mon, 4:00:00";
      encryption = {
        enable  = true;
        keyPath = "/root/backup-key";
      };
    };
  };
}
```

Apply with `nixos-rebuild switch`. The service runs as `podmanix-myapp.service`.

### External compose file

```nix
services.podmanix.services.myapp = {
  enable      = true;
  composeFile = ./compose/myapp.yml;
};
```

`compose` and `composeFile` are mutually exclusive; exactly one must be set.

### Flake Setup

```nix
{
  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-26.11";

    podmanix = {
      url = "git+http://forgejo.immerhouse.com/jimurrito/podmanix";
      inputs.nixpkgs.follows = "nixpkgs";
    };
  };

  outputs = { nixpkgs, podmanix, ... }: {
    nixosConfigurations.my-host = nixpkgs.lib.nixosSystem {
      system = "x86_64-linux";
      modules = [
        podmanix.nixosModules.default
        ./configuration.nix
      ];
    };
  };
}
```

`nixosModules.default` also imports the [Burenix](https://forgejo.immerhouse.com/jimurrito/burenix) module (used for backups). **If your configuration already imports Burenix** (directly or via another flake), import `nixosModules.podmanix` instead, which contains only podmanix, so the module isn't imported twice. Point both at the same Burenix input (`inputs.burenix.follows`).

## Options Reference

All options live under `services.podmanix`.

### Top-level

| Option | Type | Default | Description |
|---|---|---|---|
| `enable` | bool | `false` | Enable the Podmanix module |

---

### `services.<name>`

One entry per containerized service, keyed by name. Each becomes `podmanix-<name>.service`.

| Option | Type | Default | Description |
|---|---|---|---|
| `enable` | bool | `false` | Enable this service |
| `compose` | attrs\|null | `null` | Compose document in Nix (rendered to YAML) |
| `composeFile` | path\|null | generated from `compose` | Path to an external `compose.yml` |
| `user` | string | `<name>` | System user the service runs as |
| `group` | string | `<name>` | Primary group of the service user (one per service) |
| `uid` / `gid` | int\|null | `null` | Fixed uid/gid. With `uid` set, the unit is ordered after `user@<uid>.service` and `XDG_RUNTIME_DIR` is set |
| `extraGroups` | list of string | `[]` | Additional groups for the service user |
| `joinPodmanixGroup` | bool | `false` | Also add the user to the shared `podmanix` group |
| `home` | string | `/var/podmanix/<user>` | Home directory, where podman stores images and containers |
| `subIdStart` | int\|null | `null` | Start of an explicit 65536-wide subuid/subgid range; `null` = allocated automatically |
| `pullOnStart` | bool | `true` | Run `up --pull` on every start |
| `restartSec` | string | `"10s"` | Delay before restarting after a failure |
| `dataDirs` | list of string | `[]` | Host data dirs: created (tmpfiles), mount-ordered, default backup source |
| `dataDirMode` | string | `"0750"` | Mode for `dataDirs` |
| `fixOwnership` | bool | `false` | Recursively chown `dataDirs` to the service user on boot (tmpfiles `Z`) |
| `requiresMountsFor` | list of string | `dataDirs ++ backups.dataPaths` | `RequiresMountsFor=` for the unit |
| `firewall.allowedTCPPorts` | list of port | `[]` | TCP ports to open in the firewall |
| `firewall.allowedUDPPorts` | list of port | `[]` | UDP ports to open in the firewall |
| `backups.enable` | bool | `false` | Enable backups for this service (also needs top-level `backups.enable`) |
| `backups.dataPaths` | list of string | `dataDirs` | Paths to include in the backup archive |
| `backups.<field>` | — | inherited | Every field of the top-level [`backups`](#backups) block (except `enable`) can be set here; unset fields inherit the top-level value |

---

### `updates`

| Option | Type | Default | Description |
|---|---|---|---|
| `enable` | bool | `false` | Enable automatic updates |
| `updateTime` | string | `"Thu, 4:00:00"` | Update schedule (systemd calendar expression) |

---

### `backups`

Global backup settings; each service's `backups.*` fields default to these.

| Option | Type | Default | Description |
|---|---|---|---|
| `enable` | bool | `false` | Enable the backup system |
| `user` | string | `"root"` | User the backup job runs as (see below) |
| `group` | string | `"root"` | Group the backup job runs as |
| `targetDirs` | list of string | `[]` | Destination directories for backup archives |
| `tempDir` | string | `"/tmp"` | Temporary directory used during compression |
| `rollover.enable` | bool | `false` | Enable pruning of old backup archives |
| `rollover.intervalDays` | positive int | `14` | Days before old backups are pruned (only this service's archives) |
| `backupTime` | string\|null | `null` | Backup schedule (systemd calendar expression); `null` disables the timer |
| `useSSH` | bool | `false` | Transfer backups via SCP |
| `usePigz` | bool | `false` | Use `pigz` (multi-threaded gzip) for compression |
| `encryption.enable` | bool | `false` | Enable GPG encryption |
| `encryption.keyPath` | string\|null | `null` | Path to the GPG encryption key |
| `checksum` | bool | `false` | Enable checksum validation (sha256 for plain archives, GPG for encrypted) |

**Why root?** Files written by a container's users (anything other than the keep-id user) are owned on the host by subuids, which the service user cannot read. Running the backup as the service user only works if every file in the data paths is owned by it, e.g. with the [keep-id pattern](#rootless-gotchas).

## How It Works

1. **Rebuild**: NixOS creates a user and group per service, allocates a unique subuid/subgid range, and generates `podmanix-<name>.service`.
2. **Run**: the unit waits for `network-online.target` and the mounts of its data paths, then runs `podman-compose -p <name> up` as the service user. It restarts after `restartSec` on failure.
3. **Update**: a timer runs `podmanix-update-<name>`, which pulls new images, then restarts `podmanix-<name>.service` so the containers are recreated on the new images, then prunes unused resources. A polkit rule lets the service user restart only its own unit.
4. **Backup**: a [Burenix](https://forgejo.immerhouse.com/jimurrito/burenix) timer stops the service, archives (and optionally encrypts) the data paths, copies them to the targets, and starts the service again. The service is started again even if the backup fails. If stopping the service fails, the backup is skipped and the job is marked as failed.

## User & Directory Layout

Each service gets:

- a system user `<name>` and group `<name>`
- a home directory at `/var/podmanix/<user>/` (configurable with `home`)
- a unique 65536-wide subuid/subgid range: allocated automatically and kept in `/var/lib/nixos/auto-subuid-map`, or set with `subIdStart` (overlaps are rejected at evaluation)
- lingering enabled, so the user's systemd manager runs without a login

Services configured with `user = "root"` skip user creation and rootless setup entirely. The service then runs with full root privileges, which is not recommended.

## Rootless Gotchas

**Images that take `PUID`/`PGID` (linuxserver.io style).** Map the service user to the uid the image switches to, so its files are owned by the service user on the host:

```nix
compose.services.app = {
  userns_mode = "keep-id:uid=1000,gid=1000";
  environment = { PUID = "1000"; PGID = "1000"; };
};
```

**Reaching the host's own LAN address.** With podman ≥ 5's default `pasta` network, the container gets a copy of the host's IP, so connecting to the host's LAN address loops back into the container. Give the container its own address instead:

```nix
compose.services.app.network_mode = "pasta:-a,10.0.2.100,-n,24,-g,10.0.2.2";
```

**Migrating data from a rootful container.** Data owned by other host uids appears as `nobody` inside the user namespace, so an in-container `chown` fails. Fix ownership on the host first. Set `fixOwnership = true` with the paths in `dataDirs`, or run a one-off `chown -R <user>:<group>`.

**Devices.** Pass them through as usual (`devices = [ "/dev/dri:/dev/dri" ];`). The service user needs host permission on the device node, e.g. via `extraGroups = [ "render" ];`.

## Migrating from 0e30f05 or earlier

This release changes defaults:

- **Unit names**: `<name>.service` is now `podmanix-<name>.service`. Update any `after`/`requires` references to it.
- **Compose project name**: containers are now named `<name>_<service>_1` instead of `store_<service>_1`. The old unit's `down` removes the old containers during the switch.
- **Groups**: each service's default group is now `<name>`, no longer the shared `podmanix` group. Set `group = "podmanix";` to keep the old behaviour, or re-own existing data (`fixOwnership = true`).
- **subuid ranges**: these are no longer `100000–165535` for every service. After switching, the files that container users created on bind mounts are owned by the old range. Recursively chown them to the new range, or set `subIdStart = 100000;` for one service to keep its old mapping. That range is also used by normal users' automatic allocation, so this keeps the old (non-isolated) overlap.

**After switching, the service won't start until you clean up podman's storage.** Otherwise it keeps failing with `crun: open .../storage/overlay/<id>/merged: Permission denied`. Run these as root for each service:

```sh
U=<user>; G=<group>                   # e.g. nostalgia-tv nostalgia-tv
H=/var/podmanix/$U
# 1. NixOS only changes the group of the home directory itself. The files inside it
#    still have the `podmanix` group, which isn't mapped into the container's user
#    namespace any more, so crun (running as container root) can't open them.
find "$H" -xdev -user "$U" -group podmanix -exec chgrp -h "$G" {} +
# 2. Image layers are owned by the old subuid range. Wipe the cache; images are
#    re-pulled. This also deletes podman volumes: check `podman volume ls` first.
cd "$H" && runuser -u "$U" -- env XDG_RUNTIME_DIR=/run/user/$(id -u "$U") podman system reset -f
systemctl reset-failed podmanix-<name>.service && systemctl start podmanix-<name>.service
```
- **Backups**: `backups.overrides` is removed. Set the fields directly under `services.<name>.backups`; unset fields inherit from `services.podmanix.backups`. The backup job now runs as `root` by default.

## Testing

```sh
nix flake check                                   # evaluation + VM test
nix build -L .#checks.x86_64-linux.vm             # VM test only
nix run .#nixosConfigurations.test-vm.config.system.build.vm   # interactive VM
```

The VM test runs offline. It checks that both compose sources work, the per-service group and subuid isolation, that the update job recreates the containers, and the backup stop/archive/start cycle, including that the service is started again after a failed backup.

## License

[GPL v3](LICENSE.md)
