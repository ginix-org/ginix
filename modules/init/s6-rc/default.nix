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

  s6rc = pkgs.s6-rc;

  # s6-rc dependencies bind lifetimes: stopping or restarting a unit restarts what depends
  # on it, and a switch brings everything back up afterwards. Across a database update stock
  # s6-rc-update additionally propagates restarts to still-up dependents of new services;
  # the s6-rc-update fixes overlay removes that part. Without it, switches bounce more.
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

  # the PATH and environment preamble every generated script for a unit shares - its run,
  # its oneshot down and its finish all start from the same process state the unit asked for
  preamble = name: unit: ''
    ${lib.optionalString (unit.path != [ ]) "export PATH=${lib.makeBinPath unit.path}:$PATH"}
    ${lib.concatStringsSep "\n" (
      lib.mapAttrsToList (k: v: "export ${k}=${lib.escapeShellArg v}") unit.environment
    )}
  '';

  # how a unit's user and group become a command prefix. `s6-setuidgid user:group` is no
  # shortcut: upstream parses only numeric uid:gid there, and resolving names to numbers at
  # build time would need every account's ids known here - they are not (userborn units have
  # no uid yet, and a unit may name an external account). So names resolve at runtime:
  # s6-envuidgid reads UID/GID/GIDLIST from the account, a second `-g` replaces the primary
  # group, and s6-applyuidgid applies all three. The primary group is what is promised;
  # the supplementary set is the named user's, which no s6 tool combination overrides to a
  # different account's set - and nothing in the contract asks it to.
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
      ${preamble name unit}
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

  # a oneshot's teardown, run by s6-rc when the oneshot comes down or restarts. Same
  # preamble and syslog road as its `up` - it is the same unit, undoing itself.
  downScript =
    logs: name: unit:
    pkgs.writeShellScript "${name}-down" ''
      ${preamble name unit}
      ${lib.optionalString ((logs.${name} or null) != null) ''
        exec > >(exec ${lib.escapeShellArgs logs.${name}}) 2>&1
      ''}
      exec ${asUser unit}${(variantOf unit).down}
    '';

  # a service's finish: s6-supervise runs it on every exit with exit code / signal /
  # servicedir / process-group as arguments. The wrapper exports the contract's
  # normalised names, passes the arguments through untouched as "$@", and always
  # exits 0 - s6-supervise reads a finish exit of 125 as "do not restart", and that
  # convention is the supervisor's, not the unit's to trigger by accident. No syslog
  # redirect: a finish script is short-lived, it is not a daemon with a logger child of
  # its own to orphan, and its output belongs with the supervisor's catch-all.
  finishScript =
    name: unit:
    pkgs.writeShellScript "${name}-finish" ''
      ${preamble name unit}
      SERVICE_EXIT_CODE=$1
      if [ "$1" -gt 255 ] 2>/dev/null; then SERVICE_EXIT_SIGNAL=$2; else SERVICE_EXIT_SIGNAL=0; fi
      SERVICE_NAME=${lib.escapeShellArg name}
      export SERVICE_EXIT_CODE SERVICE_EXIT_SIGNAL SERVICE_NAME
      ${asUser unit}${(variantOf unit).finish} "$@"
      exit 0
    '';

  # s6 has two clocks where the contract's older vocabulary had one: `timeout-kill`
  # bounds SIGTERM-to-SIGKILL in s6-supervise, `timeout-down` bounds how long s6-rc
  # waits for the down transition to report. The mapping the contract describes:
  # the kill clock is timeoutKill where set, stopTimeout otherwise (so a unit which
  # set only stopTimeout gains the kill stopTimeout always promised); the transition
  # clock is stopTimeout where set, else the kill clock plus five seconds of grace
  # for finish to run in. Neither being set emits neither file, which is s6's own
  # unbounded default.
  killTimeoutOf =
    unit:
    if (variantOf unit).timeoutKill or null != null then
      (variantOf unit).timeoutKill
    else
      (variantOf unit).stopTimeout or null;

  downTimeoutOf =
    unit:
    if (variantOf unit).stopTimeout or null != null then
      (variantOf unit).stopTimeout
    else if killTimeoutOf unit != null then
      killTimeoutOf unit + 5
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
  scanDir = "/run/service";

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

  # ---- PID 1 ----
  #
  # s6-linux-init wraps s6-svscan with what else PID 1 needs: reboot, Ctrl-Alt-Del, early
  # logging and ordered shutdown. s6-linux-init-maker generates it.
  inherit (pkgs) s6-linux-init;

  # scripts the maker installs in place of its examples
  skeleton = pkgs.runCommand "s6-linux-init-skeleton" { } ''
    mkdir -p $out

    # stage 2, run once s6-svscan is up
    cat > $out/rc.init <<'EOF'
    #!${pkgs.runtimeShell} -e
    rl="$1"
    shift

    export PATH=${
      lib.makeBinPath [
        pkgs.coreutils
        pkgs.s6
        s6rc
      ]
    }:$PATH

    # finix-init has already run activation. The maker's `-n` keeps s6 from remounting /run.

    s6-rc-init -c ${database}/db -l ${live} ${scanDir}
    exec s6-rc -l ${live} -v2 -up change everything
    EOF

    # `telinit`. There are no runlevels, so every level brings up everything.
    cat > $out/runlevel <<'EOF'
    #!${pkgs.runtimeShell} -e
    exec ${lib.getExe' s6rc "s6-rc"} -l ${live} -v2 -up change everything
    EOF

    # stop everything in dependency order, then run the shutdown units
    cat > $out/rc.shutdown <<'EOF'
    #!${pkgs.runtimeShell} -e
    exec >/dev/console 2>&1

    ${lib.getExe' s6rc "s6-rc"} -l ${live} -v2 -bDa change

    ${lib.optionalString (shutdownScript != null) shutdownScript}
    EOF

    # empty: everything is already stopped and unmounted
    cat > $out/rc.shutdown.final <<'EOF'
    #!${pkgs.runtimeShell} -e
    EOF

    chmod +x $out/rc.init $out/rc.runlevel 2>/dev/null || true
    chmod +x $out/*
  '';

  # where the generated init directory is placed at boot; baked into its scripts. Not under
  # /run, which s6-linux-init mounts over.
  initBase = "/s6-linux-init";

  # Fifos the maker creates, which cannot be stored in the Nix store. finix-init creates them
  # at boot. The build fails if the maker creates any others.
  initFifos = [
    "run-image/service/s6-svscan-log/fifo"
    "run-image/service/s6-linux-init-shutdownd/fifo"
  ];

  # The generated init tree. fakeroot because the maker calls chown, which fails in the sandbox
  # (reported as "unable to mkdir").
  initTree =
    pkgs.runCommand "s6-linux-init-tree"
      {
        nativeBuildInputs = [
          s6-linux-init
          pkgs.fakeroot
        ];
      }
      ''
        fakeroot bash -c '
          s6-linux-init-maker \
            -c ${initBase} \
            -p ${
              lib.makeBinPath [
                pkgs.coreutils
                pkgs.s6
                s6rc
              ]
            } \
            -f ${skeleton} \
            -1 \
            -n \
            -u root \
            "$TMPDIR/gen"

          ${lib.concatMapStringsSep "\n          " (f: ''rm -f "$TMPDIR/gen/${f}"'') initFifos}

          left=$(find "$TMPDIR/gen" -type p -printf "%P\n")
          if [ -n "$left" ]; then
            echo "s6-linux-init-maker made fifos this module does not name:" >&2
            echo "$left" >&2
            echo "add them to initFifos in modules/init/s6-rc/default.nix" >&2
            exit 1
          fi

          cp -a "$TMPDIR/gen" $out
        '
      '';
in
{
  options.s6-rc.enable = lib.mkOption {
    type = lib.types.bool;
    default = false;
    example = true;
    description = ''
      Whether to boot s6 as PID 1, through `s6-linux-init`, supervising with `s6-rc`. Sets
      {option}`providers.services.backend` to `s6-rc` by default.
    '';
  };

  options.s6-rc.userSupervisor.enable = lib.mkOption {
    type = lib.types.bool;
    default = false;
    example = true;
    description = ''
      Whether an `s6-svscan` started by each user's session supervises that user's units. Sets
      {option}`providers.services.user.backend` to `s6-rc` by default.

      Works with any PID 1, independent of {option}`s6-rc.enable`.
    '';
  };

  options.s6-rc.userSupervisor.users = lib.mkOption {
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
    (lib.mkIf config.s6-rc.enable {
      providers.services.backend = lib.mkDefault "s6-rc";
    })

    (lib.mkIf config.s6-rc.userSupervisor.enable {
      providers.services.user.backend = lib.mkDefault "s6-rc";
    })

    {
      # stopped by the default TERM; see userSigterm
      providers.services.user.implementations.s6-rc = {
        supervisor.command = user: [ (userSupervisor user cfg.users.${user}) ];
        ctl = userCtl;
        status = user: userStatus user cfg.users.${user};
      };

      providers.services.users = lib.genAttrs config.s6-rc.userSupervisor.users (_: {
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
      providers.services.s6-rc.database = database;

      providers.services.supportedFeatures = {
        # `timeout-up`, `timeout-down` and `timeout-kill`, per unit - the two clocks s6
        # distinguishes natively, mapped from stopTimeout/timeoutKill as described at
        # killTimeoutOf above
        startTimeout = true;
        stopTimeout = true;
        timeoutKill = true;

        # `./finish`, run by s6-supervise on every exit, and a oneshot's `down`, run by
        # s6-rc on the way down: both are the supervisor's own files here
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
        # through the s6-envuidgid/s6-applyuidgid chain in asUser: the primary group is
        # the named one; the supplementary set remains the named user's, which s6 has no
        # way to replace with another group's set and the contract does not promise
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

      # s6-linux-init starts s6-svscan, then runs rc.init, which initialises the database.
      providers.services.pid1.exec = [ "${initBase}/bin/init" ];

      providers.services.initPaths = {
        # writable: s6 writes into run-image
        ${initBase}.copy = {
          from = initTree;
          writable = true;
        };

        # seeded at boot, not in activation, which also runs on switch
        ${runFingerprints}.copy = {
          from = fingerprintDir;
          writable = true;
        };
      }
      // lib.genAttrs' initFifos (f: lib.nameValuePair "${initBase}/${f}" { fifo.mode = 384; }) # 0600, as the maker makes them

      # s6-linux-init mounts none of these
      // lib.getAttrs [
        "/sys/fs/cgroup"
        "/dev/pts"
        "/dev/shm"
        "/dev/mqueue"
      ] (import ../../providers/services/init-paths.nix { inherit config; });

      # the maker's commands, run from the copied tree, whose fifo they use
      providers.services.pid1.shutdownCommands = {
        poweroff = "${initBase}/bin/poweroff";
        reboot = "${initBase}/bin/reboot";
        halt = "${initBase}/bin/halt";
      };
    })
  ];
}
