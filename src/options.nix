{
  config,
  lib,
  pkgs,
  ...
}:
with lib;
let
  cfg = config.services.podmanix;
  yaml = pkgs.formats.yaml { };
  # creates sub module options for a dynamic option
  mkDynSubmod = mod: types.attrsOf (types.submodule mod);
  # creates sub module options for a static option
  mkSubmod =
    mod:
    types.submodule {
      options = mod;
    };
  #
  # Root-level backup defaults
  rootBackupDefaults = {
    user = "root";
    group = "root";
    targetDirs = [ ];
    tempDir = "/tmp";
    rollover = {
      enable = false;
      intervalDays = 14;
    };
    backupTime = null;
    useSSH = false;
    usePigz = false;
    encryption = {
      enable = false;
      keyPath = null;
    };
    checksum = false;
  };
  #
  # Shared backup option set.
  # `d` holds the defaults; `inherited` toggles whether the defaults come from
  # `services.podmanix.backups` (per-service) or are literals (root).
  mkBackupOpts =
    d: inherited:
    let
      opt =
        path: type: description:
        mkOption (
          {
            inherit type description;
            default = attrByPath path null d;
          }
          // optionalAttrs inherited {
            defaultText = literalExpression "config.services.podmanix.backups.${concatStringsSep "." path}";
          }
        );
    in
    {
      user = opt [ "user" ] types.str ''
        User the backup job runs as. Defaults to `root`, because files written by a
        container's (non keep-id) users are owned by subuids that the service user cannot read.
      '';
      group = opt [ "group" ] types.str "Group the backup job runs as.";
      targetDirs = opt [ "targetDirs" ] (types.listOf types.str) "Backup targets for the containers.";
      tempDir = opt [
        "tempDir"
      ] types.str "Temporary directory used when compressing/encrypting the backup.";
      rollover = mkOption {
        default = { };
        description = "Optional rollover of old archives within the target directories.";
        type = mkSubmod {
          enable = opt [ "rollover" "enable" ] types.bool "Rollover (pruning) of existing backup files.";
          intervalDays = opt [
            "rollover"
            "intervalDays"
          ] types.ints.positive "Age, in days, a backup needs to be before it is pruned.";
        };
      };
      backupTime = opt [
        "backupTime"
      ] (types.nullOr types.str) "Time the backup will trigger (systemd calendar format). `null` disables the timer.";
      useSSH = opt [ "useSSH" ] types.bool "If toggled, scp will be used for the backup transfers.";
      usePigz = opt [
        "usePigz"
      ] types.bool "Use pigz (multi-threaded gzip) when compressing the archive. Pigz will use all cores and memory available.";
      encryption = mkOption {
        default = { };
        description = "Uses `gpg` for encryption and integrity checks.";
        type = mkSubmod {
          enable = opt [ "encryption" "enable" ] types.bool "Enables use of gpg.";
          keyPath = opt [ "encryption" "keyPath" ] (types.nullOr types.str) "Path to the encryption key.";
        };
      };
      checksum = opt [
        "checksum"
      ] types.bool "Enables checksum validation. Uses sha256 for non-encrypted backups, GPG for encrypted ones.";
    };
