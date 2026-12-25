# A providers.services implementation backed by OpenRC, with openrc-init as PID 1.
#
# Dependencies are `need`. OpenRC has no readiness protocol, so waitFor is polled in
# `start_post`. Every unit is in the `default` runlevel.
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

  readinessLib = import ../../providers/services/readiness.nix {
    inherit pkgs lib;
  };

  shutdownLib = import ../../providers/services/shutdown.nix { inherit pkgs lib; };

  bootSide = shutdownLib.bootSideOf cfg.units;

  # Shutdown units stay out of `default`, which starts at boot. They run as one script in the
  # `shutdown` runlevel, after everything else has stopped.
  shutdownScript = shutdownLib.scriptFor cfg;

  openrc = config.init.openrc.package;

  # The running generation's runscripts. During a switch /etc/init.d already holds the new
  # generation, and lacks the scripts of removed units, which are needed to stop them.
  runUnits = "/run/openrc-units";

  # `need`, not `after`, so a failed dependency blocks the start. Edges to units this backend
  # does not emit are dropped, or openrc would refuse the service.
  dependsOf =
    units: unit:
    let
      real = lib.filter (dep: units ? ${dep}) unit.requires;
    in
    if real == [ ] then
      # `:` because an empty shell function is a syntax error
      ":"
    else
      "need ${lib.concatStringsSep " " real}";

  # openrc has no per-service PATH, so the script sets it
  environmentOf =
    unit:
    lib.optionalString (unit.path != [ ]) ''
      export PATH=${lib.makeBinPath unit.path}''${PATH:+:$PATH}
    ''
    + lib.concatStrings (
      lib.mapAttrsToList (k: v: "export ${k}=${lib.escapeShellArg v}\n") unit.environment
    );

  # waitFor readiness is polled in start_post (services only)
  waitForBlock =
    name: unit:
    let
      v = variantOf unit;
    in
    lib.optionalString (lib.head (lib.attrNames v.readiness) == "waitFor") ''
      start_post() {
        ${readinessLib.scriptFor name v.readiness}
      }
    '';

  # `scope`: the units edges may point at, and their log commands
  runscriptFor =
    scope: name: unit:
    let
      kind = kindOf unit;
      v = variantOf unit;
      # supervise-daemon takes the program and arguments separately. The command is split on
      # spaces; arguments containing spaces need a script.
      words = lib.splitString " " v.command or "";
    in
    pkgs.writeScript "openrc-${name}" (
      ''
        #!${openrc}/bin/openrc-run

        description=${lib.escapeShellArg (if unit.description == null then name else unit.description)}

        depend() {
          ${dependsOf scope.units unit}
        }

        ${environmentOf unit}
      ''
      + (
        if kind == "oneshot" then
          ''
            # started once the command returns
            start() {
              ${
                if (scope.logCommands.${name} or null) == null then
                  v.command
                else
                  ''
                    # through the logger; the exit status comes back on fd 3 (sh has no pipefail)
                    rc=$( { { ${v.command}; echo $? >&3; } 2>&1 | ${
                      lib.escapeShellArgs scope.logCommands.${name}
                    } >/dev/null; } 3>&1 )
                    return "$rc"
                  ''
              }
            }

            stop() {
              return 0
            }
          ''
        else
          ''
            supervisor=supervise-daemon
            command=${lib.escapeShellArg (lib.head words)}
            command_args=${lib.escapeShellArg (lib.concatStringsSep " " (lib.tail words))}
            ${lib.optionalString (unit.user != null) ''
              command_user=${
                lib.escapeShellArg (unit.user + lib.optionalString (unit.group != null) ":${unit.group}")
              }
            ''}
            ${lib.optionalString ((scope.logCommands.${name} or null) != null) ''
              output_logger=${lib.escapeShellArg (lib.escapeShellArgs scope.logCommands.${name})}
              error_logger=${lib.escapeShellArg (lib.escapeShellArgs scope.logCommands.${name})}
            ''}
            ${waitForBlock name unit}
          ''
      )
    );

  systemScope = {
    units = bootSide;
    logCommands = cfg.log.commands;
  };

  initd = pkgs.runCommand "openrc-init.d" { } (
    ''
      mkdir -p $out
    ''
    + lib.concatStrings (
      lib.mapAttrsToList (name: unit: ''
        install -m 0755 ${runscriptFor systemScope name unit} $out/${name}

        # fingerprint, for reference; switch reads the /run copy
        printf '\n# fingerprint: %s\n' ${cfg.switch.fingerprints.${name}} >> $out/${name}
      '') bootSide
    )
    + lib.optionalString (shutdownScript != null) ''
      install -m 0755 ${shutdownRunscript} $out/providers-services-shutdown
    ''
  );

  # Runs the shutdown script in the `shutdown` runlevel. Not a unit.
  shutdownRunscript = pkgs.writeScript "openrc-providers-services-shutdown" ''
    #!${openrc}/bin/openrc-run

    description='the shutdown units, in order'

    depend() {
      :
    }

    start() {
      ${shutdownScript}
    }

    stop() {
      return 0
    }
  '';

  # every unit is in `default`; ordering comes from `need`
  runlevels = pkgs.runCommand "openrc-runlevels" { } (
    ''
      mkdir -p $out/default $out/sysinit $out/boot $out/shutdown
    ''
    + lib.concatStrings (
      lib.mapAttrsToList (name: _: ''
        ln -s /etc/init.d/${name} $out/default/${name}
      '') bootSide
    )
    + lib.optionalString (shutdownScript != null) ''
      ln -s /etc/init.d/providers-services-shutdown $out/shutdown/providers-services-shutdown
    ''
  );

  # ---- the user scope ----
  #
  # `openrc --user` reads its init.d, runlevels and rc.conf from `$XDG_CONFIG_HOME/rc`, and keeps
  # its state in `$XDG_RUNTIME_DIR/openrc`. The session links the first to a generated tree,
  # replacing whatever is there.
  userRoot = user: "/run/user-services/${user}";

  # the session's XDG directories, for ctl and status, which may run outside it
  userEnv = user: "${userRoot user}/env";

  userUnits = u: lib.filterAttrs (_: unit: unit.enable) u.units;

  userTree =
    user: u:
    let
      units = userUnits u;
      scope = {
        inherit units;
        logCommands = u.log.commands;
      };
    in
    pkgs.runCommand "openrc-user-rc-${user}" { } (
      ''
        mkdir -p $out/init.d $out/runlevels/boot $out/runlevels/default $out/runlevels/shutdown

        # Pass the session's environment through. Start services in parallel, as the system does.
        cat > $out/rc.conf <<'EOF'
        rc_env_allow="*"
        rc_parallel="YES"
        EOF
      ''
      + lib.concatStrings (
        lib.mapAttrsToList (name: unit: ''
          install -m 0755 ${runscriptFor scope name unit} $out/init.d/${name}
          ln -s $out/init.d/${name} $out/runlevels/default/${name}
        '') units
      )
    );

  # One session per user runs the tree: OpenRC's state is per user, not per session.
  userSupervisor =
    user: u:
    toString (
      pkgs.writeShellScript "openrc-user-supervisor-${user}" ''
        export PATH=${
          lib.makeBinPath [
            pkgs.coreutils
            pkgs.util-linux
            openrc
          ]
        }:$PATH

        exec 9>${userRoot user}/lock
        if ! flock -n 9; then
          echo "openrc: ${user}'s services already run in another session" >&2
          exit 1
        fi

        # outside a login session there may be no runtime directory
        export XDG_RUNTIME_DIR=''${XDG_RUNTIME_DIR:-${userRoot user}}
        # the user's own home, not whatever HOME the session was started with
        export HOME=${lib.escapeShellArg config.users.users.${user}.home}
        export XDG_CONFIG_HOME=''${XDG_CONFIG_HOME:-$HOME/.config}
        printf 'export XDG_RUNTIME_DIR=%q XDG_CONFIG_HOME=%q\n' \
          "$XDG_RUNTIME_DIR" "$XDG_CONFIG_HOME" > ${userEnv user}

        mkdir -p "$XDG_CONFIG_HOME"
        rm -rf "$XDG_CONFIG_HOME/rc"
        ln -s ${userTree user u} "$XDG_CONFIG_HOME/rc"

        # the last session's state, or openrc would take its units as started
        rm -rf "$XDG_RUNTIME_DIR/openrc"

        trap 'openrc --user shutdown; rm -f ${userEnv user}; kill $! 2>/dev/null; exit 0' TERM

        openrc --user default || echo "openrc: some of ${user}'s units failed to start" >&2

        # openrc exits once the units are up; supervise-daemon keeps them running
        while :; do
          sleep infinity &
          wait $!
        done
      ''
    );

  # `<verb> <unit>`, as the user: run as root, rc-service would leave root-owned state behind
  userCtl =
    user:
    toString (
      pkgs.writeShellScript "openrc-user-ctl-${user}" ''
        if [ "$(${lib.getExe' pkgs.coreutils "id"} -u)" = 0 ]; then
          exec ${lib.getExe' pkgs.util-linux "runuser"} -u ${user} -- "$0" "$@"
        fi
        if [ ! -e ${userEnv user} ]; then
          echo "openrc: ${user} has no running session" >&2
          exit 1
        fi
        . ${userEnv user}
        exec ${lib.getExe' openrc "rc-service"} --user "$2" "$1"
      ''
    );

  # as the system's status, from the user's state directory
  userStatus =
    user: u:
    toString (
      pkgs.writeShellScript "openrc-user-status-${user}" (
        ''
          started=/nonexistent
          if [ -e ${userEnv user} ]; then
            . ${userEnv user}
            started=$XDG_RUNTIME_DIR/openrc/started
          fi
        ''
        + lib.concatStrings (
          lib.mapAttrsToList (name: unit: ''
            if [ -e "$started"/${name} ]; then
              printf '%s\t%s\n' ${lib.escapeShellArg name} ${
                if kindOf unit == "oneshot" then "done" else "running"
              }
            else
              printf '%s\tstopped\n' ${lib.escapeShellArg name}
            fi
          '') (userUnits u)
        )
      )
    );
in
{
  imports = [
    ../harmonix-rc/initrd.nix
    (lib.mkRenamedOptionModule [ "openrc" ] [ "init" "openrc" ])
  ];

  options.init.openrc = {
    enable = lib.mkOption {
      type = lib.types.bool;
      default = false;
      example = true;
      description = ''
        Whether to boot OpenRC, through `openrc-init` as PID 1. Sets
        {option}`providers.services.backend` to `openrc` by default.
      '';
    };

    package = lib.mkOption {
      type = lib.types.package;
      default = pkgs.callPackage ../../../pkgs/openrc { };
      defaultText = lib.literalExpression "pkgs.callPackage ../../../pkgs/openrc { }";
      description = ''
        The OpenRC package to use.
      '';
    };

    userSupervisor.enable = lib.mkOption {
      type = lib.types.bool;
      default = false;
      example = true;
      description = ''
        Whether `openrc --user`, started by each user's session, supervises that user's units.
        Sets {option}`providers.services.user.backend` to `openrc` by default.

        The session links {file}`$XDG_CONFIG_HOME/rc` (by default {file}`~/.config/rc`) to the
        user's generated tree, replacing whatever is there. Works with any PID 1, independent of
        {option}`init.openrc.enable`.
      '';
    };

    userSupervisor.users = lib.mkOption {
      type = with lib.types; listOf str;
      default = [ ];
      example = [ "alice" ];
      description = ''
        Users whose units `openrc --user`, started by their session, supervises, whatever
        {option}`providers.services.user.backend` is. Sets their
        {option}`providers.services.users.<name>.backend`, which gives each a tree.
      '';
    };
  };

  options.providers.services = {
    backend = lib.mkOption {
      type = lib.types.enum [ "openrc" ];
    };

    # it has a per-user mode: `user.implementations.openrc` below
    user.backend = lib.mkOption {
      type = lib.types.nullOr (lib.types.enum [ "openrc" ]);
    };
  };

  config = lib.mkMerge [
    (lib.mkIf config.init.openrc.enable {
      providers.services.backend = lib.mkDefault "openrc";
    })

    (lib.mkIf config.init.openrc.userSupervisor.enable {
      providers.services.user.backend = lib.mkDefault "openrc";
    })

    {
      providers.services.user.implementations.openrc = {
        supervisor.command = user: [ (userSupervisor user cfg.users.${user}) ];
        ctl = userCtl;
        status = user: userStatus user cfg.users.${user};
      };

      providers.services.users = lib.genAttrs config.init.openrc.userSupervisor.users (_: {
        backend = lib.mkDefault "openrc";
      });

      # The user's directory, created as root at boot. Other backends define the same unit for
      # their users.
      providers.services.units = lib.mapAttrs' (
        user: _:
        lib.nameValuePair "user-services-dir--${user}" {
          description = "service directory for ${user}";
          requires = [ "tmpfiles-setup" ];
          type.oneshot.command = pkgs.writeShellScript "user-services-dir-${user}" ''
            ${lib.getExe' pkgs.coreutils "mkdir"} -p ${userRoot user}
            ${lib.getExe' pkgs.coreutils "chown"} ${user} ${userRoot user}
          '';
        }
      ) (cfg.user.usersOf "openrc");
    }

    (lib.mkIf (cfg.backend == "openrc") {
      # no initrd mode of its own yet
      providers.services.initrd.backend = lib.mkDefault "harmonix-rc";

      providers.services.supportedFeatures = {
        # supervise-daemon cannot bound a unit's start or stop
        startTimeout = false;
        stopTimeout = false;
        timeoutKill = false;
        finish = false;
        oneshotDown = false;

        # No notify or s6. No pidfile: supervise-daemon would treat the fork as the daemon dying.
        readiness = [
          "fork"
          "waitFor.socket"
          "waitFor.path"
          "waitFor.check"
        ];

        # command_user, which supervise-daemon takes as user:group
        user = true;
        group = true;

        path = true;
      };

      providers.services.pid1.exec = [ "${openrc}/bin/openrc-init" ];

      # Under another init: the runlevels openrc-init would run. `openrc` exits once they are up;
      # supervise-daemon keeps the services running.
      providers.services.pid1.hosted = {
        child = toString (
          pkgs.writeShellScript "openrc-child" ''
            for level in sysinit boot default; do
              ${openrc}/bin/openrc "$level" || echo "openrc: runlevel $level failed" >&2
            done
            exec ${lib.getExe' pkgs.coreutils "sleep"} infinity
          ''
        );

        # every service down, then the shutdown units
        stop = "${openrc}/bin/openrc shutdown";
      };

      # Fingerprints seeded at boot, not in activation, which also runs on switch. openrc's own
      # mount scripts are not in the generated runlevels, so harmonix-init mounts these.
      providers.services.initPaths = {
        ${runUnits}.copy = {
          from = initd;
          writable = true;
        };
      }
      // lib.getAttrs [
        "/sys/fs/cgroup"
        "/dev/pts"
        "/dev/shm"
        "/dev/mqueue"
      ] (import ../../providers/services/init-paths.nix { inherit config; });

      # `now`: without a time, openrc-shutdown does nothing.
      providers.services.pid1.shutdownCommands = {
        poweroff = "${openrc}/bin/openrc-shutdown --poweroff now";
        reboot = "${openrc}/bin/openrc-shutdown --reboot now";
        halt = "${openrc}/bin/openrc-shutdown --halt now";
      };

      # PAM stacks for supervise-daemon and start-stop-daemon, from openrc. Without them, units
      # with `user` fail authentication.
      security.pam.services = {
        supervise-daemon.text = ''
          auth      required  pam_permit.so
          account   required  pam_permit.so
          password  required  pam_deny.so
          session   optional  pam_limits.so conf=/etc/security/limits.conf
        '';

        start-stop-daemon.text = ''
          auth      required  pam_permit.so
          account   required  pam_permit.so
          password  required  pam_deny.so
          session   optional  pam_limits.so conf=/etc/security/limits.conf
        '';
      };

      environment.etc."init.d".source = initd;
      environment.etc."runlevels".source = runlevels;

      # Start services in parallel. One at a time, a oneshot that waits could block the unit it
      # waits for (tests/providers/core/readiness).
      environment.etc."rc.conf".text = ''
        rc_parallel="YES"
      '';

      environment.systemPackages = [ openrc ];

      # A unit is running if it is in /run/openrc/started. Units not started report `stopped`.
      providers.services.ctl.status = toString (
        pkgs.writeShellScript "openrc-status" (
          lib.concatStrings (
            lib.mapAttrsToList (name: unit: ''
              if [ -e /run/openrc/started/${name} ]; then
                printf '%s\t%s\n' ${lib.escapeShellArg name} ${
                  if kindOf unit == "oneshot" then "done" else "running"
                }
              else
                printf '%s\tstopped\n' ${lib.escapeShellArg name}
              fi
            '') bootSide
          )
        )
      );

      providers.services.switch = {
        # Read /run/openrc/started directly. rc-status skips services whose script is gone, which
        # are the units a switch removes.
        list = pkgs.writeShellScript "openrc-list" ''
          export PATH=${
            lib.makeBinPath [
              pkgs.coreutils
              pkgs.gnused
            ]
          }:$PATH

          [ -d /run/openrc/started ] || exit 0

          for path in /run/openrc/started/*; do
            unit=$(basename "$path")
            [ "$unit" = '*' ] && continue

            # A unit with no recorded fingerprint is still listed, as `unknown`, so the engine
            # reconciles it.
            fp=unknown
            if [ -e ${runUnits}/"$unit" ]; then
              fp=$(sed -n 's/^# fingerprint: //p' ${runUnits}/"$unit")
            fi

            printf '%s\t%s\n' "$unit" "''${fp:-unknown}"
          done
        '';

        activate = pkgs.writeShellScript "openrc-activate" ''
          export PATH=${
            lib.makeBinPath [
              pkgs.coreutils
              openrc
            ]
          }:$PATH

          while read -r unit; do
            rc-service "$unit" start || echo "  start $unit failed" >&2

            # record the fingerprint after starting, so a failed start is not recorded
            if [ -e /etc/init.d/"$unit" ]; then
              mkdir -p ${runUnits}
              install -m 0755 /etc/init.d/"$unit" ${runUnits}/"$unit"
            fi
          done
        '';

        deactivate = pkgs.writeShellScript "openrc-deactivate" ''
          export PATH=${
            lib.makeBinPath [
              pkgs.coreutils
              openrc
            ]
          }:$PATH

          while read -r unit; do
            # Point the started-service link at this generation's copy of the script, so stopping
            # works for units this switch removes.
            if [ -L /run/openrc/started/"$unit" ] && [ ! -e /run/openrc/started/"$unit" ] && [ -x ${runUnits}/"$unit" ]; then
              ln -sfn ${runUnits}/"$unit" /run/openrc/started/"$unit"
            fi

            # --nodeps: leave the units that need it running; `requires` only gates starting
            rc-service "$unit" --nodeps stop || echo "  stop $unit failed" >&2

            rm -f ${runUnits}/"$unit"
          done
        '';
      };
    })
  ];
}
