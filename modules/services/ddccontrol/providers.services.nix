# how services.ddccontrol runs, as providers.services units
{
  config,
  pkgs,
  lib,
  ...
}:
let
  cfg = config.services.ddccontrol;
in
{
  config = lib.mkIfKernel config "services.ddccontrol" [ "linux" ] {
    providers.services.units.ddccontrol = {
      description = "control monitor parameters, like brightness, contrast, and other...";

      # the bus, which is how it is reached, and the logger
      requires = [
        "tmpfiles-setup"
      ]
      ++ config.providers.services.lib.present [
        "syslogd"
        "dbus"
      ];

      type.service.command = "${pkgs.ddccontrol}/libexec/ddccontrol/ddccontrol_service";
    };
  };
}
