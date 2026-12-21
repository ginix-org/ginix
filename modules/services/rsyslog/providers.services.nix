# services.rsyslog as providers.services units.
{
  config,
  pkgs,
  lib,
  ...
}:
let
  cfg = config.services.rsyslog;
in
{
  config = lib.mkIfKernel config "services.rsyslog" [ "linux" ] {
    providers.services.units.syslogd = {
      description = "system logging daemon";

      type.service = {
        command = "${pkgs.rsyslog-light}/bin/rsyslogd -n -d -f ${cfg.configFile}";

        # ready once it listens on /dev/log, not merely once running. A datagram socket, so the
        # path, not a connect.
        readiness.waitFor.path.path = "/dev/log";
      };

      # The unit is `syslogd`, as for sysklogd, so enabling both conflicts. The device manager
      # first, for /dev/log.
      requires = [
        # /var/log is created by the base tmpfiles rules
        "tmpfiles-setup"
      ]
      ++ config.providers.devices.lib.upTo "coldplugged";
    };
  };
}
