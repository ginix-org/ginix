# how services.docker runs, as providers.services units
{
  config,
  pkgs,
  lib,
  ...
}:
let
  cfg = config.services.docker;
in
{
  config = lib.mkIf cfg.enable {
    providers.services.units.docker = {
      description = "docker daemon";

      # the logger, and the firewall, which docker adds rules to
      requires = [
        "tmpfiles-setup"
        "network-online"
      ]
      ++ config.providers.services.lib.present [
        "syslogd"
        "nftables"
      ];

      # dockerd runs modprobe and the configured extra packages by name
      path = [ pkgs.kmod ] ++ cfg.extraPackages;

      type.service = {
        command = "${cfg.package}/bin/dockerd " + lib.escapeShellArgs cfg.extraArgs;

        # no reload: dockerd rereads its startup config file on SIGHUP

        # sd_notify where observable, otherwise ready once spawned
        readiness = [
          "notify"
          "fork"
        ];
      };
    };
  };
}
