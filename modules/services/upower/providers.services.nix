# services.upower as providers.services units.
{
  config,
  pkgs,
  lib,
  ...
}:
let
  cfg = config.services.upower;
in
{
  config = lib.mkIfKernel config "services.upower" [ "linux" ] {
    providers.services.units.upower = {
      description = "daemon for power management";

      # the bus it is reached over, and the logger
      requires = [
        "tmpfiles-setup"
      ]
      ++ config.providers.services.lib.present [
        "syslogd"
        "dbus"
        "polkit"
      ];

      type.service.command = "${cfg.package}/libexec/upowerd";
    };
  };
}
