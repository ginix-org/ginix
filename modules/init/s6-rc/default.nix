# A providers.services implementation backed by s6-rc.
#
# Units are compiled into an s6-rc database at build time. s6 readiness is native, through
# `notification-fd`; pid files are not supported.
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
  commandOf = unit: (variantOf unit).command or null;

  s6rc = pkgs.callPackage ../../../pkgs/s6-rc { };

  # s6-rc dependencies bind lifetimes: stopping or restarting a unit restarts what depends
  # on it, and a switch brings everything back up afterwards. pkgs/s6-rc patches out
  # stock s6-rc-update's restart propagation to still-up dependents of new services.
  dependencies = unit: lib.concatMapStrings (dep: "${dep}\n") unit.requires;

  readinessLib = import ../../providers/services/readiness.nix {
    inherit pkgs lib;
  };
  shutdownLib = import ../../providers/services/shutdown.nix { inherit pkgs lib; };

  # Shutdown units are left out of the database, which is started whole at boot. rc.shutdown
  # runs them.
  bootSide = shutdownLib.bootSideOf cfg.units;

  shutdownScript = shutdownLib.scriptFor cfg;

  # Reads unit names on stdin and keeps those in this database, in $units. s6-rc rejects a
  # whole change that names an unknown service.
  knownFilter = ''
    known=" ${lib.concatStringsSep " " (lib.attrNames bootSide)} "
    units=""
    while read -r unit; do
      case "$known" in
        *" $unit "*) units="$units $unit" ;;
      esac
    done
  '';

  # null unless this unit is a service with a waitFor readiness
  waitScript =
    name: unit:
    if kindOf unit == "service" then readinessLib.scriptFor name (variantOf unit).readiness else null;

  # `logs`: unit name -> logger argv or null. Only the system tree has loggers.

  # Shared by run/up/down/finish so cleanup sees the unit's PATH/environment.
  preamble = unit: ''
    ${lib.optionalString (unit.path != [ ]) "export PATH=${lib.makeBinPath unit.path}:$PATH"}
    ${lib.concatStringsSep "\n" (
      lib.mapAttrsToList (k: v: "export ${k}=${lib.escapeShellArg v}") unit.environment
    )}
  '';

  # `s6-setuidgid user:group` parses only numeric ids, and ids aren't known at build
  # time (userborn/external accounts) - resolve names at runtime instead. Primary
  # group is the named one; supplementary groups stay the named user's.
  asUser =
    unit:
    if unit.user == null && unit.group == null then
      ""
    else if unit.group == null then
      "${lib.getExe' pkgs.s6 "s6-setuidgid"} ${unit.user} "
    else if unit.user != null then
      "${lib.getExe' pkgs.s6 "s6-envuidgid"} ${unit.user} ${lib.getExe' pkgs.s6 "s6-envuidgid"} -g ${unit.group} ${lib.getExe' pkgs.s6 "s6-applyuidgid"} -Uz "
    else
      "${lib.getExe' pkgs.s6 "s6-envuidgid"} root ${lib.getExe' pkgs.s6 "s6-envuidgid"} -g ${unit.group} ${lib.getExe' pkgs.s6 "s6-applyuidgid"} -Uz ";
  runScript =
    logs: name: unit:
    pkgs.writeShellScript "${name}-run" ''
      ${preamble unit}
      ${lib.optionalString ((logs.${name} or null) != null) ''
        # stdout and stderr to the unit's logger
        exec > >(exec ${lib.escapeShellArgs logs.${name}}) 2>&1
      ''}
      ${
        lib.optionalString (waitScript name unit != null) ''
          # waitFor: wait in the background, then notify s6 on fd 3
          (
            ${waitScript name unit}
            printf '\n' >&3
          ) &
          # the daemon must not inherit it: sysklogd reads an open fd 3 as a passed socket
          exec 3>&-
        ''
      }exec ${asUser unit}${commandOf unit}${
        # s6 readiness: append the daemon's flag with fd 3 (services only)
        lib.optionalString (
          kindOf unit == "service" && readinessOf unit == "s6" && (variantOf unit).readiness.s6.flag != null
        ) " ${(variantOf unit).readiness.s6.flag} 3"
      }
    '';

  # Shares up's identity/environment: teardown must undo as the unit that set up.
  downScript =
    logs: name: unit:
    pkgs.writeShellScript "${name}-down" ''
      ${preamble unit}
      ${lib.optionalString ((logs.${name} or null) != null) ''
        exec > >(exec ${lib.escapeShellArgs logs.${name}}) 2>&1
      ''}
      exec ${asUser unit}${(variantOf unit).down}
    '';

  # Always exit 0 (hence `|| :` too, in case the shell ever gains `-e`): s6 reads
  # finish exit 125 as "do not restart", which must not be unit-triggerable. No syslog
  # redirect: short-lived, output to the catch-all. $3 is normalised to the unit name
  # (s6 passes the service directory there).
  finishScript =
    name: unit:
    pkgs.writeShellScript "${name}-finish" ''
      ${preamble unit}
      SERVICE_EXIT_CODE=$1
      if [ "$1" -gt 255 ] 2>/dev/null; then SERVICE_EXIT_SIGNAL=$2; else SERVICE_EXIT_SIGNAL=0; fi
      SERVICE_NAME=${lib.escapeShellArg name}
      export SERVICE_EXIT_CODE SERVICE_EXIT_SIGNAL SERVICE_NAME
      ${asUser unit}${(variantOf unit).finish} "$1" "$2" ${lib.escapeShellArg name} "$4" || :
      exit 0
    '';

  # timeout-kill = timeoutKill ?? stopTimeout; timeout-down = stopTimeout
  # ?? timeout-kill+5 (finish grace; 5s is also s6's default finish cap, raised
  # to timeout-down when finish is set - see unitDir). Neither set, or a set
  # value of 0: emit neither file - s6's unbounded default. Where both are set
  # timeout-down never undercuts timeout-kill+5.
  killTimeoutOf =
    unit:
    let
      v =
        if (variantOf unit).timeoutKill or null != null then
          (variantOf unit).timeoutKill
        else
          (variantOf unit).stopTimeout or null;
    in
    if v == null || v == 0 then null else v;

  downTimeoutOf =
    unit:
    let
      s = (variantOf unit).stopTimeout or null;
      k = killTimeoutOf unit;
    in
    if s != null && s != 0 then
      if k != null then lib.max s (k + 5) else s
    else if k != null then
      k + 5
    else
      null;

  # one directory per unit, in the source layout s6-rc-compile expects
  unitDir =
    logs: name: unit:
    let
      kind = kindOf unit;
    in
    ''
      mkdir -p $out/source/${name}
      printf '%s\n' ${if kind == "service" then "longrun" else "oneshot"} > $out/source/${name}/type
      printf '%s' ${lib.escapeShellArg (dependencies unit)} > $out/source/${name}/dependencies
    ''
    + (
      # `run` is an executable, so it is linked. `up` is an execline command line, so the
      # script's path is written into it.
      if kind == "service" then
        ''
          ln -s ${runScript logs name unit} $out/source/${name}/run
        ''
        # `s6` and `waitFor` both notify on fd 3; `fork` does not notify
        +
          lib.optionalString
            (lib.elem (readinessOf unit) [
              "s6"
              "waitFor"
            ])
            ''
              printf '3\n' > $out/source/${name}/notification-fd
            ''
        + lib.optionalString ((variantOf unit).finish or null != null) ''
          ln -s ${finishScript name unit} $out/source/${name}/finish
        ''
        # s6 caps finish at 5s unless told otherwise; a transition bound the unit
        # asked for is the budget its finish may use
        + lib.optionalString ((variantOf unit).finish or null != null && downTimeoutOf unit != null) ''
          printf '%d\n' ${toString (downTimeoutOf unit * 1000)} > $out/source/${name}/timeout-finish
        ''
      else
        ''
          printf '%s\n' ${runScript logs name unit} > $out/source/${name}/up
        ''
        + lib.optionalString (((variantOf unit).down or null) != null) ''
          printf '%s\n' ${downScript logs name unit} > $out/source/${name}/down
        ''
    )
    + lib.optionalString ((variantOf unit).startTimeout or null != null) ''
      printf '%d\n' ${toString ((variantOf unit).startTimeout * 1000)} > $out/source/${name}/timeout-up
    ''
    + lib.optionalString (killTimeoutOf unit != null) ''
      printf '%d\n' ${toString (killTimeoutOf unit * 1000)} > $out/source/${name}/timeout-kill
    ''
    + lib.optionalString (downTimeoutOf unit != null) ''
      printf '%d\n' ${toString (downTimeoutOf unit * 1000)} > $out/source/${name}/timeout-down
    '';

  # Compiles a unit set into a database, so configuration errors fail the build. Used for the
  # system and for each user.
  databaseFor =
    label: units: logs:
    pkgs.runCommand "s6-rc-database-${label}" { nativeBuildInputs = [ s6rc ]; } ''
      mkdir -p $out
      ${lib.concatStrings (lib.mapAttrsToList (unitDir logs) units)}

      mkdir -p $out/source/everything
      printf 'bundle\n' > $out/source/everything/type
      printf '%s' ${
        lib.escapeShellArg (lib.concatMapStrings (n: "${n}\n") (lib.attrNames units))
      } > $out/source/everything/contents

      s6-rc-compile $out/db $out/source
    '';

  database = databaseFor "system" bootSide cfg.log.commands;

  live = "/run/s6-rc";
  # not /run/service, which s6-linux-init's s6-svscan scans
  scanDir = "/run/s6-rc-service";

  # ---- the user scope ----
  #
  # A user's tree runs under its own s6-svscan and s6-rc, in /run/user-services/<user>.
  userRoot = user: "/run/user-services/${user}";
  userLive = user: "${userRoot user}/live";
  userScanDir = user: "${userRoot user}/service";

  userUnits = u: lib.filterAttrs (_: unit: unit.enable) u.units;
  userDatabase = user: u: databaseFor "user-${user}" (userUnits u) u.log.commands;

  # s6-svscan's SIGTERM handler. Stops the services through s6-rc first, so they stop in
  # dependency order, and removes the live directory for the next session.
  userSigterm =
    user:
    pkgs.writeShellScript "s6-rc-user-sigterm-${user}" ''
      ${lib.getExe' s6rc "s6-rc"} -l ${userLive user} -bDa change || :
      ${lib.getExe' pkgs.coreutils "rm"} -rf ${userLive user}
      exec ${lib.getExe' pkgs.s6 "s6-svscanctl"} -t ${userScanDir user}
    '';

  # What a session runs. It execs into s6-svscan, so the launcher signals s6-svscan directly.
  #
  # The database is copied out of the store first: s6-rc-init writes into the service
  # directories it copies, and as a non-root user it cannot write to read-only ones.
  #
  # s6-rc-init needs a running s6-svscan, so it runs in the background after the scanner's
  # control fifo appears.
  userSupervisor =
    user: u:
    toString (
      pkgs.writeShellScript "s6-rc-user-supervisor-${user}" ''
        set -e
        export PATH=${
          lib.makeBinPath [
            pkgs.coreutils
            pkgs.s6
            s6rc
          ]
        }:$PATH

        # a second session for the same user is refused, leaving the first one's tree intact
        if [ -p ${userScanDir user}/.s6-svscan/control ]; then
          echo "s6-rc: a supervision tree for ${user} is already running" >&2
          exit 1
        fi

        # Start clean: s6-rc-init refuses an existing live directory, and a leftover scan
        # directory would start every unit at once. chmod first, as leftovers may be read-only.
        chmod -R u+w ${userRoot user}/db ${userLive user} ${userScanDir user} 2>/dev/null || :
        rm -rf ${userRoot user}/db ${userLive user} ${userScanDir user}

        cp -rL ${userDatabase user u}/db ${userRoot user}/db
        chmod -R u+rwX ${userRoot user}/db

        mkdir -p ${userScanDir user}/.s6-svscan
        ln -sf ${userSigterm user} ${userScanDir user}/.s6-svscan/SIGTERM

        (
          while [ ! -p ${userScanDir user}/.s6-svscan/control ]; do
            sleep 0.05
          done

          s6-rc-init -c ${userRoot user}/db -l ${userLive user} ${userScanDir user}
          s6-rc -l ${userLive user} -up change everything
        ) &

        exec s6-svscan ${userScanDir user}
      ''
    );

  # `<verb> <unit>`, translated to s6-rc's `-u`/`-d change`
  userCtl =
    user:
    toString (
      pkgs.writeShellScript "s6-rc-user-ctl-${user}" ''
        verb="$1"
        shift

        s6rc() { exec ${lib.getExe' s6rc "s6-rc"} -l ${userLive user} "$@"; }

        case "$verb" in
          start) s6rc -u change "$@" ;;
          stop) s6rc -d change "$@" ;;
          restart)
            ${lib.getExe' s6rc "s6-rc"} -l ${userLive user} -d change "$@"
            s6rc -u change "$@"
            ;;
          status) exec ${lib.getExe' pkgs.s6 "s6-svstat"} ${userScanDir user}/"$1" ;;
          *)
            echo "s6-rc: unknown verb $verb" >&2
            exit 2
            ;;
        esac
      ''
    );

  # a unit is running if it is in the up set
  userStatus =
    user: u:
    toString (
      pkgs.writeShellScript "s6-rc-user-status-${user}" ''
        up=$(${lib.getExe' s6rc "s6-rc"} -l ${userLive user} -a list 2>/dev/null || :)

        for unit in ${lib.concatStringsSep " " (lib.attrNames (userUnits u))}; do
          if printf '%s\n' "$up" | ${lib.getExe' pkgs.gnugrep "grep"} -qx -- "$unit"; then
            state=running
          else
            state=stopped
          fi

          printf '%s\t%s\n' "$unit" "$state"
        done
      ''
    );
  # The running generation's fingerprints, seeded at boot. Not in /etc, which a switch rewrites
  # before the engine reads it.
  runFingerprints = "/run/s6-rc-fingerprints";

  fingerprintDir = pkgs.runCommand "s6-rc-fingerprints" { } (
    ''
      mkdir -p $out
    ''
    + lib.concatStrings (
      lib.mapAttrsToList (
        name: fp: "printf '%s' ${lib.escapeShellArg fp} > $out/${name}\n"
      ) cfg.switch.fingerprints
    )
  );

  # ---- under PID 1 ----
  #
  # s6-rc runs its own s6-svscan as PID 1's child, over its own scan directory. Under
  # s6-linux-init that is a second s6-svscan, beside PID 1's.

  # Start clean: s6-rc-init refuses an existing live directory. It needs a running s6-svscan, so
  # it runs in the background once the scanner's control fifo appears.
  child = pkgs.writeShellScript "s6-rc-child" ''
    set -e
    export PATH=${
      lib.makeBinPath [
        pkgs.coreutils
        pkgs.s6
        s6rc
      ]
    }:$PATH

    rm -rf ${live} ${scanDir}
    mkdir -p ${scanDir}/.s6-svscan

    (
      while [ ! -p ${scanDir}/.s6-svscan/control ]; do
        sleep 0.05
      done

      s6-rc-init -c ${database}/db -l ${live} ${scanDir}
      exec s6-rc -l ${live} -v2 -up change everything
    ) &

    exec s6-svscan ${scanDir}
  '';

  # Every unit down in dependency order, then the shutdown units, then the scanner exits.
  stop = pkgs.writeShellScript "s6-rc-stop" ''
    ${lib.getExe' s6rc "s6-rc"} -l ${live} -v2 -bDa change || :
    ${lib.optionalString (shutdownScript != null) shutdownScript}
    ${lib.getExe' pkgs.s6 "s6-svscanctl"} -t ${scanDir} || :
  '';
in
{
  imports = [
    ../s6-linux-init
    ../harmonix-rc/initrd.nix
    (lib.mkRenamedOptionModule [ "s6-rc" ] [ "init" "s6-rc" ])
  ];

  options.init.s6-rc.enable = lib.mkOption {
    type = lib.types.bool;
    default = false;
    example = true;
    description = ''
      Whether to supervise services with `s6-rc`. Sets {option}`providers.services.backend` to
      `s6-rc` by default. It runs under {option}`providers.init.backend`, which defaults to
      `s6-linux-init`.
    '';
  };

  options.init.s6-rc.userSupervisor.enable = lib.mkOption {
    type = lib.types.bool;
    default = false;
    example = true;
    description = ''
      Whether an `s6-svscan` started by each user's session supervises that user's units. Sets
      {option}`providers.services.user.backend` to `s6-rc` by default.

      Works with any PID 1, independent of {option}`init.s6-rc.enable`.
    '';
  };

  options.init.s6-rc.userSupervisor.users = lib.mkOption {
    type = with lib.types; listOf str;
    default = [ ];
    example = [ "alice" ];
    description = ''
      Users whose units an `s6-svscan` started by their session supervises, whatever
      {option}`providers.services.user.backend` is. Sets their
      {option}`providers.services.users.<name>.backend`, which gives each a tree.
    '';
  };

  options.providers.services = {
    backend = lib.mkOption {
      type = lib.types.enum [ "s6-rc" ];
    };

    # it has a per-user mode: `user.implementations.s6-rc` below
    user.backend = lib.mkOption {
      type = lib.types.nullOr (lib.types.enum [ "s6-rc" ]);
    };

    s6-rc.database = lib.mkOption {
      type = lib.types.path;
      readOnly = true;
      description = ''
        The compiled service database. Use with `s6-rc-init -c <this>/db -l ${live}` under a
        running `s6-svscan`; see `tests/providers/services-s6rc.nix`.
      '';
    };
  };

  config = lib.mkMerge [
    (lib.mkIf config.init.s6-rc.enable {
      providers.services.backend = lib.mkDefault "s6-rc";
    })

    (lib.mkIf config.init.s6-rc.userSupervisor.enable {
      providers.services.user.backend = lib.mkDefault "s6-rc";
    })

    {
      # stopped by the default TERM; see userSigterm
      providers.services.user.implementations.s6-rc = {
        supervisor.command = user: [ (userSupervisor user cfg.users.${user}) ];
        ctl = userCtl;
        status = user: userStatus user cfg.users.${user};
      };

      providers.services.users = lib.genAttrs config.init.s6-rc.userSupervisor.users (_: {
        backend = lib.mkDefault "s6-rc";
      });

      # The user's directory, created as root at boot. The dinit and runit backends define the
      # same unit for their users.
      providers.services.units = lib.mapAttrs' (
        user: _:
        lib.nameValuePair "user-services-dir--${user}" {
          description = "supervision directory for ${user}";
          requires = [ "tmpfiles-setup" ];
          type.oneshot.command = pkgs.writeShellScript "user-services-dir-${user}" ''
            ${lib.getExe' pkgs.coreutils "mkdir"} -p ${userRoot user}
            ${lib.getExe' pkgs.coreutils "chown"} ${user} ${userRoot user}
          '';
        }
      ) (cfg.user.usersOf "s6-rc");
    }

    (lib.mkIf (cfg.backend == "s6-rc") {
      # no initrd mode of its own yet
      providers.services.initrd.backend = lib.mkDefault "harmonix-rc";

      providers.services.s6-rc.database = database;

      providers.services.supportedFeatures = {
        # timeout-up/down/kill per unit - mapping at killTimeoutOf
        startTimeout = true;
        stopTimeout = true;
        timeoutKill = true;
        finish = true;
        oneshotDown = true;

        # No notify. No pidfile: s6-supervise would restart a forking daemon forever.
        readiness = [
          "fork"
          "s6"
          "waitFor.socket"
          "waitFor.path"
          "waitFor.check"
        ];

        user = true;
        # primary group only - see asUser
        group = true;
        path = true;
      };

      # a unit is running if it is in the up set
      providers.services.ctl.status = toString (
        pkgs.writeShellScript "s6-rc-status" ''
          up=$(${lib.getExe' s6rc "s6-rc"} -l ${live} -a list 2>/dev/null || :)

          for unit in ${lib.concatStringsSep " " (lib.attrNames bootSide)}; do
            if printf '%s\n' "$up" | ${lib.getExe' pkgs.gnugrep "grep"} -qx -- "$unit"; then
              state=running
            else
              state=stopped
            fi

            printf '%s\t%s\n' "$unit" "$state"
          done
        ''
      );

      providers.services.switch = {
        list = pkgs.writeShellScript "s6-rc-list" ''
          # A unit with no recorded fingerprint is still listed, as `unknown`, so the engine
          # reconciles it.
          known=" ${lib.concatStringsSep " " (lib.attrNames bootSide)} "

          ${lib.getExe' s6rc "s6-rc"} -l ${live} -a list 2>/dev/null | while read -r unit; do
            # skip s6-rc internals such as s6rc-oneshot-runner, or the engine would stop them
            case "$known" in
              *" $unit "*) ;;
              *) continue ;;
            esac

            fp="${runFingerprints}/$unit"
            if [ -e "$fp" ]; then
              printf '%s\t%s\n' "$unit" "$(cat "$fp")"
            else
              printf '%s\tunknown\n' "$unit"
            fi
          done
        '';

        activate = pkgs.writeShellScript "s6-rc-activate" ''
          export PATH=${lib.makeBinPath [ pkgs.coreutils ]}:$PATH

          ${knownFilter}
          [ -n "$units" ] || exit 0

          # Switch the live state to the new database, so new units can start. Here and not in
          # deactivate, which needs the old database to stop removed units.
          ${lib.getExe' s6rc "s6-rc-update"} -v2 -t 30000 -l ${live} ${database}/db

          ${lib.getExe' s6rc "s6-rc"} -v2 -t 30000 -l ${live} -u change $units

          # bring back the dependants s6-rc took down with the units it stopped, once s6-svscan has
          # started supervisors for the updated service directories
          ${lib.getExe' pkgs.s6 "s6-svscanctl"} -a ${scanDir}
          for d in ${live}/servicedirs/*; do
            for _ in $(seq 50); do ${lib.getExe' pkgs.s6 "s6-svok"} "$d" && break; sleep 0.1; done
          done
          ${lib.getExe' s6rc "s6-rc"} -v2 -t 30000 -l ${live} -u change everything

          # record fingerprints after the change, so failed units are not recorded
          mkdir -p ${runFingerprints}
          for unit in $units; do
            if [ -e ${fingerprintDir}/"$unit" ]; then
              cp -f ${fingerprintDir}/"$unit" ${runFingerprints}/"$unit"
            fi
          done
        '';

        deactivate = pkgs.writeShellScript "s6-rc-deactivate" ''
          export PATH=${lib.makeBinPath [ pkgs.coreutils ]}:$PATH

          ${knownFilter}
          [ -n "$units" ] || exit 0

          ${lib.getExe' s6rc "s6-rc"} -v2 -t 30000 -l ${live} -d change $units

          for unit in $units; do
            rm -f ${runFingerprints}/"$unit"
          done
        '';
      };

      # s6-svscan runs under an init, s6-linux-init unless another is chosen
      providers.init.backend = lib.mkOverride 1100 "s6-linux-init";

      providers.services.pid1.hosted = {
        child = toString child;
        stop = toString stop;
      };

      # seeded at boot, not in activation, which also runs on switch
      providers.services.initPaths.${runFingerprints}.copy = {
        from = fingerprintDir;
        writable = true;
      };
    })
  ];
}
