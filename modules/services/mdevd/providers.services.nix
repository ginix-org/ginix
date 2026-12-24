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
  config = lib.mkIf cfg.enable {
    providers.services.units.mdevd = {
      description = "device event daemon (mdevd)";

      type.service = import ./readiness.nix { inherit pkgs lib; } {
        supported = config.providers.services.supportedFeatures.readiness;
        file = "/run/mdevd.ready";
        bin = "${pkgs.coreutils}/bin/";
        command =
          "${cfg.package}/bin/mdevd -F /run/current-system/firmware -f ${cfg.mdevConf}"
          + lib.optionalString (cfg.nlgroups != null) " -O ${toString cfg.nlgroups}"
          + lib.optionalString cfg.debug " -v 3";
      };

      # no `path`: the daemon, the modalias rule and the disk script name their commands
      # absolutely
    };
  };
}
