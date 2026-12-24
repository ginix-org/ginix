# runit in the initrd, under harmonix-initrd: runsvdir over service directories built from the
# initrd's units.
{
  config,
  pkgs,
  lib,
  ...
}:
let
  cfg = config.providers.services.initrd;
  inherit (import ./tree.nix { inherit pkgs lib; }) serviceTree;

  kindOf = unit: lib.head (lib.attrNames unit.type);

  # not the system's: /run moves along to it
  scanDir = "/run/initrd-runit/service";
  latchDir = "/run/initrd-runit/latch";

  # The initramfs has no store paths for `path`: its packages are on the initramfs PATH. A
  # oneshot that fails opens the rescue shell, then waits: its run script latches it once the
  # command returns, which would start its dependants.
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
            ) && exit
            ${cfg.failureCommand} ${lib.escapeShellArg "${name} failed"}
            while :; do sleep 3600; done
          ''
        );
      };
    }
  ) (lib.filterAttrs (_: u: u.enable) cfg.units);

  tree = serviceTree {
    label = "initrd";
    inherit units latchDir;
    logCommands = cfg.log.commands;
  };

  # The run scripts the tree links to, as a text file contentsOf follows: it does not look
  # inside directories.
  references = pkgs.runCommand "runit-initrd-references" { } ''
    find ${tree} -type l -exec readlink {} + | sort -u > $out
  '';

  # runit on PATH, since runsvdir execs runsv by name. `-P` gives each runsv a session.
  child = pkgs.writeScript "runit-initrd" ''
    #!/bin/sh
    PATH=${pkgs.runit}/bin:/bin:/sbin
    export PATH
    mkdir -p ${latchDir} ${dirOf scanDir}
    cp -rL ${tree} ${scanDir}
    chmod -R u+w ${scanDir}
    exec runsvdir -P ${scanDir}
  '';

  # every service at once, as runit has no order; KILL after 10s
  stop = pkgs.writeScript "runit-initrd-stop" ''
    #!/bin/sh
    ${pkgs.runit}/bin/sv -w 10 force-stop ${scanDir}/* > /dev/null
  '';
in
{
  options.providers.services.initrd.backend = lib.mkOption {
    type = with lib.types; nullOr (enum [ "runit" ]);
  };

  config = lib.mkMerge [
    # not only with the initrd enabled: the units' type reads the readiness
    (lib.mkIf (cfg.backend == "runit") {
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

    (lib.mkIf (config.boot.initrd.enable && cfg.backend == "runit") {
      boot.initrd.contents = [
        { source = tree; }
      ]
      ++ cfg.lib.contentsOf "runit" [ "${references}" ];
    })
  ];
}
