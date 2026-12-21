# how services.fprintd runs, as providers.services units
{
  config,
  pkgs,
  lib,
  ...
}:
let
  cfg = config.services.fprintd;
in
{
  config = lib.mkIfKernel config "services.fprintd" [ "linux" ] {
    providers.services.units.fprintd = {
      description = "fingerprint authentication daemon";

      requires = [
        "tmpfiles-setup"
        "polkit"
      ]
      ++ config.providers.services.lib.present [
        "dbus"
        "syslogd"
      ];

      type.service.command = "${cfg.package}/libexec/fprintd --no-timeout";

      environment = {
        G_MESSAGES_DEBUG = lib.mkIf cfg.debug "all";
      };
    };
  };
}