in
{
  #  Options for services overlay
  options.services.podmanix = {
    enable = mkEnableOption "podmanix module";
    backups = mkOption {
      default = { };
      description = "Root configuration for Podmanix backups via Burenix. Every per-service backup field defaults to the value set here.";
      type = mkSubmod (
        {
          enable = mkEnableOption "backups for podman services";
        }
        // mkBackupOpts rootBackupDefaults false
      );
    };
    updates = mkOption {
      default = { };
      type = mkSubmod {
        enable = mkEnableOption "updates for rootless podman services";
        updateTime = mkOption {
          type = types.str;
          default = "Thu, 4:00:00";
          description = "Time the image pull and service restart will trigger. Uses systemd calendar format.";
        };
      };
    };
    services = mkOption {
      default = { };
      description = "The podman compose services, keyed by name. Each runs as `podmanix-<name>.service`.";
      type = mkDynSubmod (
        {
          name,
          config,
          options,
          ...
        }:
        {
          options = {
            enable = mkEnableOption "this podman compose service";
            user = mkOption {
              type = types.str;
              default = name;
              description = "System user to run the service under.";
            };
            group = mkOption {
              type = types.str;
              default = if config.user == "root" then "root" else name;
              defaultText = literalExpression "<name>";
              description = "Primary group for the service user. Defaults to a group per service, so data directories are not shared between services.";
            };
            uid = mkOption {
              type = types.nullOr types.int;
              default = null;
              description = "Fixed uid for the service user. When set, the unit is ordered after `user@<uid>.service` and `XDG_RUNTIME_DIR` is set explicitly.";
            };
            gid = mkOption {
              type = types.nullOr types.int;
              default = null;
              description = "Fixed gid for the service group.";
            };
            extraGroups = mkOption {
              type = types.listOf types.str;
              default = [ ];
              description = "Additional groups for the rootless user.";
            };
            joinPodmanixGroup = mkOption {
              type = types.bool;
              default = false;
              description = "Add the service user to the shared `podmanix` group.";
            };
            home = mkOption {
              type = types.str;
              default = "/var/podmanix/${config.user}";
              defaultText = literalExpression ''"/var/podmanix/''${user}"'';
              description = "Home directory of the service user. Podman's image and container storage lives here.";
            };
            subIdStart = mkOption {
              type = types.nullOr types.ints.positive;
              default = null;
              example = 300000;
              description = ''
                Start of an explicit 65536-wide subuid/subgid range. When `null`, NixOS allocates a
                unique range automatically (`autoSubUidGidRange`).
              '';
            };
            compose = mkOption {
              type = types.nullOr yaml.type;
              default = null;
              example = literalExpression ''
                {
                  services.web = {
                    image = "docker.io/library/nginx:latest";
                    ports = [ "8080:80" ];
                  };
                }
              '';
              description = "The compose document, written in Nix. Mutually exclusive with `composeFile`.";
            };
            composeFile = mkOption {
              type = types.nullOr types.path;
              default = if config.compose != null then yaml.generate "${name}-compose.yml" config.compose else null;
              defaultText = literalExpression "generated from `compose`";
              description = "Path to an external compose.yml file. Defaults to the file generated from `compose`.";
            };
            _composeFileSet = mkOption {
              type = types.bool;
              internal = true;
              readOnly = true;
              default = options.composeFile.highestPrio < (mkOptionDefault null).priority;
            };
            pullOnStart = mkOption {
              type = types.bool;
              default = true;
              description = "Pull images every time the service starts (`up --pull`). The update timer pulls independently.";
            };
            restartSec = mkOption {
              type = types.str;
              default = "10s";
              description = "Delay before systemd restarts a failed service.";
            };
            dataDirs = mkOption {
              type = types.listOf types.str;
              default = [ ];
              description = "Host directories used by the containers. Created via tmpfiles, owned by the service user and group, and required as mounts before start.";
            };
            dataDirMode = mkOption {
              type = types.str;
              default = "0750";
              description = "Mode for directories in `dataDirs`.";
            };
            fixOwnership = mkOption {
              type = types.bool;
              default = false;
              description = "Recursively chown `dataDirs` to the service user/group on boot (tmpfiles `Z`). Useful when migrating from a rootful container.";
            };
            requiresMountsFor = mkOption {
              type = types.listOf types.str;
              default = unique (config.dataDirs ++ config.backups.dataPaths);
              defaultText = literalExpression "dataDirs ++ backups.dataPaths";
              description = "Paths whose mounts must be up before the service starts (`RequiresMountsFor`).";
            };
            firewall = mkOption {
              default = { };
              description = "Firewall ports to open on the host.";
              type = mkSubmod {
                allowedTCPPorts = mkOption {
                  type = types.listOf types.port;
                  default = [ ];
                  description = "TCP ports to open on the local firewall.";
                };
                allowedUDPPorts = mkOption {
                  type = types.listOf types.port;
                  default = [ ];
                  description = "UDP ports to open on the local firewall.";
                };
              };
            };
            backups = mkOption {
              default = { };
              description = "Backup config for this service. Unset fields inherit from `services.podmanix.backups`.";
              type = mkSubmod (
                {
                  enable = mkEnableOption "backups for this service";
                  dataPaths = mkOption {
                    type = types.listOf types.str;
                    default = config.dataDirs;
                    defaultText = literalExpression "dataDirs";
                    description = "Path(s) to the container's state data.";
                  };
                  # removed in favour of per-field inheritance; asserted against in config.nix
                  overrides = mkOption {
                    type = types.nullOr types.anything;
                    default = null;
                    visible = false;
                  };
                }
                // mkBackupOpts cfg.backups true
              );
            };
          };
        }
      );
    };
  };
}
