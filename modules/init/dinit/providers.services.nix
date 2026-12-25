{
  config,
  pkgs,
  lib,
  ...
}:
let
  cfg = config.providers.services;

  # the users whose trees dinit supervises
  dinitUsers = cfg.user.usersOf "dinit";

  # Edges are `depends-ms`: the dependency must start once, and may stop later without
  # affecting this unit. This matches the contract.

  kindOf = unit: lib.head (lib.attrNames unit.type);
  variantOf = unit: unit.type.${kindOf unit};
  readinessOf = unit: lib.head (lib.attrNames (variantOf unit).readiness);

  readinessLib = import ../../providers/services/readiness.nix {
    inherit pkgs lib;
  };
  shutdownLib = import ../../providers/services/shutdown.nix { inherit pkgs lib; };

  # The running generation's fingerprints, seeded at boot. Not in /etc, which a switch rewrites
  # before the engine reads it.
  runFingerprints = "/run/dinit-fingerprints";

  fingerprintDir = pkgs.runCommand "dinit-fingerprints" { } (
    ''
      mkdir -p $out
    ''
    + lib.concatStrings (
      lib.mapAttrsToList (
        name: fp: "printf '%s' ${lib.escapeShellArg fp} > $out/${name}\n"
      ) cfg.switch.fingerprints
    )
  );

  waitKindOf =
    unit:
    if kindOf unit == "service" && readinessOf unit == "waitFor" then
      lib.head (lib.attrNames (variantOf unit).readiness.waitFor)
    else
      null;

  # dinit handles pidfile readiness itself (bgprocess). Other waitFor kinds get a companion
  # `<name>-ready` unit that waits, and dependants' edges point at it.
  needsWaitUnit = unit: waitKindOf unit != null && waitKindOf unit != "pidfile";
  waitNameOf = name: "${name}-ready";

  # An edge to a unit with a companion points at the companion. Looked up in the unit's own tree
  # (system or a user's), or user edges would skip the wait.
  edgeIn = scope: dep: if (scope ? ${dep}) && needsWaitUnit scope.${dep} then waitNameOf dep else dep;

  edgeTo = edgeIn enabled;

  # 0 (unlimited) when unset; dinit's own default is 60 seconds
  startTimeoutOf =
    unit:
    let
      t = (variantOf unit).startTimeout or null;
    in
    if t == null then 0 else t;

  typeOf =
    unit:
    if kindOf unit == "oneshot" then
      "scripted"
    else if waitKindOf unit == "pidfile" then
      "bgprocess"
    else
      "process";

  # dinit has no per-service PATH, so a wrapper sets it. `"$@"` passes on appended arguments,
  # such as a readiness descriptor.
  withPath =
    name: unit: command:
    if unit.path == [ ] then
      command
    else
      "${pkgs.writeShellScript "${name}-with-path" ''
        export PATH=${lib.makeBinPath unit.path}:$PATH
        exec ${command} "$@"
      ''}";

  commandOf =
    name: unit:
    if (variantOf unit) ? command then withPath name unit (variantOf unit).command else null;

  # Shutdown units as one ordered script, run as the latch's stop-command. dinit does not
  # reliably order separate stop-commands.
  shutdownScript = shutdownLib.scriptFor cfg;

  enabled = shutdownLib.bootSideOf cfg.units;

  # The latch does nothing at boot and stops last, running the shutdown script. Every unit that
  # requires nothing depends on it, so everything else stops first.
  latchName = "providers-services-shutdown";

  latch = {
    type = "scripted";
    command = true';

    # Kill leftover processes before the shutdown script runs. Only as PID 1: under another init
    # it would also kill that init's shutdown script, which then kills what is left itself.
    options = lib.optional (config.providers.init.backend == "self") "kill-all-on-stop";
  }
  // lib.optionalAttrs (shutdownScript != null) {
    stop-command = "${shutdownScript}";
  };

  true' = lib.getExe' pkgs.coreutils "true";

  mkBootSide =
    scope: name: unit:
    let
      # one clock, as on finit: timeoutKill where set, else stopTimeout
      killTimeout =
        if (variantOf unit).timeoutKill or null != null then
          (variantOf unit).timeoutKill
        else
          (variantOf unit).stopTimeout or null;
    in
    {
      type = typeOf unit;
      depends-ms = map (edgeIn scope) unit.requires;

      # started through `default` (waits-for), so one failing unit does not fail the boot
      default = true;
    }
    // lib.optionalAttrs (commandOf name unit != null) { command = commandOf name unit; }

    // lib.optionalAttrs (unit.user != null) { run-as = unit.user; }
    // lib.optionalAttrs (unit.environment != { }) { inherit (unit) environment; }
    // lib.optionalAttrs (waitKindOf unit == "pidfile") {
      pid-file = (variantOf unit).readiness.waitFor.pidfile.file;
    }
    # always set; see startTimeoutOf
    // {
      start-timeout = startTimeoutOf unit;
    }
    // lib.optionalAttrs (killTimeout != null) {
      stop-timeout = killTimeout;
    };

  # units that require nothing depend on the latch
  mkSystemUnit =
    name: unit:
    mkBootSide enabled name unit
    # output through dinit's pipe to `<name>-log`, started first so nothing is lost
    // lib.optionalAttrs (cfg.log.commands.${name} != null) {
      log-type = "pipe";
      waits-for = [ "${name}-log" ];
    }
    // lib.optionalAttrs (unit.requires == [ ]) {
      depends-on = [ latchName ];
    };

  # ---- the user role ----
  #
  # Each user's session starts its own dinit instance, with any PID 1.
  settingsFormat = import ./format.nix { inherit pkgs lib; };

  # env-file format: unquoted `NAME=value` lines
  envFormat = pkgs.formats.keyValue {
    mkKeyValue = k: v: "${k}=${toString v}";
  };

  # A unit's file. `environment` becomes an env-file named `envName`, and `default` is a link
  # in default.d, not a key: dinit exits on keys it does not know.
  unitFile =
    envName: name: unit:
    settingsFormat.generate name (
      builtins.removeAttrs unit [
        "environment"
        "default"
      ]
      // lib.optionalAttrs ((unit.environment or { }) != { }) {
        env-file = envFormat.generate envName unit.environment;
      }
    );

  userDir = user: "dinit-user/${user}";
  socketDir = user: "/run/user-services/${user}";
  # Each unit's state via `dinitctl status`, not list's undocumented glyphs. `sockArgs` picks
  # the system or a user's instance.
  statusScript =
    name: sockArgs:
    toString (
      pkgs.writeShellScript name ''
        ${lib.getExe' config.init.dinit.package "dinitctl"} ${sockArgs} list 2>/dev/null |
          ${lib.getExe' pkgs.gnused "sed"} -n 's/.*][[:space:]]*//; s/[[:space:]].*//; /./p' |
          while read -r unit; do
            case "$unit" in boot|default|${latchName}) continue ;; esac
            state=$(
              ${lib.getExe' config.init.dinit.package "dinitctl"} ${sockArgs} status "$unit" 2>/dev/null |
                ${lib.getExe' pkgs.gnused "sed"} -n 's/^[[:space:]]*State:[[:space:]]*//p'
            )
            case "$state" in
              STARTED) state=running ;;
              STOPPED) state=stopped ;;
              STARTING) state=starting ;;
              STOPPING) state=stopping ;;
              *) state=unknown ;;
            esac
            printf '%s\t%s\n' "$unit" "$state"
          done
      ''
    );

  # A user's unit files, plus a `boot` root that only waits-for them, so one failing unit does
  # not fail the session.
  userFiles =
    user: u:
    lib.mapAttrs' (
      name: unit:
      lib.nameValuePair "${userDir user}/${name}" {
        source = unitFile "${user}-${name}.env" name (
          mkBootSide u.units name unit
          // (
            if u.log.commands.${name} != null then
              # output through dinit's pipe to `<name>-log`, started first so nothing is lost
              {
                log-type = "pipe";
                waits-for = [ "${name}-log" ];
              }
            else
              # Keep output in memory (dinit's default discards it). Read with
              # `dinitctl catlog <unit>`. Lasts as long as the session.
              {
                log-type = "buffer";
                # the default 4k wraps too soon
                log-buffer-size = 65536;
              }
          )
        );
      }
    ) u.units

    # each logged unit's logger, fed its output through dinit's pipe
    // lib.mapAttrs' (
      name: argv:
      lib.nameValuePair "${userDir user}/${name}-log" {
        source = settingsFormat.generate "${name}-log" {
          type = "process";
          command = lib.escapeShellArgs argv;
          consumer-of = name;
          # after the unit's requires, as the unit waits: one of them may mount where the logger
          # writes
          depends-ms = map (edgeIn u.units) u.units.${name}.requires;
        };
      }
    ) (lib.filterAttrs (_: argv: argv != null) u.log.commands)

    # readiness companions; see needsWaitUnit
    // lib.mapAttrs' (
      name: unit:
      lib.nameValuePair "${userDir user}/${waitNameOf name}" {
        source = settingsFormat.generate (waitNameOf name) {
          type = "scripted";
          command = "${readinessLib.scriptFor name (variantOf unit).readiness}";
          start-timeout = startTimeoutOf unit;
          depends-ms = [ name ];
        };
      }
    ) (lib.filterAttrs (_: needsWaitUnit) u.units)

    // {
      # every unit and companion
      "${userDir user}/boot".source = settingsFormat.generate "boot" {
        type = "internal";
        waits-for =
          lib.attrNames u.units
          ++ map waitNameOf (lib.attrNames (lib.filterAttrs (_: needsWaitUnit) u.units));
      };
    };

  # every file in /etc/dinit.d, but `boot` and `default`
  systemUnits =
    lib.mapAttrs mkSystemUnit enabled
    // {
      ${latchName} = latch;
    }

    # each logged unit's logger, fed its output through dinit's pipe
    // lib.mapAttrs' (
      name: argv:
      lib.nameValuePair "${name}-log" {
        type = "process";
        command = lib.escapeShellArgs argv;
        consumer-of = name;
        default = true;

        # after the unit's requires, as the unit waits: one of them may mount where the logger
        # writes
        depends-ms = map (edgeIn enabled) enabled.${name}.requires;
      }
    ) (lib.filterAttrs (name: argv: argv != null && enabled ? ${name}) cfg.log.commands)

    # readiness companions; see needsWaitUnit
    // lib.mapAttrs' (
      name: unit:
      lib.nameValuePair (waitNameOf name) {
        type = "scripted";
        command = "${readinessLib.scriptFor name (variantOf unit).readiness}";
        start-timeout = startTimeoutOf unit;
        depends-ms = [ name ];
        default = true;
      }
    ) (lib.filterAttrs (_: needsWaitUnit) enabled);

