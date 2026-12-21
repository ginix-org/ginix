# services.power-profiles-daemon as providers.services units.
{
  config,
  pkgs,
  lib,
  ...
}:
let
  cfg = config.services.power-profiles-daemon;
in
{
  config = lib.mkIfKernel config "services.power-profiles-daemon" [ "linux" ] {
    providers.services.units.power-profiles-daemon = {
      description = "power profiles daemon";

      # the bus it is reached over, and the logger
      requires = [
        "tmpfiles-setup"
      ]
      ++ config.providers.services.lib.present [
        "syslogd"
        "dbus"
        "polkit"
      ];

      type.service.command = "${cfg.package}/libexec/power-profiles-daemon";
    };

    providers.services.tmpfiles.rules = [
      {
        type = "directory";
        path = "/var/lib/power-profiles-daemon";
      }
    ];
  };
}
