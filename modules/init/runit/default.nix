# A providers.services implementation backed by runit.
#
# runit has no dependencies: every service starts at once. So each unit touches a latch file
# once it is ready, and waits for its dependencies' latch files before starting. Latches are
# never removed while running, so edges only gate starting.
{
  config,
  pkgs,
  lib,
  ...
}:
let
  cfg = config.providers.services;

  kindOf = unit: lib.head (lib.attrNames unit.type);
  variantOf = unit: unit.type.${kindOf unit};
  readinessOf = unit: lib.head (lib.attrNames (variantOf unit).readiness);

  readinessLib = import ../../providers/services/readiness.nix {
    inherit pkgs lib;
  };
  shutdownLib = import ../../providers/services/shutdown.nix { inherit pkgs lib; };

  # Shutdown units stay out of the scan directory, where they would start at boot. Stage 3 runs
  # them.
  bootSide = shutdownLib.bootSideOf cfg.units;

  shutdownScript = shutdownLib.scriptFor cfg;

  # run scripts get a bare environment, so commands are absolute paths
  mkdir = lib.getExe' pkgs.coreutils "mkdir";
  sleep = lib.getExe' pkgs.coreutils "sleep";
  touch = lib.getExe' pkgs.coreutils "touch";

  # runsv does not give a service its own session, which e.g. agetty needs for a controlling
  # terminal. `setsid` here does not fork.
  setsid = "${pkgs.util-linux}/bin/setsid";

  # `sv` calls name the directory explicitly; SVDIR defaults elsewhere
  systemScanDir = "/run/service";
  systemLatchDir = "/run/providers-services";

  # a user's directory, created as root at boot (same as the dinit backend)
  userRoot = user: "/run/user-services/${user}";
  userScanDir = user: "${userRoot user}/service";
  userLatchDir = user: "${userRoot user}/latch";

  latch = latchDir: name: "${latchDir}/${name}.ready";

  # waits for each dependency's latch
  waitFor =
    latchDir: unit:
    lib.concatMapStrings (dep: readinessLib.waitForPath (latch latchDir dep)) unit.requires;

  # a finished oneshot must not exit, or runsv restarts it
  park = "exec ${sleep} infinity";

  # drops privileges for `user`/`group`
  chpst = lib.getExe' pkgs.runit "chpst";
  asUser =
    unit:
    if unit.user == null then
      ""
    else
      "${chpst} -u ${unit.user}${lib.optionalString (unit.group != null) ":${unit.group}"} ";

  runScript =
    latchDir: name: unit:
    let
      kind = kindOf unit;
      v = variantOf unit;
    in
    pkgs.writeShellScript "${name}-run" (
      ''
        exec 2>&1
        ${lib.optionalString (unit.path != [ ]) "export PATH=${lib.makeBinPath unit.path}:\$PATH"}
        ${mkdir} -p ${latchDir}
        ${waitFor latchDir unit}
      ''
      + (
        if kind == "oneshot" then
          ''
            ${asUser unit}${v.command}
            ${touch} ${latch latchDir name}
            ${park}
          ''
        else if readinessOf unit == "waitFor" then
          ''
            # wait in the background, then latch
            ( ${readinessLib.scriptFor name v.readiness}
              ${touch} ${latch latchDir name} ) &
            exec ${setsid} ${asUser unit}${v.command}
          ''
        else
          ''
            # fork readiness: latch immediately
            ${touch} ${latch latchDir name}
            exec ${setsid} ${asUser unit}${v.command}
          ''
      )
    );

  # Service directories, built in the store and copied somewhere writable before scanning
  # (runsv writes `supervise/` into each). Only the system tree has fingerprints; user trees
  # are not switched.
  serviceTree =
    {
      label,
      units,
      latchDir,
      fingerprints ? null,
      # unit name -> logger argv or null; runsv pipes the unit's output into log/run
      logCommands ? { },
    }:
    pkgs.runCommand "runit-services-${label}" { } ''
      mkdir -p $out
      ${lib.concatStringsSep "\n" (
        lib.mapAttrsToList (name: unit: ''
          mkdir -p $out/${name}
          ln -s ${runScript latchDir name unit} $out/${name}/run
          ${lib.optionalString ((logCommands.${name} or null) != null) ''
            mkdir -p $out/${name}/log
            # after the unit's requires, as its run script waits: one of them may mount where the
            # logger writes
            ln -s ${pkgs.writeShellScript "${name}-log" ''
              ${mkdir} -p ${latchDir}
              ${waitFor latchDir unit}
              exec ${lib.escapeShellArgs logCommands.${name}}
            ''} $out/${name}/log/run
          ''}
          ${lib.optionalString (fingerprints != null) ''
            printf '%s' ${lib.escapeShellArg fingerprints.${name}} > $out/${name}/fingerprint
          ''}
        '') units
      )}
    '';

  serviceDir = serviceTree {
    label = "system";
    units = bootSide;
    latchDir = systemLatchDir;
    fingerprints = cfg.switch.fingerprints;
    logCommands = cfg.log.commands;
  };

  sv = lib.getExe' pkgs.runit "sv";

  # Every service in a scan directory, including ones added by hand, as `name<TAB>state`.
  statusScript =
    label: scanDir:
    toString (
      pkgs.writeShellScript "runit-status-${label}" ''
        for dir in ${scanDir}/*; do
          [ -d "$dir" ] || continue
          unit=$(${lib.getExe' pkgs.coreutils "basename"} "$dir")

          case "$(${sv} status "$dir" 2>/dev/null)" in
            run:*) state=running ;;
            finish:*) state=stopping ;;
            down:*) state=stopped ;;
            *) state=unknown ;;
          esac

          printf '%s\t%s\n' "$unit" "$state"
        done
      ''
    );

  # ---- the user scope ----
  #
  # A user's tree runs under its own runsvdir in /run/user-services/<user>.
  userUnits = u: lib.filterAttrs (_: unit: unit.enable) u.units;

  userServiceDir =
    user: u:
    serviceTree {
      label = "user-${user}";
      units = userUnits u;
      latchDir = userLatchDir user;
      logCommands = u.log.commands;
    };

  # What a session runs: copy the tree to a writable place, then exec runsvdir.
  #
  # Files are refreshed in place rather than the tree deleted, so a second session for the same
  # user cannot remove the first one's tree. The second runsvdir finds every service locked and
  # does nothing.
  userSupervisor =
    user: u:
    toString (
      pkgs.writeShellScript "runit-user-supervisor-${user}" ''
        set -e
        export PATH=${
          lib.makeBinPath [
            pkgs.coreutils
            pkgs.runit
          ]
        }:$PATH

        ${mkdir} -p ${userLatchDir user} ${userScanDir user}

        # clear the last session's latches, or units would not wait for their dependencies
        rm -f ${userLatchDir user}/*.ready

        ${lib.concatStringsSep "\n" (
          lib.mapAttrsToList (name: _: ''
            ${mkdir} -p ${userScanDir user}/${name}
            cp -fL ${userServiceDir user u}/${name}/run ${userScanDir user}/${name}/run
            chmod u+w ${userScanDir user}/${name}/run
            ${
              if (u.log.commands.${name} or null) != null then
                ''
                  ${mkdir} -p ${userScanDir user}/${name}/log
                  cp -fL ${userServiceDir user u}/${name}/log/run ${userScanDir user}/${name}/log/run
                  chmod u+w ${userScanDir user}/${name}/log/run
                ''
              else
                # a logger left by an earlier generation
                "rm -rf ${userScanDir user}/${name}/log"
            }
          '') (userUnits u)
        )}

        # no `-P`: run scripts already use setsid
        exec ${pkgs.runit}/bin/runsvdir ${userScanDir user}
      ''
    );

  # HUP, not TERM: on TERM runsvdir exits and leaves its services running. On HUP it stops each
  # runsv, which stops its service.
  userStopSignal = "HUP";

  # `sv <verb> <unit>` with SVDIR set to the user's tree
  userCtl =
    user:
    toString (
      pkgs.writeShellScript "runit-user-ctl-${user}" ''
        export SVDIR=${userScanDir user}
        exec ${sv} "$@"
      ''
    );
in
{
  options.runit.enable = lib.mkOption {
    type = lib.types.bool;
    default = false;
    example = true;
    description = ''
      Whether to boot runit as PID 1, through `runit-init`, supervising with `runsvdir`. Sets
      {option}`providers.services.backend` to `runit` by default.
    '';
  };

  options.runit.userSupervisor.enable = lib.mkOption {
    type = lib.types.bool;
    default = false;
    example = true;
    description = ''
      Whether a `runsvdir` started by each user's session supervises that user's units. Sets
      {option}`providers.services.user.backend` to `runit` by default.

      Works with any PID 1, independent of {option}`runit.enable`.
    '';
  };

  options.runit.userSupervisor.users = lib.mkOption {
    type = with lib.types; listOf str;
    default = [ ];
    example = [ "alice" ];
    description = ''
      Users whose units a `runsvdir` started by their session supervises, whatever
      {option}`providers.services.user.backend` is. Sets their
      {option}`providers.services.users.<name>.backend`, which gives each a tree.
    '';
  };

  options.providers.services = {
    backend = lib.mkOption {
      type = lib.types.enum [ "runit" ];
    };

    runit.serviceDir = lib.mkOption {
      type = lib.types.path;
      readOnly = true;
      description = ''
        The generated runit service directories.

        To run them under another init, copy this somewhere writable once (`runsv` writes into
        it), then run `runsvdir` over the copy with `runit` on its `PATH`. See
        `tests/providers/services-runit.nix`.
      '';
    };
  };

  config = lib.mkMerge [
    (lib.mkIf config.runit.enable {
      providers.services.backend = lib.mkDefault "runit";
    })

    (lib.mkIf config.runit.userSupervisor.enable {
      providers.services.user.backend = lib.mkDefault "runit";
    })

    {
      providers.services.user.implementations.runit = {
        supervisor.command = user: [ (userSupervisor user cfg.users.${user}) ];
        supervisor.stopSignal = userStopSignal;
        ctl = userCtl;
        status = user: statusScript "user-${user}" (userScanDir user);
      };

      providers.services.users = lib.genAttrs config.runit.userSupervisor.users (_: {
        backend = lib.mkDefault "runit";
      });

      # The user's directory, created as root at boot. The dinit and s6-rc backends define the
      # same unit for their users.
      providers.services.units = lib.mapAttrs' (
        user: _:
        lib.nameValuePair "user-services-dir--${user}" {
          description = "service directory for ${user}";
          requires = [ "tmpfiles-setup" ];
          type.oneshot.command = pkgs.writeShellScript "user-services-dir-${user}" ''
            ${mkdir} -p ${userRoot user}
            ${lib.getExe' pkgs.coreutils "chown"} ${user} ${userRoot user}
          '';
        }
      ) (cfg.user.usersOf "runit");
    }

    (lib.mkIf (cfg.backend == "runit") {
      providers.services.runit.serviceDir = serviceDir;

      providers.services.supportedFeatures = {
        # stopping is TERM then KILL on a fixed schedule
        startTimeout = false;
        stopTimeout = false;
        timeoutKill = false;
        # runit's ./finish conventions differ and are not wired up here
        finish = false;
        oneshotDown = false;

        # No notify or s6. No pidfile: runsv would restart a forking daemon forever.
        readiness = [
          "fork"
          "waitFor.socket"
          "waitFor.path"
          "waitFor.check"
        ];

        # via chpst
        user = true;
        group = true;

        # set by the run script
        path = true;
      };

      # runit runs /etc/runit/1, 2 and 3 (setup, supervise, teardown). Activation, which creates
      # them, runs in finix-init first.
      providers.services.pid1.exec = [ "${pkgs.runit}/bin/runit-init" ];

      # runit mounts nothing itself
      providers.services.initPaths = lib.getAttrs [
        "/sys/fs/cgroup"
        "/dev/pts"
        "/dev/shm"
        "/dev/mqueue"
      ] (import ../../providers/services/init-paths.nix { inherit config; });

      # `runit-init 0|6` writes /etc/runit/stopit and reboot (the directory is writable), then
      # signals PID 1. runit cannot halt without powering off, so halt is poweroff.
      providers.services.pid1.shutdownCommands =
        let
          runitInit =
            arg:
            pkgs.writeShellScript "runit-${arg}" ''
              exec ${pkgs.runit}/bin/runit-init ${arg}
            '';
        in
        {
          poweroff = runitInit "0";
          halt = runitInit "0";
          reboot = runitInit "6";
        };

      environment.etc = {
        # Stage 1: copy the services somewhere writable and create the latch directory. Not
        # tmpfiles rules, which run as a unit inside this directory.
        "runit/1".source = pkgs.writeShellScript "runit-stage-1" ''
          export PATH=${lib.makeBinPath [ pkgs.coreutils ]}:$PATH
          mkdir -p ${systemLatchDir}
          rm -rf ${systemScanDir}
          cp -rL ${serviceDir} ${systemScanDir}
          chmod -R u+w ${systemScanDir}
        '';

        # Stage 2. runit on PATH, since runsvdir execs runsv by name. `-P` gives each runsv a
        # session, which agetty needs for a controlling terminal.
        "runit/2".source = pkgs.writeShellScript "runit-stage-2" ''
          export PATH=${lib.makeBinPath [ pkgs.runit ]}:$PATH
          exec ${lib.getExe' pkgs.runit "runsvdir"} -P ${systemScanDir}
        '';

        # Stage 3, after all services have stopped: run the shutdown units.
        "runit/3".source = pkgs.writeShellScript "runit-stage-3" ''
          export PATH=${lib.makeBinPath [ pkgs.coreutils ]}:$PATH
          echo "runit: shutting down"
          ${lib.optionalString (shutdownScript != null) "${shutdownScript}"}
        '';
      };

      providers.services.ctl.status = statusScript "system" systemScanDir;

      providers.services.switch = {
        list = pkgs.writeShellScript "runit-list" ''
          for dir in ${systemScanDir}/*; do
            [ -d "$dir" ] || continue
            unit=$(${lib.getExe' pkgs.coreutils "basename"} "$dir")
            ${sv} status "$dir" 2>/dev/null | ${lib.getExe' pkgs.gnugrep "grep"} -q '^run:' || continue

            # A service with no fingerprint (e.g. added by hand) is still listed, as `unknown`,
            # so the engine reconciles it.
            if [ -e "$dir/fingerprint" ]; then
              printf '%s\t%s\n' "$unit" "$(cat "$dir/fingerprint")"
            else
              printf '%s\tunknown\n' "$unit"
            fi
          done
        '';

        activate = pkgs.writeShellScript "runit-activate" ''
          export PATH=${lib.makeBinPath [ pkgs.coreutils ]}:$PATH

          while read -r unit; do
            # Copy the new definition into the scan directory first. Replace only our files;
            # `supervise/` belongs to the running runsv. Skip units neither tree has.
            if [ ! -d ${serviceDir}/"$unit" ] && [ ! -d ${systemScanDir}/"$unit" ]; then
              continue
            fi

            if [ -d ${serviceDir}/"$unit" ]; then
              mkdir -p ${systemScanDir}/"$unit"

              cp -fL ${serviceDir}/"$unit"/run ${systemScanDir}/"$unit"/run
              cp -fL ${serviceDir}/"$unit"/fingerprint ${systemScanDir}/"$unit"/fingerprint
              chmod u+w ${systemScanDir}/"$unit"/run ${systemScanDir}/"$unit"/fingerprint

              # runsvdir rescans every 5s; wait for a runsv before `sv start`
              for _ in $(seq 1 100); do
                if [ -e ${systemScanDir}/"$unit"/supervise/ok ]; then
                  break
                fi
                sleep 0.1
              done
            fi

            ${sv} start ${systemScanDir}/"$unit" || echo "start $unit failed" >&2
          done
        '';

        deactivate = pkgs.writeShellScript "runit-deactivate" ''
          while read -r unit; do
            ${sv} stop ${systemScanDir}/"$unit" || echo "stop $unit failed" >&2
            rm -f ${systemLatchDir}/"$unit".ready
          done
        '';
      };
    })
  ];
}
