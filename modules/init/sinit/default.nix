# A providers.init implementation backed by sinit (suckless.org), which only runs one child,
# reaps, and answers poweroff and reboot signals.
#
# It runs any service manager that offers providers.services.pid1.hosted. finix-rc is imported
# with it and is the default.
{
  config,
  pkgs,
  lib,
  ...
}:
let
  rc = import ../../providers/init/hosted.nix { inherit config pkgs lib; };

  sinit' = pkgs.sinit.override {
    inherit (rc) rcinit rcshutdown;
  };
in
{
  imports = [ ../finix-rc ];

  options.sinit.enable = lib.mkOption {
    type = lib.types.bool;
    default = false;
    example = true;
    description = ''
      Whether to boot sinit as PID 1. Sets {option}`providers.init.backend` to `sinit`, and
      {option}`providers.services.backend` to `finix-rc`, by default.
    '';
  };

  options.providers.init.backend = lib.mkOption {
    type = lib.types.enum [ "sinit" ];
  };

  config = lib.mkMerge [
    (lib.mkIfKernel config "sinit" [ "linux" ] {
      providers.init.backend = lib.mkDefault "sinit";
      # below mkDefault, so another service manager's `enable` wins
      providers.services.backend = lib.mkOverride 1100 "finix-rc";
    })

    (lib.mkIf (config.providers.init.backend == "sinit") {
      assertions = [ rc.assertion ];

      providers.init.exec = [ (lib.getExe' sinit' "sinit") ];

      # sinit mounts nothing, so finix-init mounts these
      providers.services.initPaths = lib.getAttrs [
        "/sys/fs/cgroup"
        "/dev/pts"
        "/dev/shm"
        "/dev/mqueue"
      ] (import ../../providers/services/init-paths.nix { inherit config; });

      # Shutdown is a signal to pid 1 (USR1 poweroff, INT reboot); sinit then runs rc.shutdown.
      # INT is also Ctrl-Alt-Del. halt is poweroff.
      providers.init.shutdownCommands =
        let
          signal =
            sig:
            toString (
              pkgs.writeShellScript "sinit-${sig}" ''
                exec ${lib.getExe' pkgs.coreutils "kill"} -s ${sig} 1
              ''
            );
        in
        {
          poweroff = signal "USR1";
          halt = signal "USR1";
          reboot = signal "INT";
        };
    })
  ];
}
