# services.udisks2 as providers.services units.
{
  config,
  pkgs,
  lib,
  ...
}:
let
  cfg = config.services.udisks2;
in
{
  config = lib.mkIf cfg.enable {
    providers.services.units.udisks2 = {
      description = "disk manager";

      # the bus it is reached over, and the logger
      requires = [
        "tmpfiles-setup"
      ]
      ++ config.providers.services.lib.present [
        "syslogd"
        "dbus"
        "polkit"
      ];

      type.service = {
        etc = cfg.etcProjection;

        command = "${cfg.package}/libexec/udisks2/udisksd" + lib.optionalString cfg.debug " --debug";
      };
    };
  };
}
