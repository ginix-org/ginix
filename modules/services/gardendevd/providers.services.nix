# gardendevd as a providers.services unit. Coldplug and settle are in providers.devices.nix.
{
  config,
  lib,
  ...
}:
let
  cfg = config.services.gardendevd;
in
{
  config = lib.mkIfKernel config "services.gardendevd" [ "linux" ] {
    providers.services.units.gardendevd = {
      description = "device event daemon (gardendevd)";

      # rule helpers are run by name
      inherit (cfg) path;

      type.service = {
        command = "${cfg.package}/bin/gardendevd " + lib.escapeShellArgs cfg.extraArgs;

        # best first; the backend appends the `-D` descriptor
        readiness = [
          { s6.flag = "-D"; }
          "fork"
        ];
      };
    };
  };
}
