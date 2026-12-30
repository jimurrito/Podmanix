{
  config,
  lib,
  pkgs,
  ...
}:
with lib;
let
  cfg = config.services.podmanix;
  srvs = cfg.services;
  enabledSrvs = filterAttrs (_: c: c.enable) srvs;
  #
  doUpdates = cfg.updates.enable;
  updateTime = cfg.updates.updateTime;
  doBackups = cfg.backups.enable;
  #
  srvMapper = logic: mkMerge (mapAttrsToList logic enabledSrvs);
  #
  podman = getExe pkgs.podman;
  podmanCompose = getExe pkgs.podman-compose;
  systemctl = "${config.systemd.package}/bin/systemctl";
  serviceDeps = [
    # allows access to the wrappers for new*idmap
    "/run/wrappers"
    pkgs.podman
    pkgs.podman-compose
  ];
  unitOf = name: "podmanix-${name}";
  #
  # Users (other than root) that may start/stop/restart a service's unit
  unitManagers =
    conf:
    unique (
      filter (u: u != "root") (
        optional doUpdates conf.user ++ optional (doBackups && conf.backups.enable) conf.backups.user
      )
    );
  #
  # Explicit subuid ranges must not overlap
  subIdWidth = 65536;
  explicitSubIds = filter (c: c.subIdStart != null) (attrValues enabledSrvs);
  overlappingSubIds = filter ({ a, b }: a.subIdStart < b.subIdStart + subIdWidth && b.subIdStart < a.subIdStart + subIdWidth) (
    concatLists (imap0 (i: a: map (b: { inherit a b; }) (drop (i + 1) explicitSubIds)) explicitSubIds)
  );
