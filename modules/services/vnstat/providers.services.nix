# services.vnstat as providers.services units.
{
  config,
  pkgs,
  lib,
  ...
}:
let
  cfg = config.services.vnstat;
in
{
  config = lib.mkIfKernel config "services.vnstat" [ "linux" ] {
    providers.services.units.vnstat = {
      inherit (cfg) user group;

      description = "vnStat network traffic monitor";
      requires = [ "tmpfiles-setup" ] ++ config.providers.services.lib.present [ "syslogd" ];

      # read from /etc, which the command does not name
      type.service.reloadTriggers = [ cfg.configFile ];

      type.service = {
        command = "${cfg.package}/bin/vnstatd ${lib.escapeShellArgs cfg.extraArgs}";

        # vnstatd rereads its configuration on SIGHUP; a restart loses unwritten data
        reload = "${lib.getExe' pkgs.procps "pkill"} -HUP -x vnstatd";
      };
    };

    providers.services.tmpfiles.rules = lib.optionals (cfg.settings.DatabaseDir == "/var/lib/vnstat") [
      {
        path = cfg.settings.DatabaseDir;
        type.directory = {
          mode = "0750";
          inherit (cfg) user group;
        };
      }
    ];
  };
}
