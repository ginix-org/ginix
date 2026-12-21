# services.keventd as providers.services units
{
  config,
  pkgs,
  lib,
  ...
}:
let
  cfg = config.services.keventd;

  # keventd ships in finit
  finit = pkgs.finit.override { udevSupport = true; };
in
{
  config = lib.mkIfKernel config "services.keventd" [ "linux" ] {
    providers.services.units.keventd = {
      description = "device event daemon (keventd)";

      # helpers called by the rules are run by name
      inherit (cfg) path;

      # the rules' source, so a change restarts the daemon
      type.service.reloadTriggers = [ cfg.rules ];

      type.service = {
        command = "${finit}/libexec/finit/keventd ${lib.escapeShellArgs cfg.extraArgs}";

        # up once running
        readiness = "fork";
      };
    };
  };
}