in
{
  options.init.dinit.enable = lib.mkOption {
    type = lib.types.bool;
    default = false;
    example = true;
    description = ''
      Whether to boot dinit as PID 1. Sets {option}`providers.services.backend` to `dinit` by
      default.
    '';
  };

  options.init.dinit.userSupervisor.enable = lib.mkOption {
    type = lib.types.bool;
    default = false;
    example = true;
    description = ''
      Whether a dinit started by each user's session supervises that user's units. Sets
      {option}`providers.services.user.backend` to `dinit` by default.

      Works with any PID 1, independent of {option}`init.dinit.enable`.
    '';
  };

  options.init.dinit.userSupervisor.users = lib.mkOption {
    type = with lib.types; listOf str;
    default = [ ];
    example = [ "alice" ];
    description = ''
      Users whose units a dinit started by their session supervises, whatever
      {option}`providers.services.user.backend` is. Sets their
      {option}`providers.services.users.<name>.backend`, which gives each a tree.
    '';
  };

  options.providers.services = {
    backend = lib.mkOption {
      type = lib.types.enum [ "dinit" ];
    };

    # it has a per-user mode: `user.implementations.dinit` below
    user.backend = lib.mkOption {
      type = lib.types.nullOr (lib.types.enum [ "dinit" ]);
    };
  };

  config = lib.mkMerge [
    (lib.mkIf config.init.dinit.enable {
      providers.services.backend = lib.mkDefault "dinit";
    })

    (lib.mkIf config.init.dinit.userSupervisor.enable {
      providers.services.user.backend = lib.mkDefault "dinit";
    })

    (lib.mkIf (cfg.backend == "dinit") {
      # no initrd mode of its own yet
      providers.services.initrd.backend = lib.mkDefault "harmonix-rc";

      providers.services.supportedFeatures = {
        startTimeout = true;
        stopTimeout = true;
        timeoutKill = true;

        # No every-exit hook for finish; no oneshot down.
        finish = false;
        oneshotDown = false;

        # dinit's `readiness-notification` is not used yet, so no notify or s6
        readiness = [
          "fork"
          "waitFor.socket"
          "waitFor.pidfile"
          "waitFor.path"
          "waitFor.check"
        ];

        user = true;

        # `run-as` takes a user only
        group = false;
        # via withPath
        path = true;
      };

      # /etc/dinit.d, not a store path, so a switch can change the services without restarting
      # PID 1. harmonix-init runs activation, which creates it, first.
      providers.services.pid1.exec = [
        "${config.init.dinit.package}/bin/dinit"
        "-p"
        "/run/dinitctl"
        "-d"
        "/etc/dinit.d"
        "boot"
      ];

      # Under another init: the system's service manager (`-s`) without its PID 1 duties (`-o`),
      # so on shutdown it stops every service and exits.
      providers.services.pid1.hosted =
        let
          pidFile = "/run/dinit.pid";
        in
        {
          child = toString (
            pkgs.writeShellScript "dinit-child" ''
              echo $$ > ${pidFile}
              exec ${config.init.dinit.package}/bin/dinit -s -o -p /run/dinitctl -d /etc/dinit.d -t boot
            ''
          );

          # dinitctl may return before dinit exits; wait up to a minute for it
          stop = toString (
            pkgs.writeShellScript "dinit-stop" ''
              ${lib.getExe' config.init.dinit.package "dinitctl"} -p /run/dinitctl shutdown || :
              pid=$(< ${pidFile})
              for _ in {1..600}; do
                kill -0 "$pid" 2>/dev/null || break
                ${lib.getExe' pkgs.coreutils "sleep"} 0.1
              done
            ''
          );
        };

      # Fingerprints seeded at boot, not in activation, which also runs on switch. dinit mounts
      # nothing itself.
      providers.services.initPaths = {
        ${runFingerprints}.copy = {
          from = fingerprintDir;
          writable = true;
        };
      }
      // lib.getAttrs [
        "/sys/fs/cgroup"
        "/dev/pts"
        "/dev/shm"
        "/dev/mqueue"
      ] (import ../../providers/services/init-paths.nix { inherit config; });

      providers.services.ctl.status = statusScript "dinit-status" "";

      providers.services.pid1.shutdownCommands = {
        poweroff = "${config.init.dinit.package}/bin/poweroff";
        reboot = "${config.init.dinit.package}/bin/reboot";
        halt = "${config.init.dinit.package}/bin/halt";
      };

      environment.systemPackages = [ config.init.dinit.package ];

      environment.etc =
        lib.mapAttrs' (
          name: unit: lib.nameValuePair "dinit.d/${name}" { source = unitFile "${name}.env" name unit; }
        ) systemUnits
        // {
          # `boot` is what dinit starts; it waits for `default`, the root of every unit
          "dinit.d/boot".source = settingsFormat.generate "boot" {
            type = "internal";
            "depends-on.d" = "boot.d";
            "waits-for" = [ "default" ];
          };
          "dinit.d/boot.d/.keep".text = "";
          "dinit.d/default".source = settingsFormat.generate "default" {
            type = "internal";
            "waits-for.d" = "default.d";
          };
          "dinit.d/default.d/.keep".text = "";
        };

      # Links are rebuilt on activation. A switch adds and removes them as it starts and stops
      # units; boot.d only ever has the switch's.
      system.activation.scripts.dinitBootD = {
        deps = [ "etc" ];
        text = ''
          find /etc/dinit.d/boot.d -maxdepth 1 -type l -exec rm -f {} +
        '';
      };
      system.activation.scripts.dinitDefaultD = {
        deps = [ "etc" ];
        text = ''
          default_d="/etc/dinit.d/default.d"
          find "$default_d" -maxdepth 1 -type l -exec rm -f {} +
        ''
        + lib.concatMapStrings (name: "ln -sf ../${name} $default_d/${name}\n") (
          lib.attrNames (lib.filterAttrs (_: u: u.default or false) systemUnits)
        );
      };

      providers.services.switch = {
        # `dinitctl list` includes stopped services, so each unit's state is checked
        list = pkgs.writeShellScript "dinit-list" ''
          ${lib.getExe' config.init.dinit.package "dinitctl"} list 2>/dev/null |
          ${lib.getExe' pkgs.gnused "sed"} -n 's/.*][[:space:]]*//; s/[[:space:]].*//; /./p' |
            while read -r unit; do
              # skip this backend's internal services, and each unit's logger (`<unit>-log`) and
              # readiness companion (`<unit>-ready`)
              case "$unit" in boot|default|${latchName}) continue ;; esac
              case "$unit" in
                *-log) ${lib.getExe' config.init.dinit.package "dinitctl"} status "''${unit%-log}" >/dev/null 2>&1 && continue ;;
                *-ready) ${lib.getExe' config.init.dinit.package "dinitctl"} status "''${unit%-ready}" >/dev/null 2>&1 && continue ;;
              esac

              ${lib.getExe' config.init.dinit.package "dinitctl"} status "$unit" 2>/dev/null |
                ${lib.getExe' pkgs.gnugrep "grep"} -q 'State: STARTED' || continue

              # A unit with no recorded fingerprint is still listed, as `unknown`, so the engine
              # reconciles it.
              fp="${runFingerprints}/$unit"
              if [ -e "$fp" ]; then
                printf '%s\t%s\n' "$unit" "$(cat "$fp")"
              else
                printf '%s\tunknown\n' "$unit"
              fi
            done
        '';

        activate = pkgs.writeShellScript "dinit-activate" ''
          export PATH=${lib.makeBinPath [ pkgs.coreutils ]}:$PATH

          while read -r unit; do
            # pick up a changed definition before starting; harmless when it is unchanged
            ${lib.getExe' config.init.dinit.package "dinitctl"} reload "$unit" >/dev/null 2>&1 || true

            # its logger first, so the unit's output has somewhere to go
            if [ -e /etc/dinit.d/"$unit"-log ]; then
              ${lib.getExe' config.init.dinit.package "dinitctl"} reload "$unit"-log >/dev/null 2>&1 || true
              ${lib.getExe' config.init.dinit.package "dinitctl"} start "$unit"-log || echo "start $unit-log failed" >&2
            fi

            ${lib.getExe' config.init.dinit.package "dinitctl"} start "$unit" || echo "start $unit failed" >&2

            # and its readiness companion, which dependants wait on
            if [ -e /etc/dinit.d/"$unit"-ready ]; then
              ${lib.getExe' config.init.dinit.package "dinitctl"} reload "$unit"-ready >/dev/null 2>&1 || true
              ${lib.getExe' config.init.dinit.package "dinitctl"} start "$unit"-ready || echo "start $unit-ready failed" >&2
            fi

            # record the fingerprint after starting, so a failed start is not recorded
            if [ -e ${fingerprintDir}/"$unit" ]; then
              mkdir -p ${runFingerprints}
              cp -f ${fingerprintDir}/"$unit" ${runFingerprints}/"$unit"
            fi
          done
        '';

        deactivate = pkgs.writeShellScript "dinit-deactivate" ''
          while read -r unit; do
            # a unit reachable from the root cannot simply be stopped, so detach it first
            ${lib.getExe' config.init.dinit.package "dinitctl"} rm-dep need boot "$unit" >/dev/null 2>&1 || true
            ${lib.getExe' config.init.dinit.package "dinitctl"} rm-dep waits-for default "$unit" >/dev/null 2>&1 || true
            ${lib.getExe' config.init.dinit.package "dinitctl"} stop "$unit" || echo "stop $unit failed" >&2

            # Its readiness companion and logger next, while the unit is still loaded: dinit
            # must not unload a unit another loaded service names.
            if ${lib.getExe' config.init.dinit.package "dinitctl"} status "$unit"-ready >/dev/null 2>&1; then
              ${lib.getExe' config.init.dinit.package "dinitctl"} rm-dep waits-for default "$unit"-ready >/dev/null 2>&1 || true
              ${lib.getExe' config.init.dinit.package "dinitctl"} stop "$unit"-ready || echo "stop $unit-ready failed" >&2
              ${lib.getExe' config.init.dinit.package "dinitctl"} unload "$unit"-ready >/dev/null 2>&1 || true
              rm -f "/etc/dinit.d/default.d/$unit-ready"
            fi

            if ${lib.getExe' config.init.dinit.package "dinitctl"} status "$unit"-log >/dev/null 2>&1; then
              ${lib.getExe' config.init.dinit.package "dinitctl"} rm-dep waits-for "$unit" "$unit"-log >/dev/null 2>&1 || true
              ${lib.getExe' config.init.dinit.package "dinitctl"} rm-dep waits-for default "$unit"-log >/dev/null 2>&1 || true
              ${lib.getExe' config.init.dinit.package "dinitctl"} stop "$unit"-log || echo "stop $unit-log failed" >&2
              ${lib.getExe' config.init.dinit.package "dinitctl"} unload "$unit"-log >/dev/null 2>&1 || true
              rm -f "/etc/dinit.d/default.d/$unit-log"
            fi

            ${lib.getExe' config.init.dinit.package "dinitctl"} unload "$unit" >/dev/null 2>&1 || true
            rm -f "/etc/dinit.d/boot.d/$unit" "/etc/dinit.d/default.d/$unit"

            rm -f ${runFingerprints}/"$unit"
          done
        '';
      };
    })

    # dinit supervising users' trees, with any PID 1 (including dinit)
    {
      providers.services.user.implementations.dinit = {
        ctl = user: "${lib.getExe' config.init.dinit.package "dinitctl"} -p ${socketDir user}/dinitctl";
        status = user: statusScript "dinit-status-${user}" "-p ${socketDir user}/dinitctl";
        supervisor.command = user: [
          "${config.init.dinit.package}/bin/dinit"
          "--user"
          "-d"
          "/etc/${userDir user}"
          "-p"
          "${socketDir user}/dinitctl"
          "boot"
        ];
      };

      providers.services.users = lib.genAttrs config.init.dinit.userSupervisor.users (_: {
        backend = lib.mkDefault "dinit";
      });

      environment.etc = lib.concatMapAttrs userFiles dinitUsers;

      # `-d` above gives each user their own directory; dinit's default search path is shared,
      # and also includes the home directory.
      #
      # The socket directory is created as root at boot.
      providers.services.units = lib.mapAttrs' (
        user: _:
        lib.nameValuePair "user-services-dir--${user}" {
          description = "control socket directory for ${user}";
          requires = [ "tmpfiles-setup" ];
          type.oneshot.command = pkgs.writeShellScript "user-services-dir-${user}" ''
            ${lib.getExe' pkgs.coreutils "mkdir"} -p ${socketDir user}
            ${lib.getExe' pkgs.coreutils "chown"} ${user} ${socketDir user}
          '';
        }
      ) dinitUsers;
    }
  ];
}
