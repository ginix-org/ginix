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
  config = lib.mkIf cfg.enable {
    providers.services.units.keyd = {
      description = "keyd, a key remapping daemon";

      # after settle: keyd grabs the keyboards present when it starts
      requires = [
        "tmpfiles-setup"
      ]
      ++ config.providers.services.lib.present [ "syslogd" ]
      ++ config.providers.devices.lib.upTo "settled";

      # restart, not reload: a reload would reread the pinned projection, and
      # a changed keyboard config is a new projection
      type.service = {
        etc = cfg.etcProjection;

        command = "${cfg.package}/bin/keyd";
      };

      environment = lib.optionalAttrs cfg.debug { KEYD_DEBUG = "2"; };
    };
  };
}
