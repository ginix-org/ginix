# how services.ratbagd runs, as providers.services units
#
# Separated from the module's own options and configuration so that what this module asks of
# the service contract is in one place, the same way a module implementing a `providers.*`
# contract keeps its implementation in a file named for it.
{
  config,
  lib,
  ...
}:
let
  cfg = config.services.ratbagd;
in
{
  config = lib.mkIf cfg.enable {
    providers.services.units.ratbagd = {
      description = "ratbagd";

      # the bus, which is how it is reached, and the logger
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
