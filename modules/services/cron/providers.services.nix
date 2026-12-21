# how services.cron runs, as providers.services units
{
  config,
  pkgs,
  lib,
  ...
}:
let
  cfg = config.services.cron;
in
{
  config = lib.mkIfKernel config "services.cron" [ "linux" ] {
    providers.services.units.cron = {
      description = "cron daemon";
      requires = [ "tmpfiles-setup" ] ++ config.providers.services.lib.present [ "syslogd" ];

      # read from a fixed path, so named here to restart the daemon on change
      type.service.reloadTriggers = [ cfg.crontabFile ];

      type.service = {
        # `-n` runs in the foreground, so `fork` readiness.
        #
        # A changed crontab restarts the daemon. Not a reload: cronie's SIGHUP only reopens its
        # log, and store files share one mtime, so cronie would not notice the change itself.
        command = "${lib.getExe cfg.package} -n ${lib.escapeShellArgs cfg.extraArgs}";
        readiness = "fork";
      };
    };

    providers.services.tmpfiles.rules = [
      {
        path = "/var/cron";
        type.directory.mode = "0710";
      }
      {
        path = "/var/spool";
        type.directory.mode = "0755";
      }
      {
        path = "/var/spool/cron";
        type.directory.mode = "0755";
      }

      # ensure this directory exists - cronie complains if it doesn't
      {
        type = "directory";
        path = "/etc/cron.d";
      }
    ];
  };
}
