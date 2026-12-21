# how services.avahi runs, as providers.services units
{
  config,
  pkgs,
  lib,
  ...
}:
let
  cfg = config.services.avahi;
in
{
  config = lib.mkIfKernel config "services.avahi" [ "linux" ] {
    providers.services.units.avahi-daemon = {
      description = "avahi daemon service";

      # the bus, the logger, and the firewall where there is one; and the hostname, which is
      # what it announces
      requires = [
        "tmpfiles-setup"
        "set-hostname"
      ]
      ++ config.providers.services.lib.present [
        "dbus"
        "syslogd"
        "nftables"
      ];

      # the daemon reads its configuration from a fixed path; a change runs `reload` below
      type.service.reloadTriggers = [ cfg.configFile ];

      type.service = {
        command = lib.escapeShellArgs ([ (lib.getExe' cfg.package "avahi-daemon") ] ++ cfg.extraArgs);

        # a reload keeps the published records
        reload = "${lib.getExe' cfg.package "avahi-daemon"} -r";
      };
    };
  };
}
