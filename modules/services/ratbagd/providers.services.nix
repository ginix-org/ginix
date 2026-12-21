# services.ratbagd as providers.services units.
{
  config,
  lib,
  ...
}:
let
  cfg = config.services.ratbagd;
in
{
  config = lib.mkIfKernel config "services.ratbagd" [ "linux" ] {
    providers.services.units.ratbagd = {
      description = "ratbagd";

      # the bus it is reached over, and the logger
      requires = [
        "tmpfiles-setup"
      ]
      ++ config.providers.services.lib.present [
        "dbus"
        "syslogd"
      ];

      type.service.command = lib.getExe' cfg.package "ratbagd";
    };
  };
}
