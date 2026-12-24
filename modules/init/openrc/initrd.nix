# OpenRC in the initrd, under harmonix-initrd: the initrd's units as runscripts in the `default`
# runlevel.
{
  config,
  pkgs,
  lib,
  ...
}:
let
  cfg = config.providers.services.initrd;
  openrc = config.init.openrc.package;
  inherit (import ./runscripts.nix { inherit pkgs lib openrc; }) kindOf runscriptFor;

  # The initramfs has no store paths for `path`: its packages are on the initramfs PATH. A
  # oneshot that fails opens the rescue shell.
  units = lib.mapAttrs (
    name: unit:
    unit
    // {
      path = [ ];
    }
    // lib.optionalAttrs (kindOf unit == "oneshot") {
      type.oneshot = unit.type.oneshot // {
        command = toString (
          pkgs.writeScript "${name}-or-rescue" ''
            #!/bin/sh
            (
            ${unit.type.oneshot.command}
            ) || exec ${cfg.failureCommand} ${lib.escapeShellArg "${name} failed"}
          ''
        );
      };
    }
  ) (lib.filterAttrs (_: u: u.enable) cfg.units);

  scope = {
    inherit units;
    logCommands = cfg.log.commands;
  };

  # /etc/init.d, /etc/runlevels and /etc/rc.conf, where openrc looks for them. Every unit is in
  # `default`; ordering comes from `need`.
  etc = pkgs.runCommand "openrc-initrd-etc" { } (
    ''
      mkdir -p $out/init.d $out/runlevels/sysinit $out/runlevels/boot $out/runlevels/default
      mkdir -p $out/runlevels/shutdown

      # one at a time, a oneshot that waits could block the unit it waits for
      echo 'rc_parallel="YES"' > $out/rc.conf
    ''
    + lib.concatStrings (
      lib.mapAttrsToList (name: unit: ''
        install -m 0755 ${runscriptFor scope name unit} $out/init.d/${name}
        ln -s /etc/init.d/${name} $out/runlevels/default/${name}
      '') units
    )
  );

  # The store paths the runscripts and openrc's own scripts name, as a text file contentsOf
  # follows: it does not look inside directories.
  references = pkgs.runCommand "openrc-initrd-references" { } ''
    grep -rhoaE '${builtins.storeDir}/[a-z0-9]{32}-[A-Za-z0-9+._?=-]+(/[A-Za-z0-9+._?=@%-]+)*' ${etc}/init.d ${openrc}/libexec | sort -u > $out
  '';

  # The runlevels openrc-init would run. `openrc` exits once they are up; supervise-daemon keeps
  # the services running.
  child = pkgs.writeScript "openrc-initrd" ''
    #!/bin/sh
    PATH=/bin:/sbin
    export PATH
    for level in sysinit boot default; do
      ${openrc}/bin/openrc "$level" || echo "openrc: runlevel $level failed" >&2
    done
    while :; do sleep 3600; done
  '';

  # Every service down. Then its state, which is always /run/openrc: /run moves along to the
  # system, whose openrc would take the initrd's units for its own.
  stop = pkgs.writeScript "openrc-initrd-stop" ''
    #!/bin/sh
    ${openrc}/bin/openrc shutdown || :
    rm -rf /run/openrc
  '';
in
{
  options.providers.services.initrd.backend = lib.mkOption {
    type = with lib.types; nullOr (enum [ "openrc" ]);
  };

  config = lib.mkMerge [
    # not only with the initrd enabled: the units' type reads the readiness
    (lib.mkIf (cfg.backend == "openrc") {
      providers.services.initrd = {
        child = toString child;
        stop = toString stop;

        # as on the system
        supportedFeatures.readiness = [
          "fork"
          "waitFor.socket"
          "waitFor.path"
          "waitFor.check"
        ];
      };
    })

    (lib.mkIf (config.boot.initrd.enable && cfg.backend == "openrc") {
      boot.initrd.contents = [
        {
          target = "/etc/init.d";
          source = "${etc}/init.d";
        }
        {
          target = "/etc/runlevels";
          source = "${etc}/runlevels";
        }
        {
          target = "/etc/rc.conf";
          source = "${etc}/rc.conf";
        }
        # openrc-run's own scripts, by a path compiled in
        { source = "${openrc}/libexec"; }
      ]
      ++ cfg.lib.contentsOf "openrc" [ "${references}" ];
    })
  ];
}
