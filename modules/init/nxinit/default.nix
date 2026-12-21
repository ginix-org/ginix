# A providers.init implementation backed by nxinit (github.com/bunless/nxinit), which only runs
# one child, reaps, and answers reboot and poweroff signals.
#
# It runs any service manager that offers providers.services.pid1.hosted. finix-rc is imported
# with it and is the default.
#
# pkgs/nxinit patches two things in: a configurable rc.init, and running rc.shutdown on a
# shutdown signal instead of rebooting at once. nxinit is WIP upstream; this is tested in VMs
# only.
{
  config,
  pkgs,
  lib,
  ...
}:
let
  rc = import ../../providers/init/hosted.nix { inherit config pkgs lib; };

  # From pkgs/nxinit. Its rc.init and rc.shutdown paths are compiled in.
  nxinit' = pkgs.callPackage ../../../pkgs/nxinit {
    inherit (rc) rcinit rcshutdown;
  };
in
{
  imports = [ ../finix-rc ];

  options.nxinit.enable = lib.mkOption {
    type = lib.types.bool;
    default = false;
    example = true;
    description = ''
      Whether to boot nxinit as PID 1. Sets {option}`providers.init.backend` to `nxinit`, and
      {option}`providers.services.backend` to `finix-rc`, by default.
    '';
  };

  options.providers.init.backend = lib.mkOption {
    type = lib.types.enum [ "nxinit" ];
  };

  config = lib.mkMerge [
    (lib.mkIfKernel config "nxinit" [ "linux" ] {
      providers.init.backend = lib.mkDefault "nxinit";
      # below mkDefault, so another service manager's `enable` wins
      providers.services.backend = lib.mkOverride 1100 "finix-rc";
    })

    (lib.mkIf (config.providers.init.backend == "nxinit") {
      assertions = [ rc.assertion ];

      providers.init.exec = [ (lib.getExe' nxinit' "nxinit") ];

      # /dev/fd: nxinit execs through a file descriptor, so a script interpreter is handed
      # /dev/fd/N. udev creates /dev/fd only later, so finix-init links it before the exec. Not
      # needed once rc.init is an ELF.
      #
      # nxinit mounts nothing, so finix-init mounts these.
      providers.services.initPaths = {
        "/dev/fd".symlink.target = "/proc/self/fd";
      }
      // lib.getAttrs [
        "/sys/fs/cgroup"
        "/dev/pts"
        "/dev/shm"
        "/dev/mqueue"
      ] (import ../../providers/services/init-paths.nix { inherit config; });

      # Shutdown is a signal to pid 1; nxinit then runs rc.shutdown.
      providers.init.shutdownCommands =
        let
          signal =
            sig:
            toString (
              pkgs.writeShellScript "nxinit-${sig}" ''
                exec ${lib.getExe' pkgs.coreutils "kill"} -s ${sig} 1
              ''
            );
        in
        {
          # USR1 reboots and USR2 powers off (sinit differs). halt is poweroff.
          #
          # Ctrl-Alt-Del does nothing: nxinit does not handle SIGINT.
          poweroff = signal "USR2";
          halt = signal "USR2";
          reboot = signal "USR1";
        };
    })
  ];
}
