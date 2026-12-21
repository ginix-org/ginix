# how services.atd runs, as providers.services units
{
  config,
  pkgs,
  lib,
  ...
}:
let
  cfg = config.services.atd;
in
{
  config = lib.mkIfKernel config "services.atd" [ "linux" ] {
    providers.services.units.atd = {
      description = "deferred execution scheduler";
      requires = [ "tmpfiles-setup" ] ++ config.providers.services.lib.present [ "syslogd" ];

      type.service = {
        # `-f` runs in the foreground, so `fork` readiness
        command = "${pkgs.at}/bin/atd -f " + lib.escapeShellArgs cfg.extraArgs;
        readiness = "fork";
      };
    };

    providers.services.tmpfiles.rules = [
      {
        path = "/var/spool/atjobs";
        type.directory = {
          mode = "1770";
          user = "atd";
          group = "atd";
        };
      }
      {
        path = "/var/spool/atjobs/.SEQ";
        type.file = {
          mode = "0600";
          user = "atd";
          group = "atd";
        };
      }
      {
        path = "/var/spool/atspool";
        type.directory = {
          mode = "1770";
          user = "atd";
          group = "atd";
        };
      }
    ];
  };
}
