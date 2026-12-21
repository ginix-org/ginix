# how services.earlyoom runs, as providers.services units
{
  config,
  pkgs,
  lib,
  ...
}:
let
  cfg = config.services.earlyoom;
in
{
  config = lib.mkIfKernel config "services.earlyoom" [ "linux" ] {
    providers.services.units.earlyoom = {
      description = "early oom daemon";
      requires = [ "tmpfiles-setup" ] ++ config.providers.services.lib.present [ "syslogd" ];

      # with `-n` earlyoom sends desktop notifications through dbus-send
      path = lib.optional (lib.elem "-n" cfg.extraArgs) pkgs.dbus;

      type.service.command = "${cfg.package}/bin/earlyoom --syslog " + lib.escapeShellArgs cfg.extraArgs;
    };
  };
}
