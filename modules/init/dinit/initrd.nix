# dinit in the initrd, under harmonix-initrd.
{
  config,
  pkgs,
  lib,
  ...
}:
let
  cfg = config.providers.services.initrd;
  dinit = config.init.dinit.package;
  dinitLib = import ./services.nix { inherit pkgs lib; };
  inherit (dinitLib) kindOf variantOf;

  units = lib.filterAttrs (_: u: u.enable) cfg.units;

  # not the system's: /run moves along to it
  socket = "/run/initrd-dinitctl";
  pidFile = "/run/initrd-dinit.pid";

  services = dinitLib.servicesFor {
    inherit units;
    logCommands = cfg.log.commands;

    # without a logger, output goes to the console
    unlogged.options = [ "shares-console" ];

    # A prompt holds the console until it is done. Stopping cancels a oneshot still starting, as
    # the other backends do; otherwise dinit waits for it, and a coldplug cut off from mdevd
    # never ends.
    extra =
      name: unit:
      let
        console = lib.elem name cfg.console;
        logged = (cfg.log.commands.${name} or null) != null;
        oneshot = kindOf unit == "oneshot";
      in
      lib.optionalAttrs (console || oneshot) {
        options =
          (if console then [ "runs-on-console" ] else lib.optional (!logged) "shares-console")
          ++ lib.optional oneshot "start-interruptible";
      };

    # dinit runs a command as an argv, not through a shell. A oneshot that fails opens the rescue
    # shell. The initramfs has no store paths for `path`: its packages are on the initramfs PATH.
    commandOf =
      name: unit:
      if !((variantOf unit) ? command) then
        null
      else if kindOf unit == "oneshot" then
        toString (
          pkgs.writeScript "${name}-or-rescue" ''
            #!/bin/sh
            # cancelled, not failed
            trap 'exit 130' INT
            (
            ${(variantOf unit).command}
            ) || exec ${cfg.failureCommand} ${lib.escapeShellArg "${name} failed"}
          ''
        )
      else
        (variantOf unit).command;
  };

  # paths under /etc/dinit.d, mapped to their files
  files =
    lib.mapAttrs (name: service: dinitLib.unitFile "initrd-${name}.env" name service) services
    // {
      boot = dinitLib.bootFor units;
    };

  child = pkgs.writeScript "dinit-initrd" ''
    #!/bin/sh
    PATH=/bin:/sbin
    export PATH
    echo $$ > ${pidFile}
    exec ${dinit}/bin/dinit -s -o -p ${socket} -d /etc/dinit.d -t boot
  '';

  # dinitctl waits as long as dinit runs, so wait beside it, at most a minute; harmonix-initrd
  # ends what is left
  stop = pkgs.writeScript "dinit-initrd-stop" ''
    #!/bin/sh
    ${dinit}/bin/dinitctl -p ${socket} shutdown &
    pid=$(cat ${pidFile})
    i=0
    while [ $i -lt 600 ] && kill -0 "$pid" 2>/dev/null; do
      sleep 0.1
      i=$((i + 1))
    done
  '';
in
{
  options.providers.services.initrd.backend = lib.mkOption {
    type = with lib.types; nullOr (enum [ "dinit" ]);
  };

  config = lib.mkMerge [
    # not only with the initrd enabled: the units' type reads the readiness
    (lib.mkIf (cfg.backend == "dinit") {
      providers.services.initrd = {
        child = toString child;
        stop = toString stop;

        # as on the system; dinit's `readiness-notification` is not used yet
        supportedFeatures.readiness = [
          "fork"
          "waitFor.socket"
          "waitFor.pidfile"
          "waitFor.path"
          "waitFor.check"
        ];
      };
    })

    (lib.mkIf (config.boot.initrd.enable && cfg.backend == "dinit") {
      boot.initrd.contents =
        lib.mapAttrsToList (name: source: {
          target = "/etc/dinit.d/${name}";
          inherit source;
        }) files
        # what the services run
        ++ cfg.lib.contentsOf "dinit" (map toString (lib.attrValues files));
    })
  ];
}
