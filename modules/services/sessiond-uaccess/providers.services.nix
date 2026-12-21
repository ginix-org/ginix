# services.sessiond-uaccess as providers.services units.
{
  config,
  pkgs,
  lib,
  ...
}:
let
  cfg = config.services.sessiond-uaccess;
in
{
  config = lib.mkIfKernel config "services.sessiond-uaccess" [ "linux" ] {
    providers.services.units.sessiond-uaccess = {
      description = "grant device access to active local sessions";

      # sessiond, whose sessions it watches
      requires = [ "sessiond" ];

      type.service.command =
        "${lib.getExe cfg.package} --log-target syslog --rules-dirs ${cfg.package}/share/sessiond-uaccess/rules "
        + lib.optionalString (cfg.extraConfig != "") "--rules-dirs ${cfg.configFile}";
      environment =
        if cfg.debug then
          {
            LOG_LEVEL = "debug";
          }
        else
          {
            LOG_LEVEL = lib.mkDefault "info";
          };
    };
  };
}
