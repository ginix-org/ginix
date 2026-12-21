# How programs.modprobe runs, as providers.services units.
{
  config,
  pkgs,
  lib,
  ...
}:
let
  cfg = config.programs.modprobe;
in
{
  config = lib.mkIfKernel config "programs.modprobe" [ "linux" ] {
    providers.services.units.modprobe = {
      description = "load the configured kernel modules";

      # no requires; daemons that need a driver require this

      # one at a time; a module that will not load is reported, not fatal
      type.oneshot.command = pkgs.writeShellScript "load-kernel-modules" ''
        for module in ${lib.escapeShellArgs config.boot.kernelModules}; do
          ${lib.getExe' pkgs.kmod "modprobe"} -b "$module" ||
            echo "modprobe: $module could not be loaded" >&2
        done
      '';
    };
  };
}