in
{
  config = mkIf cfg.enable {
    #
    assertions =
      flatten (
        mapAttrsToList (name: conf: [
          {
            assertion = conf.composeFile != null;
            message = "services.podmanix.services.${name}: set either `compose` or `composeFile`.";
          }
          {
            assertion = !(conf.compose != null && conf._composeFileSet);
            message = "services.podmanix.services.${name}: `compose` and `composeFile` are mutually exclusive.";
          }
          {
            assertion = (doBackups && conf.backups.enable) -> conf.backups.dataPaths != [ ];
            message = "services.podmanix.services.${name}: backups are enabled but `backups.dataPaths` (default: `dataDirs`) is empty.";
          }
          {
            assertion = (doBackups && conf.backups.enable) -> conf.backups.targetDirs != [ ];
            message = "services.podmanix.services.${name}: backups are enabled but `backups.targetDirs` is empty. Set it here or in services.podmanix.backups.";
          }
          {
            assertion = conf.backups.overrides == null;
            message = "services.podmanix.services.${name}.backups.overrides was removed: set the fields directly under `backups`; unset fields inherit from services.podmanix.backups.";
          }
        ]) enabledSrvs
      )
      ++ map (
        { a, b }:
        {
          assertion = false;
          message = "services.podmanix: subIdStart ranges of users `${a.user}` (${toString a.subIdStart}) and `${b.user}` (${toString b.subIdStart}) overlap; ranges are ${toString subIdWidth} wide.";
        }
      ) overlappingSubIds;
    #
    # Imports package for use in cli
    environment.systemPackages = [ pkgs.podman-compose ];
    #
    virtualisation.podman.enable = true;
    #
    # Rootless users and their groups
    users = {
      groups = mkMerge [
        { podmanix = { }; }
        (srvMapper (
          _: conf:
          mkIf (conf.group != "root" && conf.group != "podmanix") {
            ${conf.group} = optionalAttrs (conf.gid != null) { gid = conf.gid; };
          }
        ))
      ];
      users = srvMapper (
        _: conf:
        mkIf (conf.user != "root") {
          ${conf.user} = {
            isSystemUser = true;
            group = conf.group;
            extraGroups = conf.extraGroups ++ optional conf.joinPodmanixGroup "podmanix";
            uid = conf.uid;
            linger = true;
            createHome = true;
            home = conf.home;
            autoSubUidGidRange = conf.subIdStart == null;
            subUidRanges = optional (conf.subIdStart != null) {
              startUid = conf.subIdStart;
              count = subIdWidth;
            };
            subGidRanges = optional (conf.subIdStart != null) {
              startGid = conf.subIdStart;
              count = subIdWidth;
            };
          };
        }
      );
    };
    #
    # security idmap wrappers (newuidmap/newgidmap) are provided by the
    # nixpkgs shadow module (file capabilities since nixos-26.11).
    #
    networking = srvMapper (_: conf: { firewall = conf.firewall; });
    #
    systemd = srvMapper (
      name: conf:
      let
        unit = unitOf name;
        # explicit project name; otherwise podman-compose derives it from the
        # compose file's directory, which is `store` for every Nix store path
        compose = "${podmanCompose} -p ${name} -f ${conf.composeFile}";
        uid = toString conf.uid;
        userDeps = optional (conf.uid != null) "user@${uid}.service";
      in
      {
        #
        # Podman compose service
        services.${unit} = {
          description = "Podman Compose Service (${name} as ${conf.user}:${conf.group})";
          wants = [ "network-online.target" ] ++ userDeps;
          after = [ "network-online.target" ] ++ userDeps;
          wantedBy = [ "multi-user.target" ];
          path = serviceDeps;
          environment = optionalAttrs (conf.uid != null) { XDG_RUNTIME_DIR = "/run/user/${uid}"; };
          unitConfig = {
            # keep retrying for a while instead of giving up after 5 quick failures
            StartLimitIntervalSec = 600;
            StartLimitBurst = 10;
          }
          // optionalAttrs (conf.requiresMountsFor != [ ]) { RequiresMountsFor = conf.requiresMountsFor; };
          serviceConfig = {
            User = conf.user;
            Group = conf.group;
            WorkingDirectory = conf.home;
            ExecStart = "${compose} up --remove-orphans${optionalString conf.pullOnStart " --pull"}";
            ExecStop = "${compose} down -t 10";
            TimeoutStopSec = "30s";
            Restart = "always";
            RestartSec = conf.restartSec;
            # has to use simple as the notify modalities seem to have issues with rootless
          };
        };
        #
        # Update service: pull new images, then recreate the containers via a unit restart
        # (`podman-compose restart` would keep the old images).
        services."podmanix-update-${name}" = mkIf doUpdates {
          description = "Podmanix Update Service for [${name}]";
          path = serviceDeps;
          environment = optionalAttrs (conf.uid != null) { XDG_RUNTIME_DIR = "/run/user/${uid}"; };
          serviceConfig = {
            Type = "oneshot";
            User = conf.user;
            Group = conf.group;
            WorkingDirectory = conf.home;
            ExecStart = "${compose} pull";
            ExecStartPost = [
              "${systemctl} restart ${unit}.service"
              "${podman} system prune -f"
            ];
          };
        };
        timers."podmanix-update-${name}" = mkIf doUpdates {
          description = "Triggers update and restart of podmanix ${name} @ [${updateTime}]";
          wantedBy = [ "timers.target" ];
          timerConfig.OnCalendar = updateTime;
        };
        #
        # Data directories
        tmpfiles.rules =
          map (d: "d ${d} ${conf.dataDirMode} ${conf.user} ${conf.group} -") conf.dataDirs
          ++ optionals conf.fixOwnership (map (d: "Z ${d} - ${conf.user} ${conf.group} -") conf.dataDirs);
      }
    );
    #
    # Backups via Burenix
    services.burenix = mkIf doBackups {
      enable = true;
      backups = srvMapper (
        name: conf:
        let
          b = conf.backups;
          unit = unitOf name;
          mkScript = op: pkgs.writeShellScript "podmanix-${name}-${op}" ''
            echo "Performing ${op} on ${unit}.service"
            ${systemctl} ${op} ${unit}.service
            echo "${op} completed for ${unit}.service"
          '';
        in
        {
          "podmx-${name}" = mkIf b.enable {
            enable = true;
            sourceDirs = b.dataPaths;
            inherit (b)
              user
              group
              tempDir
              targetDirs
              rollover
              backupTime
              useSSH
              usePigz
              encryption
              checksum
              ;
            # If stopping the service fails, the backup does not run.
            preRunScript = {
              enable = true;
              file = mkScript "stop";
              exitOnFail = true;
            };
            # `always`: the service is started again even if the backup failed.
            postRunScript = {
              enable = true;
              file = mkScript "start";
              exitOnFail = true;
              always = true;
            };
          };
        }
      );
    };
    #
    # Polkit: let the (non-root) update/backup users manage their service's unit
    security.polkit = mkIf (doUpdates || doBackups) {
      enable = true;
      extraConfig = srvMapper (
        name: conf:
        let
          users = unitManagers conf;
        in
        mkIf (users != [ ]) ''
          polkit.addRule(function(action, subject) {
            if (action.id == "org.freedesktop.systemd1.manage-units" &&
                action.lookup("unit") == "${unitOf name}.service" &&
                ["start", "stop", "restart"].indexOf(action.lookup("verb")) >= 0 &&
                ${builtins.toJSON users}.indexOf(subject.user) >= 0) {
              return polkit.Result.YES;
            }
          });
        ''
      );
    };
  };
}
