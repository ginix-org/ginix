# services.sessiond-power as providers.services units.
{
  config,
  lib,
  ...
}:
let
  cfg = config.services.sessiond-power;
in
{
  config = lib.mkIfKernel config "services.sessiond-power" [ "linux" ] {
    providers.services.units.sessiond-power = {
      description = "Power action handler for sessiond";

      # a sessiond client, over the bus
      requires = [ "sessiond" ];

      type.service.command = "${lib.getExe cfg.package} --config ${cfg.configFile} --log-target syslog";

      environment = {
        LOG_LEVEL = if cfg.debug then "debug" else lib.mkDefault "info";
      };
    };
  };
}
