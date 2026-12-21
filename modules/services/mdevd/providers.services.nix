# services.mdevd as providers.services units
{
  config,
  pkgs,
  lib,
  ...
}:
let
  cfg = config.services.mdevd;
in
{
  config = lib.mkIfKernel config "services.mdevd" [ "linux" ] {
    providers.services.units.mdevd = {
      description = "device event daemon (mdevd)";

      type.service = {
        command =
          "${cfg.package}/bin/mdevd -F /run/current-system/firmware -f ${cfg.mdevConf}"
          + lib.optionalString (cfg.nlgroups != null) " -O ${toString cfg.nlgroups}"
          + lib.optionalString cfg.debug " -v 3";

        # best first. `-D` enables s6 readiness; the backend appends the descriptor.
        readiness = [
          { s6.flag = "-D"; }
          "fork"
        ];
      };

      # no `path`: the daemon, the modalias rule and the disk script name their commands
      # absolutely
    };
  };
}
