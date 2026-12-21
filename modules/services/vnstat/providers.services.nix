# services.vnstat as providers.services units.
{
  config,
  lib,
  ...
}:
let
  cfg = config.services.vnstat;
in
{
  config = lib.mkIf cfg.enable {
    providers.services.units.vnstat = {
      inherit (cfg) user group;

      description = "vnStat network traffic monitor";
      requires = [ "tmpfiles-setup" ] ++ config.providers.services.lib.present [ "syslogd" ];

      type.service = {
        command = "${cfg.package}/bin/vnstatd ${lib.escapeShellArgs cfg.extraArgs}";

        # no reload: vnstatd rereads the config from its startup argv on
        # SIGHUP, so a changed store path would never be picked up; the
        # restart on settings change loses unwritten data, accepted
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
