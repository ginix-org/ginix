# services.keyd as providers.services units
{
  config,
  pkgs,
  lib,
  ...
}:
let
  cfg = config.services.keyd;
in
{
  config = lib.mkIfKernel config "services.keyd" [ "linux" ] {
    providers.services.units.keyd = {
      description = "keyd, a key remapping daemon";

      # after settle: keyd grabs the keyboards present when it starts
      requires = [
        "tmpfiles-setup"
      ]
      ++ config.providers.services.lib.present [ "syslogd" ]
      ++ config.providers.devices.lib.upTo "settled";

      # every source file of /etc/keyd; a change reloads keyd (see `reload`)
      type.service.reloadTriggers = lib.mapAttrsToList (_: v: v.source) cfg.configTree;

      type.service = {
        command = "${cfg.package}/bin/keyd";

        # re-reads the configuration without dropping the keyboard grabs
        reload = "${cfg.package}/bin/keyd reload";
      };

      environment = lib.optionalAttrs cfg.debug { KEYD_DEBUG = "2"; };
    };
  };
}
