# services.lact as providers.services units
{
  config,
  pkgs,
  lib,
  ...
}:
let
  cfg = config.services.lact;
in
{
  config = lib.mkIfKernel config "services.lact" [ "linux" ] {
    providers.services.units.lactd = {
      description = "LACT GPU control daemon";

      # lact's unit orders after multi-user.target; what it uses is its state and the logger
      requires = [ "tmpfiles-setup" ] ++ config.providers.services.lib.present [ "syslogd" ];

      # `Nice=-10` from lact's unit, applied with nice(1)
      type.service.command = "${lib.getExe' pkgs.coreutils "nice"} -n -10 ${lib.getExe' cfg.package "lact"} daemon";

      # the config file's source, so a change restarts the daemon
      type.service.reloadTriggers = lib.optional (
        cfg.settings != { }
      ) config.environment.etc."lact/config.yaml".source;
    };
  };
}
