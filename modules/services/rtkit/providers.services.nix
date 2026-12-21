# services.rtkit as providers.services units.
{
  config,
  pkgs,
  lib,
  ...
}:
let
  cfg = config.services.rtkit;
in
{
  config = lib.mkIfKernel config "services.rtkit" [ "linux" ] {
    providers.services.units.rtkit-daemon = {
      description = "RealtimeKit scheduling policy service";

      # polkit, which it asks about clients, and the bus it is reached over
      requires = [
        "polkit"
      ]
      ++ config.providers.services.lib.present [
        "dbus"
        "syslogd"
      ];

      type.service.command =
        "${cfg.package}/libexec/rtkit-daemon" + lib.optionalString cfg.debug " --debug";
    };
  };
}
