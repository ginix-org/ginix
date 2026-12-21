# how services.chrony runs, as providers.services units
{
  config,
  pkgs,
  lib,
  ...
}:
let
  cfg = config.services.chrony;
  notifySupport = lib.versionAtLeast cfg.package.version "4.9";

in
{
  config = lib.mkIfKernel config "services.chrony" [ "linux" "freebsd" ] {
    providers.services.units.chronyd = {
      description = "chrony ntp daemon";

      # its state, the logger, and the firewall where there is one
      requires = [
        "tmpfiles-setup"
      ]
      ++ config.providers.services.lib.present [
        "syslogd"
        "nftables"
      ];

      type.service = {
        command = "${cfg.package}/bin/chronyd " + lib.escapeShellArgs cfg.extraArgs;

        # chrony speaks s6 readiness from 4.9; the backend appends the descriptor
        readiness = lib.optional notifySupport { s6.flag = "-N"; } ++ [ "fork" ];
      };
    };

    providers.services.tmpfiles.rules = [
      {
        path = "/var/lib/chrony";
        type.directory = {
          mode = "0750";
          user = "chrony";
          group = "chrony";
        };
      }
      {
        path = "/var/lib/chrony/chrony.drift";
        type.file = {
          mode = "0640";
          user = "chrony";
          group = "chrony";
        };
      }
      {
        path = "/var/lib/chrony/chrony.keys";
        type.file = {
          mode = "0640";
          user = "chrony";
          group = "chrony";
        };
      }
    ];
  };
}
