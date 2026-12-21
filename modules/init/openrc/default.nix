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

  openrc = config.openrc.package;

  # The running generation's runscripts. During a switch /etc/init.d already holds the new
  # generation, and lacks the scripts of removed units, which are needed to stop them.
  runUnits = "/run/openrc-units";

  # `need`, not `after`, so a failed dependency blocks the start. Edges to units this backend
  # does not emit are dropped, or openrc would refuse the service.
  dependsOf =
    unit:
    let
      real = lib.filter (dep: bootSide ? ${dep}) unit.requires;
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

  runscript =
    name: unit:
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
          ${dependsOf unit}
        }

        ${environmentOf unit}
      ''
      + (
        if kind == "oneshot" then
          ''
            # started once the command returns
            start() {
              ${
                if cfg.log.commands.${name} == null then
                  v.command
                else
                  ''
                    # through the logger; the exit status comes back on fd 3 (sh has no pipefail)
                    rc=$( { { ${v.command}; echo $? >&3; } 2>&1 | ${
                      lib.escapeShellArgs cfg.log.commands.${name}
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
            ${lib.optionalString (cfg.log.commands.${name} != null) ''
              output_logger=${lib.escapeShellArg (lib.escapeShellArgs cfg.log.commands.${name})}
              error_logger=${lib.escapeShellArg (lib.escapeShellArgs cfg.log.commands.${name})}
            ''}
            ${waitForBlock name unit}
          ''
      )
    );

  initd = pkgs.runCommand "openrc-init.d" { } (
    ''
      mkdir -p $out
    ''
    + lib.concatStrings (
      lib.mapAttrsToList (name: unit: ''
        install -m 0755 ${runscript name unit} $out/${name}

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
in
{
  options.openrc = {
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
  };

  options.providers.services = {
    backend = lib.mkOption {
      type = lib.types.enum [ "openrc" ];
    };
  };

  config = lib.mkMerge [
    (lib.mkIf config.openrc.enable {
      providers.services.backend = lib.mkDefault "openrc";
    })

    (lib.mkIf (cfg.backend == "openrc") {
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

      # Fingerprints seeded at boot, not in activation, which also runs on switch. openrc's own
      # mount scripts are not in the generated runlevels, so finix-init mounts these.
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
