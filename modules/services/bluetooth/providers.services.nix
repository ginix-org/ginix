# how services.bluetooth runs, as providers.services units
{
  config,
  pkgs,
  lib,
  ...
}:
let
  cfg = config.services.bluetooth;
in
{
  config = lib.mkIf cfg.enable {
    providers.services.units.bluetooth = {
      description = "bluetooth service";

      # the bus, which is how it is reached, and the logger
      requires = [
        "tmpfiles-setup"
      ]
      ++ config.providers.services.lib.present [
        "syslogd"
        "dbus"
      ];

      type.service.command =
        "${cfg.package}/libexec/bluetooth/bluetoothd -f ${cfg.configFile}"
        + lib.optionalString cfg.debug " -d";
    };
  };
}
